// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {IBuyCallback, IRepayCallback, ISellCallback} from "midnight/src/interfaces/ICallbacks.sol";
import {IMidnight, Market, Offer} from "midnight/src/interfaces/IMidnight.sol";
import {CALLBACK_SUCCESS, WAD} from "midnight/src/libraries/ConstantsLib.sol";
import {IdLib} from "midnight/src/libraries/IdLib.sol";
import {SafeTransferLib} from "midnight/src/libraries/SafeTransferLib.sol";
import {UtilsLib} from "midnight/src/libraries/UtilsLib.sol";
import {TakeAmountsLib} from "midnight/src/periphery/libraries/TakeAmountsLib.sol";
import {LimitKeys} from "./LimitKeys.sol";
import {MidnightManagedAccountLimits} from "./MidnightManagedAccountLimits.sol";

interface IERC20Approve {
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @notice A Midnight account whose operators manage the owner's position within owner-configured limits.
/// @dev Treasury-funded operations pull the exact amount just in time. Rolls use only the proceeds of the new borrow.
contract MidnightManagedAccount is MidnightManagedAccountLimits, IBuyCallback, IRepayCallback, ISellCallback {
    using UtilsLib for uint256;

    enum PaymentKind {
        None,
        Buy,
        Repay
    }

    struct RollCollateral {
        uint256 fromIndex;
        uint256 toIndex;
        uint256 assets;
    }

    error InvalidTreasury();
    error AccountPaused();
    error NotOperator();
    error InvalidOfferSide();
    error MarketMatured();
    error MarketNotEnabled();
    error DebtLimitExceeded();
    error InsufficientAssetsOut();
    error ExcessiveAssetsIn();
    error BorrowRateAboveLimit();
    error LendRateBelowLimit();
    error ExitNotEnabled();
    error ExitPriceBelowLimit();
    error OutstandingCredit();
    error OutstandingDebt();
    error InvalidExitUnits();
    error UnexpectedPosition();
    error InvalidRollMarkets();
    error InvalidRollCollateral();
    error NoDebt();
    error ExcessiveRollUnits();
    error PositionLocked();
    error ApproveFailed();
    error ReentrantCall();
    error OnlyMidnight();
    error UnexpectedCallback();
    error PaymentNotConsumed();

    event SetTreasury(address indexed treasury);
    event Borrow(
        address indexed operator,
        bytes32 indexed marketId,
        address indexed receiver,
        uint256 units,
        uint256 sellerAssets,
        uint256 debtAfter
    );
    event Lend(
        address indexed operator, bytes32 indexed marketId, uint256 units, uint256 buyerAssets, uint256 pendingFee
    );
    event ExitLend(
        address indexed operator,
        bytes32 indexed marketId,
        address indexed receiver,
        uint256 units,
        uint256 sellerAssets
    );
    event ExitBorrow(address indexed operator, bytes32 indexed marketId, uint256 units, uint256 buyerAssets);
    event Roll(
        address indexed operator,
        bytes32 indexed fromId,
        bytes32 indexed toId,
        uint256 repaid,
        uint256 newUnits,
        uint256 debtAfter,
        address collateralToken,
        uint256 collateralAssets
    );
    event Withdraw(address indexed operator, bytes32 indexed marketId, address indexed receiver, uint256 units);
    event Repay(address indexed operator, bytes32 indexed marketId, uint256 units);
    event SupplyCollateral(address indexed operator, bytes32 indexed marketId, uint256 collateralIndex, uint256 assets);
    event WithdrawCollateral(
        address indexed operator,
        bytes32 indexed marketId,
        address indexed receiver,
        uint256 collateralIndex,
        uint256 assets
    );
    event Sweep(address indexed token, address indexed receiver, uint256 amount);

    IMidnight public immutable MIDNIGHT;

    address public treasury;

    bool transient entered;

    PaymentKind transient expectedPayment;
    bytes32 transient expectedMarketId;
    uint256 transient expectedMaxAssets;
    uint256 transient expectedUnits;

    uint256 transient buyPendingFee;
    bytes32 transient expectedRollHash;

    modifier operate() {
        _startOperation(false);
        _;
        entered = false;
    }

    /// @dev Stays available while paused so that a freeze cannot leave the position undefended.
    modifier operateRiskReducing() {
        _startOperation(true);
        _;
        entered = false;
    }

    function _startOperation(bool allowedWhilePaused) private {
        require(!entered, ReentrantCall());
        entered = true;
        require(allowedWhilePaused || !paused, AccountPaused());
        require(isOperator[msg.sender], NotOperator());
    }

    constructor(address owner, address midnight) MidnightManagedAccountLimits(owner) {
        MIDNIGHT = IMidnight(midnight);
        treasury = owner;
        emit SetTreasury(owner);
    }

    function setTreasury(address newTreasury) external onlyOwner {
        require(newTreasury != address(0), InvalidTreasury());
        treasury = newTreasury;
        emit SetTreasury(newTreasury);
    }

    /// @notice Open or increase debt. Sell existing credit separately via exitLend.
    function borrow(
        Offer memory offer,
        bytes memory ratifierData,
        uint256 units,
        address receiver,
        uint256 minAssetsOut
    ) external operate returns (uint256 buyerAssets, uint256 sellerAssets) {
        require(offer.buy, InvalidOfferSide());
        require(offer.market.maturity > block.timestamp, MarketMatured());

        bytes32 marketId = IdLib.toId(offer.market);
        MarketConfig memory config = marketConfig[marketId];
        require(config.enabled, MarketNotEnabled());
        require(_currentCredit(offer.market, marketId) == 0, OutstandingCredit());
        uint256 debtBefore = MIDNIGHT.debt(marketId, OWNER);

        _consumeLimit(LimitKeys.borrowUnits(marketId), units);
        _consumeLimit(LimitKeys.borrowUnits(marketId, msg.sender), units);
        _consumeLimit(LimitKeys.tokenBorrowUnits(offer.market.loanToken), units);

        (buyerAssets, sellerAssets) = MIDNIGHT.take(offer, ratifierData, units, OWNER, receiver, address(0), "");

        require(sellerAssets > 0 && sellerAssets >= minAssetsOut, InsufficientAssetsOut());

        uint256 debtAfter =
            _checkBorrow(marketId, config, offer.market.maturity - block.timestamp, debtBefore, units, sellerAssets);

        _consumeLimit(LimitKeys.borrowAssetsOut(marketId, receiver), sellerAssets);

        emit Borrow(msg.sender, marketId, receiver, units, sellerAssets, debtAfter);
    }

    /// @notice Open or increase credit. Buy back existing debt separately via exitBorrow.
    function lend(Offer memory offer, bytes memory ratifierData, uint256 units, uint256 maxAssetsIn)
        external
        operate
        returns (uint256 buyerAssets, uint256 sellerAssets)
    {
        require(!offer.buy, InvalidOfferSide());
        require(offer.market.maturity > block.timestamp, MarketMatured());

        bytes32 marketId = IdLib.toId(offer.market);
        MarketConfig memory config = marketConfig[marketId];
        require(config.enabled, MarketNotEnabled());

        require(MIDNIGHT.debt(marketId, OWNER) == 0, OutstandingDebt());
        uint256 creditBefore = _currentCredit(offer.market, marketId);

        uint256 pendingFee;
        (buyerAssets, sellerAssets, pendingFee) = _buy(offer, ratifierData, marketId, units, maxAssetsIn);
        require(MIDNIGHT.credit(marketId, OWNER) == creditBefore + units, UnexpectedPosition());

        // Rate floor on net proceeds: units - pendingFee >= assets * (1 + minLendRate * timeToMaturity).
        uint256 interestFactor = uint256(config.minLendRate) * (offer.market.maturity - block.timestamp);
        require(units >= pendingFee + buyerAssets + buyerAssets.mulDivUp(interestFactor, WAD), LendRateBelowLimit());

        _consumeLimit(LimitKeys.lendAssets(marketId), buyerAssets);
        _consumeLimit(LimitKeys.lendAssets(marketId, msg.sender), buyerAssets);
        _consumeLimit(LimitKeys.tokenLendAssets(offer.market.loanToken), buyerAssets);

        emit Lend(msg.sender, marketId, units, buyerAssets, pendingFee);
    }

    /// @notice Sell existing credit at or above the owner's net price floor without opening debt.
    function exitLend(
        Offer memory offer,
        bytes memory ratifierData,
        uint256 units,
        address receiver,
        uint256 minAssetsOut
    ) external operate returns (uint256 buyerAssets, uint256 sellerAssets) {
        require(offer.buy, InvalidOfferSide());
        require(offer.market.maturity > block.timestamp, MarketMatured());
        bytes32 marketId = IdLib.toId(offer.market);
        uint256 price = exitConfig[marketId].minExitLendPrice;
        require(price != 0, ExitNotEnabled());
        uint256 creditBefore = _currentCredit(offer.market, marketId);
        require(units > 0 && units <= creditBefore, InvalidExitUnits());

        _consumeLimit(LimitKeys.exitLendUnits(marketId), units);
        _consumeLimit(LimitKeys.exitLendUnits(marketId, msg.sender), units);
        _consumeLimit(LimitKeys.tokenExitLendUnits(offer.market.loanToken), units);
        (buyerAssets, sellerAssets) = MIDNIGHT.take(offer, ratifierData, units, OWNER, receiver, address(0), "");
        require(sellerAssets >= minAssetsOut, InsufficientAssetsOut());
        require(sellerAssets >= units.mulDivUp(price, WAD), ExitPriceBelowLimit());
        require(
            MIDNIGHT.debt(marketId, OWNER) == 0 && MIDNIGHT.credit(marketId, OWNER) == creditBefore - units,
            UnexpectedPosition()
        );
        _consumeLimit(LimitKeys.exitLendAssetsOut(marketId, receiver), sellerAssets);
        emit ExitLend(msg.sender, marketId, receiver, units, sellerAssets);
    }

    /// @notice Buy back existing debt for at most its direct repayment cost, even while paused.
    function exitBorrow(Offer memory offer, bytes memory ratifierData, uint256 units, uint256 maxAssetsIn)
        external
        operateRiskReducing
        returns (uint256 buyerAssets, uint256 sellerAssets)
    {
        require(!offer.buy, InvalidOfferSide());
        require(offer.market.maturity > block.timestamp, MarketMatured());
        bytes32 marketId = IdLib.toId(offer.market);
        require(exitConfig[marketId].exitBorrowEnabled, ExitNotEnabled());
        uint256 debtBefore = MIDNIGHT.debt(marketId, OWNER);
        require(units > 0 && units <= debtBefore, InvalidExitUnits());

        (buyerAssets, sellerAssets,) = _buy(offer, ratifierData, marketId, units, units.min(maxAssetsIn));
        require(
            MIDNIGHT.debt(marketId, OWNER) == debtBefore - units && MIDNIGHT.credit(marketId, OWNER) == 0,
            UnexpectedPosition()
        );
        _consumeLimit(LimitKeys.repayAssets(marketId), buyerAssets);
        emit ExitBorrow(msg.sender, marketId, units, buyerAssets);
    }

    /// @notice Refinance the full source debt into a later maturity, moving its single active collateral.
    /// @param maxUnits Maximum additional face debt in the destination, including financing costs.
    function roll(
        Market memory fromMarket,
        Offer memory offer,
        bytes memory ratifierData,
        uint256 toCollateralIndex,
        uint256 maxUnits
    ) external operate returns (uint256 units) {
        require(offer.buy, InvalidOfferSide());
        Market memory toMarket = offer.market;
        require(toMarket.maturity > block.timestamp, MarketMatured());
        require(
            toMarket.maturity > fromMarket.maturity && fromMarket.loanToken == toMarket.loanToken, InvalidRollMarkets()
        );
        bytes32 fromId = IdLib.toId(fromMarket);
        bytes32 toId = IdLib.toId(toMarket);
        MarketConfig memory config = marketConfig[toId];
        require(config.enabled, MarketNotEnabled());

        require(
            !MIDNIGHT.liquidationLocked(fromId, OWNER) && !MIDNIGHT.liquidationLocked(toId, OWNER), PositionLocked()
        );
        uint256 repaid = MIDNIGHT.debt(fromId, OWNER);
        require(repaid > 0, NoDebt());
        require(_currentCredit(toMarket, toId) == 0, OutstandingCredit());
        uint256 debtBefore = MIDNIGHT.debt(toId, OWNER);

        RollCollateral memory collateral = _rollCollateral(fromId, fromMarket, toMarket, toCollateralIndex);

        // Initialize settlement fees before quoting the exact proceeds, even on a new market.
        MIDNIGHT.touchMarket(toMarket);
        units = TakeAmountsLib.sellerAssetsToUnits(address(MIDNIGHT), toId, offer, repaid);
        require(units <= maxUnits, ExcessiveRollUnits());
        _consumeLimit(LimitKeys.rollUnits(fromId, toId), units);
        _consumeLimit(LimitKeys.tokenRollUnits(toMarket.loanToken), units);

        bytes memory data = abi.encode(fromMarket, collateral);
        expectedRollHash = keccak256(abi.encode(toId, repaid, units, data));
        MIDNIGHT.take(offer, ratifierData, units, OWNER, address(this), address(this), data);
        require(expectedRollHash == bytes32(0), PaymentNotConsumed());
        require(
            MIDNIGHT.debt(fromId, OWNER) == 0 && MIDNIGHT.collateralBitmap(fromId, OWNER) == 0, UnexpectedPosition()
        );
        // Repaying the source early forfeits its remaining term, so the rate covers only the extension.
        uint256 start = block.timestamp > fromMarket.maturity ? block.timestamp : fromMarket.maturity;
        uint256 debtAfter = _checkBorrow(toId, config, toMarket.maturity - start, debtBefore, units, repaid);
        emit Roll(
            msg.sender,
            fromId,
            toId,
            repaid,
            units,
            debtAfter,
            toMarket.collateralParams[toCollateralIndex].token,
            collateral.assets
        );
    }

    function withdraw(Market memory market, uint256 units, address receiver) external operate {
        bytes32 marketId = IdLib.toId(market);

        _consumeLimit(LimitKeys.withdrawAssets(marketId, receiver), units);
        MIDNIGHT.withdraw(market, units, OWNER, receiver);

        emit Withdraw(msg.sender, marketId, receiver, units);
    }

    function repay(Market memory market, uint256 units) external operateRiskReducing {
        bytes32 marketId = IdLib.toId(market);

        _consumeLimit(LimitKeys.repayAssets(marketId), units);

        _expectPayment(PaymentKind.Repay, marketId, units, units);

        MIDNIGHT.repay(market, units, OWNER, address(this), "");

        _assertConsumed();

        emit Repay(msg.sender, marketId, units);
    }

    /// @dev Midnight's supplyCollateral has no callback, so the treasury pull happens before the call.
    function supplyCollateral(Market memory market, uint256 collateralIndex, uint256 assets)
        external
        operateRiskReducing
    {
        bytes32 marketId = IdLib.toId(market);
        address token = market.collateralParams[collateralIndex].token;

        _consumeLimit(LimitKeys.collateralAssetsIn(marketId, token), assets);

        _fundMidnight(token, assets);
        MIDNIGHT.supplyCollateral(market, collateralIndex, assets, OWNER);

        emit SupplyCollateral(msg.sender, marketId, collateralIndex, assets);
    }

    function withdrawCollateral(Market memory market, uint256 collateralIndex, uint256 assets, address receiver)
        external
        operate
    {
        bytes32 marketId = IdLib.toId(market);
        address token = market.collateralParams[collateralIndex].token;

        _consumeLimit(LimitKeys.collateralAssetsOut(marketId, token, receiver), assets);
        MIDNIGHT.withdrawCollateral(market, collateralIndex, assets, OWNER, receiver);

        emit WithdrawCollateral(msg.sender, marketId, receiver, collateralIndex, assets);
    }

    function onBuy(
        bytes32 id,
        Market memory market,
        uint256 buyerAssets,
        uint256 units,
        uint256 pendingFeeIncrease,
        address buyer,
        bytes memory
    ) external returns (bytes32) {
        _consumeExpectation(PaymentKind.Buy, id, buyer, buyerAssets, units);
        buyPendingFee = pendingFeeIncrease;

        _fundMidnight(market.loanToken, buyerAssets);
        return CALLBACK_SUCCESS;
    }

    /// @dev Midnight has transferred the loan assets and will check destination health after this callback.
    function onSell(
        bytes32 id,
        Market memory market,
        uint256 sellerAssets,
        uint256 units,
        uint256 pendingFeeDecrease,
        address seller,
        address receiver,
        bytes memory data
    ) external returns (bytes32) {
        require(msg.sender == address(MIDNIGHT), OnlyMidnight());
        require(
            seller == OWNER && receiver == address(this) && pendingFeeDecrease == 0 && expectedRollHash != bytes32(0)
                && expectedRollHash == keccak256(abi.encode(id, sellerAssets, units, data)),
            UnexpectedCallback()
        );
        expectedRollHash = bytes32(0);

        (Market memory fromMarket, RollCollateral memory collateral) = abi.decode(data, (Market, RollCollateral));
        _approveMidnight(market.loanToken, sellerAssets);
        MIDNIGHT.repay(fromMarket, sellerAssets, OWNER, address(0), "");
        MIDNIGHT.withdrawCollateral(fromMarket, collateral.fromIndex, collateral.assets, OWNER, address(this));
        _approveMidnight(market.collateralParams[collateral.toIndex].token, collateral.assets);
        MIDNIGHT.supplyCollateral(market, collateral.toIndex, collateral.assets, OWNER);
        return CALLBACK_SUCCESS;
    }

    function onRepay(bytes32 id, Market memory market, uint256 units, address onBehalf, bytes memory)
        external
        returns (bytes32)
    {
        _consumeExpectation(PaymentKind.Repay, id, onBehalf, units, units);

        _fundMidnight(market.loanToken, units);
        return CALLBACK_SUCCESS;
    }

    function sweep(address token, address receiver, uint256 amount) external onlyOwner {
        SafeTransferLib.safeTransfer(token, receiver, amount);
        emit Sweep(token, receiver, amount);
    }

    function _rollCollateral(bytes32 fromId, Market memory fromMarket, Market memory toMarket, uint256 toIndex)
        internal
        view
        returns (RollCollateral memory collateral)
    {
        uint128 bitmap = MIDNIGHT.collateralBitmap(fromId, OWNER);
        require(UtilsLib.countBits(bitmap) == 1, InvalidRollCollateral());
        collateral.fromIndex = UtilsLib.msb(bitmap);
        collateral.toIndex = toIndex;
        require(
            toIndex < toMarket.collateralParams.length
                && fromMarket.collateralParams[collateral.fromIndex].token == toMarket.collateralParams[toIndex].token,
            InvalidRollCollateral()
        );
        collateral.assets = MIDNIGHT.collateral(fromId, OWNER, collateral.fromIndex);
    }

    /// @dev Midnight applies accrued fees and losses before netting a trade against the owner's credit.
    function _currentCredit(Market memory market, bytes32 id) internal view returns (uint256) {
        (uint128 credit,,) = MIDNIGHT.updatePositionView(market, id, OWNER);
        return credit;
    }

    /// @param duration Seconds over which the new debt is charged at most `maxBorrowRate`.
    function _checkBorrow(
        bytes32 id,
        MarketConfig memory config,
        uint256 duration,
        uint256 debtBefore,
        uint256 units,
        uint256 sellerAssets
    ) internal view returns (uint256 debtAfter) {
        uint256 interestFactor = uint256(config.maxBorrowRate) * duration;
        require(units <= sellerAssets + sellerAssets.mulDivDown(interestFactor, WAD), BorrowRateAboveLimit());
        debtAfter = MIDNIGHT.debt(id, OWNER);
        require(debtAfter == debtBefore + units, UnexpectedPosition());
        require(debtAfter <= config.maxDebt, DebtLimitExceeded());
    }

    function _buy(Offer memory offer, bytes memory ratifierData, bytes32 id, uint256 units, uint256 maxAssetsIn)
        internal
        returns (uint256 buyerAssets, uint256 sellerAssets, uint256 pendingFee)
    {
        _expectPayment(PaymentKind.Buy, id, maxAssetsIn, units);
        (buyerAssets, sellerAssets) = MIDNIGHT.take(offer, ratifierData, units, OWNER, address(0), address(this), "");
        _assertConsumed();
        pendingFee = buyPendingFee;
        buyPendingFee = 0;
    }

    function _expectPayment(PaymentKind kind, bytes32 marketId, uint256 maxAssets, uint256 units) internal {
        expectedPayment = kind;
        expectedMarketId = marketId;
        expectedMaxAssets = maxAssets;
        expectedUnits = units;
    }

    /// @dev A foreign offer whose callback points at this account fails these checks or the single-use consumption.
    function _consumeExpectation(PaymentKind kind, bytes32 id, address account, uint256 assets, uint256 units)
        internal
    {
        require(msg.sender == address(MIDNIGHT), OnlyMidnight());
        require(
            expectedPayment == kind && id == expectedMarketId && account == OWNER && units == expectedUnits,
            UnexpectedCallback()
        );
        require(assets <= expectedMaxAssets, ExcessiveAssetsIn());
        _expectPayment(PaymentKind.None, bytes32(0), 0, 0);
    }

    function _assertConsumed() internal view {
        require(expectedPayment == PaymentKind.None, PaymentNotConsumed());
    }

    function _fundMidnight(address token, uint256 amount) internal {
        SafeTransferLib.safeTransferFrom(token, treasury, address(this), amount);
        _approveMidnight(token, amount);
    }

    /// @dev Midnight pulls the whole approval within the same call, leaving no residual allowance.
    function _approveMidnight(address token, uint256 amount) internal {
        (bool success, bytes memory returndata) =
            token.call(abi.encodeCall(IERC20Approve.approve, (address(MIDNIGHT), amount)));
        require(success && (returndata.length == 0 || abi.decode(returndata, (bool))), ApproveFailed());
    }
}
