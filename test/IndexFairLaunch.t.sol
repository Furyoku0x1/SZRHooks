// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test, console2 } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { DaoTreasuryHook } from "../src/DaoTreasuryHook.sol";
import { IndexFairLaunch } from "../src/IndexFairLaunch.sol";
import { IIndexHook } from "../src/interfaces/IIndexHook.sol";
import { IIndexPoolFactory } from "../src/interfaces/IIndexPool.sol";
import { IPostLaunchInitializer } from "../src/interfaces/IPostLaunchInitializer.sol";
import { IndexPool } from "./szr/IndexPool.sol";
import { IndexPoolFactory } from "./szr/IndexPoolFactory.sol";
import { MockLiquidity, MockToken } from "./DaoTreasuryHook.t.sol";

contract MockCustomPostHook is IIndexHook, IPostLaunchInitializer {
    address public graduatedPool;
    uint256 public graduatedShares;
    bytes public receivedData;

    function beforeSwap(address, address, address) external pure override { }
    function afterSwap(address, address, address, uint256, uint256) external pure override { }

    function onLaunchGraduated(address indexPool, uint256 lpShares, bytes calldata initData)
        external
        override
    {
        graduatedPool = indexPool;
        graduatedShares = lpShares;
        receivedData = initData;
    }
}

