// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {IMidnight, Market, Offer, CollateralParams} from "midnight/src/interfaces/IMidnight.sol";
import {WAD, CALLBACK_SUCCESS} from "midnight/src/libraries/ConstantsLib.sol";
import {TickLib, MAX_TICK} from "midnight/src/libraries/TickLib.sol";
import {UtilsLib} from "midnight/src/libraries/UtilsLib.sol";
import {ERC20Lib} from "midnight/src/periphery/libraries/ERC20Lib.sol";
import {ERC20} from "midnight/test/erc20s/ERC20.sol";
import {LimitKeys} from "../src/LimitKeys.sol";
import {MidnightManagedAccount as MMA} from "../src/MidnightManagedAccount.sol";
import {MidnightManagedAccountLimits as Limits} from "../src/MidnightManagedAccountLimits.sol";
import {MMABase} from "./MMABase.sol";

contract RollTest is MMABase {
    using UtilsLib for uint256;

    uint128 internal constant SIZE = 100e18;
    Market internal later;
    bytes32 internal laterId;
    bytes32 internal route;
    bytes32 internal aggregate;

    function setUp() public override {
        super.setUp();
        later = market;
        later.maturity += 60 days;
        laterId = toId(later);
        route = LimitKeys.rollUnits(marketId, laterId);
        aggregate = LimitKeys.tokenRollUnits(address(loanToken));
        _configure(laterId);
        _setLimit(aggregate, 2 * SIZE, 0);
    }

    function _configure(bytes32 id) internal {
        vm.prank(owner);
        mma.setMarketConfig(id, BIG, 1e10, 0, true);
        _setLimit(LimitKeys.rollUnits(marketId, id), 2 * SIZE, 0);
    }

    function _offer() internal view returns (Offer memory offer) {
        offer = _buyOffer();
        offer.market = later;
        offer.tick = 4292;
    }

    function _prepareRoll() internal {
        // Leave headroom for the new market's financing costs.
        collateralize(market, owner, SIZE);
        _borrow(SIZE);
        deal(address(loanToken), lender, 2 * SIZE);
    }

    function test_RollWithoutTreasuryOrOrdinaryBudgets() public {
        _setLimit(LimitKeys.tokenBorrowUnits(address(loanToken)), SIZE, 0);
        _prepareRoll();
        _setLimit(LimitKeys.repayAssets(marketId), 0, 0);
        vm.prank(owner);
        mma.setMarketConfig(marketId, 0, 0, 0, false);
        vm.prank(treasury);
        ERC20Lib.safeApprove(address(loanToken), address(mma), 0);
        uint256 collateral = midnight.collateral(marketId, owner, 0);
        ERC20 token = ERC20(_collateralToken(0));
        Offer memory offer = _offer();
        uint256 fee = 1e14;
        // The destination has never been touched. Its default fee must still be included.
        midnight.setDefaultSettlementFee(address(loanToken), 4, fee);
        uint256 expected = uint256(SIZE).mulDivUp(WAD, TickLib.tickToPrice(offer.tick) - fee);
        vm.prank(operator);
        uint256 units = mma.roll(market, offer, "", 0, expected);

        assertEq(units, expected);
        assertGt(units, SIZE);
        assertEq(midnight.debt(marketId, owner), 0);
        assertEq(midnight.collateralBitmap(marketId, owner), 0);
        assertEq(midnight.withdrawable(marketId), SIZE);
        assertEq(midnight.debt(laterId, owner), expected);
        assertEq(midnight.collateral(laterId, owner, 0), collateral);
        assertTrue(midnight.isHealthy(later, laterId, owner));
        assertEq(loanToken.balanceOf(receiver), SIZE);
        assertEq(loanToken.balanceOf(treasury), 0);
        assertEq(loanToken.balanceOf(address(mma)), 0);
        assertEq(token.balanceOf(address(mma)), 0);
        assertEq(loanToken.allowance(address(mma), address(midnight)), 0);
        assertEq(token.allowance(address(mma), address(midnight)), 0);
        assertEq(mma.availableLimit(route), 2 * SIZE - units);
        assertEq(mma.availableLimit(aggregate), 2 * SIZE - units);
        assertEq(mma.availableLimit(LimitKeys.tokenBorrowUnits(address(loanToken))), 0);
        assertEq(mma.availableLimit(LimitKeys.borrowUnits(marketId)), BIG - SIZE);
    }

    function testFuzz_RollExactProceeds(uint256 amount, uint256 tick) public {
        amount = bound(amount, 1e6, SIZE);
        tick = bound(tick, 4200 / 4, MAX_TICK / 4) * 4;
        collateralize(market, owner, amount);
        _borrow(amount);
        deal(address(loanToken), lender, 2 * amount);
        Offer memory offer = _offer();
        offer.tick = tick;
        vm.prank(operator);
        uint256 units = mma.roll(market, offer, "", 0, 2 * amount);
        assertEq(units.mulDivDown(TickLib.tickToPrice(tick), WAD), amount);
        assertEq(midnight.debt(marketId, owner), 0);
        assertEq(midnight.debt(laterId, owner), units);
        assertEq(loanToken.balanceOf(address(mma)), 0);
    }

    function test_RollAtParAfterSourceMaturity() public {
        _prepareRoll();
        vm.warp(market.maturity + 1);
        Offer memory offer = _offer();
        offer.tick = MAX_TICK;
        vm.prank(operator);
        assertEq(mma.roll(market, offer, "", 0, SIZE), SIZE);
        assertEq(midnight.debt(marketId, owner), 0);
        assertEq(midnight.debt(laterId, owner), SIZE);
    }

    function test_RollRateCoversOnlyTheExtension() public {
        _prepareRoll();
        Offer memory offer = _offer();
        uint256 units = uint256(SIZE).mulDivUp(WAD, TickLib.tickToPrice(offer.tick));
        // Lowest rate that fits this price over the 60 day extension. Counting all 90 days, a lower rate would pass.
        // forge-lint: disable-next-line(unsafe-typecast) the rate is far below 2^64.
        uint64 rate = uint64((units - SIZE).mulDivUp(WAD, SIZE * (later.maturity - market.maturity)));
        vm.prank(owner);
        mma.setMarketConfig(laterId, BIG, rate - 1, 0, true);
        vm.prank(operator);
        vm.expectRevert(MMA.BorrowRateAboveLimit.selector);
        mma.roll(market, offer, "", 0, BIG);
        vm.prank(owner);
        mma.setMarketConfig(laterId, BIG, rate, 0, true);
        vm.prank(operator);
        assertEq(mma.roll(market, offer, "", 0, BIG), units);
    }

    function test_RollMapsCollateralByTokenAcrossIndices() public {
        collateralize(market, owner, 2 * SIZE, 1);
        deal(address(loanToken), lender, 3 * SIZE);
        vm.prank(operator);
        mma.borrow(_buyOffer(), "", SIZE, receiver, 0);
        uint256 assets = midnight.collateral(marketId, owner, 1);
        Offer memory offer = _offer();
        offer.market.collateralParams = new CollateralParams[](1);
        offer.market.collateralParams[0] = market.collateralParams[1];
        bytes32 id = toId(offer.market);
        _configure(id);
        vm.prank(operator);
        mma.roll(market, offer, "", 0, BIG);
        assertEq(midnight.collateral(id, owner, 0), assets);
        assertEq(midnight.collateralBitmap(marketId, owner), 0);
    }

    function test_RollRequiresApprovedDirectionAndTokenBudget() public {
        _prepareRoll();
        _setLimit(route, 0, 0);
        _setLimit(LimitKeys.rollUnits(laterId, marketId), BIG, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Limits.LimitNotConfigured.selector, route));
        mma.roll(market, _offer(), "", 0, BIG);
        _setLimit(route, SIZE, 0);
        vm.prank(operator);
        vm.expectPartialRevert(Limits.LimitExceeded.selector);
        mma.roll(market, _offer(), "", 0, BIG);
        _setLimit(route, 0, 0);
        _setLimit(route, 2 * SIZE, 0);
        _setLimit(aggregate, SIZE, 0);
        vm.prank(operator);
        vm.expectPartialRevert(Limits.LimitExceeded.selector);
        mma.roll(market, _offer(), "", 0, BIG);
        assertEq(mma.availableLimit(route), 2 * SIZE);
    }

    function test_RollChecksDestinationRateDebtAndOperatorCeilingAtomically() public {
        _prepareRoll();
        uint256 assets = midnight.collateral(marketId, owner, 0);
        vm.prank(operator);
        vm.expectRevert(MMA.ExcessiveRollUnits.selector);
        mma.roll(market, _offer(), "", 0, SIZE);
        vm.prank(owner);
        mma.setMarketConfig(laterId, BIG, 0, 0, true);
        vm.prank(operator);
        vm.expectRevert(MMA.BorrowRateAboveLimit.selector);
        mma.roll(market, _offer(), "", 0, BIG);
        vm.prank(owner);
        mma.setMarketConfig(laterId, SIZE, 1e10, 0, true);
        vm.prank(operator);
        vm.expectRevert(MMA.DebtLimitExceeded.selector);
        mma.roll(market, _offer(), "", 0, BIG);
        assertEq(midnight.debt(marketId, owner), SIZE);
        assertEq(midnight.collateral(marketId, owner, 0), assets);
        assertEq(midnight.debt(laterId, owner), 0);
        assertEq(midnight.collateralBitmap(laterId, owner), 0);
        assertEq(mma.availableLimit(route), 2 * SIZE);
        assertEq(mma.availableLimit(aggregate), 2 * SIZE);
        assertEq(loanToken.balanceOf(lender), 2 * SIZE);
    }

    function test_RollIncludesExistingDestinationDebtInCeiling() public {
        _prepareRoll();
        collateralize(later, owner, SIZE);
        take(SIZE / 2, owner, _offer());
        vm.prank(owner);
        mma.setMarketConfig(laterId, SIZE * 3 / 2, 1e10, 0, true);
        vm.prank(operator);
        vm.expectRevert(MMA.DebtLimitExceeded.selector);
        mma.roll(market, _offer(), "", 0, BIG);
        _configure(laterId);
        uint256 units = uint256(SIZE).mulDivUp(WAD, TickLib.tickToPrice(_offer().tick));
        uint256 moved = midnight.collateral(marketId, owner, 0);
        // The event reports the destination's total debt, which includes the existing debt.
        vm.expectEmit(address(mma));
        emit MMA.Roll(operator, marketId, laterId, SIZE, units, SIZE / 2 + units, _collateralToken(0), moved);
        vm.prank(operator);
        assertEq(mma.roll(market, _offer(), "", 0, BIG), units);
        assertEq(midnight.debt(laterId, owner), SIZE / 2 + units);
    }

    function test_RollUnhealthyDestinationRevertsEntireMove() public {
        // Barely enough collateral for the original debt, insufficient for new debt at a discount.
        _borrow(SIZE);
        deal(address(loanToken), lender, 2 * SIZE);
        uint256 assets = midnight.collateral(marketId, owner, 0);
        vm.prank(operator);
        vm.expectRevert(IMidnight.SellerIsLiquidatable.selector);
        mma.roll(market, _offer(), "", 0, BIG);
        assertEq(midnight.debt(marketId, owner), SIZE);
        assertEq(midnight.collateral(marketId, owner, 0), assets);
        assertEq(midnight.debt(laterId, owner), 0);
        assertEq(mma.availableLimit(route), 2 * SIZE);
    }

    function test_RollRejectsDestinationCredit() public {
        _prepareRoll();
        collateralize(later, borrower, SIZE);
        deal(address(loanToken), owner, SIZE);
        vm.prank(owner);
        ERC20Lib.safeApprove(address(loanToken), address(midnight), SIZE);
        Offer memory offer = _sellOffer();
        offer.market = later;
        take(SIZE, owner, offer);
        vm.prank(operator);
        vm.expectRevert(MMA.OutstandingCredit.selector);
        mma.roll(market, _offer(), "", 0, BIG);
    }

    function test_RollRejectsMismatchedOrMultipleCollaterals() public {
        _prepareRoll();
        vm.prank(operator);
        vm.expectRevert(MMA.InvalidRollCollateral.selector);
        mma.roll(market, _offer(), "", 1, BIG);
        collateralize(market, owner, SIZE, 1);
        vm.prank(operator);
        vm.expectRevert(MMA.InvalidRollCollateral.selector);
        mma.roll(market, _offer(), "", 0, BIG);
    }

    function test_RollMarketAndOfferRestrictions() public {
        Offer memory wrongToken = _offer();
        wrongToken.market.loanToken = address(collateralToken1);
        vm.startPrank(operator);
        vm.expectRevert(MMA.InvalidOfferSide.selector);
        mma.roll(market, _sellOffer(), "", 0, BIG);
        vm.expectRevert(MMA.InvalidRollMarkets.selector);
        mma.roll(market, _buyOffer(), "", 0, BIG);
        vm.expectRevert(MMA.InvalidRollMarkets.selector);
        mma.roll(market, wrongToken, "", 0, BIG);
        vm.expectRevert(MMA.NoDebt.selector);
        mma.roll(market, _offer(), "", 0, BIG);
        vm.stopPrank();
        vm.prank(owner);
        mma.setMarketConfig(laterId, BIG, 0, 0, false);
        vm.prank(operator);
        vm.expectRevert(MMA.MarketNotEnabled.selector);
        mma.roll(market, _offer(), "", 0, BIG);
        vm.warp(later.maturity);
        vm.prank(operator);
        vm.expectRevert(MMA.MarketMatured.selector);
        mma.roll(market, _offer(), "", 0, BIG);
    }

    function test_RollRequiresActiveOperatorAndUnpausedAccount() public {
        vm.expectRevert(MMA.NotOperator.selector);
        mma.roll(market, _offer(), "", 0, BIG);
        vm.prank(freezer);
        mma.freeze();
        vm.prank(operator);
        vm.expectRevert(MMA.AccountPaused.selector);
        mma.roll(market, _offer(), "", 0, BIG);
    }

    function test_RollRejectsNestedLockedPositions() public {
        _prepareRoll();
        vm.mockCall(address(midnight), abi.encodeCall(IMidnight.liquidationLocked, (marketId, owner)), abi.encode(true));
        vm.prank(operator);
        vm.expectRevert(MMA.PositionLocked.selector);
        mma.roll(market, _offer(), "", 0, BIG);
    }

    function test_OnSellOnlyExpectedMidnightCallback() public {
        vm.expectRevert(MMA.OnlyMidnight.selector);
        mma.onSell(laterId, later, SIZE, SIZE, 0, owner, address(mma), "");
        vm.prank(address(midnight));
        vm.expectRevert(MMA.UnexpectedCallback.selector);
        mma.onSell(laterId, later, SIZE, SIZE, 0, owner, address(mma), "");
    }

    function test_RollCannotSkipCallback() public {
        _prepareRoll();
        vm.mockCall(address(midnight), abi.encodeWithSelector(IMidnight.take.selector), abi.encode(SIZE, SIZE));
        vm.prank(operator);
        vm.expectRevert(MMA.PaymentNotConsumed.selector);
        mma.roll(market, _offer(), "", 0, BIG);
    }

    function test_RollBindsInFlightCallbackAndBlocksReentry() public {
        _prepareRoll();
        Offer memory offer = _offer();
        offer.callback = address(this);
        bytes memory data = _rollData();
        deal(address(loanToken), address(this), 2 * SIZE);
        vm.prank(owner);
        mma.setOperator(address(this), true);
        uint256 units = mma.roll(market, offer, "", 0, BIG);
        assertEq(midnight.debt(laterId, owner), units);
        vm.prank(address(midnight));
        vm.expectRevert(MMA.UnexpectedCallback.selector);
        mma.onSell(laterId, later, SIZE, units, 0, owner, address(mma), data);
    }

    function _rollData() internal view returns (bytes memory) {
        return abi.encode(market, MMA.RollCollateral(0, 0, midnight.collateral(marketId, owner, 0)));
    }

    // Runs inside the maker's buy callback, before Midnight invokes the expected sell callback.
    function onBuy(bytes32, Market memory, uint256, uint256 units, uint256, address, bytes memory)
        external
        returns (bytes32)
    {
        require(msg.sender == address(midnight));
        bytes memory data = _rollData();
        vm.expectRevert(MMA.ReentrantCall.selector);
        mma.repay(market, 1);
        vm.startPrank(address(midnight));
        vm.expectRevert(MMA.UnexpectedCallback.selector);
        mma.onSell(laterId, later, SIZE - 1, units, 0, owner, address(mma), data);
        vm.expectRevert(MMA.UnexpectedCallback.selector);
        mma.onSell(laterId, later, SIZE, units, 0, owner, receiver, data);
        vm.expectRevert(MMA.UnexpectedCallback.selector);
        mma.onSell(laterId, later, SIZE, units, 0, owner, address(mma), "");
        vm.stopPrank();
        return CALLBACK_SUCCESS;
    }
}
