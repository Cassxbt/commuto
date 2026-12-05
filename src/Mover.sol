// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IMorpho, IMorphoFlashLoanCallback, IOracle, MarketParams} from "./interfaces/IMorpho.sol";
import {AssetInfo, IComet} from "./interfaces/IComet.sol";
import {IERC20} from "./interfaces/IERC20.sol";

/// @notice Moves a borrower's whole USDC loan and its collateral between a Morpho Blue market and
/// Compound v3 in one transaction, funded by a fee-free Morpho flash loan. The borrower keeps
/// custody: positions are opened on their behalf. Only Morpho markets fixed at deployment are accepted:
/// borrower authorizations are not market-scoped, so a caller-chosen market (with its own oracle)
/// would let anyone strand a borrower's collateral where it can be liquidated at will.
/// Moves refuse to merge into existing Comet debt, and every move must land at or under `maxLtv`:
/// priced by the Morpho market's oracle, and on the way to Comet by Comet's own feeds too. Inheritors must source that cap from the borrower's own
/// settings, never from a trigger.
/// Neither check can be tripped by a third party: nobody else can create debt on a Comet account.
abstract contract Mover is IMorphoFlashLoanCallback {
    IMorpho public immutable morpho;
    IComet public immutable comet;
    address public immutable usdc;

    /// Set once in the constructor; there is no setter.
    mapping(bytes32 marketId => MarketParams) private markets;

    uint8 private constant NONE = 0;
    uint8 private constant MORPHO_TO_COMET = 1;
    uint8 private constant COMET_TO_MORPHO = 2;

    // Set only for the duration of our own flash loan, so Morpho cannot be used to replay the callback.
    uint8 private transient activeLeg;

    error NotMorpho();
    error UnexpectedFlashLoan();
    error NoDebt();
    error NoCollateral();
    error MarketNotListed(bytes32 marketId);
    error CometDebtExists();
    error LtvAboveCap(uint256 ltv, uint256 cap);
    error InvalidConfig();
    error ApproveFailed();

    constructor(address morpho_, address comet_, address usdc_, MarketParams[] memory listed) {
        if (listed.length == 0 || IComet(comet_).baseToken() != usdc_) revert InvalidConfig();
        morpho = IMorpho(morpho_);
        comet = IComet(comet_);
        usdc = usdc_;
        for (uint256 i; i < listed.length; ++i) {
            if (listed[i].loanToken != usdc_ || !_isCometCollateral(comet_, listed[i].collateralToken)) {
                revert InvalidConfig();
            }
            markets[keccak256(abi.encode(listed[i]))] = listed[i];
        }
    }

    function _isCometCollateral(address comet_, address token) private view returns (bool) {
        try IComet(comet_).getAssetInfoByAddress(token) returns (AssetInfo memory info) {
            // Listed is not enough: a zero cap or zero borrow factor means Comet takes none of it.
            return info.asset == token && info.supplyCap > 0 && info.borrowCollateralFactor > 0;
        } catch {
            return false;
        }
    }

    function marketParams(bytes32 id) public view returns (MarketParams memory mp) {
        mp = markets[id];
        if (mp.loanToken == address(0)) revert MarketNotListed(id);
    }

    function _morphoToComet(bytes32 id, address borrower, uint256 maxLtv)
        internal
        returns (uint256 debt, uint256 collateral)
    {
        MarketParams memory mp = marketParams(id);
        (int104 principal,,,,) = comet.userBasic(borrower);
        if (principal < 0) revert CometDebtExists();
        morpho.accrueInterest(mp);
        (, uint128 shares, uint128 posCollateral) = morpho.position(id, borrower);
        if (shares == 0) revert NoDebt();
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = morpho.market(id);

        // Same rounding Morpho applies when repaying by shares, so the flash loan covers the debt exactly.
        debt = _toAssetsUp(shares, totalBorrowAssets, totalBorrowShares);
        collateral = posCollateral;

        // The whole position moves. Comet liquidates on its own feeds, which can disagree with
        // Morpho's oracle, so the landing LTV is the higher of the two readings.
        uint256 ltv = _morphoLtv(id, mp, borrower);
        uint256 cometLtv = _cometLtv(mp.collateralToken, debt, collateral);
        if (cometLtv > ltv) ltv = cometLtv;
        if (ltv > maxLtv) revert LtvAboveCap(ltv, maxLtv);

        activeLeg = MORPHO_TO_COMET;
        morpho.flashLoan(usdc, debt, abi.encode(mp, borrower, uint256(shares), collateral));
        activeLeg = NONE;
    }

    function _cometToMorpho(bytes32 id, address borrower, uint256 maxLtv)
        internal
        returns (uint256 debt, uint256 collateral)
    {
        MarketParams memory mp = marketParams(id);
        debt = comet.borrowBalanceOf(borrower);
        if (debt == 0) revert NoDebt();
        collateral = comet.collateralBalanceOf(borrower, mp.collateralToken);
        if (collateral == 0) revert NoCollateral();

        activeLeg = COMET_TO_MORPHO;
        morpho.flashLoan(usdc, debt, abi.encode(mp, borrower, uint256(0), collateral));
        activeLeg = NONE;

        uint256 ltv = _morphoLtv(id, mp, borrower);
        if (ltv > maxLtv) revert LtvAboveCap(ltv, maxLtv);
    }

    /// Debt over collateral value at the market's own oracle, in WAD. Excludes interest accrued
    /// since the market's last update; accrue first when the answer must be exact.
    function morphoLtv(bytes32 id, address borrower) public view returns (uint256) {
        return _morphoLtv(id, marketParams(id), borrower);
    }

    /// Morpho debt in loan-token units, excluding interest accrued since the market's last update.
    function morphoDebt(bytes32 id, address borrower) public view returns (uint256) {
        (, uint128 shares,) = morpho.position(id, borrower);
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = morpho.market(id);
        return _toAssetsUp(shares, totalBorrowAssets, totalBorrowShares);
    }

    function _morphoLtv(bytes32 id, MarketParams memory mp, address borrower) private view returns (uint256) {
        (,, uint128 collateral) = morpho.position(id, borrower);
        uint256 debt = morphoDebt(id, borrower);
        if (debt == 0) return 0;
        if (collateral == 0) return type(uint256).max;
        return debt * 1e54 / (uint256(collateral) * IOracle(mp.oracle).price());
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        if (msg.sender != address(morpho)) revert NotMorpho();
        uint8 leg = activeLeg;
        if (leg == NONE) revert UnexpectedFlashLoan();

        (MarketParams memory mp, address borrower, uint256 shares, uint256 collateral) =
            abi.decode(data, (MarketParams, address, uint256, uint256));

        if (leg == MORPHO_TO_COMET) {
            _approve(usdc, address(morpho), assets);
            morpho.repay(mp, 0, shares, borrower, "");
            morpho.withdrawCollateral(mp, collateral, borrower, address(this));
            _approve(mp.collateralToken, address(comet), collateral);
            comet.supplyTo(borrower, mp.collateralToken, collateral);
            comet.withdrawFrom(borrower, address(this), usdc, assets);
        } else {
            // type(uint256).max repays the full borrow balance as of this block.
            _approve(usdc, address(comet), assets);
            comet.supplyTo(borrower, usdc, type(uint256).max);
            comet.withdrawFrom(borrower, address(this), mp.collateralToken, collateral);
            _approve(mp.collateralToken, address(morpho), collateral);
            morpho.supplyCollateral(mp, collateral, borrower, "");
            morpho.borrow(mp, assets, 0, borrower, address(this));
        }

        _approve(usdc, address(morpho), assets);
    }

    /// Debt over collateral value at Comet's own prices, in WAD. Both feeds have 8 decimals.
    function _cometLtv(address token, uint256 debt, uint256 collateral) private view returns (uint256) {
        AssetInfo memory info = comet.getAssetInfoByAddress(token);
        if (collateral == 0) return type(uint256).max;
        // Comet's `getPrice` reverts on a non-positive feed answer, so a broken feed refuses the move.
        uint256 collateralPrice = comet.getPrice(info.priceFeed);
        uint256 basePrice = comet.getPrice(comet.baseTokenPriceFeed());
        return debt * basePrice * info.scale * 1e18 / (collateral * collateralPrice * comet.baseScale());
    }

    function _toAssetsUp(uint256 shares, uint256 totalAssets, uint256 totalShares) private pure returns (uint256) {
        // Morpho SharesMathLib: virtual assets = 1, virtual shares = 1e6.
        uint256 denominator = totalShares + 1e6;
        return (shares * (totalAssets + 1) + denominator - 1) / denominator;
    }

    function _approve(address token, address spender, uint256 amount) private {
        if (!IERC20(token).approve(spender, amount)) revert ApproveFailed();
    }
}