contract IndexFairLaunchTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant SWAP_FEE = 3e15; // 0.30%
    uint32 internal constant HOOK_GAS = 600_000;
    uint32 internal constant TWAP_WINDOW = 1 hours;
    address internal constant BURN = 0x000000000000000000000000000000000000dEaD;

    MockLiquidity internal liquidity;
    IndexPoolFactory internal factory;
    DaoTreasuryHook internal daoHook;
    IndexFairLaunch internal launcher;

    MockToken internal newTok;
    MockToken internal weth;
    MockToken internal usdc;
    MockToken internal wbtc;

    address internal protocol = makeAddr("protocol");
    address internal creator = makeAddr("creator");
    address internal daoManager = makeAddr("daoManager");
    address internal treasury = makeAddr("treasury");
    address internal launchpad = makeAddr("launchpad");
    address internal launchpadVault = makeAddr("launchpadVault");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal charlie = makeAddr("charlie");

    function setUp() public {
        vm.warp(1_700_000_000);
        liquidity = new MockLiquidity(address(this));
        factory = new IndexPoolFactory(liquidity, protocol);
        daoHook = new DaoTreasuryHook(IIndexPoolFactory(address(factory)));
        factory.setHookApproved(address(daoHook), HOOK_GAS);
        launcher = new IndexFairLaunch(IIndexPoolFactory(address(factory)));

        newTok = new MockToken("Fair Token", "NEW", 18);
        usdc = new MockToken("USD Coin", "USDC", 6);
        wbtc = new MockToken("Wrapped BTC", "WBTC", 8);
        weth = new MockToken("Wrapped ETH", "WETH", 18);

        _fundBuyer(alice);
        _fundBuyer(bob);
        _fundBuyer(charlie);
    }

    function _fundBuyer(address who) internal {
        weth.mint(who, 500e18);
        usdc.mint(who, 1_000_000e6);
        wbtc.mint(who, 20e8);
        vm.startPrank(who);
        weth.approve(address(launcher), type(uint256).max);
        usdc.approve(address(launcher), type(uint256).max);
        wbtc.approve(address(launcher), type(uint256).max);
        vm.stopPrank();
    }

    function _sortedBasket(uint128 wethTarget, uint128 usdcTarget, uint128 wbtcTarget)
        internal
        view
        returns (address[] memory tokens, uint256[] memory weights, uint128[] memory targets)
    {
        address[4] memory rawT = [address(newTok), address(usdc), address(wbtc), address(weth)];
        uint256[4] memory rawW = [uint256(40e16), 20e16, 20e16, 20e16];
        uint128[4] memory rawQ = [uint128(0), usdcTarget, wbtcTarget, wethTarget];

        for (uint256 i = 1; i < 4; i++) {
            address kt = rawT[i];
            uint256 kw = rawW[i];
            uint128 kq = rawQ[i];
            uint256 j = i;
            while (j > 0 && rawT[j - 1] > kt) {
                rawT[j] = rawT[j - 1];
                rawW[j] = rawW[j - 1];
                rawQ[j] = rawQ[j - 1];
                j--;
            }
            rawT[j] = kt;
            rawW[j] = kw;
            rawQ[j] = kq;
        }

        tokens = new address[](4);
        weights = new uint256[](4);
        targets = new uint128[](4);
        for (uint256 i; i < 4; i++) {
            tokens[i] = rawT[i];
            weights[i] = rawW[i];
            targets[i] = rawQ[i];
        }
    }

    function _defaultDaoPost(address[] memory tokens)
        internal
        view
        returns (IndexFairLaunch.DaoPostConfig memory d)
    {
        uint128[] memory maxSwap = new uint128[](tokens.length);
        uint128[] memory maxDay = new uint128[](tokens.length);
        for (uint256 i; i < tokens.length; i++) {
            if (tokens[i] == address(weth)) {
                maxSwap[i] = 50e18;
                maxDay[i] = 200e18;
            } else if (tokens[i] == address(usdc)) {
                maxSwap[i] = 100_000e6;
                maxDay[i] = 400_000e6;
            } else if (tokens[i] == address(wbtc)) {
                maxSwap[i] = 2e8;
                maxDay[i] = 8e8;
            }
        }
        d = IndexFairLaunch.DaoPostConfig({
            daoManager: daoManager,
            recipient: BURN,
            mode: DaoTreasuryHook.Mode.BURN_OR_RETIRE,
            absorptionBps: 8000,
            maxPremiumBps: 10_000,
            rewardSplitBps: 0,
            twapWindow: TWAP_WINDOW,
            stakeLpInHook: true,
            autoHarvest: true,
            minHarvestBps: 5,
            maxPerSwap: maxSwap,
            maxPerDay: maxDay
        });
    }

    function _baseLaunchParams(
        address[] memory tokens,
        uint256[] memory weights,
        uint128[] memory targets
    ) internal view returns (IndexFairLaunch.LaunchParams memory p) {
        p = IndexFairLaunch.LaunchParams({
            poolName: "Fair DAO Index",
            poolSymbol: "FDAO",
            tokens: tokens,
            weights: weights,
            quoteTargets: targets,
            poolSwapFee: SWAP_FEE,
            newToken: address(newTok),
            postHook: address(daoHook),
            hookGas: 0,
            postHookMode: IndexFairLaunch.PostHookMode.DAO_TREASURY,
            deadline: uint64(vm.getBlockTimestamp() + 7 days),
            lpUnlockTime: launcher.PERMANENT_LOCK(),
            lpRecipient: daoManager,
            treasuryRecipient: treasury,
            launchpadRecipient: address(0),
            lpQuoteBps: 10_000,
            bufferQuoteBps: 0,
            treasuryQuoteBps: 0,
            minGraduationBps: 0,
            burnUnsold: true,
            feeDecayDuration: 0,
            startFeeBps: 100, // 1% buy fee
            baseFeeBps: 100,
            sellFeeBps: 0,
            maxImbalanceFeeBps: 0,
            launchpadFeeBps: 0,
            walletCapDuration: 0,
            maxBuyPerWallet: 0,
            saleAllocation: 600_000e18,
            initialShares: 1_000_000e18,
            customInitData: ""
        });
    }

    function _spotNewIn(IndexPool pool, address other) internal view returns (uint256) {
        DaoTreasuryHook.PoolConfig memory cfg = daoHook.configOf(address(pool));
        DaoTreasuryHook.TokenInfo memory info = daoHook.tokenInfoOf(address(pool), other);
        uint256[] memory bals = pool.balances();
        uint256 balNewWad = bals[cfg.daoIndex] * cfg.daoScale;
        uint256 balOtherWad = bals[info.index] * info.scale;
        return balOtherWad.fullMulDiv(cfg.daoWeight, info.weight).fullMulDiv(WAD, balNewWad);
    }

    // -------------------------------------------------------------------------
    // Core End-to-End Tests
    // -------------------------------------------------------------------------

    function testZeroCapitalFourTokenFairLaunchAutoGraduatesIntoDaoTreasuryHookWithZeroPriceJump()
        public
    {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        IndexFairLaunch.DaoPostConfig memory daoCfg = _defaultDaoPost(tokens);

        // Team mints ONLY NEW tokens (800,000 NEW) -- ZERO WETH, ZERO USDC, ZERO WBTC!
        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, daoCfg);
        vm.stopPrank();

        IndexFairLaunch.LaunchConfig memory lc = launcher.launchOf(id);
        assertEq(lc.lpReserve, 400_000e18, "exact zero-jump LP reserve");
        assertEq(newTok.balanceOf(creator), 0, "creator deposited exact 800k NEW, $0 quote");
        assertFalse(IndexPool(lc.indexPool).started(), "IndexPool unstarted during Phase 1");

        // Buyers fill all 3 quote currencies (WETH, USDC, WBTC) with 1% buy fee.
        // Overshooting maxQuoteIn auto-clamps cleanly to exact remaining cap!
        vm.prank(alice);
        (uint256 wethGross, uint256 aliceNew) =
            launcher.buy(id, address(weth), 150e18, 1, alice, vm.getBlockTimestamp());
        assertGt(wethGross, 100e18);
        assertLt(wethGross, 102e18, "clamped cleanly to 100 WETH net + 1% fee");

        vm.prank(bob);
        (, uint256 bobNew) =
            launcher.buy(id, address(usdc), 250_000e6, 1, bob, vm.getBlockTimestamp());

        // Final buy on WBTC auto-graduates the pool + activates DaoTreasuryHook atomically!
        uint256 gasBefore = gasleft();
        vm.prank(charlie);
        (, uint256 charlieNew) =
            launcher.buy(id, address(wbtc), 5e8, 1, charlie, vm.getBlockTimestamp());
        console2.log(
            "Final closing buy + atomic IndexPool.start + DaoTreasuryHook init gas:",
            gasBefore - gasleft()
        );

        IndexPool pool = IndexPool(lc.indexPool);
        assertTrue(pool.started(), "IndexPool started atomically");
        assertEq(
            uint256(launcher.launchOf(id).state), uint256(IndexFairLaunch.LaunchState.GRADUATED)
        );

        // 1) Zero-price-jump verification ($2.00 / NEW across ALL 3 quote assets!):
        //    WETH @ $2,000 -> 0.001 WETH (1e15 WAD)
        //    USDC @ $1     -> 2.0 USDC   (2e18 WAD)
        //    WBTC @ $50k   -> 0.00004 WBTC (4e13 WAD)
        assertApproxEqRel(_spotNewIn(pool, address(weth)), 5e14, 0.0001e18, "0% jump vs WETH");
        assertApproxEqRel(_spotNewIn(pool, address(usdc)), 1e18, 0.0001e18, "0% jump vs USDC");
        assertApproxEqRel(_spotNewIn(pool, address(wbtc)), 2e13, 0.0001e18, "0% jump vs WBTC");

        // 2) DaoTreasuryHook is live: permanently locked POL + pre-funded buffers from buy fees!
        DaoTreasuryHook.StakeState memory st = daoHook.stakeStateOf(address(pool));
        assertEq(st.stakedShares, 1_000_000e18 - 1e6, "all minted IDX shares staked in hook");
        assertEq(st.unlockTime, daoHook.PERMANENT_LOCK(), "POL permanently locked from block 0");
        assertTrue(st.autoHarvest, "LP-fee auto-harvest active");
        assertGt(daoHook.tokenInfoOf(address(pool), address(weth)).held, 0, "day-0 WETH buffer");
        assertGt(daoHook.tokenInfoOf(address(pool), address(usdc)).held, 0, "day-0 USDC buffer");
        assertGt(daoHook.tokenInfoOf(address(pool), address(wbtc)).held, 0, "day-0 WBTC buffer");
        assertGt(weth.balanceOf(protocol), 0, "protocol received 15% launch fee cut");

        // Manager accepts two-step nomination on DaoTreasuryHook, cannot unstake permanently locked LP.
        vm.startPrank(daoManager);
        daoHook.acceptManager(address(pool));
        assertEq(daoHook.configOf(address(pool)).manager, daoManager);
        vm.expectRevert(DaoTreasuryHook.SharesLocked.selector);
        daoHook.unstakeShares(address(pool), daoManager, 1);
        vm.stopPrank();

        // 3) Buyers claim 100% of escrowed NEW tokens!
        vm.prank(alice);
        assertEq(launcher.claim(id), aliceNew);
        vm.prank(bob);
        assertEq(launcher.claim(id), bobNew);
        vm.prank(charlie);
        assertEq(launcher.claim(id), charlieNew);
        // Each buy rounds down on its own; the dust is disposed of with the unused tokens.
        assertApproxEqAbs(
            aliceNew + bobNew + charlieNew, 600_000e18, 1e6, "saleAllocation distributed"
        );
        assertEq(newTok.balanceOf(address(launcher)), 0, "no NEW left in the launcher");
        assertEq(newTok.balanceOf(address(launcher)), 0, "zero NEW stranded in launcher");

        // 4) Live trading: after TWAP warmup, Alice dumps NEW -> WETH and DaoTreasuryHook
        //    automatically buys back NEW using the launch-fee WETH buffer and burns it!
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);
        uint256 wethBufBefore = daoHook.tokenInfoOf(address(pool), address(weth)).held;
        vm.startPrank(alice);
        newTok.approve(address(pool), 20_000e18);
        pool.swap(
            address(newTok), address(weth), 20_000e18, true, 0, alice, vm.getBlockTimestamp()
        );
        vm.stopPrank();

        assertLt(
            daoHook.tokenInfoOf(address(pool), address(weth)).held,
            wethBufBefore,
            "launch-fee buffer absorbed first live dip"
        );
        assertGt(newTok.balanceOf(BURN), 0, "bought-back NEW burned");
    }

    function testConfigurableLiquiditySplitLpBufferAndTreasuryWithZeroPriceJump() public {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        // Custom capital split: 75% LP, 15% DaoTreasuryHook buffer, 10% protocol runway!
        params.lpQuoteBps = 7500;
        params.bufferQuoteBps = 1500;
        params.treasuryQuoteBps = 1000;
        params.startFeeBps = 0;
        params.baseFeeBps = 0;

        IndexFairLaunch.DaoPostConfig memory daoCfg = _defaultDaoPost(tokens);

        // 75% of 200k = 150k lpReserve -> 750k total NEW!
        newTok.mint(creator, 900_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 900_000e18);
        uint256 id = launcher.createLaunch(params, daoCfg);
        vm.stopPrank();

        assertEq(
            launcher.launchOf(id).lpReserve, 300_000e18, "75% LP reserve matches zero-jump math"
        );

        vm.prank(alice);
        launcher.buy(id, address(weth), 100e18, 1, alice, vm.getBlockTimestamp());
        vm.prank(bob);
        launcher.buy(id, address(usdc), 200_000e6, 1, bob, vm.getBlockTimestamp());
        vm.prank(charlie);
        launcher.buy(id, address(wbtc), 4e8, 1, charlie, vm.getBlockTimestamp());

        IndexPool pool = IndexPool(launcher.launchOf(id).indexPool);
        // Opening price STILL exact $2.00 / NEW even with 75/15/10 split!
        assertApproxEqRel(_spotNewIn(pool, address(weth)), 5e14, 0.0001e18);
        assertApproxEqRel(_spotNewIn(pool, address(usdc)), 1e18, 0.0001e18);
        assertApproxEqRel(_spotNewIn(pool, address(wbtc)), 2e13, 0.0001e18);

        // Exact 15% buffer + 10% treasury split!
        assertEq(daoHook.tokenInfoOf(address(pool), address(weth)).held, 15e18);
        assertEq(daoHook.tokenInfoOf(address(pool), address(usdc)).held, 30_000e6);
        assertEq(daoHook.tokenInfoOf(address(pool), address(wbtc)).held, 0.6e8);
        assertEq(weth.balanceOf(treasury), 10e18);
        assertEq(usdc.balanceOf(treasury), 20_000e6);
        assertEq(wbtc.balanceOf(treasury), 0.4e8);
    }

    function testSoftCapGraduationAtDeadlineBurnsUnsoldNewAndMatchesLiveCurvePrice() public {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        params.minGraduationBps = 5000; // 50% soft cap
        params.startFeeBps = 0;
        params.baseFeeBps = 0;
        params.burnUnsold = true;

        IndexFairLaunch.DaoPostConfig memory daoCfg = _defaultDaoPost(tokens);

        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, daoCfg);
        vm.stopPrank();

        // Fill WETH to 70%, USDC to 60%, WBTC to 55% (f_min = 55% >= 50% soft cap).
        vm.prank(alice);
        launcher.buy(id, address(weth), 70e18, 1, alice, vm.getBlockTimestamp());
        vm.prank(bob);
        launcher.buy(id, address(usdc), 120_000e6, 1, bob, vm.getBlockTimestamp());
        vm.prank(charlie);
        launcher.buy(id, address(wbtc), 2.2e8, 1, charlie, vm.getBlockTimestamp());

        // Cannot graduate before deadline when < 100%.
        vm.expectRevert(IndexFairLaunch.SoftCapNotMet.selector);
        launcher.graduate(id);

        uint256 closingCurveSpot = launcher.salePriceWad(id);

        // Warp past deadline: expire() must revert SoftCapMet(); graduate() succeeds!
        vm.warp(launcher.launchOf(id).deadline + 1);
        vm.expectRevert(IndexFairLaunch.SoftCapMet.selector);
        launcher.expire(id);

        launcher.graduate(id);

        IndexPool pool = IndexPool(launcher.launchOf(id).indexPool);
        assertTrue(pool.started());

        // Pool spot price in USDC matches closing curve price:
        // closingCurveSpot is normalized quote ($600k = 1 WAD) per raw NEW, so in USD =
        // closingCurveSpot * 600_000!
        uint256 expectedUsdcPriceWad = closingCurveSpot * 600_000;
        assertApproxEqRel(
            _spotNewIn(pool, address(usdc)),
            expectedUsdcPriceWad,
            0.001e18,
            "soft-cap graduation preserves exact live curve spot price"
        );

        // Surplus above 55% f_min (15 WETH + 10k USDC) is not routed to the buyback buffers...
        assertEq(daoHook.tokenInfoOf(address(pool), address(weth)).held, 0);
        assertEq(daoHook.tokenInfoOf(address(pool), address(usdc)).held, 0);
        assertEq(daoHook.tokenInfoOf(address(pool), address(wbtc)).held, 0);
        // ...it goes back to the buyers who paid it, when they claim.
        uint256 aliceWeth = weth.balanceOf(alice);
        uint256 bobUsdc = usdc.balanceOf(bob);
        vm.prank(alice);
        launcher.claim(id);
        vm.prank(bob);
        launcher.claim(id);
        assertEq(weth.balanceOf(alice) - aliceWeth, 15e18, "unmatched WETH paid back");
        assertEq(usdc.balanceOf(bob) - bobUsdc, 10_000e6, "unmatched USDC paid back");

        // Unsold NEW burned to DEAD!
        assertGt(newTok.balanceOf(BURN), 0, "unsold NEW burned on soft-cap graduation");
    }

    function testExpiryReturnsExactOneToOneRefundsInOriginalQuoteCurrencies() public {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        params.minGraduationBps = 5000; // 50% soft cap
        params.startFeeBps = 100; // 1% buy fee
        params.baseFeeBps = 100;

        IndexFairLaunch.DaoPostConfig memory daoCfg = _defaultDaoPost(tokens);

        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, daoCfg);
        vm.stopPrank();

        // Alice buys with 30 WETH + 40k USDC; Bob buys with 0.4 WBTC (10% < 50% soft cap).
        vm.startPrank(alice);
        launcher.buy(id, address(weth), 30e18, 1, alice, vm.getBlockTimestamp());
        launcher.buy(id, address(usdc), 40_000e6, 1, alice, vm.getBlockTimestamp());
        vm.stopPrank();

        vm.prank(bob);
        launcher.buy(id, address(wbtc), 0.4e8, 1, bob, vm.getBlockTimestamp());

        uint256 aliceNetWeth = launcher.contributed(id, alice, address(weth));
        uint256 aliceNetUsdc = launcher.contributed(id, alice, address(usdc));
        uint256 bobNetWbtc = launcher.contributed(id, bob, address(wbtc));
        assertEq(aliceNetWeth, 29.7e18);
        assertEq(aliceNetUsdc, 39_600e6);
        assertEq(bobNetWbtc, 0.396e8);

        // Warp past deadline -> expire!
        vm.warp(launcher.launchOf(id).deadline + 1);
        vm.expectRevert(IndexFairLaunch.SoftCapNotMet.selector);
        launcher.graduate(id);

        launcher.expire(id);
        vm.prank(creator);
        launcher.reclaim(id, creator);

        // Creator reclaimed 100% of NEW; buy fees settled to protocol (15%) + treasury (85%).
        assertEq(newTok.balanceOf(creator), 1_000_000e18, "creator reclaimed 100% of NEW");
        assertGt(weth.balanceOf(protocol), 0);
        assertGt(weth.balanceOf(treasury), 0);

        // Buyers get 100% exact 1:1 refunds in their original currencies!
        uint256 aliceWethBefore = weth.balanceOf(alice);
        uint256 aliceUsdcBefore = usdc.balanceOf(alice);
        vm.prank(alice);
        launcher.refund(id);
        assertEq(weth.balanceOf(alice) - aliceWethBefore, aliceNetWeth, "exact WETH refund");
        assertEq(usdc.balanceOf(alice) - aliceUsdcBefore, aliceNetUsdc, "exact USDC refund");

        uint256 bobWbtcBefore = wbtc.balanceOf(bob);
        vm.prank(bob);
        launcher.refund(id);
        assertEq(wbtc.balanceOf(bob) - bobWbtcBefore, bobNetWbtc, "exact WBTC refund");

        // Double refund fails; zero funds left in launcher!
        vm.prank(alice);
        vm.expectRevert(IndexFairLaunch.NothingToClaim.selector);
        launcher.refund(id);
        assertEq(weth.balanceOf(address(launcher)), 0);
        assertEq(usdc.balanceOf(address(launcher)), 0);
        assertEq(wbtc.balanceOf(address(launcher)), 0);
        assertEq(newTok.balanceOf(address(launcher)), 0);
    }

    function testAntiSnipeFeeDecayImbalanceSteeringAndWalletCap() public {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        params.startFeeBps = 2000; // 20% sniper fee at t=0
        params.baseFeeBps = 50; // decays to 0.50%
        params.feeDecayDuration = 10 minutes;
        params.maxImbalanceFeeBps = 300; // up to +3% weight-steering surcharge
        params.maxBuyPerWallet = 50_000e18;
        params.walletCapDuration = 5 minutes;

        IndexFairLaunch.DaoPostConfig memory daoCfg = _defaultDaoPost(tokens);

        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, daoCfg);
        vm.stopPrank();

        // t=0: fee is 2000 bps; wallet cap enforced.
        assertEq(launcher.currentBuyFeeBps(id, address(weth)), 2000);
        vm.prank(alice);
        vm.expectRevert(IndexFairLaunch.WalletCapExceeded.selector);
        launcher.buy(id, address(weth), 50e18, 1, alice, vm.getBlockTimestamp());

        // Smaller buy under wallet cap succeeds.
        vm.prank(alice);
        launcher.buy(id, address(weth), 10e18, 1, alice, vm.getBlockTimestamp());

        // At t=5 min: fee decayed halfway (1025 bps) + wallet cap lifted!
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        assertEq(
            launcher.currentBuyFeeBps(id, address(wbtc)), 1025, "lagging WBTC has 0 imbalance"
        );
        assertGt(
            launcher.currentBuyFeeBps(id, address(weth)),
            1025,
            "over-filled WETH carries imbalance steering surcharge"
        );

        // At t=10 min: sniper decay finished (50 bps on lagging WBTC), wallet cap lifted.
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        assertEq(launcher.currentBuyFeeBps(id, address(wbtc)), 50);
        vm.prank(alice);
        launcher.buy(id, address(wbtc), 2e8, 1, alice, vm.getBlockTimestamp());
    }

    function testCustomPostHookCallbackAndTimeLockedStandaloneLp() public {
        MockCustomPostHook customHook = new MockCustomPostHook();
        factory.setHookApproved(address(customHook), 200_000);

        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        params.postHook = address(customHook);
        params.postHookMode = IndexFairLaunch.PostHookMode.CUSTOM_CALLBACK;
        uint64 unlockAt = uint64(vm.getBlockTimestamp() + 30 days);
        params.lpUnlockTime = unlockAt;
        params.customInitData = abi.encode(uint256(42));

        IndexFairLaunch.DaoPostConfig memory emptyDao;

        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, emptyDao);
        vm.stopPrank();

        vm.prank(alice);
        launcher.buy(id, address(weth), 110e18, 1, alice, vm.getBlockTimestamp());
        vm.prank(bob);
        launcher.buy(id, address(usdc), 210_000e6, 1, bob, vm.getBlockTimestamp());
        vm.prank(charlie);
        launcher.buy(id, address(wbtc), 4.5e8, 1, charlie, vm.getBlockTimestamp());

        address pool = launcher.launchOf(id).indexPool;
        assertEq(customHook.graduatedPool(), pool, "custom post-hook callback fired");
        assertEq(customHook.graduatedShares(), 1_000_000e18 - 1e6);
        assertEq(abi.decode(customHook.receivedData(), (uint256)), 42);

        // Locked LP cannot be withdrawn before unlockAt, nor by non-recipient.
        vm.prank(daoManager);
        vm.expectRevert(IndexFairLaunch.LpLocked.selector);
        launcher.withdrawUnlockedLp(id, daoManager, 1000e18);

        vm.warp(unlockAt);
        vm.prank(alice);
        vm.expectRevert(IndexFairLaunch.NotRecipient.selector);
        launcher.withdrawUnlockedLp(id, alice, 1000e18);

        uint256 locked = launcher.lockedLp(id);
        vm.prank(daoManager);
        launcher.withdrawUnlockedLp(id, daoManager, locked);
        assertEq(ERC20(pool).balanceOf(daoManager), locked);
        assertEq(launcher.lockedLp(id), 0);
    }

    function testLaunchpadAdditiveFeeValidationActiveClaimAndZeroProtocolCut() public {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        IndexFairLaunch.DaoPostConfig memory daoCfg = _defaultDaoPost(tokens);

        // Validation: fee > 5% reverts; non-zero fee with zero recipient reverts; self recipient reverts.
        params.launchpadFeeBps = 501;
        params.launchpadRecipient = launchpad;
        vm.prank(creator);
        vm.expectRevert(IndexFairLaunch.InvalidConfig.selector);
        launcher.createLaunch(params, daoCfg);

        params.launchpadFeeBps = 150;
        params.launchpadRecipient = address(0);
        vm.prank(creator);
        vm.expectRevert(IndexFairLaunch.ZeroAddress.selector);
        launcher.createLaunch(params, daoCfg);

        params.launchpadRecipient = address(launcher);
        vm.prank(creator);
        vm.expectRevert(IndexFairLaunch.ZeroAddress.selector);
        launcher.createLaunch(params, daoCfg);

        // Valid config: 1% launch fee + 1.5% additive launchpad fee = 2.5% total buy fee.
        params.launchpadRecipient = launchpad;
        params.launchpadFeeBps = 150;
        params.startFeeBps = 100;
        params.baseFeeBps = 100;

        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, daoCfg);
        vm.stopPrank();

        assertEq(
            launcher.currentBuyFeeBps(id, address(weth)), 250, "1% launch + 1.5% launchpad"
        );

        // Partial buy on WETH: 40 WETH gross -> 39 WETH net, 0.4 WETH launch fee, 0.6 WETH launchpad fee.
        vm.prank(alice);
        launcher.buy(id, address(weth), 40e18, 1, alice, vm.getBlockTimestamp());
        assertEq(launcher.contributed(id, alice, address(weth)), 39e18);

        // Unauthorized caller cannot claim launchpad fees.
        vm.prank(alice);
        vm.expectRevert(IndexFairLaunch.NotLaunchpad.selector);
        launcher.claimLaunchpadFees(id, alice);

        // Launchpad can pull-claim mid-launch (while ACTIVE) to any destination `to`!
        vm.prank(launchpad);
        launcher.claimLaunchpadFees(id, launchpadVault);
        assertEq(weth.balanceOf(launchpadVault), 0.6e18, "exact 1.5% launchpad fee, 0% SZR cut");

        // Double claim reverts NothingToClaim.
        vm.prank(launchpad);
        vm.expectRevert(IndexFairLaunch.NothingToClaim.selector);
        launcher.claimLaunchpadFees(id, launchpadVault);

        // Finish filling all 3 quote assets -> auto-graduates with 0% price jump!
        vm.prank(alice);
        launcher.buy(id, address(weth), 80e18, 1, alice, vm.getBlockTimestamp());
        vm.prank(bob);
        launcher.buy(id, address(usdc), 220_000e6, 1, bob, vm.getBlockTimestamp());
        vm.prank(charlie);
        launcher.buy(id, address(wbtc), 5e8, 1, charlie, vm.getBlockTimestamp());

        IndexPool pool = IndexPool(launcher.launchOf(id).indexPool);
        assertTrue(pool.started(), "graduated cleanly");
        assertApproxEqRel(_spotNewIn(pool, address(weth)), 5e14, 0.0001e18);
        assertApproxEqRel(_spotNewIn(pool, address(usdc)), 1e18, 0.0001e18);
        assertApproxEqRel(_spotNewIn(pool, address(wbtc)), 2e13, 0.0001e18);

        // Protocol cut is strictly 15% of launch fees (NOT launchpad fees!).
        // Total net WETH = 100e18 at 2.5% total fee -> gross = 100 / 0.975 ~= 102.5641 WETH,
        // launch fee ~= 1.025641 WETH -> 15% protocol cut ~= 0.153846 WETH.
        uint256 wethBuf = daoHook.tokenInfoOf(address(pool), address(weth)).held;
        uint256 wethProto = weth.balanceOf(protocol);
        assertApproxEqRel(wethProto, (wethProto + wethBuf) * 15 / 100, 0.0001e18);

        // Claim remaining launchpad fees post-graduation across all 3 currencies.
        vm.prank(launchpad);
        launcher.claimLaunchpadFees(id, launchpadVault);
        assertApproxEqRel(
            weth.balanceOf(launchpadVault), uint256(100e18) * 150 / 9750, 0.0001e18
        );
        assertApproxEqRel(
            usdc.balanceOf(launchpadVault), uint256(200_000e6) * 150 / 9750, 0.0001e18
        );
        assertApproxEqRel(wbtc.balanceOf(launchpadVault), uint256(4e8) * 150 / 9750, 0.0001e18);

        // Zero quote dust left in launcher after launchpad claims!
        assertEq(weth.balanceOf(address(launcher)), 0);
        assertEq(usdc.balanceOf(address(launcher)), 0);
        assertEq(wbtc.balanceOf(address(launcher)), 0);
    }

    function testLaunchpadOnlyFeeWithZeroLaunchFeeAndExpirySolvency() public {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        params.startFeeBps = 0;
        params.baseFeeBps = 0;
        params.launchpadRecipient = launchpad;
        params.launchpadFeeBps = 200; // 2% launchpad-only fee
        IndexFairLaunch.DaoPostConfig memory daoCfg = _defaultDaoPost(tokens);

        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, daoCfg);
        vm.stopPrank();

        assertEq(launcher.currentBuyFeeBps(id, address(weth)), 200);

        // Alice buys with 50 WETH -> 49 WETH net principal, 1 WETH launchpad fee, 0 launch fee.
        vm.prank(alice);
        launcher.buy(id, address(weth), 50e18, 1, alice, vm.getBlockTimestamp());
        assertEq(launcher.contributed(id, alice, address(weth)), 49e18);

        // Expire: protocol gets 0, alice gets 49 WETH back, launchpad claims exact 1 WETH.
        vm.warp(launcher.launchOf(id).deadline + 1);
        launcher.expire(id);
        assertEq(weth.balanceOf(protocol), 0, "0% protocol cut on launchpad-only fee");
        assertEq(weth.balanceOf(treasury), 0);

        uint256 aliceBefore = weth.balanceOf(alice);
        vm.prank(alice);
        launcher.refund(id);
        assertEq(weth.balanceOf(alice) - aliceBefore, 49e18, "exact 1:1 principal refund");

        vm.prank(launchpad);
        launcher.claimLaunchpadFees(id, launchpadVault);
        assertEq(
            weth.balanceOf(launchpadVault),
            1e18,
            "launchpad claims 100% of its fee after expiry"
        );
        assertEq(weth.balanceOf(address(launcher)), 0, "zero WETH stranded");
    }

    function testFuzzMultiBuyerMultiCurrencyExactSolvencyAndRefunds(
        uint256 aWeth,
        uint256 bUsdc,
        uint256 cWbtc,
        uint16 lpBps,
        uint16 launchpadFeeBps,
        uint256 multWad
    ) public {
        aWeth = bound(aWeth, 1e18, 90e18);
        bUsdc = bound(bUsdc, 1_000e6, 180_000e6);
        cWbtc = bound(cWbtc, 0.05e8, 3.5e8);
        lpBps = uint16(bound(lpBps, 5000, 10_000));
        launchpadFeeBps = uint16(bound(launchpadFeeBps, 0, 500));
        multWad = bound(multWad, 1.25e18, 25e18);

        uint256 id;
        {
            (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
                _sortedBasket(100e18, 200_000e6, 4e8);
            IndexFairLaunch.LaunchParams memory params =
                _baseLaunchParams(tokens, weights, targets);
            params.lpQuoteBps = lpBps;
            params.bufferQuoteBps = 10_000 - lpBps;
            params.treasuryQuoteBps = 0;
            params.launchpadRecipient = launchpadFeeBps == 0 ? address(0) : launchpad;
            params.launchpadFeeBps = launchpadFeeBps;
            params.minGraduationBps = 0; // force expiry path since all 3 buys < 100%

            IndexFairLaunch.DaoPostConfig memory daoCfg = _defaultDaoPost(tokens);

            newTok.mint(creator, 5_000_000e18);
            vm.startPrank(creator);
            newTok.approve(address(launcher), type(uint256).max);
            id = launcher.createLaunch(params, daoCfg);
            vm.stopPrank();
        }

        vm.prank(alice);
        (, uint256 aOut) =
            launcher.buy(id, address(weth), aWeth, 1, alice, vm.getBlockTimestamp());
        vm.prank(bob);
        (, uint256 bOut) =
            launcher.buy(id, address(usdc), bUsdc, 1, bob, vm.getBlockTimestamp());
        vm.prank(charlie);
        (, uint256 cOut) =
            launcher.buy(id, address(wbtc), cWbtc, 1, charlie, vm.getBlockTimestamp());

        IndexFairLaunch.LaunchConfig memory lc = launcher.launchOf(id);
        assertEq(aOut + bOut + cOut, lc.saleAllocation - lc.remainingSale, "exact sold NEW");

        // Expire and verify exact 1:1 refunds + launchpad fee claim leave zero dust in launcher!
        vm.warp(lc.deadline + 1);
        launcher.expire(id);

        vm.prank(alice);
        launcher.refund(id);
        vm.prank(bob);
        launcher.refund(id);
        vm.prank(charlie);
        launcher.refund(id);
        if (launchpadFeeBps != 0) {
            vm.prank(launchpad);
            launcher.claimLaunchpadFees(id, launchpadVault);
        }

        assertEq(weth.balanceOf(address(launcher)), 0, "exact WETH solvency");
        assertEq(usdc.balanceOf(address(launcher)), 0, "exact USDC solvency");
        assertEq(wbtc.balanceOf(address(launcher)), 0, "exact WBTC solvency");
        vm.prank(creator);
        launcher.reclaim(id, creator);
        assertEq(newTok.balanceOf(address(launcher)), 0, "exact NEW solvency");
    }
}
