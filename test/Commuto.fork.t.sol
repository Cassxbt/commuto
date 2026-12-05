// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {Commuto} from "../src/Commuto.sol";
import {Mover} from "../src/Mover.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IIrm, IMorpho, Market, MarketParams} from "../src/interfaces/IMorpho.sol";
import {IComet} from "../src/interfaces/IComet.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";

interface IMorphoSupply {
    function supply(MarketParams memory, uint256 assets, uint256 shares, address onBehalf, bytes memory data)
        external
        returns (uint256, uint256);
}

interface ICometSupply {
    function supply(address asset, uint256 amount) external;
    function withdraw(address asset, uint256 amount) external;
}

/// Base mainnet fork, pinned. At this block Comet borrows (3.8%) are cheaper than the
/// Morpho wstETH/USDC market (4.7%), and Comet's rate jumps past 90% utilization.
contract CommutoForkTest is Test {
    uint256 constant PINNED_BLOCK = 66_105_000;

    IMorpho constant MORPHO = IMorpho(0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb);
    IComet constant COMET = IComet(0xb125E6687d4313864e53df431d5425969c15Eb2F);
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    address constant CBETH = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address constant CALLBACK_PROXY = 0xCc780DdE33f56f55dE778D42c930959374a4a068;

    uint64 constant MAX_LTV = 0.8e18;
    uint16 constant MIN_SPREAD_BPS = 50;
    uint32 constant MIN_HOLD = 1 hours;
    uint128 constant MAX_DEBT = 500_000e6;

    address reactive = makeAddr("reactive");
    address owner = makeAddr("commutoOwner");
    MarketParams mp;
    bytes32 marketId;
    Commuto commuto;

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_RPC"), PINNED_BLOCK);
        mp = MarketParams({
            loanToken: USDC,
            collateralToken: WSTETH,
            oracle: 0xD7A1abA119a236Fea5BBC5cAC6836465cbe9289A,
            irm: 0x46415998764C29aB2a25CbeA6254146D50D22687,
            lltv: 0.86e18
        });
        marketId = keccak256(abi.encode(mp));
        commuto = _deploy(owner);

        deal(WSTETH, owner, 1 ether);
        vm.startPrank(owner);
        IERC20(WSTETH).approve(address(MORPHO), 1 ether);
        MORPHO.supplyCollateral(mp, 1 ether, owner, "");
        MORPHO.borrow(mp, 1_000e6, 0, owner, owner);
        _authorize(commuto);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        vm.stopPrank();
    }

    function test_quotePricesTheDestinationWithTheLoanAdded() public view {
        (bool onMorpho, uint256 debt, uint256 currentApr, uint256 destinationApr, bool feasible) = commuto.quote();
        assertTrue(onMorpho && feasible);
        assertGe(debt, 1_000e6);
        uint256 cometNow = uint256(COMET.getBorrowRate(COMET.getUtilization())) * 365 days;
        assertGe(destinationApr, cometNow, "adding debt never makes Comet cheaper");
        assertGt(currentApr, destinationApr + uint256(MIN_SPREAD_BPS) * 1e14, "spread above threshold");
    }

    function test_spreadMustPersistBeforeAMove() public {
        assertEq(_check(), Commuto.Outcome.Armed);
        assertEq(_check(), Commuto.Outcome.Waiting);

        skip(MIN_HOLD);
        vm.expectEmit(false, false, false, false, address(commuto));
        emit Commuto.Moved(true, 0, 0);
        assertEq(_check(), Commuto.Outcome.Moved);

        (, uint128 shares,) = MORPHO.position(marketId, owner);
        assertEq(shares, 0, "left Morpho");
        assertEq(COMET.collateralBalanceOf(owner, WSTETH), 1 ether, "now on Comet");
        assertEq(_check(), Commuto.Outcome.Held, "Morpho is dearer, so it stays");
    }

    function test_checkedEventCarriesTheQuote() public {
        (,, uint256 currentApr, uint256 destinationApr,) = commuto.quote();
        vm.expectEmit(address(commuto));
        emit Commuto.Checked(Commuto.Outcome.Armed, true, currentApr, destinationApr, true);
        _check();

        vm.expectEmit(address(commuto));
        emit Commuto.Checked(Commuto.Outcome.Waiting, true, currentApr, destinationApr, false);
        vm.prank(owner);
        commuto.poke();
    }

    function test_movesBackWhenCometBecomesDearer() public {
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Moved);

        _setCometUtilizationBps(9700);
        assertEq(_check(), Commuto.Outcome.Armed);
        skip(lockout());
        assertEq(_check(), Commuto.Outcome.Moved);

        assertEq(COMET.borrowBalanceOf(owner), 0, "left Comet");
        (,, uint128 collateral) = MORPHO.position(marketId, owner);
        assertEq(collateral, 1 ether, "back on Morpho");
    }

    function test_aMoveLocksOutAQuickReturn() public {
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Moved);

        _setCometUtilizationBps(9700);
        assertEq(_check(), Commuto.Outcome.Armed);
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Cooldown, "locked after a move");
        skip(lockout() - MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Moved);
    }

    /// $200k on Comet at ~6% with Morpho quoted at 4.7%: adding the loan lifts Morpho past 9%, so it stays.
    function test_doesNotChaseARateItsOwnLoanWouldErase() public {
        address whale = makeAddr("bigBorrower");
        Commuto big = _deploy(whale);
        deal(WSTETH, whale, 150 ether);
        vm.startPrank(whale);
        IERC20(WSTETH).approve(address(COMET), 150 ether);
        ICometSupply(address(COMET)).supply(WSTETH, 150 ether);
        ICometSupply(address(COMET)).withdraw(USDC, 200_000e6);
        _authorize(big);
        big.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        vm.stopPrank();
        _setCometUtilizationBps(9060);

        (bool onMorpho,, uint256 currentApr, uint256 destinationApr,) = big.quote();
        assertFalse(onMorpho);
        assertGt(currentApr, _morphoAprNow() + uint256(MIN_SPREAD_BPS) * 1e14, "naive quote says move");
        assertGt(destinationApr, currentApr, "Morpho with the loan added is dearer");

        vm.prank(CALLBACK_PROXY);
        assertEq(big.check(reactive), Commuto.Outcome.Held);
    }

    function test_holdsWhenTheDestinationCannotTakeTheLoan() public {
        address drainer = makeAddr("drainer");
        uint256 cash = IERC20(USDC).balanceOf(address(COMET));
        deal(CBETH, drainer, 5_000 ether);
        vm.startPrank(drainer);
        IERC20(CBETH).approve(address(COMET), 5_000 ether);
        ICometSupply(address(COMET)).supply(CBETH, 5_000 ether);
        ICometSupply(address(COMET)).withdraw(USDC, cash);
        vm.stopPrank();

        (,,,, bool feasible) = commuto.quote();
        assertFalse(feasible, "Comet has no cash for the loan");
        assertEq(_check(), Commuto.Outcome.Held);
    }

    function test_spreadThatFadesDisarms() public {
        assertEq(_check(), Commuto.Outcome.Armed);
        _setCometUtilizationBps(9700);
        assertEq(_check(), Commuto.Outcome.Held);
        (uint40 spreadSince,,) = commuto.state();
        assertEq(spreadSince, 0, "timer reset");
    }

    function test_refusalLeavesAReceiptAndBacksOff() public {
        uint256 owed = _debtWhenMoving();
        _registerCap(500e6);
        _check();
        skip(MIN_HOLD);

        vm.expectEmit(address(commuto));
        emit Commuto.Refused(abi.encodeWithSelector(Commuto.DebtAboveCap.selector, owed, 500e6));
        assertEq(_check(), Commuto.Outcome.Refused);
        (, uint128 shares,) = MORPHO.position(marketId, owner);
        assertGt(shares, 0, "nothing moved");

        assertEq(_check(), Commuto.Outcome.Cooldown);
        skip(1 hours);
        assertEq(_check(), Commuto.Outcome.Refused, "retries after an hour");
        skip(1 hours);
        assertEq(_check(), Commuto.Outcome.Cooldown, "then waits twice as long");
        skip(1 hours);
        assertEq(_check(), Commuto.Outcome.Refused);
        (,, uint8 refusals) = commuto.state();
        assertEq(refusals, 3);
    }

    function test_reRegisteringClearsTheCooldown() public {
        vm.prank(owner);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, 500e6);
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Refused);

        vm.expectEmit(address(commuto));
        emit Commuto.Registered(Commuto.Settings(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT));
        vm.prank(owner);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        (uint40 spreadSince, uint40 retryAfter, uint8 refusals) = commuto.state();
        assertEq(spreadSince, 0);
        assertEq(retryAfter, 0, "owner fixed the cause, so no wait");
        assertEq(refusals, 0);
    }

    function test_aBlinkDoesNotResetTheBackoff() public {
        _revokeMorphoAuth();
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Refused);

        _setCometUtilizationBps(9700);
        assertEq(_check(), Commuto.Outcome.Held, "spread blinks away");
        (,, uint8 refusals) = commuto.state();
        assertEq(refusals, 1, "backoff survives the blink");
    }

    function test_backoffCapsAt32Hours() public {
        _revokeMorphoAuth();
        _check();
        skip(MIN_HOLD);
        for (uint256 i; i < 7; ++i) {
            assertEq(_check(), Commuto.Outcome.Refused);
            (, uint40 retryAfter,) = commuto.state();
            uint256 wait = retryAfter - block.timestamp;
            // forge-lint: disable-next-line(incorrect-shift)
            assertEq(wait, 1 hours << (i < 5 ? i : 5));
            skip(wait);
        }
    }

    function test_aMoveClearsTheBackoff() public {
        _revokeMorphoAuth();
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Refused);

        vm.prank(owner);
        MORPHO.setAuthorization(address(commuto), true);
        skip(1 hours);
        assertEq(_check(), Commuto.Outcome.Moved);
        (,, uint8 refusals) = commuto.state();
        assertEq(refusals, 0);
    }

    /// $300k on Morpho at ~16% with Comet quoted at ~4%: adding the loan pushes Comet past its kink, so it stays.
    function test_doesNotChaseCometPastItsKink() public {
        address whale = makeAddr("bigMorphoBorrower");
        Commuto big = _deploy(whale);
        deal(WSTETH, whale, 200 ether);
        vm.startPrank(whale);
        IERC20(WSTETH).approve(address(MORPHO), 200 ether);
        MORPHO.supplyCollateral(mp, 200 ether, whale, "");
        MORPHO.borrow(mp, 300_000e6, 0, whale, whale);
        _authorize(big);
        big.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        vm.stopPrank();
        _setCometUtilizationBps(8950);

        (bool onMorpho,, uint256 currentApr, uint256 destinationApr,) = big.quote();
        assertTrue(onMorpho);
        uint256 cometNow = uint256(COMET.getBorrowRate(COMET.getUtilization())) * 365 days;
        assertGt(currentApr, cometNow + uint256(MIN_SPREAD_BPS) * 1e14, "naive quote says move");
        assertGt(destinationApr, currentApr, "Comet with the loan added is dearer");

        vm.prank(CALLBACK_PROXY);
        assertEq(big.check(reactive), Commuto.Outcome.Held);
    }

    function test_debtCapIsExactAtTheMomentOfTheMove() public {
        uint256 exact = _debtWhenMoving();
        uint256 snap = vm.snapshotState();

        // forge-lint: disable-next-line(unsafe-typecast)
        _registerCap(uint128(exact - 1));
        _check();
        skip(MIN_HOLD);
        vm.expectEmit(address(commuto));
        emit Commuto.Refused(abi.encodeWithSelector(Commuto.DebtAboveCap.selector, exact, exact - 1));
        assertEq(_check(), Commuto.Outcome.Refused);

        vm.revertToState(snap);
        // forge-lint: disable-next-line(unsafe-typecast)
        _registerCap(uint128(exact));
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Moved);
    }

    function test_checksDoNotAccrueMorpho() public {
        skip(1 hours);
        (,,,, uint128 lastUpdate,) = MORPHO.market(marketId);
        _check();
        (,,,, uint128 after_,) = MORPHO.market(marketId);
        assertEq(after_, lastUpdate, "no AccrueInterest from a check, so no feedback into the trigger");
    }

    function test_oldRefusalsFade() public {
        _revokeMorphoAuth();
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Refused);
        skip(1 hours);
        assertEq(_check(), Commuto.Outcome.Refused);
        (,, uint8 refusals) = commuto.state();
        assertEq(refusals, 2);

        skip(2 hours + 2 hours);
        assertEq(_check(), Commuto.Outcome.Refused);
        (,, refusals) = commuto.state();
        assertEq(refusals, 3, "a short quiet spell keeps the backoff");

        skip(commuto.MAX_BACKOFF() + 4 hours);
        assertEq(_check(), Commuto.Outcome.Refused);
        (, uint40 retryAfter, uint8 fresh) = commuto.state();
        assertEq(fresh, 1, "backoff starts over");
        assertEq(retryAfter - block.timestamp, 1 hours);
    }

    function test_ownerCanWithdrawCallbackFunds() public {
        vm.deal(address(commuto), 1 ether);
        vm.expectRevert(Commuto.OnlyOwner.selector);
        commuto.withdraw(1 ether);
        vm.expectEmit(address(commuto));
        emit Commuto.Withdrawn(0.4 ether);
        vm.prank(owner);
        commuto.withdraw(0.4 ether);
        assertEq(owner.balance, 0.4 ether);
        assertEq(address(commuto).balance, 0.6 ether);
    }

    /// `_check` sees the spread on Morpho's pre-accrual quote; `execute` re-quotes after accruing and
    /// refuses. The refusal rolls the accrual back with it, so nothing feeds the rate trigger.
    function test_aSpreadGoneAfterAccrualIsRefused() public {
        _check();
        skip(MIN_HOLD);
        (,,, uint256 destinationApr,) = commuto.quote();
        bytes[] memory rates = new bytes[](2);
        // forge-lint: disable-next-line(unsafe-typecast)
        rates[0] = abi.encode(uint64(destinationApr / 365 days));
        rates[1] = abi.encode(uint64(0.5e18 / uint256(365 days)));
        vm.mockCalls(address(COMET), abi.encodeWithSelector(IComet.getBorrowRate.selector), rates);
        (,,,, uint128 lastUpdate,) = MORPHO.market(marketId);

        vm.recordLogs();
        assertEq(_check(), Commuto.Outcome.Refused);
        bytes memory reason = _refusalReason();
        // forge-lint: disable-next-line(unsafe-typecast)
        assertEq(bytes4(reason), Commuto.SpreadGone.selector);
        (,,,, uint128 lastUpdateAfter,) = MORPHO.market(marketId);
        assertEq(lastUpdateAfter, lastUpdate, "accrual rolled back");
        (, uint128 shares,) = MORPHO.position(marketId, owner);
        assertGt(shares, 0, "still on Morpho");
    }

    /// Quoting Morpho as a destination prices the loan at this instant. Hours without a Morpho
    /// transaction must not shift the quote, as replaying the stale interval would.
    /// Real IRM, no mocks on Morpho: after 72 idle hours at 50% utilization, the pre-accrual average
    /// clears the threshold but the post-accrual rate leaves a spread under `minSpreadBps`. The move
    /// is refused, and only disarms: no escalating backoff for a spread that closed.
    function test_aThinSpreadAfterRealAccrualDisarms() public {
        _setMorphoUtilizationBps(5000);
        skip(72 hours);
        (,, uint256 averaged,,) = commuto.quote();
        _setCometApr(averaged - 55e14);
        assertEq(_check(), Commuto.Outcome.Armed, "the pre-accrual average clears 50 bps");
        skip(MIN_HOLD);

        vm.recordLogs();
        assertEq(_check(), Commuto.Outcome.Refused, "the post-accrual rate does not");
        assertEq(bytes4(_refusalReason()), Commuto.SpreadGone.selector);
        (uint40 spreadSince, uint40 retryAfter, uint8 refusals) = commuto.state();
        assertEq(spreadSince, 0, "disarmed");
        assertEq(refusals, 0, "not counted as a fault");
        assertEq(retryAfter, block.timestamp + commuto.RETRY_DELAY());
    }

    function test_destinationQuoteIgnoresTheStaleInterval() public {
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Moved);
        (bool onMorpho,,, uint256 fresh,) = commuto.quote();
        assertFalse(onMorpho);

        skip(24 hours);
        (,,, uint256 stale,) = commuto.quote();
        assertApproxEqRel(stale, fresh, 0.001e18, "a day of silence leaves the quote alone");

        uint256 debt = COMET.borrowBalanceOf(owner);
        Market memory m;
        (m.totalSupplyAssets, m.totalSupplyShares, m.totalBorrowAssets, m.totalBorrowShares, m.lastUpdate, m.fee) =
            MORPHO.market(marketId);
        // forge-lint: disable-next-line(unsafe-typecast)
        m.totalBorrowAssets += uint128(debt);
        m.lastUpdate = uint128(block.timestamp);
        assertEq(stale, IIrm(mp.irm).borrowRateView(mp, m) * 365 days, "the instantaneous rate");
    }

    function test_constructorRejectsZeroAddresses() public {
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = mp;
        IPayable proxy = IPayable(payable(CALLBACK_PROXY));
        vm.expectRevert(Mover.InvalidConfig.selector);
        new Commuto(address(MORPHO), address(COMET), USDC, listed, proxy, reactive, address(0));
        vm.expectRevert(Mover.InvalidConfig.selector);
        new Commuto(address(MORPHO), address(COMET), USDC, listed, proxy, address(0), owner);
        vm.expectRevert(Mover.InvalidConfig.selector);
        new Commuto(address(MORPHO), address(COMET), USDC, listed, IPayable(payable(address(0))), reactive, owner);
    }

    function test_protocolRevocationIsRefusedEarly() public {
        _check();
        skip(MIN_HOLD);
        vm.prank(owner);
        MORPHO.setAuthorization(address(commuto), false);
        vm.expectEmit(address(commuto));
        emit Commuto.Refused(abi.encodeWithSelector(Commuto.MissingAuthorization.selector));
        assertEq(_check(), Commuto.Outcome.Refused);
    }

    function test_ltvCapBindsBothLegs() public {
        vm.prank(owner);
        commuto.register(marketId, 0.4e18, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        _check();
        skip(MIN_HOLD);
        vm.expectEmit(true, false, false, false, address(commuto));
        emit Commuto.Refused("");
        assertEq(_check(), Commuto.Outcome.Refused, "a ~51% loan may not land above a 40% cap");

        vm.prank(owner);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Moved);

        vm.prank(owner);
        commuto.register(marketId, 0.4e18, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        _setCometUtilizationBps(9700);
        _check();
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.Refused, "the cap blocks the move back too");
        assertGt(COMET.borrowBalanceOf(owner), 0, "stayed on Comet");
    }

    function test_noPositionResetsTheTimer() public {
        assertEq(_check(), Commuto.Outcome.Armed);
        _repayMorpho();
        assertEq(_check(), Commuto.Outcome.NoPosition);
        (uint40 spreadSince,,) = commuto.state();
        assertEq(spreadSince, 0);

        skip(10 days);
        vm.prank(owner);
        MORPHO.borrow(mp, 1_000e6, 0, owner, owner);
        assertEq(_check(), Commuto.Outcome.Armed, "a re-opened loan waits again");
    }

    /// The real Base proxy withholds ~130k of the requested limit before calling Commuto.
    function test_aMoveFitsTheGasTheProxyForwards() public {
        _check();
        skip(MIN_HOLD);
        vm.prank(CALLBACK_PROXY);
        assertEq(commuto.check{gas: 1_500_000 - 130_000}(reactive), Commuto.Outcome.Moved);
    }

    /// The gate is only honest if it is enough: at the least gas that gets past `LowGas`, the move succeeds.
    function test_whateverPassesTheGasGateCanMove() public {
        _check();
        skip(MIN_HOLD);
        uint256 gas = commuto.MOVE_GAS();
        Commuto.Outcome outcome = Commuto.Outcome.LowGas;
        while (outcome == Commuto.Outcome.LowGas) {
            gas += 2_000;
            uint256 snap = vm.snapshotState();
            vm.prank(CALLBACK_PROXY);
            outcome = commuto.check{gas: gas}(reactive);
            vm.revertToState(snap);
        }
        assertEq(outcome, Commuto.Outcome.Moved, "the first delivery past the gate moved");
    }

    function test_lowGasSkipsWithoutCooldown() public {
        _check();
        skip(MIN_HOLD);
        vm.prank(CALLBACK_PROXY);
        assertEq(commuto.check{gas: 650_000}(reactive), Commuto.Outcome.LowGas);
        (, uint40 retryAfter, uint8 refusals) = commuto.state();
        assertEq(retryAfter, 0);
        assertEq(refusals, 0);
        assertEq(_check(), Commuto.Outcome.Moved);
    }

    function test_revokeStopsEverything() public {
        vm.expectEmit(address(commuto));
        emit Commuto.Revoked();
        vm.prank(owner);
        commuto.revoke();
        assertEq(_check(), Commuto.Outcome.NotRegistered);
        skip(MIN_HOLD);
        assertEq(_check(), Commuto.Outcome.NotRegistered);
        (, uint128 shares,) = MORPHO.position(marketId, owner);
        assertGt(shares, 0);
    }

    function test_onlyTheReactiveContractThroughTheProxyCanCheck() public {
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), CALLBACK_PROXY));
        commuto.check(reactive);

        address impostor = makeAddr("impostor");
        vm.prank(CALLBACK_PROXY);
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, impostor, reactive));
        commuto.check(impostor);
    }

    function test_onlyTheOwnerCanPokeOrConfigure() public {
        address stranger = makeAddr("stranger");
        vm.startPrank(stranger);
        vm.expectRevert(Commuto.OnlyOwner.selector);
        commuto.poke();
        vm.expectRevert(Commuto.OnlyOwner.selector);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        vm.expectRevert(Commuto.OnlyOwner.selector);
        commuto.revoke();
        vm.stopPrank();

        vm.prank(owner);
        assertEq(commuto.poke(), Commuto.Outcome.Armed);
    }

    function test_executeIsSelfOnly() public {
        vm.expectRevert(Commuto.OnlySelf.selector);
        commuto.execute();
    }

    function test_registrationRules() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(Mover.MarketNotListed.selector, bytes32(uint256(1))));
        commuto.register(bytes32(uint256(1)), MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);

        // wstETH: Morpho LLTV 0.86 and Comet liquidation 0.85, less the 0.05 margin, so 0.80 is the most allowed.
        uint64[2] memory badLtv = [uint64(0), 0.81e18];
        for (uint256 i; i < badLtv.length; ++i) {
            vm.expectRevert(Commuto.InvalidSettings.selector);
            commuto.register(marketId, badLtv[i], MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        }
        vm.expectRevert(Commuto.InvalidSettings.selector);
        commuto.register(marketId, MAX_LTV, 24, MIN_HOLD, MAX_DEBT);
        vm.expectRevert(Commuto.InvalidSettings.selector);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, 30 minutes - 1, MAX_DEBT);
        vm.expectRevert(Commuto.InvalidSettings.selector);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, 0);
        commuto.register(marketId, 0.8e18, 25, 30 minutes, 1);

        COMET.allow(address(commuto), false);
        vm.expectRevert(Commuto.MissingAuthorization.selector);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        COMET.allow(address(commuto), true);
        MORPHO.setAuthorization(address(commuto), false);
        vm.expectRevert(Commuto.MissingAuthorization.selector);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        vm.stopPrank();
    }

    function assertEq(Commuto.Outcome a, Commuto.Outcome b) internal pure {
        assertEq(uint8(a), uint8(b));
    }

    function assertEq(Commuto.Outcome a, Commuto.Outcome b, string memory err) internal pure {
        assertEq(uint8(a), uint8(b), err);
    }

    /// cbETH: Morpho's LLTV (0.77) binds, not Comet's 0.85, so 0.72 is the most allowed.
    function test_registrationBoundOnACbEthMarket() public {
        MarketParams memory cb = MarketParams({
            loanToken: USDC,
            collateralToken: CBETH,
            oracle: 0x97FF9CbD7E77348b2B8FfBB883bF29452aD18295,
            irm: 0x46415998764C29aB2a25CbeA6254146D50D22687,
            lltv: 0.77e18
        });
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = cb;
        Commuto c = new Commuto(
            address(MORPHO), address(COMET), USDC, listed, IPayable(payable(CALLBACK_PROXY)), reactive, owner
        );
        bytes32 cbId = keccak256(abi.encode(cb));
        vm.startPrank(owner);
        _authorize(c);
        vm.expectRevert(Commuto.InvalidSettings.selector);
        c.register(cbId, 0.73e18, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        c.register(cbId, 0.72e18, MIN_SPREAD_BPS, MIN_HOLD, MAX_DEBT);
        vm.stopPrank();
    }

    function _refusalReason() internal view returns (bytes memory) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(commuto) && logs[i].topics[0] == Commuto.Refused.selector) {
                return abi.decode(logs[i].data, (bytes));
            }
        }
        revert("no refusal");
    }

    function _setCometApr(uint256 apr) internal {
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 perSecond = uint64(apr / 365 days);
        vm.mockCall(address(COMET), abi.encodeWithSelector(IComet.getBorrowRate.selector), abi.encode(perSecond));
    }

    /// Supplies to the Morpho market until its utilization falls to `bps`.
    function _setMorphoUtilizationBps(uint256 bps) internal {
        (uint128 supplied,, uint128 borrowed,,,) = MORPHO.market(marketId);
        uint256 amount = uint256(borrowed) * 10_000 / bps - supplied;
        address lender = makeAddr("morphoLender");
        deal(USDC, lender, amount);
        vm.startPrank(lender);
        IERC20(USDC).approve(address(MORPHO), amount);
        IMorphoSupply(address(MORPHO)).supply(mp, amount, 0, lender, "");
        vm.stopPrank();
    }

    function lockout() internal view returns (uint256) {
        return commuto.MOVE_LOCKOUT();
    }

    function _check() internal returns (Commuto.Outcome) {
        vm.prank(CALLBACK_PROXY);
        return commuto.check(reactive);
    }

    function _deploy(address owner_) internal returns (Commuto) {
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = mp;
        return
            new Commuto(
                address(MORPHO), address(COMET), USDC, listed, IPayable(payable(CALLBACK_PROXY)), reactive, owner_
            );
    }

    function _authorize(Commuto c) internal {
        MORPHO.setAuthorization(address(c), true);
        COMET.allow(address(c), true);
    }

    function _morphoAprNow() internal view returns (uint256) {
        Market memory m;
        (m.totalSupplyAssets, m.totalSupplyShares, m.totalBorrowAssets, m.totalBorrowShares, m.lastUpdate, m.fee) =
            MORPHO.market(marketId);
        return IIrm(mp.irm).borrowRateView(mp, m) * 365 days;
    }

    /// Debt at the block the move would run: arm, wait out the hold, accrue, read, then rewind.
    function _debtWhenMoving() internal returns (uint256 debt) {
        uint256 snap = vm.snapshotState();
        _registerCap(MAX_DEBT);
        _check();
        skip(MIN_HOLD);
        MORPHO.accrueInterest(mp);
        debt = commuto.morphoDebt(marketId, owner);
        vm.revertToState(snap);
    }

    function _registerCap(uint128 cap) internal {
        vm.prank(owner);
        commuto.register(marketId, MAX_LTV, MIN_SPREAD_BPS, MIN_HOLD, cap);
    }

    function _revokeMorphoAuth() internal {
        vm.prank(owner);
        MORPHO.setAuthorization(address(commuto), false);
    }

    function _repayMorpho() internal {
        (, uint128 shares,) = MORPHO.position(marketId, owner);
        deal(USDC, owner, 2_000e6);
        vm.startPrank(owner);
        IERC20(USDC).approve(address(MORPHO), 2_000e6);
        MORPHO.repay(mp, 0, shares, owner, "");
        vm.stopPrank();
    }

    /// A whale borrows from Comet until utilization reaches `bps`.
    function _setCometUtilizationBps(uint256 bps) internal {
        address whale = makeAddr("whale");
        uint256 target = COMET.totalSupply() * bps / 10_000;
        uint256 borrowed = COMET.totalBorrow();
        if (target <= borrowed) return;
        deal(CBETH, whale, 5_000 ether);
        vm.startPrank(whale);
        IERC20(CBETH).approve(address(COMET), 5_000 ether);
        ICometSupply(address(COMET)).supply(CBETH, 5_000 ether);
        ICometSupply(address(COMET)).withdraw(USDC, target - borrowed);
        vm.stopPrank();
    }
}
