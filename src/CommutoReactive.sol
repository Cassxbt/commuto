// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

/// @notice Runs on Reactive Network and asks one Commuto contract to check its loan: on a heartbeat,
/// and as soon as the watched Morpho market's borrow rate moves by `rateStep`. Commuto makes every
/// decision; this contract only decides when a check is worth paying for.
contract CommutoReactive is AbstractReactive {
    enum Trigger {
        Heartbeat,
        RateMove
    }

    address private constant CRON_EMITTER = 0x0000000000000000000000000000000000fffFfF;
    uint256 private constant CRON1000_TOPIC = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;
    uint256 private constant ACCRUE_INTEREST_TOPIC =
        uint256(keccak256("AccrueInterest(bytes32,uint256,uint256,uint256)"));
    /// Commuto's `MOVE_GAS` gate needs ~775k at the call, and the proxy keeps ~130k of the limit.
    /// The limit only caps gas; billing follows use.
    uint64 public constant CALLBACK_GAS = 1_500_000;

    address public immutable owner;
    /// Points the contract at Commuto once; deploy scripts run as a different key from the owner.
    address public immutable deployer;
    uint256 public immutable destinationChainId;
    address public immutable morpho;
    bytes32 public immutable marketId;
    /// Per-second WAD rate change that warrants a check outside the heartbeat.
    uint256 public immutable rateStep;
    uint256 public immutable minGapBlocks;

    address public commuto;
    uint256 public lastRate;
    uint256 public lastRateCheckBlock;
    bool public heartbeatOn;
    bool public rateFeedOn;

    event TargetSet(address commuto);
    event FeedsSet(bool heartbeat, bool rateMoves);
    event CheckRequested(Trigger trigger, uint256 morphoRate);
    event Withdrawn(uint256 amount);

    error OnlyOwner();
    error TargetAlreadySet();
    error InvalidConfig();

    constructor(
        address owner_,
        uint256 destinationChainId_,
        address morpho_,
        bytes32 marketId_,
        uint256 rateStepBps,
        uint256 minGapBlocks_
    ) payable {
        if (
            owner_ == address(0) || destinationChainId_ == 0 || morpho_ == address(0) || marketId_ == bytes32(0)
                || rateStepBps == 0 || minGapBlocks_ == 0
        ) {
            revert InvalidConfig();
        }
        owner = owner_;
        deployer = msg.sender;
        destinationChainId = destinationChainId_;
        morpho = morpho_;
        marketId = marketId_;
        rateStep = rateStepBps * 1e14 / 365 days;
        minGapBlocks = minGapBlocks_;

        _setFeeds(true, true);
    }

    /// Every delivered event is billed, even one `react` ignores, and anyone can make Morpho emit
    /// `AccrueInterest`; turning a feed off unsubscribes it so it stops costing anything.
    function setFeeds(bool heartbeat, bool rateMoves) external {
        if (msg.sender != owner) revert OnlyOwner();
        _setFeeds(heartbeat, rateMoves);
    }

    function _setFeeds(bool heartbeat, bool rateMoves) private {
        if (heartbeat != heartbeatOn) {
            _setSubscription(block.chainid, CRON_EMITTER, CRON1000_TOPIC, REACTIVE_IGNORE, heartbeat);
            heartbeatOn = heartbeat;
        }
        if (rateMoves != rateFeedOn) {
            _setSubscription(destinationChainId, morpho, ACCRUE_INTEREST_TOPIC, uint256(marketId), rateMoves);
            rateFeedOn = rateMoves;
        }
        emit FeedsSet(heartbeat, rateMoves);
    }

    /// Commuto is deployed after this contract because it pins this address as its only caller.
    function setTarget(address commuto_) external {
        if (msg.sender != deployer) revert OnlyOwner();
        if (commuto != address(0)) revert TargetAlreadySet();
        if (commuto_ == address(0)) revert InvalidConfig();
        commuto = commuto_;
        emit TargetSet(commuto_);
    }

    /// Requests a check on each Cron1000 tick, and on a rate move of at least `rateStep` outside the throttle.
    function react(LogRecord calldata log) external onlySystem {
        if (commuto == address(0)) return;

        if (log.topic0 == CRON1000_TOPIC && log.contractAddress == CRON_EMITTER && log.chainId == block.chainid) {
            _requestCheck(Trigger.Heartbeat, lastRate);
        } else if (
            log.topic0 == ACCRUE_INTEREST_TOPIC && log.contractAddress == morpho && log.chainId == destinationChainId
                && log.topic1 == uint256(marketId)
        ) {
            (uint256 rate,,) = abi.decode(log.data, (uint256, uint256, uint256));
            uint256 moved = rate > lastRate ? rate - lastRate : lastRate - rate;
            bool throttled = lastRateCheckBlock != 0 && block.number < lastRateCheckBlock + minGapBlocks;
            if (moved < rateStep || throttled) return;
            lastRate = rate;
            lastRateCheckBlock = block.number;
            _requestCheck(Trigger.RateMove, rate);
        }
    }

    function coverDebt() external {
        _coverDebt();
    }

    function withdraw(uint256 amount) external {
        if (msg.sender != owner) revert OnlyOwner();
        _pay(payable(owner), amount);
        emit Withdrawn(amount);
    }

    /// Subscribe and unsubscribe must carry identical arguments, or the unsubscribe does nothing.
    function _setSubscription(uint256 chainId, address emitter, uint256 topic0, uint256 topic1, bool on) private {
        if (on) SYSTEM.subscribe(chainId, emitter, topic0, topic1, REACTIVE_IGNORE, REACTIVE_IGNORE);
        else SYSTEM.unsubscribe(chainId, emitter, topic0, topic1, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function _requestCheck(Trigger trigger, uint256 morphoRate) private {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: destinationChainId,
                recipient: commuto,
                gasLimit: CALLBACK_GAS,
                payload: abi.encodeWithSignature("check(address)", address(0))
            })
        );
        emit CheckRequested(trigger, morphoRate);
    }
}
