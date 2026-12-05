// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {Mover} from "../src/Mover.sol";
import {IMorpho, MarketParams} from "../src/interfaces/IMorpho.sol";
import {IComet} from "../src/interfaces/IComet.sol";
import {IERC20} from "../src/interfaces/IERC20.sol";

contract MoverHarness is Mover {
    uint256 public maxLtv = 0.8e18;

    function setMaxLtv(uint256 cap) external {
        maxLtv = cap;
    }

    constructor(address morpho_, address comet_, address usdc_, MarketParams[] memory markets)
        Mover(morpho_, comet_, usdc_, markets)
    {}

    function morphoToComet(MarketParams memory mp, address borrower) external returns (uint256, uint256) {
        return _morphoToComet(keccak256(abi.encode(mp)), borrower, maxLtv);
    }

    function cometToMorpho(MarketParams memory mp, address borrower) external returns (uint256, uint256) {
        return _cometToMorpho(keccak256(abi.encode(mp)), borrower, maxLtv);
    }
}

/// Base mainnet fork, pinned. Run: BASE_RPC=<archive-capable Base RPC> forge test
contract MoverForkTest is Test {
    uint256 constant PINNED_BLOCK = 66_105_000;

    IMorpho constant MORPHO = IMorpho(0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb);
    IComet constant COMET = IComet(0xb125E6687d4313864e53df431d5425969c15Eb2F);
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;

    bytes4 constant COMET_UNAUTHORIZED = 0x82b42900;

    uint256 constant COLLATERAL = 1 ether;
    uint256 constant LOAN = 1_000e6;

    MarketParams mp;
    bytes32 marketId;
    MoverHarness mover;
    address borrower = makeAddr("borrower");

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
        assertEq(
            marketId, 0x13c42741a359ac4a8aa8287d2be109dcf28344484f91185f9a79bd5a805a55ae, "live wstETH/USDC market"
        );
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = mp;
        mover = new MoverHarness(address(MORPHO), address(COMET), USDC, listed);

        deal(WSTETH, borrower, COLLATERAL);
        vm.startPrank(borrower);
        IERC20(WSTETH).approve(address(MORPHO), COLLATERAL);
        MORPHO.supplyCollateral(mp, COLLATERAL, borrower, "");
        MORPHO.borrow(mp, LOAN, 0, borrower, borrower);
        MORPHO.setAuthorization(address(mover), true);
        COMET.allow(address(mover), true);
        vm.stopPrank();
    }

    function test_morphoToComet_movesWholePosition() public {
        skip(1 days);
        MORPHO.accrueInterest(mp);
        uint256 morphoDebt = _morphoDebt();
        assertGt(morphoDebt, LOAN, "interest accrued");

        (uint256 debt, uint256 collateral) = mover.morphoToComet(mp, borrower);

        assertEq(debt, morphoDebt, "flash amount equals Morpho debt");
        assertEq(collateral, COLLATERAL);
        (, uint128 shares, uint128 morphoCollateral) = MORPHO.position(marketId, borrower);
        assertEq(shares, 0, "Morpho debt cleared");
        assertEq(morphoCollateral, 0, "Morpho collateral cleared");
        assertEq(COMET.collateralBalanceOf(borrower, WSTETH), COLLATERAL, "collateral on Comet");
        assertApproxEqAbs(COMET.borrowBalanceOf(borrower), morphoDebt, 1, "same debt on Comet");
        assertTrue(COMET.isBorrowCollateralized(borrower));
        _assertMoverEmpty();
        assertEq(IERC20(USDC).balanceOf(borrower), LOAN, "borrower wallet untouched");
    }

    function test_roundTrip_cometBackToMorpho() public {
        mover.morphoToComet(mp, borrower);
        skip(1 days);
        uint256 cometDebt = COMET.borrowBalanceOf(borrower);

        (uint256 debt, uint256 collateral) = mover.cometToMorpho(mp, borrower);

        assertEq(debt, cometDebt);
        assertEq(collateral, COLLATERAL);
        assertEq(COMET.borrowBalanceOf(borrower), 0, "Comet debt cleared");
        assertEq(COMET.collateralBalanceOf(borrower, WSTETH), 0, "Comet collateral cleared");
        (,, uint128 morphoCollateral) = MORPHO.position(marketId, borrower);
        assertEq(morphoCollateral, COLLATERAL, "collateral back on Morpho");
        assertApproxEqAbs(_morphoDebt(), cometDebt, 1, "same debt back on Morpho");
        _assertMoverEmpty();
    }

    function test_refusesWithoutMorphoAuthorization() public {
        vm.prank(borrower);
        MORPHO.setAuthorization(address(mover), false);
        vm.expectRevert(bytes("unauthorized"));
        mover.morphoToComet(mp, borrower);
    }

    function test_refusesWithoutCometAllowance() public {
        vm.prank(borrower);
        COMET.allow(address(mover), false);
        vm.expectRevert(COMET_UNAUTHORIZED);
        mover.morphoToComet(mp, borrower);
    }

    function test_returnLegRefusesWithoutAuthorization() public {
        mover.morphoToComet(mp, borrower);
        vm.prank(borrower);
        COMET.allow(address(mover), false);
        vm.expectRevert(COMET_UNAUTHORIZED);
        mover.cometToMorpho(mp, borrower);

        vm.startPrank(borrower);
        COMET.allow(address(mover), true);
        MORPHO.setAuthorization(address(mover), false);
        vm.stopPrank();
        vm.expectRevert(bytes("unauthorized"));
        mover.cometToMorpho(mp, borrower);
    }

    function test_refusesUnlistedMarket() public {
        MarketParams memory other = mp;
        other.oracle = address(0xBAD);
        bytes32 otherId = keccak256(abi.encode(other));
        vm.expectRevert(abi.encodeWithSelector(Mover.MarketNotListed.selector, otherId));
        mover.morphoToComet(other, borrower);
        vm.expectRevert(abi.encodeWithSelector(Mover.MarketNotListed.selector, otherId));
        mover.cometToMorpho(other, borrower);
    }

    function test_constructorRejectsNonUsdcMarket() public {
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = mp;
        listed[0].loanToken = WSTETH;
        vm.expectRevert(Mover.InvalidConfig.selector);
        new MoverHarness(address(MORPHO), address(COMET), USDC, listed);
    }

    function test_constructorRejectsCollateralCometDoesNotTake() public {
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = mp;
        listed[0].collateralToken = address(0xdead);
        vm.expectRevert(Mover.InvalidConfig.selector);
        new MoverHarness(address(MORPHO), address(COMET), USDC, listed);

        // tBTC is listed on Base Comet with a zero supply cap and borrow factor.
        listed[0].collateralToken = 0x236aa50979D5f3De3Bd1Eeb40E81137F22ab794b;
        vm.expectRevert(Mover.InvalidConfig.selector);
        new MoverHarness(address(MORPHO), address(COMET), USDC, listed);
    }

    function test_constructorRejectsEmptyListAndWrongBase() public {
        vm.expectRevert(Mover.InvalidConfig.selector);
        new MoverHarness(address(MORPHO), address(COMET), USDC, new MarketParams[](0));

        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = mp;
        vm.expectRevert(Mover.InvalidConfig.selector);
        new MoverHarness(address(MORPHO), address(COMET), WSTETH, listed);

        listed[0].loanToken = WSTETH;
        vm.expectRevert(Mover.InvalidConfig.selector);
        new MoverHarness(address(MORPHO), address(COMET), WSTETH, listed);
    }

    function test_rejectsUnsolicitedFlashCallback() public {
        vm.expectRevert(Mover.NotMorpho.selector);
        mover.onMorphoFlashLoan(LOAN, abi.encode(mp, borrower, uint256(1), COLLATERAL));

        vm.prank(address(MORPHO));
        vm.expectRevert(Mover.UnexpectedFlashLoan.selector);
        mover.onMorphoFlashLoan(LOAN, abi.encode(mp, borrower, uint256(1), COLLATERAL));
    }

    function test_flashCallbackIsClosedAfterAMove() public {
        mover.morphoToComet(mp, borrower);
        vm.prank(address(MORPHO));
        vm.expectRevert(Mover.UnexpectedFlashLoan.selector);
        mover.onMorphoFlashLoan(LOAN, abi.encode(mp, borrower, uint256(0), COLLATERAL));

        skip(1 days);
        mover.cometToMorpho(mp, borrower);
        vm.prank(address(MORPHO));
        vm.expectRevert(Mover.UnexpectedFlashLoan.selector);
        mover.onMorphoFlashLoan(LOAN, abi.encode(mp, borrower, uint256(0), COLLATERAL));
    }

    function test_morphoLtvEdges() public {
        assertEq(mover.morphoLtv(marketId, makeAddr("nobody")), 0, "no debt reads zero");
        assertGt(mover.morphoLtv(marketId, borrower), 0.4e18);
        assertLt(mover.morphoLtv(marketId, borrower), 0.6e18);
    }

    function test_refusesWhenNothingToMove() public {
        address stranger = makeAddr("stranger");
        vm.expectRevert(Mover.NoDebt.selector);
        mover.morphoToComet(mp, stranger);
        vm.expectRevert(Mover.NoDebt.selector);
        mover.cometToMorpho(mp, stranger);
    }

    function test_returnLegRefusesWithoutCollateral() public {
        mover.morphoToComet(mp, borrower);
        MarketParams memory cbEth = MarketParams({
            loanToken: USDC,
            collateralToken: 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22,
            oracle: 0x97FF9CbD7E77348b2B8FfBB883bF29452aD18295,
            irm: 0x46415998764C29aB2a25CbeA6254146D50D22687,
            lltv: 0.77e18
        });
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = cbEth;
        MoverHarness cbMover = new MoverHarness(address(MORPHO), address(COMET), USDC, listed);
        vm.expectRevert(Mover.NoCollateral.selector);
        cbMover.cometToMorpho(cbEth, borrower);
    }

    function _morphoDebt() internal view returns (uint256) {
        (, uint128 shares,) = MORPHO.position(marketId, borrower);
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = MORPHO.market(marketId);
        return (uint256(shares) * (totalBorrowAssets + 1) + (totalBorrowShares + 1e6) - 1) / (totalBorrowShares + 1e6);
    }

    function _assertMoverEmpty() internal view {
        assertEq(IERC20(USDC).balanceOf(address(mover)), 0, "no USDC left in mover");
        assertEq(IERC20(WSTETH).balanceOf(address(mover)), 0, "no wstETH left in mover");
    }
}
