// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {Mover} from "../src/Mover.sol";
import {IMorpho, IOracle, MarketParams} from "../src/interfaces/IMorpho.sol";
import {IComet} from "../src/interfaces/IComet.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";

interface IExtra {
    function allowance(address owner, address spender) external view returns (uint256);
    function balanceOf(address a) external view returns (uint256);
    function supply(address asset, uint256 amount) external;
    function withdraw(address asset, uint256 amount) external;
}

interface IMorphoExtra {
    function createMarket(MarketParams memory mp) external;
    function supply(MarketParams memory mp, uint256 assets, uint256 shares, address onBehalf, bytes memory data)
        external
        returns (uint256, uint256);
}

contract EdgeHarness is Mover {
    uint256 public maxLtv = 0.8e18;

    function setMaxLtv(uint256 cap) external {
        maxLtv = cap;
    }

    constructor(address m, address c, address u, MarketParams[] memory markets) Mover(m, c, u, markets) {}

    function morphoToComet(MarketParams memory mp, address b) external returns (uint256, uint256) {
        return _morphoToComet(keccak256(abi.encode(mp)), b, maxLtv);
    }

    function cometToMorpho(MarketParams memory mp, address b) external returns (uint256, uint256) {
        return _cometToMorpho(keccak256(abi.encode(mp)), b, maxLtv);
    }
}

contract EvilOracle {
    uint256 public price;

    constructor(uint256 p) {
        price = p;
    }
}

