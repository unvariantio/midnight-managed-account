// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {Market, Offer} from "midnight/src/interfaces/IMidnight.sol";
import {WAD} from "midnight/src/libraries/ConstantsLib.sol";
import {TickLib} from "midnight/src/libraries/TickLib.sol";
import {ERC20Lib} from "midnight/src/periphery/libraries/ERC20Lib.sol";
import {LimitKeys} from "../src/LimitKeys.sol";
import {MidnightManagedAccount as MMA} from "../src/MidnightManagedAccount.sol";
import {MidnightManagedAccountLimits as Limits} from "../src/MidnightManagedAccountLimits.sol";
import {MMABase} from "./MMABase.sol";

contract SecondaryExitsTest is MMABase {
    uint128 internal constant SIZE = 100e18;

    function setUp() public override {
        super.setUp();
        _setExits(0.95e18, true);
        _setLimit(LimitKeys.exitLendUnits(marketId), SIZE, 0);
        _setLimit(LimitKeys.exitLendUnits(marketId, operator), SIZE, 0);
        _setLimit(LimitKeys.tokenExitLendUnits(address(loanToken)), SIZE, 0);
        _setLimit(LimitKeys.exitLendAssetsOut(marketId, receiver), SIZE, 0);
        _setLimit(LimitKeys.repayAssets(marketId), SIZE, 0);
    }

    function _setExits(uint64 floor, bool buyback) internal {
        vm.prank(owner);
        mma.setExitConfig(marketId, floor, buyback);
    }

    function _prepareSale() internal {
        _lend(SIZE);
        deal(address(loanToken), lender, SIZE);
    }

    function _prepareBuyback() internal {
        _borrow(SIZE);
        collateralize(market, borrower, SIZE);
        deal(address(loanToken), treasury, SIZE);
    }

    function test_ExitConfigOnlyOwnerAndBounded() public {
        vm.prank(operator);
        vm.expectRevert(Limits.OnlyOwner.selector);
        mma.setExitConfig(marketId, 1, true);
        vm.prank(owner);
        vm.expectRevert(Limits.InvalidExitPrice.selector);
        mma.setExitConfig(marketId, 1e18 + 1, true);
    }

    function test_ExitsRequireExplicitPermission() public {
        _setExits(0, false);
        vm.startPrank(operator);
        vm.expectRevert(MMA.ExitNotEnabled.selector);
        mma.exitLend(_buyOffer(), "", 1, receiver, 0);
        vm.expectRevert(MMA.ExitNotEnabled.selector);
        mma.exitBorrow(_sellOffer(), "", 1, 1);
        vm.stopPrank();
    }

    function test_ExitLendUsesOwnBudgetsOnDisabledMarket() public {
        _prepareSale();
        vm.prank(owner);
        mma.setMarketConfig(marketId, 0, 0, 0, false);
        _setLimit(LimitKeys.tokenBorrowUnits(address(loanToken)), 0, 0);
        _setLimit(LimitKeys.borrowAssetsOut(marketId, receiver), 0, 0);
        Offer memory offer = _buyOffer();
        offer.tick = 4292;
        uint256 expected = uint256(SIZE) * TickLib.tickToPrice(offer.tick) / WAD;
        vm.prank(operator);
        (, uint256 received) = mma.exitLend(offer, "", SIZE, receiver, expected);
        assertEq(received, expected);
        assertLt(received, SIZE);
        assertEq(loanToken.balanceOf(receiver), expected);
        assertEq(midnight.credit(marketId, owner), 0);
        assertEq(midnight.debt(marketId, owner), 0);
        assertEq(mma.availableLimit(LimitKeys.exitLendUnits(marketId)), 0);
        assertEq(mma.availableLimit(LimitKeys.exitLendUnits(marketId, operator)), 0);
        assertEq(mma.availableLimit(LimitKeys.tokenExitLendUnits(address(loanToken))), 0);
        assertEq(mma.availableLimit(LimitKeys.exitLendAssetsOut(marketId, receiver)), SIZE - expected);
        assertEq(mma.availableLimit(LimitKeys.borrowUnits(marketId)), BIG);
    }

    function test_ExitLendFloorIncludesFeeAndRoundsUp() public {
        _prepareSale();
        midnight.setMarketSettlementFee(marketId, 3, 1e12);
        _setExits(1e18 - 1e12 + 1, false);
        vm.prank(operator);
        vm.expectRevert(MMA.ExitPriceBelowLimit.selector);
        mma.exitLend(_buyOffer(), "", SIZE, receiver, 0);
        _setExits(1e18 - 1e12, false);
        vm.prank(operator);
        vm.expectRevert(MMA.ExitPriceBelowLimit.selector);
        mma.exitLend(_buyOffer(), "", 1, receiver, 0);
        vm.prank(operator);
        (, uint256 received) = mma.exitLend(_buyOffer(), "", SIZE, receiver, 0);
        assertEq(received, SIZE - SIZE / 1e6);
    }

    function test_ExitLendUsesCreditAfterFeeAccrual() public {
        midnight.setDefaultContinuousFee(address(loanToken), 3e8);
        collateralize(market, borrower, SIZE);
        deal(address(loanToken), treasury, SIZE);
        Offer memory offer = _sellOffer();
        offer.tick = 4292;
        vm.prank(operator);
        mma.lend(offer, "", SIZE, SIZE);
        vm.warp(vm.getBlockTimestamp() + 15 days);
        (uint256 current,,) = midnight.updatePositionView(market, marketId, owner);
        assertLt(current, midnight.credit(marketId, owner));
        deal(address(loanToken), lender, SIZE);
        vm.startPrank(operator);
        vm.expectRevert(MMA.InvalidExitUnits.selector);
        mma.exitLend(_buyOffer(), "", SIZE, receiver, 0);
        mma.exitLend(_buyOffer(), "", current, receiver, 0);
        vm.stopPrank();
        assertEq(midnight.credit(marketId, owner), 0);
        assertEq(midnight.debt(marketId, owner), 0);
    }

    function test_ExitLendUsesCreditAfterSocializedLoss() public {
        _prepareSale();
        createBadDebt(market);
        (uint256 current,,) = midnight.updatePositionView(market, marketId, owner);
        assertLt(current, midnight.credit(marketId, owner));
        vm.startPrank(operator);
        vm.expectRevert(MMA.InvalidExitUnits.selector);
        mma.exitLend(_buyOffer(), "", SIZE, receiver, 0);
        mma.exitLend(_buyOffer(), "", current, receiver, 0);
        vm.stopPrank();
        assertEq(midnight.credit(marketId, owner), 0);
        assertEq(midnight.debt(marketId, owner), 0);
    }

    function test_CanIncreasePositionAndSwitchSidesAfterFullExit() public {
        _lend(SIZE / 2);
        _lend(SIZE / 2);
        assertEq(midnight.credit(marketId, owner), SIZE);
        deal(address(loanToken), lender, SIZE);
        vm.prank(operator);
        mma.exitLend(_buyOffer(), "", SIZE, receiver, SIZE);
        _borrow(SIZE / 2);
        _borrow(SIZE / 2);
        assertEq(midnight.debt(marketId, owner), SIZE);
    }

    function test_ExitLendTokenLimitSpansMarkets() public {
        _prepareSale();
        Market memory other = market;
        other.maturity += 30 days;
        bytes32 otherId = toId(other);
        // The owner also lends directly in a second market of the same loan token.
        collateralize(other, borrower, SIZE);
        deal(address(loanToken), owner, SIZE);
        vm.prank(owner);
        ERC20Lib.safeApprove(address(loanToken), address(midnight), SIZE);
        Offer memory offer = _sellOffer();
        offer.market = other;
        take(SIZE, owner, offer);
        vm.prank(owner);
        mma.setExitConfig(otherId, 0.95e18, false);
        _setLimit(LimitKeys.exitLendUnits(otherId), SIZE, 0);
        _setLimit(LimitKeys.exitLendUnits(otherId, operator), SIZE, 0);
        _setLimit(LimitKeys.exitLendAssetsOut(otherId, receiver), SIZE, 0);

        bytes32 token = LimitKeys.tokenExitLendUnits(address(loanToken));
        offer = _buyOffer();
        vm.prank(operator);
        mma.exitLend(offer, "", SIZE / 2, receiver, 0);
        offer.market = other;
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Limits.LimitExceeded.selector, token, SIZE / 2, SIZE / 2 + 1));
        mma.exitLend(offer, "", SIZE / 2 + 1, receiver, 0);
        vm.prank(operator);
        mma.exitLend(offer, "", SIZE / 2, receiver, 0);
        assertEq(mma.availableLimit(token), 0);
    }

    function test_ExitLendReceiverSlippageAndOperatorLimit() public {
        _prepareSale();
        _setLimit(LimitKeys.exitLendUnits(marketId, operator), SIZE - 1, 0);
        vm.startPrank(operator);
        vm.expectPartialRevert(Limits.LimitExceeded.selector);
        mma.exitLend(_buyOffer(), "", SIZE, receiver, 0);
        vm.expectPartialRevert(Limits.LimitNotConfigured.selector);
        mma.exitLend(_buyOffer(), "", SIZE - 1, treasury, 0);
        vm.expectRevert(MMA.InsufficientAssetsOut.selector);
        mma.exitLend(_buyOffer(), "", SIZE - 1, receiver, SIZE);
        vm.stopPrank();
        assertEq(mma.availableLimit(LimitKeys.exitLendUnits(marketId)), SIZE);
        assertEq(midnight.credit(marketId, owner), SIZE);
        assertEq(loanToken.balanceOf(receiver), 0);
    }

    function test_ExitBorrowDiscountUsesRepayAssetsWhenDisabledAndPaused() public {
        _prepareBuyback();
        vm.prank(owner);
        mma.setMarketConfig(marketId, 0, 0, type(uint64).max, false);
        _setLimit(LimitKeys.lendAssets(marketId), 0, 0);
        vm.prank(freezer);
        mma.freeze();
        Offer memory offer = _sellOffer();
        offer.tick = 4292;
        vm.prank(operator);
        (uint256 cost,) = mma.exitBorrow(offer, "", SIZE, SIZE);
        assertLt(cost, SIZE);
        assertEq(mma.availableLimit(LimitKeys.repayAssets(marketId)), SIZE - cost);
        assertEq(mma.availableLimit(LimitKeys.tokenLendAssets(address(loanToken))), BIG);
        assertEq(loanToken.balanceOf(treasury), SIZE - cost);
        assertEq(loanToken.allowance(address(mma), address(midnight)), 0);
        assertEq(midnight.debt(marketId, owner), 0);
        assertEq(midnight.credit(marketId, owner), 0);
    }

    function test_ExitBorrowEnforcesParAfterFeeAndOperatorMaximum() public {
        _prepareBuyback();
        vm.prank(operator);
        vm.expectRevert(MMA.ExcessiveAssetsIn.selector);
        mma.exitBorrow(_sellOffer(), "", SIZE, SIZE - 1);
        midnight.setMarketSettlementFee(marketId, 3, 1e12);
        vm.prank(operator);
        vm.expectRevert(MMA.ExcessiveAssetsIn.selector);
        mma.exitBorrow(_sellOffer(), "", SIZE, BIG);
        assertEq(loanToken.balanceOf(treasury), SIZE);
        assertEq(midnight.debt(marketId, owner), SIZE);
    }

    function test_RepayAndBuybackShareBudgetAndNeverRefundBorrowing() public {
        _prepareBuyback();
        _setLimit(LimitKeys.repayAssets(marketId), SIZE - 1, 0);
        vm.startPrank(operator);
        mma.repay(market, SIZE / 2);
        vm.expectPartialRevert(Limits.LimitExceeded.selector);
        mma.exitBorrow(_sellOffer(), "", SIZE / 2, SIZE);
        mma.exitBorrow(_sellOffer(), "", SIZE / 2 - 1, SIZE);
        vm.stopPrank();
        assertEq(mma.availableLimit(LimitKeys.repayAssets(marketId)), 0);
        assertEq(mma.availableLimit(LimitKeys.borrowUnits(marketId)), BIG - SIZE);
        assertEq(midnight.debt(marketId, owner), 1);
        assertEq(loanToken.balanceOf(treasury), 1);
    }

    function testFuzz_ExitLendCanOnlyReduceCredit(uint256 units) public {
        _prepareSale();
        units = bound(units, 1, SIZE);
        vm.startPrank(operator);
        vm.expectRevert(MMA.OutstandingCredit.selector);
        mma.borrow(_buyOffer(), "", units, receiver, 0);
        vm.expectRevert(MMA.OutstandingCredit.selector);
        mma.borrow(_buyOffer(), "", SIZE + units, receiver, 0);
        vm.expectRevert(MMA.InvalidExitUnits.selector);
        mma.exitLend(_buyOffer(), "", SIZE + units, receiver, 0);
        mma.exitLend(_buyOffer(), "", units, receiver, 0);
        vm.stopPrank();
        assertEq(midnight.credit(marketId, owner), SIZE - units);
        assertEq(midnight.debt(marketId, owner), 0);
        assertEq(mma.availableLimit(LimitKeys.exitLendUnits(marketId)), SIZE - units);
    }

    function testFuzz_ExitBorrowCanOnlyReduceDebt(uint256 units) public {
        _prepareBuyback();
        units = bound(units, 1, SIZE);
        vm.startPrank(operator);
        vm.expectRevert(MMA.OutstandingDebt.selector);
        mma.lend(_sellOffer(), "", units, SIZE);
        vm.expectRevert(MMA.OutstandingDebt.selector);
        mma.lend(_sellOffer(), "", SIZE + units, BIG);
        vm.expectRevert(MMA.InvalidExitUnits.selector);
        mma.exitBorrow(_sellOffer(), "", SIZE + units, BIG);
        mma.exitBorrow(_sellOffer(), "", units, SIZE);
        vm.stopPrank();
        assertEq(midnight.debt(marketId, owner), SIZE - units);
        assertEq(midnight.credit(marketId, owner), 0);
        assertEq(mma.availableLimit(LimitKeys.repayAssets(marketId)), SIZE - units);
    }

    function test_ExitRestrictions() public {
        vm.startPrank(operator);
        vm.expectRevert(MMA.InvalidOfferSide.selector);
        mma.exitLend(_sellOffer(), "", 1, receiver, 0);
        vm.expectRevert(MMA.InvalidOfferSide.selector);
        mma.exitBorrow(_buyOffer(), "", 1, 1);
        vm.expectRevert(MMA.InvalidExitUnits.selector);
        mma.exitLend(_buyOffer(), "", 0, receiver, 0);
        vm.expectRevert(MMA.InvalidExitUnits.selector);
        mma.exitBorrow(_sellOffer(), "", 0, 1);
        vm.warp(market.maturity);
        vm.expectRevert(MMA.MarketMatured.selector);
        mma.exitLend(_buyOffer(), "", 1, receiver, 0);
        vm.expectRevert(MMA.MarketMatured.selector);
        mma.exitBorrow(_sellOffer(), "", 1, 1);
        vm.stopPrank();
    }

    function test_FreezeStopsSalesAndOperatorRevocationStopsBuybacks() public {
        vm.prank(freezer);
        mma.freeze();
        vm.prank(operator);
        vm.expectRevert(MMA.AccountPaused.selector);
        mma.exitLend(_buyOffer(), "", 1, receiver, 0);
        vm.prank(freezer);
        mma.freezeOperator(operator);
        vm.prank(operator);
        vm.expectRevert(MMA.NotOperator.selector);
        mma.exitBorrow(_sellOffer(), "", 1, 1);
    }
}
