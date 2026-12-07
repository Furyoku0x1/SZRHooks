// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test, console2 } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { DaoTreasuryHook } from "../src/DaoTreasuryHook.sol";
import { IIndexPoolFactory } from "../src/interfaces/IIndexPool.sol";
import { IndexPool } from "./szr/IndexPool.sol";
import { IndexPoolFactory } from "./szr/IndexPoolFactory.sol";
import { ISzrLiquidity } from "./szr/ISzrLiquidity.sol";

contract MockToken is ERC20 {
    string internal _name;
    string internal _symbol;
    uint8 internal _decimals;
    bool public feeOnTransfer;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) {
        _name = name_;
        _symbol = symbol_;
        _decimals = decimals_;
    }

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setFeeOnTransfer(bool on) external {
        feeOnTransfer = on;
    }

    function transferFrom(address from, address to, uint256 amount)
        public
        override
        returns (bool)
    {
        if (!feeOnTransfer) return super.transferFrom(from, to, amount);
        uint256 fee = amount / 100;
        super.transferFrom(from, address(0xdead), fee);
        return super.transferFrom(from, to, amount - fee);
    }
}

contract MockLiquidity is ISzrLiquidity {
    address public manager;

    constructor(address manager_) {
        manager = manager_;
    }
}

contract DaoTreasuryHookTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant SWAP_FEE = 3e15; // 0.30%
    uint32 internal constant HOOK_GAS = 600_000;
    uint32 internal constant TWAP_WINDOW = 1 hours;
    address internal constant BURN = 0x000000000000000000000000000000000000dEaD;

    MockLiquidity internal liquidity;
    IndexPoolFactory internal factory;
    DaoTreasuryHook internal hook;

    address internal protocol = makeAddr("protocol");
    address internal creator = makeAddr("creator");
    address internal daoManager = makeAddr("daoManager");
    address internal daoTreasury = makeAddr("daoTreasury");
    address internal trader = makeAddr("trader");
    address internal attacker = makeAddr("attacker");

    // 4-token mixed-decimal basket: DAO (18), USDC (6), WBTC (8), WETH (18)
    MockToken internal dao;
    MockToken internal usdc;
    MockToken internal wbtc;
    MockToken internal weth;

    IndexPool internal pool;

    function setUp() public {
        vm.warp(1_700_000_000);
        liquidity = new MockLiquidity(address(this));
        factory = new IndexPoolFactory(liquidity, protocol);
        hook = new DaoTreasuryHook(IIndexPoolFactory(address(factory)));

        // Approve hook on factory with 600k hookGas.
        factory.setHookApproved(address(hook), HOOK_GAS);

        dao = new MockToken("DAO Token", "DAO", 18);
        usdc = new MockToken("USD Coin", "USDC", 6);
        wbtc = new MockToken("Wrapped BTC", "WBTC", 8);
        weth = new MockToken("Wrapped ETH", "WETH", 18);

        (address[] memory tokens, uint256[] memory weights, uint256[] memory startAmounts) =
            _sortedSetup();

        vm.startPrank(creator);
        pool = IndexPool(
            factory.create("DAO Index", "DAOIDX", tokens, weights, SWAP_FEE, address(hook), 0)
        );
        for (uint256 i; i < tokens.length; i++) {
            MockToken(tokens[i]).mint(creator, startAmounts[i]);
            MockToken(tokens[i]).approve(address(pool), startAmounts[i]);
        }
        pool.start(startAmounts, 1_000_000e18, vm.getBlockTimestamp());

        hook.configurePool(
            address(pool),
            DaoTreasuryHook.ConfigParams({
                manager: daoManager,
                daoToken: address(dao),
                recipient: BURN,
                mode: DaoTreasuryHook.Mode.BURN_OR_RETIRE,
                absorptionBps: 8000, // absorb 80% of sell price impact
                maxPremiumBps: 10_000, // never buy above EWMA
                rewardSplitBps: 0,
                twapWindow: TWAP_WINDOW
            })
        );
        vm.stopPrank();

        // Configure per-token budgets as DAO manager.
        vm.startPrank(daoManager);
        hook.setTokenBudget(address(pool), address(weth), 50e18, 200e18);
        hook.setTokenBudget(address(pool), address(usdc), 100_000e6, 400_000e6);
        hook.setTokenBudget(address(pool), address(wbtc), 2e8, 8e8);
        vm.stopPrank();

        // Mint trading balances to trader & attacker.
        _fundTrader(trader);
        _fundTrader(attacker);
    }

    function _sortedSetup()
        internal
        view
        returns (address[] memory tokens, uint256[] memory weights, uint256[] memory amounts)
    {
        // Target initial USD values:
        // DAO:  40% ($400k @ $1)      -> 400_000e18
        // USDC: 20% ($200k @ $1)      -> 200_000e6
        // WBTC: 20% ($200k @ $50,000) -> 4e8
        // WETH: 20% ($200k @ $2,000)  -> 100e18
        address[4] memory rawT = [address(dao), address(usdc), address(wbtc), address(weth)];
        uint256[4] memory rawW = [uint256(40e16), 20e16, 20e16, 20e16];
        uint256[4] memory rawA = [uint256(400_000e18), 200_000e6, 4e8, 100e18];

        // Simple insertion sort by token address (IndexPool requires strictly sorted tokens).
        for (uint256 i = 1; i < 4; i++) {
            address kt = rawT[i];
            uint256 kw = rawW[i];
            uint256 ka = rawA[i];
            uint256 j = i;
            while (j > 0 && rawT[j - 1] > kt) {
                rawT[j] = rawT[j - 1];
                rawW[j] = rawW[j - 1];
                rawA[j] = rawA[j - 1];
                j--;
            }
            rawT[j] = kt;
            rawW[j] = kw;
            rawA[j] = ka;
        }

        tokens = new address[](4);
        weights = new uint256[](4);
        amounts = new uint256[](4);
        for (uint256 i; i < 4; i++) {
            tokens[i] = rawT[i];
            weights[i] = rawW[i];
            amounts[i] = rawA[i];
        }
    }

    function _fundTrader(address who) internal {
        dao.mint(who, 500_000e18);
        usdc.mint(who, 500_000e6);
        wbtc.mint(who, 20e8);
        weth.mint(who, 500e18);
        vm.startPrank(who);
        dao.approve(address(pool), type(uint256).max);
        usdc.approve(address(pool), type(uint256).max);
        wbtc.approve(address(pool), type(uint256).max);
        weth.approve(address(pool), type(uint256).max);
        vm.stopPrank();
    }

    function _fundHook(address targetPool, MockToken token, uint256 amount) internal {
        token.mint(address(this), amount);
        token.approve(address(hook), amount);
        hook.fund(targetPool, address(token), amount);
    }

    function _spotIn(address other) internal view returns (uint256) {
        DaoTreasuryHook.PoolConfig memory cfg = hook.configOf(address(pool));
        DaoTreasuryHook.TokenInfo memory info = hook.tokenInfoOf(address(pool), other);
        uint256[] memory bals = pool.balances();
        uint256 balDaoWad = bals[cfg.daoIndex] * cfg.daoScale;
        uint256 balOtherWad = bals[info.index] * info.scale;
        return balOtherWad.fullMulDiv(cfg.daoWeight, info.weight).fullMulDiv(WAD, balDaoWad);
    }

    // -------------------------------------------------------------------------
    // Core Buyback & Multi-Currency Fallback Tests
    // -------------------------------------------------------------------------

    function testHookCallsFlagsEnabledForBothSides() public view {
        assertEq(
            hook.indexHookCalls(), 0, "DaoTreasuryHook requests both beforeSwap and afterSwap"
        );
        assertTrue(pool.callsBefore(), "IndexPool calls beforeSwap");
        assertTrue(pool.callsAfter(), "IndexPool calls afterSwap");
    }

    function testWarmupBlocksEarlyBuyback() public {
        _fundHook(address(pool), weth, 10e18);

        // Before TWAP_WINDOW has elapsed, no buyback should execute.
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW - 1);
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 20_000e18, true, 0, trader, vm.getBlockTimestamp()
        );

        assertEq(dao.balanceOf(BURN), 0, "no buyback before warmup");
        assertEq(hook.tokenInfoOf(address(pool), address(weth)).held, 10e18);
    }

    function testDirectCurrencyDipBuybackAndBurn() public {
        _fundHook(address(pool), weth, 20e18);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        uint256 preSpot = _spotIn(address(weth));
        uint256 burnBefore = dao.balanceOf(BURN);

        uint256 gasBefore = gasleft();
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 40_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        uint256 gasUsed = gasBefore - gasleft();
        console2.log("Sell DAO->WETH + direct WETH dip buyback gas:", gasUsed);

        uint256 burned = dao.balanceOf(BURN) - burnBefore;
        uint256 postSpot = _spotIn(address(weth));
        uint256 wethLeft = hook.tokenInfoOf(address(pool), address(weth)).held;

        assertGt(burned, 0, "should burn bought DAO");
        assertLt(wethLeft, 20e18, "should spend WETH buffer");
        assertLe(postSpot, preSpot, "buyback must not overshoot pre-swap price");
        assertEq(weth.allowance(address(hook), address(pool)), 0, "no dangling allowance");
    }

    function testCrossCurrencyFallbackWhenTokenOutEmpty() public {
        // Fund ONLY USDC (6 dec) and WBTC (8 dec) -- ZERO WETH!
        // USDC held: 20,000 USDC = 10% of 200k pool USDC balance (deepest relative budget).
        // WBTC held: 0.1 WBTC = 2.5% of 4 WBTC pool balance.
        _fundHook(address(pool), usdc, 20_000e6);
        _fundHook(address(pool), wbtc, 0.1e8);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        uint256 preSpotUsdc = _spotIn(address(usdc));

        // Trader dumps DAO -> WETH! Even though hook holds 0 WETH, DAO dropped vs USDC too.
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 40_000e18, true, 0, trader, vm.getBlockTimestamp()
        );

        uint256 usdcSpent = 20_000e6 - hook.tokenInfoOf(address(pool), address(usdc)).held;
        uint256 wbtcSpent = 0.1e8 - hook.tokenInfoOf(address(pool), address(wbtc)).held;

        assertGt(usdcSpent, 0, "should absorb DAO->WETH sell using USDC buffer");
        assertEq(wbtcSpent, 0, "should pick highest-score token (USDC over WBTC)");
        assertGt(dao.balanceOf(BURN), 0, "should burn bought DAO");
        assertLe(_spotIn(address(usdc)), preSpotUsdc, "never overshoot pre-swap USDC price");
    }

    function testStakeRewardsModeStreamsZeroFeeDaoToStakedLpsProportionally() public {
        address lp1 = makeAddr("lp1");
        address lp2 = makeAddr("lp2");
        vm.startPrank(creator);
        pool.transfer(lp1, 300_000e18);
        pool.transfer(lp2, 100_000e18);
        vm.stopPrank();

        // LP1 stakes 300k (75%), LP2 stakes 100k (25%).
        vm.startPrank(lp1);
        pool.approve(address(hook), 300_000e18);
        hook.stakeLp(address(pool), 300_000e18);
        vm.stopPrank();

        vm.startPrank(lp2);
        pool.approve(address(hook), 100_000e18);
        hook.stakeLp(address(pool), 100_000e18);
        vm.stopPrank();

        vm.prank(daoManager);
        hook.updateConfig(
            address(pool),
            DaoTreasuryHook.Mode.STAKE_REWARDS,
            address(0),
            8000,
            10_000,
            0,
            TWAP_WINDOW
        );
        _fundHook(address(pool), weth, 20e18);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        uint256 owedBefore = pool.owed(address(dao));
        uint256 hookDaoBefore = dao.balanceOf(address(hook));

        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 40_000e18, true, 0, trader, vm.getBlockTimestamp()
        );

        uint256 boughtDao = dao.balanceOf(address(hook)) - hookDaoBefore;
        assertGt(boughtDao, 0, "bought DAO held in hook for LP stakers");
        assertEq(pool.unreleased(address(dao)), 0, "no IndexPool.donate() used");
        assertEq(
            pool.owed(address(dao)),
            owedBefore + (40_000e18 * SWAP_FEE / WAD) * 1500 / 10_000,
            "zero 30% donation cut -- only normal swap fee cut"
        );

        // Anti-JIT check: at t = 0 right after buyback, earned rewards are 0!
        assertEq(hook.earnedRewards(address(pool), lp1), 0, "anti-JIT: 0 instant drop");
        assertEq(hook.earnedRewards(address(pool), lp2), 0, "anti-JIT: 0 instant drop");

        // After full 3-day stream: LP1 gets 75%, LP2 gets 25% of 100% of boughtDao!
        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.prank(lp1);
        uint256 r1 = hook.claimRewards(address(pool), lp1);
        vm.prank(lp2);
        (uint256 exitedShares, uint256 r2) = hook.exitLp(address(pool), lp2);

        assertEq(exitedShares, 100_000e18, "LP2 unstaked 100% of principal shares");
        assertEq(pool.balanceOf(lp2), 100_000e18);
        assertApproxEqRel(r1, boughtDao * 3 / 4, 0.0001e18, "LP1 earned 75% (0% fee)");
        assertApproxEqRel(r2, boughtDao / 4, 0.0001e18, "LP2 earned 25% (0% fee)");
        assertLe(r1 + r2, boughtDao, "strict solvency: never overpays");
    }

    function testAccumulateModeWithRewardSplit() public {
        address lp1 = makeAddr("lp1");
        vm.prank(creator);
        pool.transfer(lp1, 200_000e18);
        vm.startPrank(lp1);
        pool.approve(address(hook), 200_000e18);
        hook.stakeLp(address(pool), 200_000e18);
        vm.stopPrank();

        vm.prank(daoManager);
        hook.updateConfig(
            address(pool),
            DaoTreasuryHook.Mode.ACCUMULATE,
            daoTreasury,
            8000,
            10_000,
            2500, // 25% streamed to LP stakers (0% fee!), 75% to daoTreasury
            TWAP_WINDOW
        );
        _fundHook(address(pool), usdc, 40_000e6);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        vm.prank(trader);
        pool.swap(
            address(dao), address(usdc), 40_000e18, true, 0, trader, vm.getBlockTimestamp()
        );

        uint256 toTreasury = dao.balanceOf(daoTreasury);
        uint256 toStakers = dao.balanceOf(address(hook));
        assertGt(toTreasury, 0, "75% goes to daoTreasury");
        assertGt(toStakers, 0, "25% streams to LP stakers");
        assertApproxEqRel(toStakers, toTreasury / 3, 0.0001e18, "exact 25/75 split with 0% cut");

        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.prank(lp1);
        uint256 claimed = hook.claimRewards(address(pool), lp1);
        assertApproxEqAbs(claimed, toStakers, 10, "LP1 claims full 25% slice");
    }

    // -------------------------------------------------------------------------
    // Budget, Pause, Governance & Deposit/Withdraw Tests
    // -------------------------------------------------------------------------

    function testDailyBudgetCapAndNextDayReset() public {
        vm.prank(daoManager);
        hook.setTokenBudget(address(pool), address(weth), 4e18, 6e18);
        _fundHook(address(pool), weth, 30e18);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        // First sell: capped at maxPerSwap = 4 WETH.
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 40_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        assertEq(hook.tokenInfoOf(address(pool), address(weth)).spentToday, 4e18);

        // Second sell same day: capped at remaining daily budget = 2 WETH.
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 30_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        assertEq(hook.tokenInfoOf(address(pool), address(weth)).spentToday, 6e18);
        assertEq(hook.availableBudget(address(pool), address(weth)), 0);

        // Third sell same day: 0 spent (daily budget exhausted).
        uint256 heldBefore = hook.tokenInfoOf(address(pool), address(weth)).held;
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 10_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        assertEq(hook.tokenInfoOf(address(pool), address(weth)).held, heldBefore);

        // Next day: daily budget resets!
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertEq(hook.availableBudget(address(pool), address(weth)), 4e18);
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 30_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        assertLt(hook.tokenInfoOf(address(pool), address(weth)).held, heldBefore);
    }

    function testPausedSkipsBuybacksAndManagerWithdraws() public {
        _fundHook(address(pool), weth, 10e18);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        vm.prank(daoManager);
        hook.setPaused(address(pool), true);

        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 40_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        assertEq(dao.balanceOf(BURN), 0, "paused hook skips buyback");

        uint256 before = weth.balanceOf(daoTreasury);
        vm.prank(daoManager);
        hook.withdraw(address(pool), address(weth), daoTreasury, 10e18);
        assertEq(weth.balanceOf(daoTreasury) - before, 10e18);
        assertEq(hook.tokenInfoOf(address(pool), address(weth)).held, 0);
    }

    function testDonateFromBufferAndTwoStepManagerTransfer() public {
        _fundHook(address(pool), usdc, 5000e6);

        address nextManager = makeAddr("nextManager");
        vm.prank(daoManager);
        hook.nominateManager(address(pool), nextManager);

        vm.prank(attacker);
        vm.expectRevert(DaoTreasuryHook.NotNominee.selector);
        hook.acceptManager(address(pool));

        vm.prank(nextManager);
        hook.acceptManager(address(pool));
        assertEq(hook.configOf(address(pool)).manager, nextManager);

        vm.prank(nextManager);
        hook.donateFromBuffer(address(pool), address(usdc), 5000e6);
        assertEq(hook.tokenInfoOf(address(pool), address(usdc)).held, 0);
        assertEq(pool.unreleased(address(usdc)), 3500e6); // 70% of 5000 USDC
    }

    function testFundRejectsFeeOnTransferToken() public {
        weth.setFeeOnTransfer(true);
        weth.mint(address(this), 1e18);
        weth.approve(address(hook), 1e18);
        vm.expectRevert(DaoTreasuryHook.TransferMismatch.selector);
        hook.fund(address(pool), address(weth), 1e18);
    }

    // -------------------------------------------------------------------------
    // Adversarial & MEV / Sandwich Resistance Tests
    // -------------------------------------------------------------------------

    function testSameTransactionSandwichCannotForceInflatedBuyback() public {
        _fundHook(address(pool), weth, 50e18);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        uint256 wethStart = weth.balanceOf(attacker);
        uint256 daoStart = dao.balanceOf(attacker);

        // Step 1: Attacker pumps DAO price UP by buying DAO with 25 WETH (25% of pool WETH).
        vm.startPrank(attacker);
        (, uint256 daoBought) = pool.swap(
            address(weth), address(dao), 25e18, true, 0, attacker, vm.getBlockTimestamp()
        );

        // Step 2: Attacker sells a small slice of DAO (5,000 DAO) to try to trigger buyback
        // at the pumped price (~+60% above EWMA!).
        pool.swap(
            address(dao), address(weth), 5_000e18, true, 0, attacker, vm.getBlockTimestamp()
        );

        // Hook MUST NOT buy because post-sell spot is still way above pre-pump EWMA!
        assertEq(dao.balanceOf(BURN), 0, "sandwich must not trigger buyback above EWMA");
        assertEq(hook.tokenInfoOf(address(pool), address(weth)).held, 50e18);

        // Step 3: Attacker dumps the rest of their DAO back.
        pool.swap(
            address(dao),
            address(weth),
            daoBought - 5_000e18,
            true,
            0,
            attacker,
            vm.getBlockTimestamp()
        );
        vm.stopPrank();

        // Even if step 3 dipped slightly below EWMA, attacker STILL loses money on swap fees!
        assertEq(dao.balanceOf(attacker), daoStart, "attacker returned all DAO");
        assertLt(weth.balanceOf(attacker), wethStart, "attacker must lose money on sandwich");
    }

    function testQuietPeriodPumpClampedByMaxUpStep() public {
        _fundHook(address(pool), weth, 50e18);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        uint256 ewmaBefore = hook.tokenInfoOf(address(pool), address(weth)).ewmaPriceWad;

        // Attacker pumps DAO price +60% in block N.
        vm.prank(attacker);
        pool.swap(address(weth), address(dao), 25e18, true, 0, attacker, vm.getBlockTimestamp());

        // Wait a FULL twapWindow (1 hour) with zero swaps, then trigger a tiny sell in block N+1.
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);
        vm.prank(attacker);
        pool.swap(
            address(dao), address(weth), 1_000e18, true, 0, attacker, vm.getBlockTimestamp()
        );

        uint256 ewmaAfter = hook.tokenInfoOf(address(pool), address(weth)).ewmaPriceWad;
        uint256 maxAllowed = ewmaBefore.fullMulDiv(10_000 + hook.MAX_UP_STEP_BPS(), 10_000);

        assertLe(ewmaAfter, maxAllowed, "EWMA upward jump must be clamped to +5%");
        assertEq(dao.balanceOf(BURN), 0, "still way above clamped EWMA -> zero buyback");
    }

    function testCrossPoolIsolationAndStrayTransfers() public {
        // Deploy a second independent pool on the same hook sharing WETH & USDC.
        (address[] memory tokens, uint256[] memory weights, uint256[] memory startAmounts) =
            _sortedSetup();
        address creator2 = makeAddr("creator2");
        address manager2 = makeAddr("manager2");

        vm.startPrank(creator2);
        IndexPool pool2 = IndexPool(
            factory.create("DAO Index 2", "DAO2", tokens, weights, SWAP_FEE, address(hook), 0)
        );
        for (uint256 i; i < tokens.length; i++) {
            MockToken(tokens[i]).mint(creator2, startAmounts[i]);
            MockToken(tokens[i]).approve(address(pool2), startAmounts[i]);
        }
        pool2.start(startAmounts, 1_000_000e18, vm.getBlockTimestamp());
        hook.configurePool(
            address(pool2),
            DaoTreasuryHook.ConfigParams({
                manager: manager2,
                daoToken: address(dao),
                recipient: BURN,
                mode: DaoTreasuryHook.Mode.BURN_OR_RETIRE,
                absorptionBps: 8000,
                maxPremiumBps: 10_000,
                rewardSplitBps: 0,
                twapWindow: TWAP_WINDOW
            })
        );
        vm.stopPrank();

        // Fund pool1 with 2 WETH, pool2 with 100 WETH, plus 50 stray WETH sent directly to hook.
        _fundHook(address(pool), weth, 2e18);
        _fundHook(address(pool2), weth, 100e18);
        weth.mint(address(hook), 50e18);

        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        // Sell on pool1 can spend AT MOST pool1's 2 WETH, never touching pool2 or stray WETH.
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 50_000e18, true, 0, trader, vm.getBlockTimestamp()
        );

        assertEq(hook.tokenInfoOf(address(pool), address(weth)).held, 0);
        assertEq(hook.tokenInfoOf(address(pool2), address(weth)).held, 100e18);

        // Manager1 cannot withdraw pool2's funds.
        vm.prank(daoManager);
        vm.expectRevert(DaoTreasuryHook.InsufficientBalance.selector);
        hook.withdraw(address(pool), address(weth), daoTreasury, 1);

        vm.prank(daoManager);
        vm.expectRevert(DaoTreasuryHook.NotManager.selector);
        hook.withdraw(address(pool2), address(weth), daoTreasury, 1);
    }

    function testCrossCurrencySameBlockSandwichCannotMoveOtherAnchor() public {
        _fundHook(address(pool), weth, 50e18);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        uint256 ewmaWethBefore = hook.tokenInfoOf(address(pool), address(weth)).ewmaPriceWad;

        // Step 1 (same block): Attacker pumps DAO via USDC -> DAO (moving DAO/WETH up ~+35% too!).
        vm.startPrank(attacker);
        pool.swap(
            address(usdc), address(dao), 50_000e6, true, 0, attacker, vm.getBlockTimestamp()
        );

        // Step 2 (SAME BLOCK): Attacker sells small DAO -> WETH trying to shift WETH's EWMA!
        pool.swap(
            address(dao), address(weth), 5_000e18, true, 0, attacker, vm.getBlockTimestamp()
        );
        vm.stopPrank();

        // Because all non-DAO anchors checkpointed together on Step 1's pre-block balances,
        // WETH's EWMA must NOT have moved by even 1 wei, and ZERO buyback triggered!
        assertEq(
            hook.tokenInfoOf(address(pool), address(weth)).ewmaPriceWad,
            ewmaWethBefore,
            "same-block cross-currency pump must not move WETH EWMA"
        );
        assertEq(dao.balanceOf(BURN), 0, "no buyback above pre-block WETH EWMA");
    }

    function testConfigureBeforeStartThenSeedAnchors() public {
        (address[] memory tokens, uint256[] memory weights, uint256[] memory startAmounts) =
            _sortedSetup();
        address creator3 = makeAddr("creator3");

        vm.startPrank(creator3);
        IndexPool fresh = IndexPool(
            factory.create("Fresh DAO", "FDAO", tokens, weights, SWAP_FEE, address(hook), 0)
        );
        // Configure BEFORE start(): anchors remain unseeded.
        hook.configurePool(
            address(fresh),
            DaoTreasuryHook.ConfigParams({
                manager: daoManager,
                daoToken: address(dao),
                recipient: BURN,
                mode: DaoTreasuryHook.Mode.BURN_OR_RETIRE,
                absorptionBps: 5000,
                maxPremiumBps: 10_000,
                rewardSplitBps: 0,
                twapWindow: TWAP_WINDOW
            })
        );
        assertEq(hook.configOf(address(fresh)).initializedAt, 0);

        // Start pool, then permissionlessly seed anchors.
        for (uint256 i; i < tokens.length; i++) {
            MockToken(tokens[i]).mint(creator3, startAmounts[i]);
            MockToken(tokens[i]).approve(address(fresh), startAmounts[i]);
        }
        fresh.start(startAmounts, 1_000_000e18, vm.getBlockTimestamp());
        vm.stopPrank();

        hook.seedAnchors(address(fresh));
        assertEq(hook.configOf(address(fresh)).initializedAt, uint64(vm.getBlockTimestamp()));
        assertGt(hook.tokenInfoOf(address(fresh), address(weth)).ewmaPriceWad, 0);
        assertGt(hook.tokenInfoOf(address(fresh), address(usdc)).ewmaPriceWad, 0);
        assertGt(hook.tokenInfoOf(address(fresh), address(wbtc)).ewmaPriceWad, 0);
    }

    function testSilentFallbackWhenPoolAtOutflowLimit() public {
        _fundHook(address(pool), weth, 50e18);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        // Drain DAO near its 24h 70% outflow floor first by buying DAO.
        vm.prank(trader);
        pool.swap(address(weth), address(dao), 25e18, true, 0, trader, vm.getBlockTimestamp());

        // Even if afterSwap's buyback reverts on IndexPool (e.g. slippage/outflow), user swap passes!
        vm.prank(trader);
        (uint256 spent, uint256 received) = pool.swap(
            address(dao), address(weth), 5_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        assertEq(spent, 5_000e18);
        assertGt(received, 0);
        assertEq(weth.allowance(address(hook), address(pool)), 0);
    }

    // -------------------------------------------------------------------------
    // Fuzz Tests
    // -------------------------------------------------------------------------

    function testFuzzDipBuybackRespectsPriceCeilingAndBudgets(
        uint256 sellDao,
        uint16 absorption
    ) public {
        // Keep sellDao within IndexPool's 30% MAX_OUT_RATIO on 40/20 weights (~75k max).
        sellDao = bound(sellDao, 500e18, 70_000e18);
        absorption = uint16(bound(absorption, 100, 10_000));

        vm.prank(daoManager);
        hook.updateConfig(
            address(pool),
            DaoTreasuryHook.Mode.BURN_OR_RETIRE,
            BURN,
            absorption,
            10_000,
            0,
            TWAP_WINDOW
        );
        _fundHook(address(pool), weth, 40e18);
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        uint256 preSpot = _spotIn(address(weth));
        uint256 ewma = hook.tokenInfoOf(address(pool), address(weth)).ewmaPriceWad;
        uint256 pCap = preSpot < ewma ? preSpot : ewma;

        vm.prank(trader);
        pool.swap(address(dao), address(weth), sellDao, true, 0, trader, vm.getBlockTimestamp());

        uint256 postSpot = _spotIn(address(weth));
        DaoTreasuryHook.TokenInfo memory info = hook.tokenInfoOf(address(pool), address(weth));

        // Core safety invariants:
        assertLe(postSpot, pCap, "post-buyback price must never exceed pCap");
        assertLe(info.spentToday, info.maxPerSwap, "single swap never exceeds maxPerSwap");
        assertLe(info.spentToday, info.maxPerDay, "daily spend never exceeds maxPerDay");
        assertEq(weth.balanceOf(address(hook)), info.held, "exact token balance solvency");
        assertEq(weth.allowance(address(hook), address(pool)), 0, "zero residual approval");
    }

    // -------------------------------------------------------------------------
    // Option 1: Self-Funding POL (LP-Fee Harvest) Tests
    // -------------------------------------------------------------------------

    function _stakeFromCreator(IndexPool targetPool, address mgr, uint256 shares) internal {
        vm.prank(creator);
        targetPool.transfer(mgr, shares);
        vm.startPrank(mgr);
        targetPool.approve(address(hook), shares);
        hook.stakeShares(address(targetPool), shares);
        vm.stopPrank();
    }

    function _generateSwapFees(uint256 rounds) internal {
        vm.startPrank(trader);
        for (uint256 i; i < rounds; i++) {
            pool.swap(
                address(usdc), address(weth), 40_000e6, true, 0, trader, vm.getBlockTimestamp()
            );
            pool.swap(
                address(weth), address(usdc), 20e18, true, 0, trader, vm.getBlockTimestamp()
            );
        }
        vm.stopPrank();
    }

    function testStakeSharesAndManualHarvestLpFeesRefillsBuffersAndRetiresDao() public {
        uint256 stakeAmt = 500_000e18; // 50% POL
        _stakeFromCreator(pool, daoManager, stakeAmt);

        uint256 initialGrowth = hook.stakeStateOf(address(pool)).lastGrowthIndex;
        assertEq(hook.harvestableShares(address(pool)), 0, "nothing harvestable before fees");

        // Generate LP swap fees purely from non-DAO trading (WETH <-> USDC).
        _generateSwapFees(4);
        assertGt(hook.harvestableShares(address(pool)), 0, "fees accrued -> harvestable");

        // Anyone (e.g. trader/keeper) can permissionlessly harvest LP fees.
        vm.prank(trader);
        uint256 burnedShares = hook.harvestLpFees(address(pool));
        assertGt(burnedShares, 0, "should burn fee-growth shares");

        DaoTreasuryHook.StakeState memory st = hook.stakeStateOf(address(pool));
        assertEq(st.stakedShares, stakeAmt - burnedShares, "exact remaining shares");
        assertGe(
            uint256(st.stakedShares).fullMulDiv(pool.growthIndex(), WAD),
            stakeAmt.fullMulDiv(initialGrowth, WAD),
            "principal value must never shrink"
        );

        // Non-DAO buffers refilled across ALL 3 currencies; DAO slice retired to BURN.
        uint256 wethHeld = hook.tokenInfoOf(address(pool), address(weth)).held;
        uint256 usdcHeld = hook.tokenInfoOf(address(pool), address(usdc)).held;
        uint256 wbtcHeld = hook.tokenInfoOf(address(pool), address(wbtc)).held;
        uint256 burnAfterHarvest = dao.balanceOf(BURN);

        assertGt(wethHeld, 0, "WETH buffer refilled from LP fees");
        assertGt(usdcHeld, 0, "USDC buffer refilled from LP fees");
        assertGt(wbtcHeld, 0, "WBTC buffer refilled from LP fees");
        assertGt(burnAfterHarvest, 0, "DAO LP fee slice retired directly");
        assertEq(weth.balanceOf(address(hook)), wethHeld);
        assertEq(usdc.balanceOf(address(hook)), usdcHeld);
        assertEq(wbtc.balanceOf(address(hook)), wbtcHeld);

        // Now a DAO sell automatically executes a dip buyback funded 100% by those LP fees!
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 30_000e18, true, 0, trader, vm.getBlockTimestamp()
        );

        assertLt(
            hook.tokenInfoOf(address(pool), address(weth)).held,
            wethHeld,
            "dip buyback spent harvested WETH LP fees"
        );
        assertGt(dao.balanceOf(BURN), burnAfterHarvest, "dip buyback burned additional DAO");
    }

    function testAutoHarvestInAfterSwapTriggersAtThresholdAndFundsBuyback() public {
        uint256 stakeAmt = 500_000e18;
        _stakeFromCreator(pool, daoManager, stakeAmt);
        uint256 initialGrowth = hook.stakeStateOf(address(pool)).lastGrowthIndex;

        // Enable auto-harvest at 5 bps (0.05%) growth threshold. Zero manual funding!
        vm.prank(daoManager);
        hook.setAutoHarvest(address(pool), true, 5);

        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);

        // Small DAO sell: growth is < 5 bps -> auto-harvest must NOT trigger.
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 5_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        assertEq(hook.stakeStateOf(address(pool)).stakedShares, stakeAmt, "below threshold");
        assertEq(dao.balanceOf(BURN), 0, "no harvest and no buffer yet");

        // Push growthIndex past the 5 bps threshold via organic WETH <-> USDC volume.
        _generateSwapFees(4);
        assertEq(
            hook.tokenInfoOf(address(pool), address(weth)).held, 0, "still zero manual funds"
        );

        // Next DAO sell triggers BOTH auto-harvest AND dip buyback in a single swap tx!
        uint256 gasBefore = gasleft();
        vm.prank(trader);
        pool.swap(
            address(dao), address(weth), 30_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        uint256 gasUsed = gasBefore - gasleft();
        console2.log("Sell DAO->WETH + auto-harvest LP fees + dip buyback gas:", gasUsed);

        DaoTreasuryHook.StakeState memory st = hook.stakeStateOf(address(pool));
        assertLt(st.stakedShares, stakeAmt, "auto-harvest burned growth shares in afterSwap");
        assertGe(
            uint256(st.stakedShares).fullMulDiv(pool.growthIndex(), WAD),
            stakeAmt.fullMulDiv(initialGrowth, WAD),
            "principal value preserved after auto-harvest"
        );
        assertGt(
            hook.tokenInfoOf(address(pool), address(weth)).spentToday,
            0,
            "freshly harvested WETH immediately funded dip buyback"
        );
        assertGt(
            hook.tokenInfoOf(address(pool), address(usdc)).held,
            0,
            "USDC LP fee slice buffered for future cross-currency buybacks"
        );
        assertGt(dao.balanceOf(BURN), 0, "retired harvested DAO + bought-back DAO");
    }

    function testStakeAdditionalSharesSettlesPendingFeesFirst() public {
        _stakeFromCreator(pool, daoManager, 200_000e18);
        _generateSwapFees(4);
        assertGt(hook.harvestableShares(address(pool)), 0);

        // Staking additional shares settles pending fees on the first 200k before rebasing.
        _stakeFromCreator(pool, daoManager, 300_000e18);

        assertGt(dao.balanceOf(BURN), 0, "pending fees harvested before adding stake");
        assertGt(hook.tokenInfoOf(address(pool), address(weth)).held, 0);
        assertEq(
            hook.harvestableShares(address(pool)),
            0,
            "newly added shares must not immediately appear as harvestable fees"
        );
    }

    function testUnstakeSharesPreservesPerShareBaselineAndWorksInStakeRewardsMode() public {
        _stakeFromCreator(pool, daoManager, 400_000e18);

        // Switching to STAKE_REWARDS while POL shares are staked + autoHarvest active IS allowed!
        vm.startPrank(daoManager);
        hook.setAutoHarvest(address(pool), true, 10);
        hook.updateConfig(
            address(pool),
            DaoTreasuryHook.Mode.STAKE_REWARDS,
            address(0),
            8000,
            10_000,
            0,
            TWAP_WINDOW
        );
        vm.stopPrank();

        // Stake external LP shares (completely isolated from DAO POL!).
        address lp1 = makeAddr("lp1");
        vm.prank(creator);
        pool.transfer(lp1, 100_000e18);
        vm.startPrank(lp1);
        pool.approve(address(hook), 100_000e18);
        hook.stakeLp(address(pool), 100_000e18);
        vm.stopPrank();

        // Generate fees, then partially unstake 150k DAO POL shares.
        _generateSwapFees(4);
        uint256 lastGrowthBefore = hook.stakeStateOf(address(pool)).lastGrowthIndex;

        vm.prank(daoManager);
        hook.unstakeShares(address(pool), daoTreasury, 150_000e18);
        assertEq(pool.balanceOf(daoTreasury), 150_000e18);
        assertEq(hook.stakeStateOf(address(pool)).stakedShares, 250_000e18);
        assertEq(hook.lpStakedOf(address(pool), lp1), 100_000e18, "external LP untouched");
        assertEq(
            hook.stakeStateOf(address(pool)).lastGrowthIndex,
            lastGrowthBefore,
            "partial unstake preserves per-share baseline"
        );

        // Harvest DAO POL fees: non-DAO refills buffers, harvested DAO streams to external LP1!
        uint256 burned = hook.harvestLpFees(address(pool));
        assertGt(burned, 0);
        assertEq(
            hook.lpStakedOf(address(pool), lp1), 100_000e18, "harvest never burns LP1 shares"
        );

        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.prank(lp1);
        uint256 lp1Reward = hook.claimRewards(address(pool), lp1);
        assertGt(lp1Reward, 0, "100% of harvested POL DAO fees streamed to external LP stakers");

        // Full DAO POL unstake resets stakedShares & lastGrowthIndex to 0 without affecting LP1.
        uint256 remaining = hook.stakeStateOf(address(pool)).stakedShares;
        vm.prank(daoManager);
        hook.unstakeShares(address(pool), daoTreasury, remaining);
        assertEq(hook.stakeStateOf(address(pool)).stakedShares, 0);
        assertEq(hook.stakeStateOf(address(pool)).lastGrowthIndex, 0);
        assertEq(pool.balanceOf(address(hook)), 100_000e18, "exact LP1 shares remain in hook");
    }

    function testMultiPoolStakedSharesIsolation() public {
        (address[] memory tokens, uint256[] memory weights, uint256[] memory startAmounts) =
            _sortedSetup();
        address creator2 = makeAddr("creator2");
        address manager2 = makeAddr("manager2");

        vm.startPrank(creator2);
        IndexPool pool2 = IndexPool(
            factory.create("DAO Index 2", "DAO2", tokens, weights, SWAP_FEE, address(hook), 0)
        );
        for (uint256 i; i < tokens.length; i++) {
            MockToken(tokens[i]).mint(creator2, startAmounts[i]);
            MockToken(tokens[i]).approve(address(pool2), startAmounts[i]);
        }
        pool2.start(startAmounts, 1_000_000e18, vm.getBlockTimestamp());
        hook.configurePool(
            address(pool2),
            DaoTreasuryHook.ConfigParams({
                manager: manager2,
                daoToken: address(dao),
                recipient: daoTreasury,
                mode: DaoTreasuryHook.Mode.ACCUMULATE,
                absorptionBps: 8000,
                maxPremiumBps: 10_000,
                rewardSplitBps: 0,
                twapWindow: TWAP_WINDOW
            })
        );
        pool2.transfer(manager2, 500_000e18);
        vm.stopPrank();

        // Both pools stake 500k shares on the same shared hook.
        _stakeFromCreator(pool, daoManager, 500_000e18);
        vm.startPrank(manager2);
        pool2.approve(address(hook), 500_000e18);
        hook.stakeShares(address(pool2), 500_000e18);
        vm.stopPrank();

        // Generate fees ONLY on pool1 and harvest pool1.
        _generateSwapFees(4);
        uint256 burned1 = hook.harvestLpFees(address(pool));
        assertGt(burned1, 0);

        // pool2 is completely untouched.
        assertEq(hook.stakeStateOf(address(pool2)).stakedShares, 500_000e18);
        assertEq(hook.tokenInfoOf(address(pool2), address(weth)).held, 0);
        assertEq(dao.balanceOf(daoTreasury), 0);
        assertEq(
            weth.balanceOf(address(hook)), hook.tokenInfoOf(address(pool), address(weth)).held
        );
    }

    function testFuzzHarvestNeverShrinksPrincipalValue(uint256 stakeAmt, uint256 swapUsdc)
        public
    {
        stakeAmt = bound(stakeAmt, 10_000e18, pool.balanceOf(creator));
        swapUsdc = bound(swapUsdc, 20_000e6, 55_000e6);

        _stakeFromCreator(pool, daoManager, stakeAmt);
        uint256 initialGrowth = hook.stakeStateOf(address(pool)).lastGrowthIndex;

        // Round-trip swaps generate LP swap fees across USDC and WETH.
        vm.startPrank(trader);
        (, uint256 wethOut) = pool.swap(
            address(usdc), address(weth), swapUsdc, true, 0, trader, vm.getBlockTimestamp()
        );
        pool.swap(
            address(weth), address(usdc), wethOut, true, 0, trader, vm.getBlockTimestamp()
        );
        vm.stopPrank();

        hook.harvestLpFees(address(pool));

        DaoTreasuryHook.StakeState memory st = hook.stakeStateOf(address(pool));
        uint256 growthAfter = pool.growthIndex();

        // Core principal-preservation invariant: remainingShares * growthAfter >= stakeAmt * initialGrowth
        assertGe(
            uint256(st.stakedShares).fullMulDiv(growthAfter, WAD),
            stakeAmt.fullMulDiv(initialGrowth, WAD),
            "harvest must never shrink DAO principal value"
        );
        assertEq(pool.balanceOf(address(hook)), st.stakedShares, "exact IDX share solvency");
        assertEq(
            weth.balanceOf(address(hook)), hook.tokenInfoOf(address(pool), address(weth)).held
        );
        assertEq(
            usdc.balanceOf(address(hook)), hook.tokenInfoOf(address(pool), address(usdc)).held
        );
        assertEq(
            wbtc.balanceOf(address(hook)), hook.tokenInfoOf(address(pool), address(wbtc)).held
        );
    }

    function testTimeLockSharesExtendOnlyAndUnlock() public {
        _stakeFromCreator(pool, daoManager, 400_000e18);

        uint64 lock1 = uint64(vm.getBlockTimestamp() + 30 days);
        vm.prank(daoManager);
        hook.lockShares(address(pool), lock1);
        assertEq(hook.stakeStateOf(address(pool)).unlockTime, lock1);

        // Cannot unstake while locked.
        vm.prank(daoManager);
        vm.expectRevert(DaoTreasuryHook.SharesLocked.selector);
        hook.unstakeShares(address(pool), daoTreasury, 100_000e18);

        // Cannot shorten lock.
        vm.prank(daoManager);
        vm.expectRevert(DaoTreasuryHook.InvalidConfig.selector);
        hook.lockShares(address(pool), lock1 - 1);

        // Can extend lock forward.
        uint64 lock2 = uint64(vm.getBlockTimestamp() + 90 days);
        vm.prank(daoManager);
        hook.lockShares(address(pool), lock2);
        assertEq(hook.stakeStateOf(address(pool)).unlockTime, lock2);

        // LP fees remain harvestable while locked!
        _generateSwapFees(4);
        assertGt(hook.harvestLpFees(address(pool)), 0, "LP fees harvestable while time-locked");

        // Still locked at lock1, unlocks at lock2.
        vm.warp(lock1);
        vm.prank(daoManager);
        vm.expectRevert(DaoTreasuryHook.SharesLocked.selector);
        hook.unstakeShares(address(pool), daoTreasury, 100_000e18);

        vm.warp(lock2);
        uint256 rem = hook.stakeStateOf(address(pool)).stakedShares;
        vm.prank(daoManager);
        hook.unstakeShares(address(pool), daoTreasury, rem);
        assertEq(pool.balanceOf(daoTreasury), rem);
    }

    function testPermanentLockBlocksUnstakeForeverWhileHarvestingContinues() public {
        _stakeFromCreator(pool, daoManager, 400_000e18);
        uint256 initialGrowth = hook.stakeStateOf(address(pool)).lastGrowthIndex;

        vm.prank(daoManager);
        hook.lockSharesPermanently(address(pool));
        assertEq(hook.stakeStateOf(address(pool)).unlockTime, hook.PERMANENT_LOCK());

        // Cannot re-lock or shorten permanent lock.
        vm.prank(daoManager);
        vm.expectRevert(DaoTreasuryHook.InvalidConfig.selector);
        hook.lockShares(address(pool), uint64(vm.getBlockTimestamp() + 365 days));

        // Can still add MORE LP shares to a permanently locked stake.
        _stakeFromCreator(pool, daoManager, 100_000e18);
        assertEq(hook.stakeStateOf(address(pool)).stakedShares, 500_000e18);

        // Even 100 years later, unstaking is permanently impossible.
        vm.warp(vm.getBlockTimestamp() + 100 * 365 days);
        vm.prank(daoManager);
        vm.expectRevert(DaoTreasuryHook.SharesLocked.selector);
        hook.unstakeShares(address(pool), daoTreasury, 1);

        // Meanwhile LP fees keep harvesting and funding dip buybacks forever!
        _generateSwapFees(4);
        uint256 burnedShares = hook.harvestLpFees(address(pool));
        assertGt(burnedShares, 0);
        assertGt(hook.tokenInfoOf(address(pool), address(weth)).held, 0);
        assertGt(dao.balanceOf(BURN), 0);
        assertGe(
            uint256(hook.stakeStateOf(address(pool)).stakedShares)
                .fullMulDiv(pool.growthIndex(), WAD),
            uint256(500_000e18).fullMulDiv(initialGrowth, WAD)
        );
    }

    function testLpStakingQueuePauseResumeAndSetRewardDuration() public {
        address lp1 = makeAddr("lp1");
        address lp2 = makeAddr("lp2");
        vm.startPrank(creator);
        pool.transfer(lp1, 100_000e18);
        pool.transfer(lp2, 100_000e18);
        vm.stopPrank();

        // Manager sets a 1-day reward stream duration.
        vm.prank(daoManager);
        hook.setRewardDuration(address(pool), 1 days);
        assertEq(hook.rewardStateOf(address(pool)).rewardDuration, 1 days);

        // Fund 1,000 DAO BEFORE anyone stakes -> queues safely with zero loss!
        dao.mint(daoManager, 1_000e18);
        vm.startPrank(daoManager);
        dao.approve(address(hook), 1_000e18);
        hook.fundRewards(address(pool), 1_000e18);
        vm.stopPrank();
        assertEq(hook.rewardStateOf(address(pool)).queuedRewards, 1_000e18);
        assertEq(hook.rewardStateOf(address(pool)).periodFinish, 0);

        // Time passes with 0 stakers: queuedRewards stays 100% intact.
        vm.warp(vm.getBlockTimestamp() + 5 days);
        assertEq(hook.rewardStateOf(address(pool)).queuedRewards, 1_000e18);

        // LP1 stakes -> stream starts immediately for 1 day!
        vm.startPrank(lp1);
        pool.approve(address(hook), 100_000e18);
        hook.stakeLp(address(pool), 100_000e18);
        vm.stopPrank();
        assertEq(hook.rewardStateOf(address(pool)).queuedRewards, 0);
        assertEq(
            hook.rewardStateOf(address(pool)).periodFinish, vm.getBlockTimestamp() + 1 days
        );

        // Halfway through (12 hours), LP1 exits completely -> receives ~500 DAO, remaining ~500 pauses!
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        vm.prank(lp1);
        (, uint256 r1) = hook.exitLp(address(pool), lp1);
        assertApproxEqRel(r1, 500e18, 0.0001e18, "LP1 gets first half");
        assertApproxEqRel(
            hook.rewardStateOf(address(pool)).queuedRewards,
            500e18,
            0.0001e18,
            "second half paused in queue when last LP exited"
        );

        // 10 days later with 0 stakers, LP2 stakes and earns the entire paused ~500 DAO!
        vm.warp(vm.getBlockTimestamp() + 10 days);
        vm.startPrank(lp2);
        pool.approve(address(hook), 100_000e18);
        hook.stakeLp(address(pool), 100_000e18);
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(lp2);
        uint256 r2 = hook.claimRewards(address(pool), lp2);
        assertApproxEqRel(r2, 500e18, 0.0001e18, "LP2 earns resumed paused stream");
        assertLe(r1 + r2, 1_000e18, "strict solvency");
        assertGe(r1 + r2, 1_000e18 - 10, "virtually zero rounding dust");
    }

    function testFuzzLpStakingMultiUserStreamingSolvency(
        uint256 stake1,
        uint256 stake2,
        uint256 reward1,
        uint256 reward2,
        uint256 dt1,
        uint256 dt2
    ) public {
        stake1 = bound(stake1, 1e15, 400_000e18);
        stake2 = bound(stake2, 1e15, 400_000e18);
        reward1 = bound(reward1, 1e12, 500_000e18);
        reward2 = bound(reward2, 1e12, 500_000e18);
        dt1 = bound(dt1, 1, 5 days);
        dt2 = bound(dt2, 1, 5 days);

        address lp1 = makeAddr("lp1");
        address lp2 = makeAddr("lp2");
        vm.startPrank(creator);
        pool.transfer(lp1, stake1);
        pool.transfer(lp2, stake2);
        vm.stopPrank();

        vm.startPrank(lp1);
        pool.approve(address(hook), stake1);
        hook.stakeLp(address(pool), stake1);
        vm.stopPrank();

        dao.mint(daoManager, reward1 + reward2);
        vm.startPrank(daoManager);
        dao.approve(address(hook), reward1 + reward2);
        hook.fundRewards(address(pool), reward1);
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + dt1);

        vm.startPrank(lp2);
        pool.approve(address(hook), stake2);
        hook.stakeLp(address(pool), stake2);
        vm.stopPrank();

        vm.prank(daoManager);
        hook.fundRewards(address(pool), reward2);

        vm.warp(vm.getBlockTimestamp() + dt2 + 3 days);

        vm.prank(lp1);
        (uint256 s1, uint256 r1) = hook.exitLp(address(pool), lp1);
        vm.prank(lp2);
        (uint256 s2, uint256 r2) = hook.exitLp(address(pool), lp2);

        assertEq(s1, stake1);
        assertEq(s2, stake2);
        assertEq(pool.balanceOf(address(hook)), 0, "zero IDX shares left");
        assertLe(r1 + r2, reward1 + reward2, "never overpays DAO rewards");
        assertApproxEqRel(r1 + r2, reward1 + reward2, 0.0001e18, "all rewards distributed");
    }
}
