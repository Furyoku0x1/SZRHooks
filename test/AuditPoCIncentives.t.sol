// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexFairLaunch } from "../src/IndexFairLaunch.sol";
import { IncentiveHub } from "../src/IncentiveHub.sol";
import { TeamTokenLocker } from "../src/TeamTokenLocker.sol";
import { MerkleIncentiveProgram } from "../src/programs/MerkleIncentiveProgram.sol";
import { SignedIncentiveProgram } from "../src/programs/SignedIncentiveProgram.sol";
import { IncentiveHubTest } from "./IncentiveHub.t.sol";
import { TeamTokenLockerTest } from "./TeamTokenLocker.t.sol";

/// Regression tests for the incentive-contract audit findings (M-1, M-2, L-1..L-4).
contract AuditPoCLockerAutoActivate is TeamTokenLockerTest {
    /// L-1: `claim` on a graduated, unactivated launch lock starts the clock and keeps it started.
    function testClaimActivatesLaunchLock() public {
        uint256 launchId = _createIndexLaunch();
        vm.prank(creator);
        uint256 lockId = locker.createLaunchLock(
            TeamTokenLocker.LaunchKind.INDEX_FAIR_LAUNCH,
            launchId,
            address(newTok),
            teamBeneficiary,
            200_000e18,
            0,
            90 days,
            false
        );

        uint64 ts = uint64(vm.getBlockTimestamp());
        vm.startPrank(buyer);
        indexLauncher.buy(launchId, address(weth), 200e18, 0, buyer, ts);
        indexLauncher.buy(launchId, address(usdc), 300_000e6, 0, buyer, ts);
        indexLauncher.buy(launchId, address(wbtc), 10e8, 0, buyer, ts);
        vm.stopPrank();

        vm.prank(teamBeneficiary);
        assertEq(locker.claim(lockId, teamBeneficiary), 0);
        assertTrue(locker.lockOf(lockId).activated);

        vm.warp(ts + 45 days);
        vm.prank(teamBeneficiary);
        assertEq(locker.claim(lockId, teamBeneficiary), 100_000e18);
    }

    /// L-4: only a launch's creator can create a vault linked to it.
    function testOnlyCreatorLinksVaultToLaunch() public {
        IncentiveHub hub =
            new IncentiveHub(protocol, address(locker), address(indexLauncher), address(0));
        uint256 launchId = _createIndexLaunch();
        vm.prank(attacker);
        vm.expectRevert(IncentiveHub.InvalidLauncher.selector);
        hub.createVault(attacker, IncentiveHub.LaunchKind.INDEX_FAIR_LAUNCH, launchId);
        vm.prank(creator);
        hub.createVault(daoManager, IncentiveHub.LaunchKind.INDEX_FAIR_LAUNCH, launchId);
    }

    /// A team links its lock to a throwaway second launch of the same token, lets that one
    /// expire, and takes the "non-revocable" tokens back although the real launch graduated.
    function testDummyLaunchCannotMakeLockRevocable() public {
        uint256 real = _createIndexLaunch();
        uint256 dummy = _createIndexLaunch();
        vm.prank(creator);
        uint256 lockId = locker.createLaunchLock(
            TeamTokenLocker.LaunchKind.INDEX_FAIR_LAUNCH,
            dummy,
            address(newTok),
            teamBeneficiary,
            200_000e18,
            30 days,
            90 days,
            false
        );

        uint64 ts = uint64(vm.getBlockTimestamp());
        vm.startPrank(buyer);
        indexLauncher.buy(real, address(weth), 200e18, 0, buyer, ts);
        indexLauncher.buy(real, address(usdc), 300_000e6, 0, buyer, ts);
        indexLauncher.buy(real, address(wbtc), 10e8, 0, buyer, ts);
        vm.stopPrank();
        assertEq(
            uint8(indexLauncher.launchOf(real).state),
            uint8(IndexFairLaunch.LaunchState.GRADUATED)
        );

        vm.warp(ts + 7 days + 1);
        indexLauncher.expire(dummy);
        uint256 before = newTok.balanceOf(creator);
        vm.prank(creator);
        vm.expectRevert(TeamTokenLocker.LaunchNotExpired.selector);
        locker.reclaimOnExpiry(lockId, creator);
        assertEq(newTok.balanceOf(creator), before);

        // The lock vests instead.
        locker.activate(lockId);
        assertTrue(locker.lockOf(lockId).activated);
    }
}

