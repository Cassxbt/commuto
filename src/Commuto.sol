// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {Mover} from "./Mover.sol";
import {IIrm, Market, MarketParams} from "./interfaces/IMorpho.sol";

/// @notice Keeps one owner's USDC loan at the cheaper of Morpho and Compound v3. Each owner deploys
/// their own Commuto and Reactive contract, so nobody else can spend its callback budget.
/// The loan moves only after the other venue, priced with this loan added, has stayed cheaper by
/// `minSpreadBps` for `minHold`. Every check ends in an `Outcome`; a failed move leaves a `Refused`
/// receipt instead of reverting, because the network bills reverted callbacks too.
contract Commuto is Mover, AbstractCallback {
    enum Outcome {
        NotRegistered,
        NoPosition,
        Held,
        Armed,
        Waiting,
        Cooldown,
        LowGas,
        Moved,
        Refused
    }

    struct Settings {
        bytes32 marketId;
        uint64 maxLtv;
        uint16 minSpreadBps;
        uint32 minHold;
        uint128 maxDebt;
    }

    struct State {
        uint40 spreadSince;
        uint40 retryAfter;
        uint8 refusals;
    }

    uint256 public constant MIN_HOLD = 30 minutes;
    uint256 public constant MIN_SPREAD_BPS = 25;
    /// `maxLtv` must sit this far below both venues' liquidation thresholds.
    uint256 public constant LTV_MARGIN = 0.05e18;
    uint256 public constant RETRY_DELAY = 1 hours;
    uint256 public constant MAX_BACKOFF_DOUBLINGS = 5;
    uint256 public constant MAX_BACKOFF = RETRY_DELAY << MAX_BACKOFF_DOUBLINGS;
    uint256 public constant MOVE_LOCKOUT = 6 hours;
    /// The worst measured move uses ~676k inside `execute`, including the post-accrual re-quote and
    /// Comet's price reads; this leaves ~110k spare after 63/64 forwarding.
    uint256 public constant MOVE_GAS = 800_000;
    uint256 private constant ONE_BP = 1e14;

    address public immutable owner;
    Settings public settings;
    State public state;

    event Registered(Settings settings);
    event Revoked();
    event Checked(Outcome outcome, bool onMorpho, uint256 currentApr, uint256 destinationApr, bool byCallback);
    event Moved(bool toComet, uint256 debt, uint256 collateral);
    event Refused(bytes reason);
    event Withdrawn(uint256 amount);

    error OnlyOwner();
    error OnlySelf();
    error InvalidSettings();
    error MissingAuthorization();
    error DebtAboveCap(uint256 debt, uint256 cap);
    error SpreadGone(uint256 currentApr, uint256 destinationApr);

    modifier onlyOwner() {
        if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    constructor(
        address morpho_,
        address comet_,
        address usdc_,
        MarketParams[] memory listed,
        IPayable callbackProxy,
        address reactiveContract,
        address owner_
    ) Mover(morpho_, comet_, usdc_, listed) AbstractCallback(callbackProxy, reactiveContract) {
        if (owner_ == address(0) || address(callbackProxy) == address(0) || reactiveContract == address(0)) {
            revert InvalidConfig();
        }
        owner = owner_;
    }

    /// @param maxLtv Highest LTV (WAD) a move may land at, on either venue; at least `LTV_MARGIN` under
    /// both Morpho's LLTV and Comet's liquidation factor for the collateral.
    /// @param minSpreadBps How much cheaper, in APR basis points, the other venue must be.
    /// @param minHold Seconds the spread must hold before the loan moves.
    /// @param maxDebt Largest debt, in USDC units, Commuto may move.
    function register(bytes32 marketId, uint64 maxLtv, uint16 minSpreadBps, uint32 minHold, uint128 maxDebt)
        external
        onlyOwner
    {
        MarketParams memory mp = marketParams(marketId);
        uint256 cometLiquidation = comet.getAssetInfoByAddress(mp.collateralToken).liquidateCollateralFactor;
        if (
            maxLtv == 0 || maxLtv + LTV_MARGIN > mp.lltv || maxLtv + LTV_MARGIN > cometLiquidation
                || minSpreadBps < MIN_SPREAD_BPS || minHold < MIN_HOLD || maxDebt == 0
        ) revert InvalidSettings();
        if (!_authorized()) revert MissingAuthorization();

        settings = Settings(marketId, maxLtv, minSpreadBps, minHold, maxDebt);
        delete state;
        emit Registered(settings);
    }

    /// Stops all moves at once. Revoke the Morpho and Comet authorizations too.
    function revoke() external onlyOwner {
        delete settings;
        emit Revoked();
    }

    /// Returns funds held for callback payments.
    function withdraw(uint256 amount) external onlyOwner {
        _pay(payable(owner), amount);
        emit Withdrawn(amount);
    }

    /// @param reactiveContract Overwritten by the network with the requesting Reactive contract.
    function check(address reactiveContract)
        external
        onlyServiceProvider
        onlyCallbackSender(reactiveContract)
        returns (Outcome)
    {
        return _check(true);
    }

    /// The owner's manual check, for example to compare against the Reactive trigger.
    function poke() external onlyOwner returns (Outcome) {
        return _check(false);
    }

    /// Settles any callback debt from this contract's balance; fund it with plain transfers.
    function coverDebt() external {
        _coverDebt();
    }

    /// Self-call target, so a failed move reverts atomically and `_check` can record why.
    function execute() external {
        if (msg.sender != address(this)) revert OnlySelf();
        if (!_authorized()) revert MissingAuthorization();
        Settings memory s = settings;
        bool toComet = _onMorpho(s.marketId);
        // Accrued here, not in `_check`: accrual emits the Morpho event the Reactive contract watches,
        // so doing it only on a move keeps checks from triggering more checks. It also makes `owed` exact.
        morpho.accrueInterest(marketParams(s.marketId));
        uint256 owed = _debt(s.marketId, toComet);
        if (owed > s.maxDebt) revert DebtAboveCap(owed, s.maxDebt);

        // `_check` quoted Morpho before accrual; with the market now current the quote is exact,
        // so a move that would no longer pay is refused here.
        (,, uint256 currentApr, uint256 destinationApr, bool feasible) = quote();
        if (!feasible || currentApr < destinationApr + uint256(s.minSpreadBps) * ONE_BP) {
            revert SpreadGone(currentApr, destinationApr);
        }

        (uint256 debt, uint256 collateral) =
            toComet ? _morphoToComet(s.marketId, owner, s.maxLtv) : _cometToMorpho(s.marketId, owner, s.maxLtv);
        emit Moved(toComet, debt, collateral);
    }

    /// The APR the loan pays now, and the APR the other venue would charge with this loan added,
    /// both in WAD. `feasible` is false when the other venue lacks the cash to take the loan.
    /// On Morpho the current APR is the IRM's average since the market last updated. Priced as a
    /// destination, Morpho is quoted at that instant: the stored rate target with this loan added,
    /// not that utilization replayed over the whole stale interval. `execute` re-quotes after accrual.
    function quote()
        public
        view
        returns (bool onMorpho, uint256 debt, uint256 currentApr, uint256 destinationApr, bool feasible)
    {
        bytes32 marketId = settings.marketId;
        MarketParams memory mp = marketParams(marketId);
        onMorpho = _onMorpho(marketId);
        debt = _debt(marketId, onMorpho);

        Market memory m;
        (m.totalSupplyAssets, m.totalSupplyShares, m.totalBorrowAssets, m.totalBorrowShares, m.lastUpdate, m.fee) =
            morpho.market(marketId);

        if (onMorpho) {
            currentApr = IIrm(mp.irm).borrowRateView(mp, m) * 365 days;
            uint256 supplied = comet.totalSupply();
            uint256 borrowed = comet.totalBorrow() + debt;
            feasible = borrowed <= supplied;
            if (feasible) destinationApr = uint256(comet.getBorrowRate(borrowed * 1e18 / supplied)) * 365 days;
        } else {
            currentApr = uint256(comet.getBorrowRate(comet.getUtilization())) * 365 days;
            uint256 borrowed = m.totalBorrowAssets + debt;
            feasible = borrowed <= m.totalSupplyAssets;
            if (feasible) {
                // forge-lint: disable-next-line(unsafe-typecast)
                m.totalBorrowAssets = uint128(borrowed); // borrowed <= totalSupplyAssets, a uint128
                // forge-lint: disable-next-line(unsafe-typecast)
                m.lastUpdate = uint128(block.timestamp);
                destinationApr = IIrm(mp.irm).borrowRateView(mp, m) * 365 days;
            }
        }
    }

    function _check(bool byCallback) private returns (Outcome) {
        if (settings.marketId == bytes32(0)) return _record(Outcome.NotRegistered, false, 0, 0, byCallback);

        (bool onMorpho, uint256 debt, uint256 currentApr, uint256 destinationApr, bool feasible) = quote();
        State storage st = state;
        Outcome outcome;

        if (debt == 0) {
            st.spreadSince = 0;
            outcome = Outcome.NoPosition;
        } else if (!feasible || currentApr < destinationApr + uint256(settings.minSpreadBps) * ONE_BP) {
            st.spreadSince = 0;
            outcome = Outcome.Held;
        } else if (st.spreadSince == 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            st.spreadSince = uint40(block.timestamp);
            outcome = Outcome.Armed;
        } else if (block.timestamp < uint256(st.spreadSince) + settings.minHold) {
            outcome = Outcome.Waiting;
        } else if (block.timestamp < st.retryAfter) {
            outcome = Outcome.Cooldown;
        } else if (gasleft() < MOVE_GAS) {
            outcome = Outcome.LowGas;
        } else {
            outcome = _tryMove(st);
        }
        return _record(outcome, onMorpho, currentApr, destinationApr, byCallback);
    }

    function _tryMove(State storage st) private returns (Outcome) {
        try this.execute() {
            st.spreadSince = 0;
            st.refusals = 0;
            // forge-lint: disable-next-line(unsafe-typecast)
            st.retryAfter = uint40(block.timestamp + MOVE_LOCKOUT);
            return Outcome.Moved;
        } catch (bytes memory reason) {
            emit Refused(reason);
            // The spread closing at the last moment is not a fault: disarm and look again, without
            // escalating. The refusal rolled the accrual back, so a stale quote can recur; the fixed
            // delay bounds that.
            // forge-lint: disable-next-line(unsafe-typecast)
            if (bytes4(reason) == SpreadGone.selector) {
                st.spreadSince = 0;
                // forge-lint: disable-next-line(unsafe-typecast)
                st.retryAfter = uint40(block.timestamp + RETRY_DELAY);
                return Outcome.Refused;
            }
            // A refusal long after the last one starts the backoff over.
            if (block.timestamp >= uint256(st.retryAfter) + MAX_BACKOFF) st.refusals = 0;
            uint256 doublings = st.refusals < MAX_BACKOFF_DOUBLINGS ? st.refusals : MAX_BACKOFF_DOUBLINGS;
            if (st.refusals < type(uint8).max) ++st.refusals;
            // forge-lint: disable-next-line(unsafe-typecast)
            st.retryAfter = uint40(block.timestamp + (RETRY_DELAY << doublings));
            return Outcome.Refused;
        }
    }

    function _authorized() private view returns (bool) {
        return morpho.isAuthorized(owner, address(this)) && comet.isAllowed(owner, address(this));
    }

    function _onMorpho(bytes32 marketId) private view returns (bool) {
        (, uint128 shares,) = morpho.position(marketId, owner);
        return shares > 0;
    }

    function _debt(bytes32 marketId, bool onMorpho) private view returns (uint256) {
        return onMorpho ? morphoDebt(marketId, owner) : comet.borrowBalanceOf(owner);
    }

    function _record(Outcome outcome, bool onMorpho, uint256 currentApr, uint256 destinationApr, bool byCallback)
        private
        returns (Outcome)
    {
        emit Checked(outcome, onMorpho, currentApr, destinationApr, byCallback);
        return outcome;
    }
}
