// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { DaoTreasuryHook } from "../src/DaoTreasuryHook.sol";
import { IndexFairLaunch } from "../src/IndexFairLaunch.sol";
import { TeamTokenLocker } from "../src/TeamTokenLocker.sol";
import { V4FairLaunch } from "../src/V4FairLaunch.sol";
import { IIndexPoolFactory } from "../src/interfaces/IIndexPool.sol";
import { IPermit2, IV4PositionManager } from "../src/interfaces/IV4PoolManager.sol";
import { IndexPoolFactory } from "./szr/IndexPoolFactory.sol";
import { MockLiquidity, MockToken } from "./DaoTreasuryHook.t.sol";
import { MockV4PoolManager, MockWETH } from "./V4PermanentLpFeeder.t.sol";

contract TeamTokenLockerTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant SWAP_FEE = 3e15;
    uint32 internal constant HOOK_GAS = 600_000;
    address internal constant BURN = 0x000000000000000000000000000000000000dEaD;

    MockLiquidity internal liquidity;
    IndexPoolFactory internal factory;
    DaoTreasuryHook internal daoHook;
    IndexFairLaunch internal indexLauncher;
    MockV4PoolManager internal v4pm;
    MockWETH internal weth;
    V4FairLaunch internal v4Launcher;
    TeamTokenLocker internal locker;

    MockToken internal newTok;
    MockToken internal usdc;
    MockToken internal wbtc;
    MockToken internal otherTok;

    address internal protocol = makeAddr("protocol");
    address internal creator = makeAddr("creator");
    address internal teamBeneficiary = makeAddr("teamBeneficiary");
    address internal newBeneficiary = makeAddr("newBeneficiary");
    address internal daoManager = makeAddr("daoManager");
    address internal treasury = makeAddr("treasury");
    address internal buyer = makeAddr("buyer");
    address internal attacker = makeAddr("attacker");

    function setUp() public {
        vm.warp(1_700_000_000);
        liquidity = new MockLiquidity(address(this));
        factory = new IndexPoolFactory(liquidity, protocol);
        daoHook = new DaoTreasuryHook(IIndexPoolFactory(address(factory)));
        factory.setHookApproved(address(daoHook), HOOK_GAS);
        indexLauncher = new IndexFairLaunch(IIndexPoolFactory(address(factory)));

        weth = new MockWETH();
        v4pm = new MockV4PoolManager();
        v4Launcher = new V4FairLaunch(
            v4pm, weth, protocol, IV4PositionManager(address(0)), IPermit2(address(0))
        );

        locker = new TeamTokenLocker(address(indexLauncher), address(v4Launcher));

        newTok = new MockToken("Team Token", "TEAM", 18);
        usdc = new MockToken("USD Coin", "USDC", 6);
        wbtc = new MockToken("Wrapped BTC", "WBTC", 8);
        otherTok = new MockToken("Other Token", "OTH", 18);

        newTok.mint(creator, 5_000_000e18);
        otherTok.mint(creator, 1_000_000e18);
        weth.mint(buyer, 500e18);
        usdc.mint(buyer, 1_000_000e6);
        wbtc.mint(buyer, 20e8);
        vm.deal(buyer, 500 ether);

        vm.startPrank(creator);
        newTok.approve(address(locker), type(uint256).max);
        newTok.approve(address(indexLauncher), type(uint256).max);
        newTok.approve(address(v4Launcher), type(uint256).max);
        otherTok.approve(address(locker), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(buyer);
        weth.approve(address(indexLauncher), type(uint256).max);
        usdc.approve(address(indexLauncher), type(uint256).max);
        wbtc.approve(address(indexLauncher), type(uint256).max);
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------
    // Standalone Cliff, Linear Vesting & Permanent Lock Tests
    // -------------------------------------------------------------------------

    function testStandaloneCliffAndLinearVesting() public {
        uint64 cliff = 30 days;
        uint64 vest = 120 days;
        uint256 amt = 1_000_000e18;

        vm.prank(creator);
        uint256 id =
            locker.createLock(address(newTok), teamBeneficiary, amt, 0, cliff, vest, false);

        assertEq(locker.vestedAmount(id), 0);
        assertEq(locker.claimableAmount(id), 0);

        // Before cliff: claim reverts NothingToClaim.
        vm.warp(vm.getBlockTimestamp() + cliff - 1);
        vm.prank(teamBeneficiary);
        vm.expectRevert(TeamTokenLocker.NothingToClaim.selector);
        locker.claim(id, teamBeneficiary);

        // At 25% of linear vesting (cliff + 30 days): 250,000 TEAM claimable.
        vm.warp(vm.getBlockTimestamp() + 1 + 30 days);
        assertEq(locker.claimableAmount(id), 250_000e18);

        // Non-beneficiary cannot claim.
        vm.prank(attacker);
        vm.expectRevert(TeamTokenLocker.NotBeneficiary.selector);
        locker.claim(id, attacker);

        vm.prank(teamBeneficiary);
        uint256 got1 = locker.claim(id, teamBeneficiary);
        assertEq(got1, 250_000e18);
        assertEq(newTok.balanceOf(teamBeneficiary), 250_000e18);
        assertEq(locker.claimableAmount(id), 0);

        // Past full vesting: remaining 750,000 TEAM claimable.
        vm.warp(vm.getBlockTimestamp() + 200 days);
        assertEq(locker.claimableAmount(id), 750_000e18);
        vm.prank(teamBeneficiary);
        uint256 got2 = locker.claim(id, teamBeneficiary);
        assertEq(got2, 750_000e18);
        assertEq(newTok.balanceOf(teamBeneficiary), amt);
        assertEq(newTok.balanceOf(address(locker)), 0);
    }

    function testPureCliffAndPermanentLock() public {
        vm.startPrank(creator);
        uint256 cliffId = locker.createLock(
            address(newTok), teamBeneficiary, 100_000e18, 0, 90 days, 0, false
        );
        uint256 permId =
            locker.createLock(address(newTok), teamBeneficiary, 200_000e18, 0, 0, 0, true);
        vm.stopPrank();

        // Warp 10 years: permanent lock still yields 0; pure cliff yields 100%.
        vm.warp(vm.getBlockTimestamp() + 10 * 365 days);
        assertEq(locker.vestedAmount(permId), 0);
        assertEq(locker.claimableAmount(permId), 0);
        assertEq(locker.claimableAmount(cliffId), 100_000e18);

        vm.prank(teamBeneficiary);
        vm.expectRevert(TeamTokenLocker.NothingToClaim.selector);
        locker.claim(permId, teamBeneficiary);

        vm.prank(teamBeneficiary);
        assertEq(locker.claim(cliffId, teamBeneficiary), 100_000e18);
    }

    function testExtendOnlyLockMidVestingAndConvertToPermanent() public {
        vm.prank(creator);
        uint256 id = locker.createLock(
            address(newTok), teamBeneficiary, 1_000e18, 0, 10 days, 100 days, false
        );

        // Claim 50% at midpoint (cliff + 50 days).
        vm.warp(vm.getBlockTimestamp() + 60 days);
        vm.prank(teamBeneficiary);
        assertEq(locker.claim(id, teamBeneficiary), 500e18);

        // Shortening reverts.
        vm.prank(teamBeneficiary);
        vm.expectRevert(TeamTokenLocker.InvalidSchedule.selector);
        locker.extendLock(id, 10 days, 90 days);

        // Extending vestingDuration to 200 days pauses claimable cleanly (no underflow).
        vm.prank(teamBeneficiary);
        locker.extendLock(id, 10 days, 200 days);
        assertEq(locker.claimableAmount(id), 0);

        // At 150 days past cliff (= 75% of 200d = 750e18), 250e18 more is claimable.
        vm.warp(vm.getBlockTimestamp() + 100 days);
        assertEq(locker.claimableAmount(id), 250e18);
        vm.prank(teamBeneficiary);
        assertEq(locker.claim(id, teamBeneficiary), 250e18);

        // Permanently lock the remaining 250e18 forever.
        vm.prank(teamBeneficiary);
        locker.lockPermanently(id);

        vm.warp(vm.getBlockTimestamp() + 50 * 365 days);
        assertEq(locker.claimableAmount(id), 0);
        vm.prank(teamBeneficiary);
        vm.expectRevert(TeamTokenLocker.LockPermanent.selector);
        locker.extendLock(id, 20 days, 300 days);
    }

    function testTopUpRejectsFeeOnTransferAndTwoStepBeneficiaryHandover() public {
        MockToken fot = new MockToken("Fee Token", "FOT", 18);
        fot.setFeeOnTransfer(true);
        fot.mint(creator, 1_000e18);
        vm.startPrank(creator);
        fot.approve(address(locker), 1_000e18);
        vm.expectRevert(TeamTokenLocker.TransferMismatch.selector);
        locker.createLock(address(fot), teamBeneficiary, 1_000e18, 0, 10 days, 0, false);

        uint256 id =
            locker.createLock(address(newTok), teamBeneficiary, 100e18, 0, 10 days, 0, false);
        // Permissionless top-up.
        locker.topUpLock(id, 50e18);
        vm.stopPrank();
        assertEq(locker.lockOf(id).totalAmount, 150e18);

        // Two-step beneficiary transfer.
        vm.prank(teamBeneficiary);
        locker.nominateBeneficiary(id, newBeneficiary);

        vm.prank(attacker);
        vm.expectRevert(TeamTokenLocker.NotNominee.selector);
        locker.acceptBeneficiary(id);

        vm.prank(newBeneficiary);
        locker.acceptBeneficiary(id);
        assertEq(locker.lockOf(id).beneficiary, newBeneficiary);

        vm.warp(vm.getBlockTimestamp() + 10 days);
        vm.prank(teamBeneficiary);
        vm.expectRevert(TeamTokenLocker.NotBeneficiary.selector);
        locker.claim(id, teamBeneficiary);

        vm.prank(newBeneficiary);
        assertEq(locker.claim(id, newBeneficiary), 150e18);
    }

    // -------------------------------------------------------------------------
    // Fair Launch Integration Tests (IndexFairLaunch & V4FairLaunch)
    // -------------------------------------------------------------------------

    function testIndexFairLaunchLinkedLockActivatesAtGraduationAndBlocksExpiryReclaim() public {
        uint256 launchId = _createIndexLaunch();

        // Wrong token rejected.
        vm.prank(creator);
        vm.expectRevert(TeamTokenLocker.TokenMismatch.selector);
        locker.createLaunchLock(
            TeamTokenLocker.LaunchKind.INDEX_FAIR_LAUNCH,
            launchId,
            address(otherTok),
            teamBeneficiary,
            100_000e18,
            30 days,
            90 days,
            false
        );

        // Lock 200,000 TEAM linked to the ACTIVE IndexFairLaunch.
        vm.prank(creator);
        uint256 lockId = locker.createLaunchLock(
            TeamTokenLocker.LaunchKind.INDEX_FAIR_LAUNCH,
            launchId,
            address(newTok),
            teamBeneficiary,
            200_000e18,
            30 days,
            90 days,
            false
        );

        // While ACTIVE: cannot activate, claim, or reclaim.
        assertEq(locker.vestedAmount(lockId), 0);
        vm.expectRevert(TeamTokenLocker.LaunchNotGraduated.selector);
        locker.activate(lockId);

        vm.prank(creator);
        vm.expectRevert(TeamTokenLocker.LaunchNotExpired.selector);
        locker.reclaimOnExpiry(lockId, creator);

        // Graduate the IndexFairLaunch (buyer fills all 3 quote targets).
        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint64 gradTs = uint64(vm.getBlockTimestamp());
        vm.startPrank(buyer);
        indexLauncher.buy(launchId, address(weth), 200e18, 0, buyer, gradTs);
        indexLauncher.buy(launchId, address(usdc), 300_000e6, 0, buyer, gradTs);
        indexLauncher.buy(launchId, address(wbtc), 10e8, 0, buyer, gradTs);
        vm.stopPrank();
        assertEq(
            uint8(indexLauncher.launchOf(launchId).state),
            uint8(IndexFairLaunch.LaunchState.GRADUATED)
        );

        // Reclaim is permanently impossible once graduated.
        vm.prank(creator);
        vm.expectRevert(TeamTokenLocker.LaunchNotExpired.selector);
        locker.reclaimOnExpiry(lockId, creator);

        // Permissionlessly activate at graduation timestamp.
        locker.activate(lockId);
        assertTrue(locker.lockOf(lockId).activated);
        assertEq(locker.lockOf(lockId).startTime, gradTs);

        // Cliff (30 days) + half vesting (45 days) = 50% claimable.
        vm.warp(gradTs + 30 days + 45 days);
        vm.prank(teamBeneficiary);
        assertEq(locker.claim(lockId, teamBeneficiary), 100_000e18);
    }

    function testV4FairLaunchLinkedLockReclaimsOnExpiry() public {
        uint256 launchId = _createV4Launch();

        vm.prank(creator);
        uint256 lockId = locker.createLaunchLock(
            TeamTokenLocker.LaunchKind.V4_FAIR_LAUNCH,
            launchId,
            address(newTok),
            teamBeneficiary,
            300_000e18,
            60 days,
            180 days,
            false
        );

        // Launch misses target and expires past deadline.
        vm.warp(vm.getBlockTimestamp() + 8 days);
        v4Launcher.expire(launchId);
        assertEq(
            uint8(v4Launcher.launchOf(launchId).state), uint8(V4FairLaunch.LaunchState.EXPIRED)
        );

        // Top-up rejected on expired launch lock.
        vm.prank(creator);
        vm.expectRevert(TeamTokenLocker.LaunchAlreadyExpired.selector);
        locker.topUpLock(lockId, 1e18);

        // Non-depositor cannot reclaim.
        vm.prank(teamBeneficiary);
        vm.expectRevert(TeamTokenLocker.NotDepositor.selector);
        locker.reclaimOnExpiry(lockId, teamBeneficiary);

        // Depositor reclaims 100% cleanly.
        uint256 beforeBal = newTok.balanceOf(creator);
        vm.prank(creator);
        uint256 reclaimed = locker.reclaimOnExpiry(lockId, creator);
        assertEq(reclaimed, 300_000e18);
        assertEq(newTok.balanceOf(creator) - beforeBal, 300_000e18);
        assertTrue(locker.lockOf(lockId).reclaimed);

        // Double reclaim fails.
        vm.prank(creator);
        vm.expectRevert(TeamTokenLocker.AlreadyReclaimed.selector);
        locker.reclaimOnExpiry(lockId, creator);
    }

    // -------------------------------------------------------------------------
    // Fuzz Test: Multi-Claim Solvency & Exact Schedule Bounds
    // -------------------------------------------------------------------------

    function testFuzzLinearVestingAndMultiClaimSolvency(
        uint96 amount,
        uint32 cliff,
        uint32 vest,
        uint32 step1,
        uint32 step2
    ) public {
        uint256 amt = bound(uint256(amount), 1, 1e30);
        uint64 c = uint64(bound(uint256(cliff), 0, 365 days));
        uint64 v = uint64(bound(uint256(vest), 1, 4 * 365 days));
        uint64 s1 = uint64(bound(uint256(step1), 0, 5 * 365 days));
        uint64 s2 = uint64(bound(uint256(step2), 0, 5 * 365 days));

        newTok.mint(creator, amt);
        vm.prank(creator);
        uint256 id = locker.createLock(address(newTok), teamBeneficiary, amt, 0, c, v, false);

        uint256 totalGot;
        vm.warp(vm.getBlockTimestamp() + s1);
        uint256 c1 = locker.claimableAmount(id);
        if (c1 != 0) {
            vm.prank(teamBeneficiary);
            totalGot += locker.claim(id, teamBeneficiary);
        }

        vm.warp(vm.getBlockTimestamp() + s2);
        uint256 c2 = locker.claimableAmount(id);
        if (c2 != 0) {
            vm.prank(teamBeneficiary);
            totalGot += locker.claim(id, teamBeneficiary);
        }

        // Advance past full vesting and claim remainder.
        vm.warp(vm.getBlockTimestamp() + uint256(c) + v + 1);
        uint256 c3 = locker.claimableAmount(id);
        if (c3 != 0) {
            vm.prank(teamBeneficiary);
            totalGot += locker.claim(id, teamBeneficiary);
        }

        assertEq(totalGot, amt);
        assertEq(locker.claimableAmount(id), 0);
        assertEq(newTok.balanceOf(address(locker)), 0);
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    function _createIndexLaunch() internal returns (uint256) {
        address[4] memory rawT = [address(newTok), address(usdc), address(wbtc), address(weth)];
        uint256[4] memory rawW = [uint256(40e16), 20e16, 20e16, 20e16];
        uint128[4] memory rawQ = [uint128(0), 200_000e6, 4e8, 100e18];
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
        address[] memory tokens = new address[](4);
        uint256[] memory weights = new uint256[](4);
        uint128[] memory targets = new uint128[](4);
        uint128[] memory zeros = new uint128[](4);
        for (uint256 i; i < 4; i++) {
            tokens[i] = rawT[i];
            weights[i] = rawW[i];
            targets[i] = rawQ[i];
        }

        IndexFairLaunch.LaunchParams memory p = IndexFairLaunch.LaunchParams({
            poolName: "Team Index",
            poolSymbol: "TIDX",
            tokens: tokens,
            weights: weights,
            quoteTargets: targets,
            poolSwapFee: SWAP_FEE,
            newToken: address(newTok),
            postHook: address(daoHook),
            hookGas: 0,
            postHookMode: IndexFairLaunch.PostHookMode.DAO_TREASURY,
            deadline: uint64(vm.getBlockTimestamp() + 7 days),
            lpUnlockTime: indexLauncher.PERMANENT_LOCK(),
            lpRecipient: daoManager,
            treasuryRecipient: treasury,
            launchpadRecipient: address(0),
            lpQuoteBps: 10_000,
            bufferQuoteBps: 0,
            treasuryQuoteBps: 0,
            minGraduationBps: 0,
            burnUnsold: true,
            feeDecayDuration: 0,
            startFeeBps: 100,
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
        IndexFairLaunch.DaoPostConfig memory d = IndexFairLaunch.DaoPostConfig({
            daoManager: daoManager,
            recipient: BURN,
            mode: DaoTreasuryHook.Mode.BURN_OR_RETIRE,
            absorptionBps: 8000,
            maxPremiumBps: 10_000,
            rewardSplitBps: 0,
            twapWindow: 1 hours,
            stakeLpInHook: true,
            autoHarvest: false,
            minHarvestBps: 0,
            maxPerSwap: zeros,
            maxPerDay: zeros
        });

        vm.prank(creator);
        return indexLauncher.createLaunch(p, d);
    }

    function _createV4Launch() internal returns (uint256) {
        V4FairLaunch.V4LaunchParams memory p = V4FairLaunch.V4LaunchParams({
            newToken: address(newTok),
            quoteToken: address(0),
            v4Fee: 3000,
            v4TickSpacing: 60,
            v4Hooks: address(0),
            tickLower: 0,
            tickUpper: 0,
            callHookInit: false,
            hookInitData: "",
            graduationHookData: "",
            deadline: uint64(vm.getBlockTimestamp() + 7 days),
            lpUnlockTime: v4Launcher.PERMANENT_LOCK(),
            lpOwner: daoManager,
            lpLocker: address(0),
            treasuryRecipient: treasury,
            launchpadRecipient: address(0),
            linkedDaoHook: address(0),
            linkedIndexPool: address(0),
            lpQuoteBps: 10_000,
            bufferQuoteBps: 0,
            treasuryQuoteBps: 0,
            minGraduationBps: 0,
            burnUnsold: true,
            feeDecayDuration: 0,
            startFeeBps: 100,
            baseFeeBps: 100,
            sellFeeBps: 0,
            launchpadFeeBps: 0,
            walletCapDuration: 0,
            maxBuyPerWallet: 0,
            quoteTarget: 100 ether,
            saleAllocation: 200_000e18
        });

        vm.prank(creator);
        return v4Launcher.createLaunch(p);
    }
}
