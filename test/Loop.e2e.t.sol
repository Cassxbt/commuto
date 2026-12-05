// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ReactiveTest, FeeMode, CallbackResult} from "reactive-test-lib/ReactiveTest.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {Commuto} from "../src/Commuto.sol";
import {CommutoReactive} from "../src/CommutoReactive.sol";
import {IMorpho, MarketParams} from "../src/interfaces/IMorpho.sol";
import {IComet} from "../src/interfaces/IComet.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";

/// The whole loop on a pinned Base mainnet fork: real Morpho and Comet, the real Omni system
/// contract and callback proxy (deployed by the library), Reactive heartbeat -> `react` ->
/// callback -> `Commuto.check` -> the loan moves.
interface IDebts {
    function debts(address) external view returns (uint256);
}

contract LoopE2ETest is ReactiveTest {
    uint256 constant PINNED_BLOCK = 66_105_000;
    uint256 constant REACTIVE_CHAIN = 1597;
    uint256 constant BASE = 8453;

    IMorpho constant MORPHO = IMorpho(0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb);
    IComet constant COMET = IComet(0xb125E6687d4313864e53df431d5425969c15Eb2F);
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    uint32 constant MIN_HOLD = 1 hours;
    bytes32 constant ACCRUE_INTEREST = keccak256("AccrueInterest(bytes32,uint256,uint256,uint256)");

    address owner = makeAddr("commutoOwner");
    MarketParams mp;
    bytes32 marketId;
    CommutoReactive rc;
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

        _reactiveSetUp(REACTIVE_CHAIN);
        address proxy = _registerChain(BASE);
        _registerContract(BASE, address(MORPHO));

        rc = new CommutoReactive(address(this), BASE, address(MORPHO), marketId, 50, 10);
        _registerContract(REACTIVE_CHAIN, address(rc));

        _switchToChain(BASE);
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = mp;
        commuto =
            new Commuto(address(MORPHO), address(COMET), USDC, listed, IPayable(payable(proxy)), address(rc), owner);
        _registerContract(BASE, address(commuto));

        deal(WSTETH, owner, 1 ether);
        vm.startPrank(owner);
        IERC20(WSTETH).approve(address(MORPHO), 1 ether);
        MORPHO.supplyCollateral(mp, 1 ether, owner, "");
        MORPHO.borrow(mp, 1_000e6, 0, owner, owner);
        MORPHO.setAuthorization(address(commuto), true);
        COMET.allow(address(commuto), true);
        commuto.register(marketId, 0.8e18, 50, MIN_HOLD, 5_000e6);
        vm.stopPrank();

        _switchToChain(REACTIVE_CHAIN);
        rc.setTarget(address(commuto));
    }

    function test_heartbeatsArmThenMoveTheLoan() public {
        _tick(1000);
        (uint40 spreadSince,,) = commuto.state();
        assertGt(spreadSince, 0, "armed by the first callback");

        skip(MIN_HOLD);
        CallbackResult[] memory results = _tick(2000);
        _assertAllDelivered(results);

        (, uint128 shares,) = MORPHO.position(marketId, owner);
        assertEq(shares, 0, "left Morpho");
        assertEq(COMET.collateralBalanceOf(owner, WSTETH), 1 ether, "now on Comet");
        assertApproxEqAbs(COMET.borrowBalanceOf(owner), 1_000e6, 1e6, "same loan on Comet");
    }

    /// Ties the Reactive side's gas request to Commuto's move gate: the proxy keeps ~130k.
    function test_theRequestedGasIsEnoughToMove() public {
        assertGe(rc.CALLBACK_GAS() - 130_000, commuto.MOVE_GAS() + 100_000);
        _tick(1000);
        skip(MIN_HOLD);
        uint256 forwarded = rc.CALLBACK_GAS() - 130_000;
        _switchToChain(BASE);
        vm.prank(_getCallbackProxy(BASE));
        assertEq(uint8(commuto.check{gas: forwarded}(address(rc))), uint8(Commuto.Outcome.Moved));
    }

    function test_checksEmitNoMorphoAccrual() public {
        _tick(1000);
        skip(60);
        _tick(2000);
        assertEq(_countEmitted(address(MORPHO), ACCRUE_INTEREST), 0, "a check must not feed the rate trigger");
    }

    function test_strangersCannotDriveTheLoop() public {
        rc.setFeeds(false, false);
        _react(FeeMode.Subsidized);
        vm.prank(owner);
        commuto.register(marketId, 0.8e18, 50, MIN_HOLD, 5_000e6);

        CommutoReactive rogue = new CommutoReactive(address(this), BASE, address(MORPHO), marketId, 50, 10);
        _registerContract(REACTIVE_CHAIN, address(rogue));
        rogue.setTarget(address(commuto));

        _emitCron(1000);
        CallbackResult[] memory results = _react(FeeMode.Subsidized);
        assertGt(results.length, 0);
        for (uint256 i; i < results.length; ++i) {
            assertEq(results[i].sender, address(rogue));
            assertFalse(results[i].success, "rogue callback rejected");
        }
        (uint40 spreadSince,,) = commuto.state();
        assertEq(spreadSince, 0, "the rogue could not even arm the timer");
    }

    /// Real charging: an unfunded Commuto runs up a debt on the proxy and checks stop arriving;
    /// a plain transfer plus `coverDebt` brings them back.
    function test_anUnfundedCommutoStallsUntilItCoversItsDebt() public {
        _fund(address(rc), 10 ether);
        vm.txGasPrice(1 gwei);
        _switchToChain(REACTIVE_CHAIN);
        _emitCron(1000);
        _react(FeeMode.Metered);
        _switchToChain(BASE);
        address proxy = _getCallbackProxy(BASE);
        uint256 debt = IDebts(proxy).debts(address(commuto));
        assertGt(debt, 0, "the first check was charged to an empty balance");

        _switchToChain(REACTIVE_CHAIN);
        _emitCron(2000);
        CallbackResult[] memory stalled = _react(FeeMode.Metered);
        assertGt(stalled.length, 0);
        for (uint256 i; i < stalled.length; ++i) {
            assertFalse(stalled[i].success, "no checks while in debt");
        }

        _switchToChain(BASE);
        vm.deal(address(commuto), 0.01 ether);
        commuto.coverDebt();
        assertEq(IDebts(proxy).debts(address(commuto)), 0);

        _switchToChain(REACTIVE_CHAIN);
        _emitCron(3000);
        CallbackResult[] memory resumed = _react(FeeMode.Metered);
        assertGt(resumed.length, 0);
        _assertAllDelivered(resumed);
    }

    function _tick(uint256 reactiveBlock) internal returns (CallbackResult[] memory results) {
        _switchToChain(REACTIVE_CHAIN);
        _emitCron(reactiveBlock);
        results = _react(FeeMode.Subsidized);
        assertGt(results.length, 0, "a check was requested");
        _assertAllDelivered(results);
    }

    function _assertAllDelivered(CallbackResult[] memory results) internal pure {
        for (uint256 i; i < results.length; ++i) {
            assertTrue(results[i].success, "callback delivered within the gas limit");
        }
    }
}
