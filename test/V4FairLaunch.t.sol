// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { DaoTreasuryHook } from "../src/DaoTreasuryHook.sol";
import { V4FairLaunch } from "../src/V4FairLaunch.sol";
import { IIndexPoolFactory } from "../src/interfaces/IIndexPool.sol";
import { IV4PostLaunchInitializer } from "../src/interfaces/IPostLaunchInitializer.sol";
import { IPermit2, IV4PositionManager, V4PoolKey } from "../src/interfaces/IV4PoolManager.sol";
import { IndexPool } from "./szr/IndexPool.sol";
import { IndexPoolFactory } from "./szr/IndexPoolFactory.sol";
import { MockLiquidity, MockToken } from "./DaoTreasuryHook.t.sol";
import { MockV4PoolManager, MockWETH } from "./V4PermanentLpFeeder.t.sol";

/// @notice Mock custom Uniswap v4 Hook receiving atomic post-graduation initialization from
/// `V4FairLaunch`. Uses clean hook address bits (no add/remove return-delta flags).
contract MockV4PostLaunchHook is IV4PostLaunchInitializer {
    bool public activated;
    uint256 public activatedLaunchId;
    address public activatedNewToken;
    uint128 public activatedLiquidity;
    uint160 public activatedSqrtPriceX96;
    bytes public activatedInitData;
    V4PoolKey public activatedKey;

    function onV4LaunchGraduated(
        V4PoolKey calldata key,
        uint256 launchId,
        address newToken,
        uint128 liquidity,
        uint160 sqrtPriceX96,
        bytes calldata initData
    ) external override {
        activated = true;
        activatedKey = key;
        activatedLaunchId = launchId;
        activatedNewToken = newToken;
        activatedLiquidity = liquidity;
        activatedSqrtPriceX96 = sqrtPriceX96;
        activatedInitData = initData;
    }
}

/// @notice Reverting contract used to prove pull-based launchpad fees cannot DoS graduation.
contract RevertingEthReceiver {
    function claimFrom(V4FairLaunch launcher, uint256 launchId, address to)
        external
        returns (uint256)
    {
        return launcher.claimLaunchpadFees(launchId, to);
    }

    receive() external payable {
        revert("no eth");
    }
}