/// Edge cases and adversarial checks from the step 1 stress test. Base mainnet fork, pinned.
contract MoverEdgeForkTest is Test {
    uint256 constant PINNED_BLOCK = 66_105_000;
    IMorpho constant MORPHO = IMorpho(0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb);
    IComet constant COMET = IComet(0xb125E6687d4313864e53df431d5425969c15Eb2F);
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    address constant CBETH = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant IRM = 0x46415998764C29aB2a25CbeA6254146D50D22687;

    bytes4 constant COMET_UNAUTHORIZED = 0x82b42900;
    bytes4 constant COMET_NOT_COLLATERALIZED = 0x14c5f7b6;
    bytes4 constant COMET_PAUSED = 0x9e87fac8;

    MarketParams WST;
    MarketParams CB;
    EdgeHarness mover;
    address borrower = makeAddr("borrower");
    address attacker = makeAddr("attacker");

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_RPC"), PINNED_BLOCK);
        WST = MarketParams(USDC, WSTETH, 0xD7A1abA119a236Fea5BBC5cAC6836465cbe9289A, IRM, 0.86e18);
        CB = MarketParams(USDC, CBETH, 0x97FF9CbD7E77348b2B8FfBB883bF29452aD18295, IRM, 0.77e18);
        assertEq(keccak256(abi.encode(CB)), 0x0ca10126f6c94cbd9cf0a48cc9516ae5e3dec5aa68303e6d988ee37c5149bf0d);
        assertEq(keccak256(abi.encode(WST)), 0x13c42741a359ac4a8aa8287d2be109dcf28344484f91185f9a79bd5a805a55ae);
        MarketParams[] memory listed = new MarketParams[](2);
        listed[0] = WST;
        listed[1] = CB;
        mover = new EdgeHarness(address(MORPHO), address(COMET), USDC, listed);
    }

    function _open(address who, MarketParams memory m, uint256 collat, uint256 loan) internal {
        deal(m.collateralToken, who, collat);
        vm.startPrank(who);
        IERC20(m.collateralToken).approve(address(MORPHO), collat);
        MORPHO.supplyCollateral(m, collat, who, "");
        if (loan > 0) MORPHO.borrow(m, loan, 0, who, who);
        MORPHO.setAuthorization(address(mover), true);
        COMET.allow(address(mover), true);
        vm.stopPrank();
    }

    function _loanAt(MarketParams memory m, uint256 collat, uint256 ltvWad) internal view returns (uint256) {
        return collat * IOracle(m.oracle).price() / 1e36 * ltvWad / 1e18;
    }

    function _assertClean() internal view {
        address[3] memory toks = [USDC, WSTETH, CBETH];
        for (uint256 i; i < 3; ++i) {
            assertEq(IERC20(toks[i]).balanceOf(address(mover)), 0, "mover balance");
            assertEq(IExtra(toks[i]).allowance(address(mover), address(MORPHO)), 0, "allowance morpho");
            assertEq(IExtra(toks[i]).allowance(address(mover), address(COMET)), 0, "allowance comet");
        }
    }

    function _try(bool toComet, MarketParams memory m, address who) internal returns (bool ok, bytes memory ret) {
        bytes memory cd = toComet
            ? abi.encodeCall(EdgeHarness.morphoToComet, (m, who))
            : abi.encodeCall(EdgeHarness.cometToMorpho, (m, who));
        (ok, ret) = address(mover).call(cd);
    }

    function testFuzz_flashAmountEqualsMorphoRepay(uint256 loanSeed, uint256 dtSeed) public {
        uint256 loan = bound(loanSeed, 1, 600e6);
        uint256 dt = bound(dtSeed, 0, 90 days);
        _open(borrower, WST, 1 ether, loan);
        skip(dt);
        bytes32 id = keccak256(abi.encode(WST));
        uint256 snap = vm.snapshotState();

        MORPHO.accrueInterest(WST);
        (, uint128 shares,) = MORPHO.position(id, borrower);
        deal(USDC, borrower, 1e12);
        vm.startPrank(borrower);
        IERC20(USDC).approve(address(MORPHO), type(uint256).max);
        (uint256 repaid,) = MORPHO.repay(WST, 0, shares, borrower, "");
        vm.stopPrank();
        vm.revertToState(snap);

        (uint256 debt, uint256 coll) = mover.morphoToComet(WST, borrower);
        assertEq(debt, repaid, "flash amount == Morpho assetsRepaid");
        assertEq(coll, 1 ether);
        _assertClean();
        (, uint128 sh2, uint128 c2) = MORPHO.position(id, borrower);
        assertEq(sh2, 0);
        assertEq(c2, 0);
        assertLe(COMET.borrowBalanceOf(borrower), debt + 1);
        assertGe(COMET.borrowBalanceOf(borrower), debt);
    }

    function testFuzz_cometMaxRepayExact(uint256 loanSeed, uint256 dt1, uint256 dt2) public {
        uint256 loan = bound(loanSeed, 1, 600e6);
        _open(borrower, WST, 1 ether, loan);
        skip(bound(dt1, 0, 30 days));
        mover.morphoToComet(WST, borrower);
        skip(bound(dt2, 0, 90 days));
        uint256 cometDebt = COMET.borrowBalanceOf(borrower);
        (uint256 debt, uint256 coll) = mover.cometToMorpho(WST, borrower);
        assertEq(debt, cometDebt);
        assertEq(coll, 1 ether);
        assertEq(COMET.borrowBalanceOf(borrower), 0, "comet debt zero");
        assertEq(COMET.collateralBalanceOf(borrower, WSTETH), 0);
        _assertClean();
    }

    /// Probes Comet's own limit, so the harness cap is lifted to Morpho's LLTV.
    function test_boundary_wstETH_morphoToComet() public {
        mover.setMaxLtv(0.86e18);
        uint256[6] memory ltvs = [uint256(0.795e18), 0.8e18, 0.801e18, 0.802e18, 0.81e18, 0.84e18];
        for (uint256 i; i < ltvs.length; ++i) {
            uint256 snap = vm.snapshotState();
            address who = makeAddr(string.concat("b", vm.toString(i)));
            uint256 loan = _loanAt(WST, 1 ether, ltvs[i]);
            _open(who, WST, 1 ether, loan);
            (bool ok, bytes memory ret) = _try(true, WST, who);
            if (ltvs[i] <= 0.801e18) {
                assertTrue(ok, "moves at or below Comet's borrow factor");
            } else {
                assertFalse(ok);
                // forge-lint: disable-next-line(unsafe-typecast)
                assertEq(bytes4(ret), COMET_NOT_COLLATERALIZED, "refused above it");
            }
            vm.revertToState(snap);
        }
    }

    function test_outwardMoveRespectsTheCap() public {
        uint256 loan = _loanAt(WST, 1 ether, 0.79e18);
        _open(borrower, WST, 1 ether, loan);
        mover.setMaxLtv(0.75e18);
        vm.expectPartialRevert(Mover.LtvAboveCap.selector);
        mover.morphoToComet(WST, borrower);
        (, uint128 shares,) = MORPHO.position(keccak256(abi.encode(WST)), borrower);
        assertGt(shares, 0, "nothing moved");
        mover.setMaxLtv(0.8e18);
        mover.morphoToComet(WST, borrower);
        assertEq(COMET.collateralBalanceOf(borrower, WSTETH), 1 ether);
    }

    /// Comet liquidates on its own feeds. If they price the collateral lower than Morpho's oracle,
    /// the landing LTV is Comet's reading, and the cap applies to it.
    function test_outwardCapUsesCometsPricesToo() public {
        uint256 loan = _loanAt(WST, 1 ether, 0.7e18);
        _open(borrower, WST, 1 ether, loan);
        mover.setMaxLtv(0.75e18);
        address feed = COMET.getAssetInfoByAddress(WSTETH).priceFeed;
        uint256 price = COMET.getPrice(feed);

        uint256 snap = vm.snapshotState();
        vm.mockCall(address(COMET), abi.encodeCall(IComet.getPrice, (feed)), abi.encode(price * 90 / 100));
        vm.expectPartialRevert(Mover.LtvAboveCap.selector);
        mover.morphoToComet(WST, borrower);
        vm.revertToState(snap);
        vm.clearMockedCalls();

        mover.morphoToComet(WST, borrower);
        assertEq(COMET.collateralBalanceOf(borrower, WSTETH), 1 ether, "moves at Comet's real price");
    }

    /// The reverse disagreement: Comet prices the collateral higher, so Morpho's reading binds.
    function test_outwardCapStillUsesMorphosOracle() public {
        uint256 loan = _loanAt(WST, 1 ether, 0.7e18);
        _open(borrower, WST, 1 ether, loan);
        mover.setMaxLtv(0.65e18);
        address feed = COMET.getAssetInfoByAddress(WSTETH).priceFeed;
        uint256 price = COMET.getPrice(feed);
        vm.mockCall(address(COMET), abi.encodeCall(IComet.getPrice, (feed)), abi.encode(price * 120 / 100));
        vm.expectPartialRevert(Mover.LtvAboveCap.selector);
        mover.morphoToComet(WST, borrower);
    }

    function test_84pct_revertsNotCollateralized_andAtomic() public {
        mover.setMaxLtv(0.86e18);
        uint256 loan = _loanAt(WST, 1 ether, 0.84e18);
        _open(borrower, WST, 1 ether, loan);
        bytes32 id = keccak256(abi.encode(WST));
        (, uint128 sharesBefore, uint128 collBefore) = MORPHO.position(id, borrower);
        vm.expectRevert(COMET_NOT_COLLATERALIZED);
        mover.morphoToComet(WST, borrower);
        (, uint128 s, uint128 c) = MORPHO.position(id, borrower);
        assertEq(s, sharesBefore);
        assertEq(c, collBefore);
    }

    function test_cbETH_roundTrip() public {
        _open(borrower, CB, 1 ether, _loanAt(CB, 1 ether, 0.7e18));
        skip(1 days);
        (uint256 d1,) = mover.morphoToComet(CB, borrower);
        assertEq(COMET.collateralBalanceOf(borrower, CBETH), 1 ether);
        skip(1 days);
        (uint256 d2, uint256 c2) = mover.cometToMorpho(CB, borrower);
        assertGt(d2, d1);
        assertEq(c2, 1 ether);
        _assertClean();
    }

    function test_cbETH_cometAbove77_revertsInsufficientCollateral() public {
        deal(CBETH, borrower, 1 ether);
        vm.startPrank(borrower);
        IERC20(CBETH).approve(address(COMET), 1 ether);
        IExtra(address(COMET)).supply(CBETH, 1 ether);
        IExtra(address(COMET)).withdraw(USDC, _loanAt(CB, 1 ether, 0.785e18));
        MORPHO.setAuthorization(address(mover), true);
        COMET.allow(address(mover), true);
        vm.stopPrank();
        assertTrue(COMET.isBorrowCollateralized(borrower), "valid on Comet at 78.5%");
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "insufficient collateral"));
        mover.cometToMorpho(CB, borrower);
    }

    function test_authReasons() public {
        _open(borrower, WST, 1 ether, 1000e6);

        vm.prank(borrower);
        MORPHO.setAuthorization(address(mover), false);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "unauthorized"));
        mover.morphoToComet(WST, borrower);
        vm.prank(borrower);
        MORPHO.setAuthorization(address(mover), true);

        vm.prank(borrower);
        COMET.allow(address(mover), false);
        vm.expectRevert(COMET_UNAUTHORIZED);
        mover.morphoToComet(WST, borrower);
        vm.prank(borrower);
        COMET.allow(address(mover), true);

        mover.morphoToComet(WST, borrower);

        vm.prank(borrower);
        COMET.allow(address(mover), false);
        vm.expectRevert(COMET_UNAUTHORIZED);
        mover.cometToMorpho(WST, borrower);
        vm.prank(borrower);
        COMET.allow(address(mover), true);

        vm.prank(borrower);
        MORPHO.setAuthorization(address(mover), false);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "unauthorized"));
        mover.cometToMorpho(WST, borrower);
    }

    function test_cometPaused() public {
        _open(borrower, WST, 1 ether, 1000e6);
        address guardian = 0x3cb4653F3B45F448D9100b118B75a1503281d2ee;

        vm.prank(guardian);
        (bool ok,) = address(COMET)
            .call(abi.encodeWithSignature("pause(bool,bool,bool,bool,bool)", true, false, false, false, false));
        assertTrue(ok);
        vm.expectRevert(COMET_PAUSED);
        mover.morphoToComet(WST, borrower);

        vm.prank(guardian);
        (ok,) = address(COMET)
            .call(abi.encodeWithSignature("pause(bool,bool,bool,bool,bool)", false, false, true, false, false));
        assertTrue(ok);
        vm.expectRevert(COMET_PAUSED);
        mover.morphoToComet(WST, borrower);
    }

    function test_existingCometDebtIsRefused() public {
        _open(borrower, WST, 1 ether, 1000e6);
        deal(WSTETH, borrower, 1 ether);
        vm.startPrank(borrower);
        IERC20(WSTETH).approve(address(COMET), 1 ether);
        IExtra(address(COMET)).supply(WSTETH, 1 ether);
        IExtra(address(COMET)).withdraw(USDC, 500e6);
        vm.stopPrank();
        vm.expectRevert(Mover.CometDebtExists.selector);
        mover.morphoToComet(WST, borrower);
    }

    function test_existingCometSupplyNetsAgainstDebt() public {
        _open(borrower, WST, 1 ether, 1000e6);
        deal(USDC, borrower, 3000e6);
        vm.startPrank(borrower);
        IERC20(USDC).approve(address(COMET), 3000e6);
        IExtra(address(COMET)).supply(USDC, 3000e6);
        vm.stopPrank();
        uint256 supplyBefore = IExtra(address(COMET)).balanceOf(borrower);

        mover.morphoToComet(WST, borrower);

        assertEq(COMET.borrowBalanceOf(borrower), 0, "supply covered the debt");
        assertApproxEqAbs(IExtra(address(COMET)).balanceOf(borrower), supplyBefore - 1000e6, 2);
        assertEq(COMET.collateralBalanceOf(borrower, WSTETH), 1 ether);
        _assertClean();
    }

    function test_cometDebtOtherCollateral_revertsNoCollateral() public {
        deal(CBETH, borrower, 1 ether);
        vm.startPrank(borrower);
        IERC20(CBETH).approve(address(COMET), 1 ether);
        IExtra(address(COMET)).supply(CBETH, 1 ether);
        IExtra(address(COMET)).withdraw(USDC, 1000e6);
        MORPHO.setAuthorization(address(mover), true);
        COMET.allow(address(mover), true);
        vm.stopPrank();
        vm.expectRevert(Mover.NoCollateral.selector);
        mover.cometToMorpho(WST, borrower);
    }

    function test_returnLegCannotConcentrateDebt() public {
        deal(CBETH, borrower, 1 ether);
        deal(WSTETH, borrower, 1 ether);
        vm.startPrank(borrower);
        IERC20(CBETH).approve(address(COMET), 1 ether);
        IERC20(WSTETH).approve(address(COMET), 1 ether);
        IExtra(address(COMET)).supply(CBETH, 1 ether);
        IExtra(address(COMET)).supply(WSTETH, 1 ether);
        IExtra(address(COMET)).withdraw(USDC, 1600e6);
        MORPHO.setAuthorization(address(mover), true);
        COMET.allow(address(mover), true);
        vm.stopPrank();
        vm.expectPartialRevert(Mover.LtvAboveCap.selector);
        mover.cometToMorpho(WST, borrower);
        assertEq(COMET.collateralBalanceOf(borrower, CBETH), 1 ether, "nothing moved");
    }

    function test_collateralDustDoesNotBlockEitherLeg() public {
        _open(borrower, WST, 1 ether, 1000e6);
        deal(CBETH, attacker, 1);
        deal(USDC, attacker, 2);
        vm.startPrank(attacker);
        IERC20(CBETH).approve(address(COMET), 1);
        IERC20(USDC).approve(address(COMET), 2);
        COMET.supplyTo(borrower, CBETH, 1);
        COMET.supplyTo(borrower, USDC, 2);
        vm.stopPrank();

        mover.morphoToComet(WST, borrower);
        assertEq(COMET.collateralBalanceOf(borrower, WSTETH), 1 ether);
        skip(1 days);
        mover.cometToMorpho(WST, borrower);
        assertEq(COMET.borrowBalanceOf(borrower), 0);
        assertEq(COMET.collateralBalanceOf(borrower, WSTETH), 0);
        assertEq(COMET.collateralBalanceOf(borrower, CBETH), 1, "dust stays behind");
        _assertClean();
    }

    function test_ltvCapIsEnforcedOnReturn() public {
        _open(borrower, WST, 1 ether, _loanAt(WST, 1 ether, 0.75e18));
        mover.morphoToComet(WST, borrower);
        mover.setMaxLtv(0.7e18);
        vm.expectPartialRevert(Mover.LtvAboveCap.selector);
        mover.cometToMorpho(WST, borrower);
        mover.setMaxLtv(0.8e18);
        mover.cometToMorpho(WST, borrower);
        assertApproxEqAbs(mover.morphoLtv(keccak256(abi.encode(WST)), borrower), 0.75e18, 0.001e18);
    }

    function test_cometLiquidityCeiling() public {
        _open(borrower, CB, 2000 ether, 2_200_000e6);
        assertLt(IERC20(USDC).balanceOf(address(COMET)), 2_200_000e6, "loan exceeds Comet cash");
        vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
        mover.morphoToComet(CB, borrower);
    }

    // An attacker-built market (own oracle) is refused, so the victim's position stays put.
    function test_attackerMarketIsRefused() public {
        address victim = makeAddr("victim");
        _open(victim, WST, 1 ether, 1000e6);
        mover.morphoToComet(WST, victim);
        uint256 victimDebt = COMET.borrowBalanceOf(victim);

        EvilOracle ev = new EvilOracle(IOracle(WST.oracle).price());
        MarketParams memory evil = MarketParams(USDC, WSTETH, address(ev), IRM, 0.86e18);
        IMorphoExtra(address(MORPHO)).createMarket(evil);
        deal(USDC, attacker, 5000e6);
        vm.startPrank(attacker);
        IERC20(USDC).approve(address(MORPHO), type(uint256).max);
        IMorphoExtra(address(MORPHO)).supply(evil, 5000e6, 0, attacker, "");
        vm.expectRevert(abi.encodeWithSelector(Mover.MarketNotListed.selector, keccak256(abi.encode(evil))));
        mover.cometToMorpho(evil, victim);
        vm.stopPrank();

        assertEq(COMET.collateralBalanceOf(victim, WSTETH), 1 ether, "victim collateral untouched");
        assertEq(COMET.borrowBalanceOf(victim), victimDebt, "victim debt untouched");
        assertEq(IERC20(WSTETH).balanceOf(attacker), 0);
    }

    function test_loanTokenMismatchIsRefused() public {
        MarketParams memory m = WST;
        m.loanToken = WETH;
        vm.expectRevert(abi.encodeWithSelector(Mover.MarketNotListed.selector, keccak256(abi.encode(m))));
        mover.morphoToComet(m, borrower);
    }

    function test_gas_morphoToComet() public {
        _open(borrower, WST, 1 ether, 1000e6);
        skip(1 days);
        uint256 g = gasleft();
        mover.morphoToComet(WST, borrower);
        emit log_named_uint("GAS morphoToComet fresh wstETH", g - gasleft());
    }

    function test_gas_cometToMorpho() public {
        _open(borrower, WST, 1 ether, 1000e6);
        mover.morphoToComet(WST, borrower);
        skip(1 days);
        uint256 g = gasleft();
        mover.cometToMorpho(WST, borrower);
        emit log_named_uint("GAS cometToMorpho wstETH", g - gasleft());
    }

    function test_gas_cbETH_both() public {
        _open(borrower, CB, 1 ether, _loanAt(CB, 1 ether, 0.6e18));
        skip(1 days);
        uint256 g = gasleft();
        mover.morphoToComet(CB, borrower);
        emit log_named_uint("GAS morphoToComet cbETH", g - gasleft());
        skip(1 days);
        g = gasleft();
        mover.cometToMorpho(CB, borrower);
        emit log_named_uint("GAS cometToMorpho cbETH", g - gasleft());
    }
}
