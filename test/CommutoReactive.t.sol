// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ReactiveTest, FeeMode, CallbackResult} from "reactive-test-lib/ReactiveTest.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {CommutoReactive} from "../src/CommutoReactive.sol";

contract RateSource {
    event AccrueInterest(bytes32 indexed id, uint256 prevBorrowRate, uint256 interest, uint256 feeShares);

    function accrue(bytes32 id, uint256 rate) external {
        emit AccrueInterest(id, rate, 0, 0);
    }
}

contract CheckCounter is AbstractCallback {
    uint256 public checks;

    constructor(address proxy, address reactive) AbstractCallback(IPayable(payable(proxy)), reactive) {}

    function check(address reactive) external onlyServiceProvider onlyCallbackSender(reactive) {
        ++checks;
    }
}

/// Runs the real Omni system contract and callback proxy through the library's match, trigger and deliver pipeline.
contract CommutoReactiveTest is ReactiveTest {
    uint256 constant REACTIVE_CHAIN = 1597;
    uint256 constant BASE = 8453;
    bytes32 constant MARKET = keccak256("wstETH/USDC");
    uint256 constant RATE_STEP_BPS = 50;
    uint256 constant MIN_GAP_BLOCKS = 10;
    uint256 constant FIVE_PERCENT = 0.05e18 / uint256(365 days);
    uint256 constant ONE_BP = 1e14 / uint256(365 days);

    RateSource morpho;
    CommutoReactive rc;
    CheckCounter commuto;

    receive() external payable {}

    function setUp() public {
        _reactiveSetUp(REACTIVE_CHAIN);
        address proxy = _registerChain(BASE);

        _switchToChain(BASE);
        morpho = new RateSource();
        _registerContract(BASE, address(morpho));

        _switchToChain(REACTIVE_CHAIN);
        rc = new CommutoReactive(address(this), BASE, address(morpho), MARKET, RATE_STEP_BPS, MIN_GAP_BLOCKS);
        _registerContract(REACTIVE_CHAIN, address(rc));

        _switchToChain(BASE);
        commuto = new CheckCounter(proxy, address(rc));
        _registerContract(BASE, address(commuto));

        _switchToChain(REACTIVE_CHAIN);
        rc.setTarget(address(commuto));
    }

    function test_heartbeatRequestsACheck() public {
        _emitCron(1000);
        CallbackResult[] memory results = _react(FeeMode.Subsidized);
        assertEq(results.length, 1);
        assertTrue(results[0].success);
        assertEq(results[0].destChainId, BASE);
        assertEq(results[0].recipient, address(commuto));
        assertEq(results[0].sender, address(rc));
        assertEq(results[0].gasLimit, rc.CALLBACK_GAS());
        assertEq(commuto.checks(), 1);
        _assertEmitted(
            address(rc), CommutoReactive.CheckRequested.selector, abi.encode(CommutoReactive.Trigger.Heartbeat, 0)
        );
    }

    function test_rateDropsCountToo() public {
        _accrue(MARKET, 2 * FIVE_PERCENT);
        _react(FeeMode.Subsidized);
        vm.roll(block.number + MIN_GAP_BLOCKS);
        _accrue(MARKET, FIVE_PERCENT);
        assertEq(_react(FeeMode.Subsidized).length, 1);
        assertEq(rc.lastRate(), FIVE_PERCENT);
    }

    function test_feedsCanBeSwitchedOff() public {
        vm.expectEmit(address(rc));
        emit CommutoReactive.FeedsSet(false, true);
        rc.setFeeds(false, true);
        _emitCron(1000);
        assertEq(_react(FeeMode.Subsidized).length, 0, "heartbeat off");

        rc.setFeeds(true, false);
        _accrue(MARKET, FIVE_PERCENT);
        assertEq(_react(FeeMode.Subsidized).length, 0, "rate feed off");
        _emitCron(2000);
        assertEq(_react(FeeMode.Subsidized).length, 1, "heartbeat back on");

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(CommutoReactive.OnlyOwner.selector);
        rc.setFeeds(false, false);
    }

    function test_ownerCanWithdrawAndAnyoneCanCoverDebt() public {
        vm.deal(address(rc), 1 ether);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(CommutoReactive.OnlyOwner.selector);
        rc.withdraw(1 ether);

        vm.expectEmit(address(rc));
        emit CommutoReactive.Withdrawn(0.25 ether);
        rc.withdraw(0.25 ether);
        assertEq(address(rc).balance, 0.75 ether);

        vm.prank(makeAddr("stranger"));
        rc.coverDebt();
        assertEq(address(rc).balance, 0.75 ether, "no debt, nothing paid");
    }

    function test_onlyTheThousandBlockCronCounts() public {
        _emitCron(999);
        assertEq(_react(FeeMode.Subsidized).length, 0);
        assertEq(commuto.checks(), 0);
    }

    function test_rateMoveRequestsACheck() public {
        _accrue(MARKET, FIVE_PERCENT);
        CallbackResult[] memory results = _react(FeeMode.Subsidized);
        assertEq(results.length, 1);
        assertTrue(results[0].success);
        assertEq(commuto.checks(), 1);
        assertEq(rc.lastRate(), FIVE_PERCENT);
    }

    function test_smallRateMovesAreIgnored() public {
        _accrue(MARKET, FIVE_PERCENT);
        _react(FeeMode.Subsidized);
        vm.roll(block.number + MIN_GAP_BLOCKS);

        _accrue(MARKET, FIVE_PERCENT + 49 * ONE_BP);
        assertEq(_react(FeeMode.Subsidized).length, 0, "49 bps is under the step");
        _accrue(MARKET, FIVE_PERCENT + 51 * ONE_BP);
        assertEq(_react(FeeMode.Subsidized).length, 1, "51 bps clears it");
        assertEq(commuto.checks(), 2);
    }

    function test_rateChecksAreThrottled() public {
        _accrue(MARKET, FIVE_PERCENT);
        _react(FeeMode.Subsidized);

        vm.roll(block.number + MIN_GAP_BLOCKS - 1);
        _accrue(MARKET, 2 * FIVE_PERCENT);
        assertEq(_react(FeeMode.Subsidized).length, 0, "inside the gap");

        vm.roll(block.number + 1);
        _accrue(MARKET, 2 * FIVE_PERCENT);
        assertEq(_react(FeeMode.Subsidized).length, 1, "gap passed");
    }

    function test_otherMarketsAndSourcesAreIgnored() public {
        _accrue(keccak256("other"), FIVE_PERCENT);
        assertEq(_react(FeeMode.Subsidized).length, 0);

        _switchToChain(BASE);
        RateSource impostor = new RateSource();
        _registerContract(BASE, address(impostor));
        impostor.accrue(MARKET, FIVE_PERCENT);
        _switchToChain(REACTIVE_CHAIN);
        assertEq(_react(FeeMode.Subsidized).length, 0);
        assertEq(commuto.checks(), 0);
    }

    function test_nothingIsSentBeforeTheTargetIsSet() public {
        CommutoReactive fresh =
            new CommutoReactive(address(this), BASE, address(morpho), MARKET, RATE_STEP_BPS, MIN_GAP_BLOCKS);
        _registerContract(REACTIVE_CHAIN, address(fresh));
        _accrue(MARKET, FIVE_PERCENT);
        _emitCron(1000);
        _react(FeeMode.Subsidized);
        assertEq(_countEmitted(address(fresh), CommutoReactive.CheckRequested.selector), 0);
        assertEq(fresh.lastRate(), 0, "returned before touching any state");
    }

    function test_targetIsSetOnceByTheOwner() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(CommutoReactive.OnlyOwner.selector);
        rc.setTarget(address(1));

        vm.expectRevert(CommutoReactive.TargetAlreadySet.selector);
        rc.setTarget(address(1));

        CommutoReactive fresh =
            new CommutoReactive(address(this), BASE, address(morpho), MARKET, RATE_STEP_BPS, MIN_GAP_BLOCKS);
        vm.expectRevert(CommutoReactive.InvalidConfig.selector);
        fresh.setTarget(address(0));
        vm.expectEmit(address(fresh));
        emit CommutoReactive.TargetSet(address(commuto));
        fresh.setTarget(address(commuto));
    }

    /// Deploy keys and loan wallets differ: the deployer wires the target once, the owner runs it.
    function test_ownerRunsItAndTheDeployerOnlyWiresIt() public {
        address loanOwner = makeAddr("loanOwner");
        CommutoReactive split =
            new CommutoReactive(loanOwner, BASE, address(morpho), MARKET, RATE_STEP_BPS, MIN_GAP_BLOCKS);
        vm.deal(address(split), 1 ether);

        vm.prank(loanOwner);
        vm.expectRevert(CommutoReactive.OnlyOwner.selector);
        split.setTarget(address(commuto));
        split.setTarget(address(commuto));

        vm.expectRevert(CommutoReactive.OnlyOwner.selector);
        split.setFeeds(false, false);
        vm.expectRevert(CommutoReactive.OnlyOwner.selector);
        split.withdraw(1 ether);

        vm.startPrank(loanOwner);
        split.setFeeds(false, false);
        split.withdraw(1 ether);
        vm.stopPrank();
        assertEq(loanOwner.balance, 1 ether);
    }

    function test_onlyTheSystemContractCanReact() public {
        IReactive.LogRecord memory log;
        vm.expectRevert();
        rc.react(log);
    }

    function test_constructorRejectsBadConfig() public {
        vm.expectRevert(CommutoReactive.InvalidConfig.selector);
        new CommutoReactive(address(this), 0, address(morpho), MARKET, RATE_STEP_BPS, MIN_GAP_BLOCKS);
        vm.expectRevert(CommutoReactive.InvalidConfig.selector);
        new CommutoReactive(address(this), BASE, address(morpho), MARKET, 0, MIN_GAP_BLOCKS);
        vm.expectRevert(CommutoReactive.InvalidConfig.selector);
        new CommutoReactive(address(this), BASE, address(0), MARKET, RATE_STEP_BPS, MIN_GAP_BLOCKS);
        vm.expectRevert(CommutoReactive.InvalidConfig.selector);
        new CommutoReactive(address(this), BASE, address(morpho), bytes32(0), RATE_STEP_BPS, MIN_GAP_BLOCKS);
        vm.expectRevert(CommutoReactive.InvalidConfig.selector);
        new CommutoReactive(address(this), BASE, address(morpho), MARKET, RATE_STEP_BPS, 0);
        vm.expectRevert(CommutoReactive.InvalidConfig.selector);
        new CommutoReactive(address(0), BASE, address(morpho), MARKET, RATE_STEP_BPS, MIN_GAP_BLOCKS);
    }

    function _accrue(bytes32 id, uint256 rate) internal {
        _switchToChain(BASE);
        morpho.accrue(id, rate);
        _switchToChain(REACTIVE_CHAIN);
    }
}