contract V4FairLaunchTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant SWAP_FEE = 3e15;
    uint32 internal constant HOOK_GAS = 600_000;
    uint32 internal constant TWAP_WINDOW = 1 hours;
    address internal constant BURN = 0x000000000000000000000000000000000000dEaD;

    MockLiquidity internal liquidity;
    IndexPoolFactory internal factory;
    DaoTreasuryHook internal daoHook;
    MockV4PoolManager internal v4pm;
    MockWETH internal weth;
    V4FairLaunch internal v4Launcher;
    MockV4PostLaunchHook internal customV4Hook;

    MockToken internal newTok;
    MockToken internal usdc;
    IndexPool internal indexPool;

    address internal protocol = makeAddr("protocol");
    address internal creator = makeAddr("creator");
    address internal daoManager = makeAddr("daoManager");
    address internal treasury = makeAddr("treasury");
    address internal launchpad = makeAddr("launchpad");
    address internal launchpadVault = makeAddr("launchpadVault");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");

    function setUp() public {
        vm.warp(1_700_000_000);
        liquidity = new MockLiquidity(address(this));
        factory = new IndexPoolFactory(liquidity, protocol);
        daoHook = new DaoTreasuryHook(IIndexPoolFactory(address(factory)));
        factory.setHookApproved(address(daoHook), HOOK_GAS);

        weth = new MockWETH();
        v4pm = new MockV4PoolManager();
        v4Launcher = new V4FairLaunch(
            v4pm, weth, protocol, IV4PositionManager(address(0)), IPermit2(address(0))
        );
        // Deploy MockV4PostLaunchHook at an address with lowest 2 bits == 00 (no delta flags).
        customV4Hook = new MockV4PostLaunchHook();
        if (uint160(address(customV4Hook)) & 3 != 0) {
            address cleanAddr =
                address(uint160(uint160(address(customV4Hook)) & ~uint160(3)) + 4);
            vm.etch(cleanAddr, address(customV4Hook).code);
            customV4Hook = MockV4PostLaunchHook(cleanAddr);
        }

        newTok = new MockToken("V4 Fair Token", "NEW", 18);
        usdc = new MockToken("USD Coin", "USDC", 6);

        // Set up an accompanying SZR IndexPool + DaoTreasuryHook to test v4 fee piping!
        (address[] memory toks, uint256[] memory wts, uint256[] memory amts) =
            _sortedIndexPair();
        vm.startPrank(creator);
        indexPool = IndexPool(
            factory.create("DAO Index", "DAOIDX", toks, wts, SWAP_FEE, address(daoHook), 0)
        );
        for (uint256 i; i < toks.length; i++) {
            if (toks[i] == address(weth)) weth.mint(creator, amts[i]);
            else MockToken(toks[i]).mint(creator, amts[i]);
            ERC20(toks[i]).approve(address(indexPool), amts[i]);
        }
        indexPool.start(amts, 1_000_000e18, vm.getBlockTimestamp());
        daoHook.configurePool(
            address(indexPool),
            DaoTreasuryHook.ConfigParams({
                manager: daoManager,
                daoToken: address(newTok),
                recipient: BURN,
                mode: DaoTreasuryHook.Mode.BURN_OR_RETIRE,
                absorptionBps: 8000,
                maxPremiumBps: 10_000,
                rewardSplitBps: 0,
                twapWindow: TWAP_WINDOW
            })
        );
        vm.stopPrank();

        vm.deal(alice, 500 ether);
        vm.deal(bob, 500 ether);
        usdc.mint(alice, 1_000_000e6);
        usdc.mint(bob, 1_000_000e6);
        vm.prank(alice);
        usdc.approve(address(v4Launcher), type(uint256).max);
        vm.prank(bob);
        usdc.approve(address(v4Launcher), type(uint256).max);
    }

    function _sortedIndexPair()
        internal
        view
        returns (address[] memory tokens, uint256[] memory weights, uint256[] memory amounts)
    {
        tokens = new address[](3);
        weights = new uint256[](3);
        amounts = new uint256[](3);
        address[3] memory rawT = [address(newTok), address(weth), address(usdc)];
        uint256[3] memory rawW = [uint256(40e16), 30e16, 30e16];
        uint256[3] memory rawA = [uint256(400_000e18), 150e18, 300_000e6];
        for (uint256 i = 1; i < 3; i++) {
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
        for (uint256 i; i < 3; i++) {
            tokens[i] = rawT[i];
            weights[i] = rawW[i];
            amounts[i] = rawA[i];
        }
    }

    function _baseNativeEthParams() internal view returns (V4FairLaunch.V4LaunchParams memory) {
        return V4FairLaunch.V4LaunchParams({
            newToken: address(newTok),
            quoteToken: address(0), // native ETH
            v4Fee: 3000,
            v4TickSpacing: 60,
            v4Hooks: address(customV4Hook),
            tickLower: 0, // full range
            tickUpper: 0,
            callHookInit: true,
            hookInitData: abi.encode("v4-hook-live", uint256(777)),
            graduationHookData: "",
            deadline: uint64(vm.getBlockTimestamp() + 7 days),
            lpUnlockTime: v4Launcher.PERMANENT_LOCK(),
            lpOwner: daoManager,
            lpLocker: address(0),
            treasuryRecipient: treasury,
            launchpadRecipient: address(0),
            linkedDaoHook: address(daoHook),
            linkedIndexPool: address(indexPool),
            lpQuoteBps: 8000, // 80% into permanent v4 LP
            bufferQuoteBps: 1500, // 15% auto-wrapped to WETH -> DaoTreasuryHook.fund()
            treasuryQuoteBps: 500, // 5% to treasury
            minGraduationBps: 0,
            burnUnsold: true,
            feeDecayDuration: 0,
            startFeeBps: 100, // 1% buy fee
            baseFeeBps: 100,
            sellFeeBps: 0,
            launchpadFeeBps: 0,
            walletCapDuration: 0,
            maxBuyPerWallet: 0,
            quoteTarget: 100 ether,
            saleAllocation: 200_000e18
        });
    }

    // -------------------------------------------------------------------------
    // Tests
    // -------------------------------------------------------------------------

    function testNativeEthV4FairLaunchGraduatesWithCustomV4HookAndPipesFeesToDaoTreasuryHook()
        public
    {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        // lpReserve = 0.8 * 200_000 / sqrt(4) = 80_000 NEW -> total 280_000 NEW.
        newTok.mint(creator, 360_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 360_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        assertEq(v4Launcher.launchOf(id).lpReserve, 160_000e18);

        // Alice buys with 60 ETH (59.4 ETH net + 0.6 ETH fee).
        vm.prank(alice);
        (, uint256 aliceNew) =
            v4Launcher.buy{ value: 60 ether }(id, 60 ether, 1, alice, vm.getBlockTimestamp());

        // Bob sends 60 ETH (over-sized -> clamped to exact 40.6 ETH net + fee, excess refunded!).
        uint256 bobEthBefore = bob.balance;
        vm.prank(bob);
        (uint256 bobGross, uint256 bobNew) =
            v4Launcher.buy{ value: 60 ether }(id, 60 ether, 1, bob, vm.getBlockTimestamp());
        assertEq(bobEthBefore - bob.balance, bobGross, "excess ETH refunded cleanly");
        assertLt(bobGross, 42 ether);

        V4FairLaunch.V4LaunchConfig memory lc = v4Launcher.launchOf(id);
        assertEq(uint256(lc.state), uint256(V4FairLaunch.LaunchState.GRADUATED));
        assertGt(lc.liquidity, 0, "v4 liquidity added");

        // 1) Uniswap v4 pool initialized at EXACT zero-price-jump sqrtPriceX96:
        //    currency0 = ETH (80 ETH), currency1 = NEW (80,000 NEW) -> P = amount1/amount0 = 1000!
        //    sqrt(1000) * 2^96 -> price = (sqrtP / 2^96)^2 == 1000 NEW per ETH!
        bytes32 pid = keccak256(abi.encode(lc.key));
        assertTrue(v4pm.initialized(pid), "v4 pool initialized");
        uint256 impliedNewPerEth =
            uint256(lc.gradSqrtPriceX96).fullMulDiv(lc.gradSqrtPriceX96, Q96) * WAD / Q96;
        assertApproxEqRel(impliedNewPerEth, 2000e18, 0.0001e18, "exact 0% price jump on v4");

        // 2) Custom Uniswap v4 Hook activated atomically!
        assertTrue(customV4Hook.activated(), "custom v4 hook initialized atomically");
        assertEq(customV4Hook.activatedLaunchId(), id);
        assertEq(customV4Hook.activatedLiquidity(), lc.liquidity);
        assertEq(customV4Hook.activatedSqrtPriceX96(), lc.gradSqrtPriceX96);
        assertEq(customV4Hook.activatedInitData(), p.hookInitData);

        // 3) 80/15/5 capital split + buy fees routed cleanly (ETH auto-wrapped to WETH for hook!).
        assertGt(
            daoHook.tokenInfoOf(address(indexPool), address(weth)).held,
            15e18,
            "15% buffer + net buy fees auto-wrapped to WETH in DaoTreasuryHook"
        );
        assertApproxEqAbs(treasury.balance, 5 ether, 10, "5% runway to treasury");
        assertGt(protocol.balance, 0, "15% buy fee cut to protocol");

        // 4) Permanently locked v4 LP can NEVER be removed — even 100 years later!
        vm.warp(vm.getBlockTimestamp() + 100 * 365 days);
        vm.prank(daoManager);
        vm.expectRevert(V4FairLaunch.LpLocked.selector);
        v4Launcher.removeUnlockedLiquidity(id, 1, 0, 0, daoManager, vm.getBlockTimestamp(), "");

        // 5) Ongoing Uniswap v4 swap fees flow permissionlessly into DaoTreasuryHook + BURN!
        _verifyV4FeeCollection(id);

        // 6) Buyers claim 100% of escrowed NEW tokens!
        vm.prank(alice);
        assertEq(v4Launcher.claim(id), aliceNew);
        vm.prank(bob);
        assertEq(v4Launcher.claim(id), bobNew);
        assertEq(aliceNew + bobNew, 200_000e18);
        assertEq(newTok.balanceOf(address(v4Launcher)), 0);
        assertEq(address(v4Launcher).balance, 0);
    }

    function _verifyV4FeeCollection(uint256 id) internal {
        V4FairLaunch.V4LaunchConfig memory lc = v4Launcher.launchOf(id);
        uint256 wethHeldBefore = daoHook.tokenInfoOf(address(indexPool), address(weth)).held;
        uint256 burnBefore = newTok.balanceOf(BURN);
        newTok.mint(address(this), 2_500e18);
        newTok.approve(address(v4pm), 2_500e18);
        vm.deal(address(this), 3 ether);
        v4pm.accrueFees{ value: 3 ether }(
            address(v4Launcher),
            lc.key,
            lc.tickLower,
            lc.tickUpper,
            bytes32(id + 1),
            3 ether,
            2_500e18
        );

        vm.prank(keeper);
        (uint256 f0, uint256 f1) = v4Launcher.collectFees(id, "");
        assertEq(f0, 3 ether);
        assertEq(f1, 2_500e18);
        assertEq(
            daoHook.tokenInfoOf(address(indexPool), address(weth)).held - wethHeldBefore,
            3e18,
            "collected v4 ETH swap fees wrapped & funded DaoTreasuryHook"
        );
        assertEq(
            newTok.balanceOf(BURN) - burnBefore, 2_500e18, "collected v4 NEW swap fees burned"
        );
    }

    function testErc20UsdcV4LaunchZeroPriceJumpAcrossMixedDecimals() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.quoteToken = address(usdc); // 6 decimals vs 18-dec NEW!
        p.v4Hooks = address(0);
        p.callHookInit = false;
        p.linkedDaoHook = address(0);
        p.linkedIndexPool = address(0);
        p.lpQuoteBps = 10_000;
        p.bufferQuoteBps = 0;
        p.treasuryQuoteBps = 0;
        p.startFeeBps = 0;
        p.baseFeeBps = 0;
        p.quoteTarget = 200_000e6; // $200k USDC
        p.saleAllocation = 200_000e18; // fixed $1.00 / NEW

        // lpReserve = 200k / 2 = 100k NEW -> 100k NEW + 200k USDC => $2.00 / NEW!
        newTok.mint(creator, 400_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 400_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        vm.prank(alice);
        v4Launcher.buy(id, 200_000e6, 1, alice, vm.getBlockTimestamp());

        V4FairLaunch.V4LaunchConfig memory lc = v4Launcher.launchOf(id);
        assertEq(uint256(lc.state), uint256(V4FairLaunch.LaunchState.GRADUATED));

        // Check price implied by sqrtPriceX96 across 6-dec USDC & 18-dec NEW:
        // Fixed $1.00 sale price: raw ratio = 200_000e6 / 200_000e18.
        if (lc.key.currency0 == address(usdc)) {
            uint256 rawNewPerRawUsdc =
                uint256(lc.gradSqrtPriceX96).fullMulDiv(lc.gradSqrtPriceX96, Q96) / Q96;
            // 1 raw USDC buys 1e12 raw NEW.
            assertApproxEqRel(rawNewPerRawUsdc, 1e12, 0.0001e18);
        } else {
            uint256 rawUsdcPerNewWad =
                uint256(lc.gradSqrtPriceX96).fullMulDiv(lc.gradSqrtPriceX96, Q96) * WAD / Q96;
            // 1e18 raw NEW = 1e6 raw USDC.
            assertApproxEqRel(rawUsdcPerNewWad, 1e6, 0.0001e18);
        }

        vm.prank(alice);
        assertEq(v4Launcher.claim(id), 200_000e18);
        assertEq(newTok.balanceOf(address(v4Launcher)), 0);
        assertEq(usdc.balanceOf(address(v4Launcher)), 0);
    }

    function testSoftCapV4GraduationAndTimeLockedLiquidityRemoval() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.v4Hooks = address(0);
        p.callHookInit = false;
        p.linkedDaoHook = address(0);
        p.linkedIndexPool = address(0);
        p.lpQuoteBps = 10_000;
        p.bufferQuoteBps = 0;
        p.treasuryQuoteBps = 0;
        p.minGraduationBps = 5000; // 50% soft-cap
        uint64 unlock1 = uint64(vm.getBlockTimestamp() + 30 days);
        p.lpUnlockTime = unlock1;
        p.startFeeBps = 0;
        p.baseFeeBps = 0;

        newTok.mint(creator, 400_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 400_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        // Fill 60% (>= 50% soft-cap).
        vm.prank(alice);
        v4Launcher.buy{ value: 60 ether }(id, 60 ether, 1, alice, vm.getBlockTimestamp());

        vm.warp(v4Launcher.launchOf(id).deadline + 1);
        v4Launcher.graduate(id);

        V4FairLaunch.V4LaunchConfig memory lc = v4Launcher.launchOf(id);
        assertEq(uint256(lc.state), uint256(V4FairLaunch.LaunchState.GRADUATED));
        assertGt(newTok.balanceOf(BURN), 0, "unsold NEW burned on soft-cap graduation");

        // Cannot remove before unlock1; can extend to unlock2.
        vm.startPrank(daoManager);
        vm.expectRevert(V4FairLaunch.LpLocked.selector);
        v4Launcher.removeUnlockedLiquidity(id, 1, 0, 0, daoManager, vm.getBlockTimestamp(), "");

        uint64 unlock2 = uint64(vm.getBlockTimestamp() + 60 days);
        v4Launcher.lockLp(id, unlock2);
        vm.stopPrank();

        // After unlock2, lpOwner removes 100% of unlocked liquidity cleanly!
        vm.warp(unlock2);
        uint256 ethBefore = daoManager.balance;
        vm.prank(daoManager);
        (uint256 got0, uint256 got1) = v4Launcher.removeUnlockedLiquidity(
            id, lc.liquidity, 1, 1, daoManager, vm.getBlockTimestamp(), ""
        );
        assertGt(got0, 0);
        assertGt(got1, 0);
        assertEq(daoManager.balance - ethBefore, got0);
        assertEq(v4Launcher.launchOf(id).liquidity, 0);
    }

    function testNativeEthExpiryReturnsExactOneToOneRefunds() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.minGraduationBps = 5000;

        newTok.mint(creator, 360_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 360_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        // Only 30 ETH total (< 50 ETH soft-cap).
        vm.prank(alice);
        v4Launcher.buy{ value: 20 ether }(id, 20 ether, 1, alice, vm.getBlockTimestamp());
        vm.prank(bob);
        v4Launcher.buy{ value: 10 ether }(id, 10 ether, 1, bob, vm.getBlockTimestamp());

        vm.warp(v4Launcher.launchOf(id).deadline + 1);
        v4Launcher.expire(id);
        vm.prank(creator);
        v4Launcher.reclaim(id, creator);

        assertEq(newTok.balanceOf(creator), 360_000e18, "creator reclaimed 100% of NEW");

        uint256 aliceBefore = alice.balance;
        vm.prank(alice);
        uint256 aliceRefund = v4Launcher.refund(id);
        assertEq(aliceRefund, 19.8 ether);
        assertEq(alice.balance - aliceBefore, 19.8 ether);

        uint256 bobBefore = bob.balance;
        vm.prank(bob);
        uint256 bobRefund = v4Launcher.refund(id);
        assertEq(bobRefund, 9.9 ether);
        assertEq(bob.balance - bobBefore, 9.9 ether);

        assertEq(address(v4Launcher).balance, 0, "zero ETH stranded");
        assertEq(newTok.balanceOf(address(v4Launcher)), 0, "zero NEW stranded");
    }

    function testRejectsMaliciousV4HookDeltaFlagsAndEnforcesAntiSnipe() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.v4Hooks = address(uint160(0x10002)); // AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
        vm.prank(creator);
        vm.expectRevert(V4FairLaunch.InvalidConfig.selector);
        v4Launcher.createLaunch(p);

        p.v4Hooks = address(uint160(0x10001)); // AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        vm.prank(creator);
        vm.expectRevert(V4FairLaunch.InvalidConfig.selector);
        v4Launcher.createLaunch(p);

        // Anti-snipe fee decay + wallet cap check.
        p.v4Hooks = address(customV4Hook);
        p.startFeeBps = 2000;
        p.baseFeeBps = 50;
        p.feeDecayDuration = 10 minutes;
        p.maxBuyPerWallet = 25_000e18;
        p.walletCapDuration = 5 minutes;

        newTok.mint(creator, 360_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 360_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        assertEq(v4Launcher.currentFeeBps(id), 2000);
        vm.prank(alice);
        vm.expectRevert(V4FairLaunch.WalletCapExceeded.selector);
        v4Launcher.buy{ value: 20 ether }(id, 20 ether, 1, alice, vm.getBlockTimestamp());

        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        assertEq(v4Launcher.currentFeeBps(id), 1025);
        vm.prank(alice);
        v4Launcher.buy{ value: 20 ether }(id, 20 ether, 1, alice, vm.getBlockTimestamp());

        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        assertEq(v4Launcher.currentFeeBps(id), 50);
    }

    function testV4LaunchpadAdditiveFeePullClaimAndRevertingRecipientSafety() public {
        RevertingEthReceiver revLaunchpad = new RevertingEthReceiver();

        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();

        // Validation checks.
        p.launchpadFeeBps = 501;
        p.launchpadRecipient = address(revLaunchpad);
        vm.prank(creator);
        vm.expectRevert(V4FairLaunch.InvalidConfig.selector);
        v4Launcher.createLaunch(p);

        p.launchpadFeeBps = 150;
        p.launchpadRecipient = address(0);
        vm.prank(creator);
        vm.expectRevert(V4FairLaunch.ZeroAddress.selector);
        v4Launcher.createLaunch(p);

        // Valid launch: 1% launch fee + 1.5% launchpad fee = 2.5% total, recipient reverts on ETH!
        p.launchpadRecipient = address(revLaunchpad);
        p.launchpadFeeBps = 150;
        p.startFeeBps = 100;
        p.baseFeeBps = 100;

        newTok.mint(creator, 360_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 360_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        assertEq(v4Launcher.currentFeeBps(id), 250, "1% launch + 1.5% launchpad");

        // Alice buys with 40 ETH -> 39 ETH net, 0.4 ETH launch fee, 0.6 ETH launchpad fee.
        vm.prank(alice);
        v4Launcher.buy{ value: 40 ether }(id, 40 ether, 1, alice, vm.getBlockTimestamp());
        assertEq(v4Launcher.contributed(id, alice), 39 ether);
        assertEq(v4Launcher.launchOf(id).launchpadFees, 0.6 ether);

        // Non-launchpad cannot claim.
        vm.prank(alice);
        vm.expectRevert(V4FairLaunch.NotLaunchpad.selector);
        v4Launcher.claimLaunchpadFees(id, alice);

        // Launchpad pulls mid-launch to `launchpadVault` (works even though receiver rejects ETH!).
        uint256 claimed1 = revLaunchpad.claimFrom(v4Launcher, id, launchpadVault);
        assertEq(claimed1, 0.6 ether);
        assertEq(launchpadVault.balance, 0.6 ether);

        // Bob completes graduation — reverting launchpad contract does NOT DoS graduation!
        vm.prank(bob);
        v4Launcher.buy{ value: 70 ether }(id, 70 ether, 1, bob, vm.getBlockTimestamp());
        assertEq(
            uint256(v4Launcher.launchOf(id).state), uint256(V4FairLaunch.LaunchState.GRADUATED)
        );

        // Claim remaining launchpad fees after graduation -> 0 ETH stranded in launcher!
        uint256 claimed2 = revLaunchpad.claimFrom(v4Launcher, id, launchpadVault);
        assertGt(claimed2, 0);
        assertApproxEqRel(claimed1 + claimed2, uint256(100 ether) * 150 / 9750, 0.0001e18);
        assertEq(address(v4Launcher).balance, 0, "zero ETH stranded after launchpad claim");

        // Double claim reverts.
        vm.expectRevert(V4FairLaunch.NothingToClaim.selector);
        revLaunchpad.claimFrom(v4Launcher, id, launchpadVault);
    }

    function testV4Erc20LaunchpadOnlyFeeZeroProtocolCut() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.quoteToken = address(usdc);
        p.v4Hooks = address(0);
        p.callHookInit = false;
        p.linkedDaoHook = address(0);
        p.linkedIndexPool = address(0);
        p.lpQuoteBps = 10_000;
        p.bufferQuoteBps = 0;
        p.treasuryQuoteBps = 0;
        p.startFeeBps = 0;
        p.baseFeeBps = 0;
        p.launchpadRecipient = launchpad;
        p.launchpadFeeBps = 200; // 2% launchpad-only fee
        p.quoteTarget = 98_000e6;
        p.saleAllocation = 200_000e18;

        newTok.mint(creator, 400_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 400_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        // Alice sends 100,000 USDC -> exact 98,000 USDC net (hits cap) + 2,000 USDC launchpad fee.
        vm.prank(alice);
        (uint256 grossIn,) = v4Launcher.buy(id, 100_000e6, 1, alice, vm.getBlockTimestamp());
        assertEq(grossIn, 100_000e6);
        assertEq(usdc.balanceOf(protocol), 0, "zero SZR protocol cut on launchpad-only fee");
        assertLe(usdc.balanceOf(treasury), 2, "at most 1-2 wei v4 LP rounding dust");

        vm.prank(launchpad);
        uint256 claimed = v4Launcher.claimLaunchpadFees(id, launchpadVault);
        assertEq(claimed, 2_000e6);
        assertEq(usdc.balanceOf(launchpadVault), 2_000e6);
        assertEq(usdc.balanceOf(address(v4Launcher)), 0);
    }

    function testFuzzNativeEthV4BuyAndExactRefundSolvency(
        uint256 aEth,
        uint256 bEth,
        uint16 lpBps,
        uint16 launchpadFeeBps,
        uint256 multWad
    ) public {
        aEth = bound(aEth, 0.1 ether, 40 ether);
        bEth = bound(bEth, 0.1 ether, 40 ether);
        lpBps = uint16(bound(lpBps, 5000, 10_000));
        launchpadFeeBps = uint16(bound(launchpadFeeBps, 0, 500));
        multWad = bound(multWad, 1.25e18, 25e18);

        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.lpQuoteBps = lpBps;
        p.bufferQuoteBps = 10_000 - lpBps;
        p.treasuryQuoteBps = 0;
        p.launchpadRecipient = launchpadFeeBps == 0 ? address(0) : launchpad;
        p.launchpadFeeBps = launchpadFeeBps;

        newTok.mint(creator, 500_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), type(uint256).max);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        vm.prank(alice);
        (, uint256 aOut) =
            v4Launcher.buy{ value: aEth }(id, aEth, 1, alice, vm.getBlockTimestamp());
        vm.prank(bob);
        (, uint256 bOut) =
            v4Launcher.buy{ value: bEth }(id, bEth, 1, bob, vm.getBlockTimestamp());

        V4FairLaunch.V4LaunchConfig memory lc = v4Launcher.launchOf(id);
        assertEq(aOut + bOut, lc.saleAllocation - lc.remainingSale);

        vm.warp(lc.deadline + 1);
        v4Launcher.expire(id);

        vm.prank(alice);
        v4Launcher.refund(id);
        vm.prank(bob);
        v4Launcher.refund(id);
        if (launchpadFeeBps != 0) {
            vm.prank(launchpad);
            v4Launcher.claimLaunchpadFees(id, launchpadVault);
        }

        assertEq(address(v4Launcher).balance, 0, "exact ETH solvency");
        vm.prank(creator);
        v4Launcher.reclaim(id, creator);
        assertEq(newTok.balanceOf(address(v4Launcher)), 0, "exact NEW solvency");
    }
}