contract AuditPoCIncentiveHub is IncentiveHubTest {
    function _handover(uint256 vaultId, address from, address to) internal {
        vm.prank(from);
        hub.nominateManager(vaultId, to);
        vm.prank(to);
        hub.acceptManager(vaultId);
    }

    /// The default Merkle distributor is the manager at attach time; it survives a handover.
    function testOldManagerCannotPublishRootsAfterHandover() public {
        uint256 vaultId = hub.createVault(teamA, IncentiveHub.LaunchKind.NONE, 0);
        vm.startPrank(teamA);
        hub.fundVault(vaultId, address(daoTok), 100_000e18);
        uint256 progId = hub.addProgram(
            vaultId,
            address(merkleProgram),
            address(daoTok),
            100_000e18,
            0,
            uint64(vm.getBlockTimestamp() + 30 days),
            ""
        );
        vm.stopPrank();

        _handover(vaultId, teamA, teamANewMgr);
        assertEq(hub.programManagerOf(progId), teamANewMgr);

        // teamA no longer manages the vault, yet publishes a root paying the whole budget out.
        bytes32 root = merkleProgram.leafOf(progId, attacker, 100_000e18);
        vm.prank(teamA);
        vm.expectRevert(MerkleIncentiveProgram.NotDistributor.selector);
        merkleProgram.proposeRoot(progId, root, bytes32(0));
        vm.prank(teamANewMgr);
        merkleProgram.proposeRoot(progId, root, bytes32(0));
    }

    /// Same for the default voucher signer.
    function testOldManagerVouchersDieAtHandover() public {
        uint256 vaultId = hub.createVault(signer, IncentiveHub.LaunchKind.NONE, 0);
        vm.prank(teamA);
        hub.fundVault(vaultId, address(usdc), 50_000e6);
        vm.prank(signer);
        uint256 progId = hub.addProgram(
            vaultId,
            address(signedProgram),
            address(usdc),
            50_000e6,
            0,
            uint64(vm.getBlockTimestamp() + 30 days),
            ""
        );

        _handover(vaultId, signer, teamANewMgr);

        SignedIncentiveProgram.Voucher memory v = SignedIncentiveProgram.Voucher({
            programId: progId,
            recipient: attacker,
            amount: 50_000e6,
            nonce: 1,
            deadline: uint64(vm.getBlockTimestamp() + 1 days)
        });
        bytes memory sig = _signVoucher(v, signerPk);
        vm.expectRevert(SignedIncentiveProgram.InvalidSignature.selector);
        signedProgram.claim(v, sig);
    }

    /// L-2: a mistaken or compromised program can be ended early; the budget frees after the grace.
    function testBudgetRecoverableByEndingEarly() public {
        uint256 vaultId = hub.createVault(teamA, IncentiveHub.LaunchKind.NONE, 0);
        vm.startPrank(teamA);
        hub.fundVault(vaultId, address(daoTok), 100_000e18);
        uint256 progId = hub.addProgram(
            vaultId,
            address(merkleProgram),
            address(daoTok),
            100_000e18,
            0,
            type(uint64).max,
            ""
        );
        hub.setProgramActive(progId, false);
        uint64 nowTs = uint64(vm.getBlockTimestamp());
        hub.setProgramEndTime(progId, nowTs);
        vm.expectRevert(IncentiveHub.ProgramNotEnded.selector);
        hub.reclaimUnused(progId);
        vm.warp(nowTs + hub.CLAIM_GRACE());
        assertEq(hub.reclaimUnused(progId), 100_000e18);
        vm.stopPrank();
    }

    /// L-3: rewards in an active root stay claimable for `CLAIM_GRACE` after `endTime`.
    function testEarnedRewardsClaimableDuringGrace() public {
        uint256 vaultId = hub.createVault(teamA, IncentiveHub.LaunchKind.NONE, 0);
        uint64 endTs = uint64(vm.getBlockTimestamp() + 30 days);
        vm.startPrank(teamA);
        hub.fundVault(vaultId, address(daoTok), 100_000e18);
        uint256 progId = hub.addProgram(
            vaultId, address(merkleProgram), address(daoTok), 100_000e18, 0, endTs, ""
        );
        merkleProgram.proposeRoot(
            progId, merkleProgram.leafOf(progId, alice, 1_000e18), bytes32(0)
        );
        vm.stopPrank();

        vm.warp(endTs);
        vm.prank(teamA);
        vm.expectRevert(IncentiveHub.ProgramNotEnded.selector);
        hub.reclaimUnused(progId);
        merkleProgram.claim(progId, alice, 1_000e18, new bytes32[](0));
        assertEq(daoTok.balanceOf(alice), 1_000e18);

        vm.warp(endTs + hub.CLAIM_GRACE());
        vm.prank(teamA);
        assertEq(hub.reclaimUnused(progId), 99_000e18);
    }
}
