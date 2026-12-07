// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { IncentiveHub } from "../src/IncentiveHub.sol";
import { TeamTokenLocker } from "../src/TeamTokenLocker.sol";
import { IIncentiveProgram } from "../src/interfaces/IIncentiveProgram.sol";
import { MerkleIncentiveProgram } from "../src/programs/MerkleIncentiveProgram.sol";
import { SignedIncentiveProgram } from "../src/programs/SignedIncentiveProgram.sol";
import { MockToken } from "./DaoTreasuryHook.t.sol";

/// @notice Bespoke custom activity program demonstrating a team-specific program approved via
/// `setVaultProgramApproved`: pays a fixed reward per verified on-chain milestone.
contract MockBespokeActivityProgram is IIncentiveProgram {
    IncentiveHub public immutable hub;
    mapping(uint256 programId => uint256) public rewardPerAction;
    mapping(uint256 programId => mapping(address user => bool)) public completed;

    constructor(IncentiveHub hub_) {
        hub = hub_;
    }

    function onProgramAttached(
        uint256 programId,
        uint256,
        address,
        address,
        uint256,
        uint64,
        uint64,
        bytes calldata initData
    ) external override {
        require(msg.sender == address(hub), "not hub");
        rewardPerAction[programId] = abi.decode(initData, (uint256));
    }

    function onBudgetIncreased(uint256, uint256, uint256) external view override {
        require(msg.sender == address(hub), "not hub");
    }

    function onProgramActiveChanged(uint256, bool) external view override {
        require(msg.sender == address(hub), "not hub");
    }

    function recordActivityAndPay(uint256 programId, address user) external {
        require(msg.sender == hub.programManagerOf(programId), "not manager");
        require(!completed[programId][user], "already paid");
        completed[programId][user] = true;
        hub.payout(programId, user, rewardPerAction[programId]);
    }
}

/// @notice Adversarial custom program that burns all gas / reverts on pause and tries to overdraw.
contract MaliciousProgram is IIncentiveProgram {
    IncentiveHub public immutable hub;

    constructor(IncentiveHub hub_) {
        hub = hub_;
    }

    function onProgramAttached(
        uint256,
        uint256,
        address,
        address,
        uint256,
        uint64,
        uint64,
        bytes calldata
    ) external pure override { }

    function onBudgetIncreased(uint256, uint256, uint256) external pure override { }

    function onProgramActiveChanged(uint256, bool) external pure override {
        // Attempt to block pausing by reverting.
        revert("cannot pause me");
    }

    function attemptDrain(uint256 programId, address to, uint256 amount) external {
        hub.payout(programId, to, amount);
    }
}

/// @notice Minimal ERC-1271 smart-wallet signer to verify smart contract signers in SignedIncentiveProgram.
contract MockERC1271Signer {
    address public owner;

    constructor(address owner_) {
        owner = owner_;
    }

    function isValidSignature(bytes32 hash, bytes memory sig) external view returns (bytes4) {
        if (sig.length != 65) return 0xffffffff;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(sig, 32))
            s := mload(add(sig, 64))
            v := byte(0, mload(add(sig, 96)))
        }
        return ecrecover(hash, v, r, s) == owner ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

contract IncentiveHubTest is Test {
    TeamTokenLocker internal locker;
    IncentiveHub internal hub;
    MerkleIncentiveProgram internal merkleProgram;
    SignedIncentiveProgram internal signedProgram;
    MockBespokeActivityProgram internal bespokeProgram;
    MaliciousProgram internal evilProgram;

    MockToken internal daoTok;
    MockToken internal usdc;

    address internal curator = makeAddr("curator");
    address internal newCurator = makeAddr("newCurator");
    address internal teamA = makeAddr("teamA");
    address internal teamANewMgr = makeAddr("teamANewMgr");
    address internal teamB = makeAddr("teamB");
    address internal distributor = makeAddr("distributor");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal relayer = makeAddr("relayer");
    address internal attacker = makeAddr("attacker");

    uint256 internal signerPk = 0xA11CE;
    address internal signer;

    function setUp() public {
        vm.warp(1_700_000_000);
        signer = vm.addr(signerPk);

        locker = new TeamTokenLocker(address(0), address(0));
        hub = new IncentiveHub(curator, address(locker), address(0), address(0));

        merkleProgram = new MerkleIncentiveProgram(hub);
        signedProgram = new SignedIncentiveProgram(hub);
        bespokeProgram = new MockBespokeActivityProgram(hub);
        evilProgram = new MaliciousProgram(hub);

        // Curator approves reusable programs globally.
        vm.startPrank(curator);
        hub.setProgramApproved(address(merkleProgram), true);
        hub.setProgramApproved(address(signedProgram), true);
        vm.stopPrank();

        daoTok = new MockToken("DAO Token", "DAO", 18);
        usdc = new MockToken("USD Coin", "USDC", 6);

        daoTok.mint(teamA, 2_000_000e18);
        usdc.mint(teamA, 500_000e6);
        daoTok.mint(teamB, 1_000_000e18);

        vm.startPrank(teamA);
        daoTok.approve(address(hub), type(uint256).max);
        usdc.approve(address(hub), type(uint256).max);
        vm.stopPrank();

        vm.prank(teamB);
        daoTok.approve(address(hub), type(uint256).max);
    }

    // -------------------------------------------------------------------------
    // Vault Lifecycle, Delayed Program Attachment & Registry Governance
    // -------------------------------------------------------------------------

    function testVaultFundedUpfrontAndProgramsAddedLaterWithPerVaultBespokeApproval() public {
        // 1. Team A creates a vault with NO programs yet and funds two reward tokens.
        uint256 vaultA = hub.createVault(teamA, IncentiveHub.LaunchKind.NONE, 0);
        uint256 vaultB = hub.createVault(teamB, IncentiveHub.LaunchKind.NONE, 0);

        vm.startPrank(teamA);
        hub.fundVault(vaultA, address(daoTok), 500_000e18);
        hub.fundVault(vaultA, address(usdc), 100_000e6);
        vm.stopPrank();

        assertEq(hub.unallocated(vaultA, address(daoTok)), 500_000e18);
        assertEq(hub.unallocated(vaultA, address(usdc)), 100_000e6);

        // 2. Weeks later, Team A wants to run a bespoke custom program not globally approved.
        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint64 endTs = uint64(vm.getBlockTimestamp() + 30 days);

        // Unapproved program reverts.
        vm.prank(teamA);
        vm.expectRevert(IncentiveHub.ProgramNotApproved.selector);
        hub.addProgram(
            vaultA,
            address(bespokeProgram),
            address(daoTok),
            50_000e18,
            0,
            endTs,
            abi.encode(500e18)
        );

        // Curator approves the bespoke program specifically for Team A's vault only.
        vm.prank(curator);
        hub.setVaultProgramApproved(vaultA, address(bespokeProgram), true);

        // Team B STILL cannot attach Team A's bespoke program!
        vm.prank(teamB);
        hub.fundVault(vaultB, address(daoTok), 100_000e18);
        vm.prank(teamB);
        vm.expectRevert(IncentiveHub.ProgramNotApproved.selector);
        hub.addProgram(
            vaultB,
            address(bespokeProgram),
            address(daoTok),
            10_000e18,
            0,
            endTs,
            abi.encode(100e18)
        );

        // Team A attaches the bespoke program cleanly and rewards Alice.
        vm.prank(teamA);
        uint256 progId = hub.addProgram(
            vaultA,
            address(bespokeProgram),
            address(daoTok),
            50_000e18,
            0,
            endTs,
            abi.encode(500e18)
        );
        assertEq(hub.unallocated(vaultA, address(daoTok)), 450_000e18);

        vm.prank(teamA);
        bespokeProgram.recordActivityAndPay(progId, alice);
        assertEq(daoTok.balanceOf(alice), 500e18);
        assertEq(hub.remainingBudget(progId), 49_500e18);

        // Two-step manager rotation propagates live into the attached program!
        vm.prank(teamA);
        hub.nominateManager(vaultA, teamANewMgr);
        vm.prank(teamANewMgr);
        hub.acceptManager(vaultA);

        vm.prank(teamA);
        vm.expectRevert("not manager");
        bespokeProgram.recordActivityAndPay(progId, bob);

        vm.prank(teamANewMgr);
        bespokeProgram.recordActivityAndPay(progId, bob);
        assertEq(daoTok.balanceOf(bob), 500e18);
    }

    function testCuratorTwoStepTransferAndRejectsFeeOnTransfer() public {
        vm.prank(curator);
        hub.nominateCurator(newCurator);
        vm.prank(attacker);
        vm.expectRevert(IncentiveHub.NotNominee.selector);
        hub.acceptCurator();
        vm.prank(newCurator);
        hub.acceptCurator();
        assertEq(hub.curator(), newCurator);

        uint256 vaultId = hub.createVault(teamA, IncentiveHub.LaunchKind.NONE, 0);
        MockToken fot = new MockToken("Fee Token", "FOT", 18);
        fot.setFeeOnTransfer(true);
        fot.mint(teamA, 1_000e18);
        vm.startPrank(teamA);
        fot.approve(address(hub), 1_000e18);
        vm.expectRevert(IncentiveHub.TransferMismatch.selector);
        hub.fundVault(vaultId, address(fot), 1_000e18);
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------
    // MerkleIncentiveProgram (Multi-Epoch, Timelock, Vested Claims, Replay Guard)
    // -------------------------------------------------------------------------

    function testMerkleProgramMultiEpochTimelockAndVestedClaims() public {
        uint256 vaultId = hub.createVault(teamA, IncentiveHub.LaunchKind.NONE, 0);
        vm.startPrank(teamA);
        hub.fundVault(vaultId, address(daoTok), 300_000e18);

        uint64 endTs = uint64(vm.getBlockTimestamp() + 60 days);
        // Attach Merkle program with 1-day rootDelay + 30-day linear vesting into TeamTokenLocker.
        uint256 progId = hub.addProgram(
            vaultId,
            address(merkleProgram),
            address(daoTok),
            200_000e18,
            0,
            endTs,
            abi.encode(
                MerkleIncentiveProgram.InitParams({
                    distributor: distributor,
                    rootDelay: 1 days,
                    cliffDuration: 0,
                    vestingDuration: 30 days
                })
            )
        );
        vm.stopPrank();

        // Build 2-leaf Epoch 1 tree: Alice = 10,000 DAO, Bob = 25,000 DAO.
        bytes32 leafA1 = merkleProgram.leafOf(progId, alice, 10_000e18);
        bytes32 leafB1 = merkleProgram.leafOf(progId, bob, 25_000e18);
        bytes32 root1 = _hashPair(leafA1, leafB1);

        // Distributor proposes root1; cannot activate before rootDelay.
        vm.prank(distributor);
        merkleProgram.proposeRoot(progId, root1, keccak256("epoch-1"));

        vm.expectRevert(MerkleIncentiveProgram.RootNotReady.selector);
        merkleProgram.activateRoot(progId);

        // Manager can cancel a bad proposal; re-propose and activate after 1 day.
        vm.prank(teamA);
        merkleProgram.cancelPendingRoot(progId);

        vm.prank(distributor);
        merkleProgram.proposeRoot(progId, root1, keccak256("epoch-1-fixed"));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        merkleProgram.activateRoot(progId);
        assertEq(merkleProgram.configOf(progId).epoch, 1);

        // Relayer claims for Alice -> creates a 30-day linear vesting lock for Alice!
        bytes32[] memory proofA1 = new bytes32[](1);
        proofA1[0] = leafB1;
        vm.prank(relayer);
        (uint256 owed1, uint256 lockId1) =
            merkleProgram.claim(progId, alice, 10_000e18, proofA1);
        assertEq(owed1, 10_000e18);
        assertEq(locker.lockOf(lockId1).beneficiary, alice);
        assertEq(locker.lockOf(lockId1).totalAmount, 10_000e18);

        // Duplicate claim reverts.
        vm.expectRevert(MerkleIncentiveProgram.NothingToClaim.selector);
        merkleProgram.claim(progId, alice, 10_000e18, proofA1);

        // Halfway through Alice's 30-day vesting lock, Alice claims 5,000 DAO from locker.
        vm.warp(vm.getBlockTimestamp() + 15 days);
        vm.prank(alice);
        assertEq(locker.claim(lockId1, alice), 5_000e18);

        // Epoch 2 cumulative root: Alice = 18,000 DAO (+8,000), Bob = 25,000 DAO.
        bytes32 leafA2 = merkleProgram.leafOf(progId, alice, 18_000e18);
        bytes32 root2 = _hashPair(leafA2, leafB1);
        vm.prank(distributor);
        merkleProgram.proposeRoot(progId, root2, keccak256("epoch-2"));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        merkleProgram.activateRoot(progId);

        (uint256 owed2, uint256 lockId2) =
            merkleProgram.claim(progId, alice, 18_000e18, proofA1);
        assertEq(owed2, 8_000e18);
        assertEq(locker.lockOf(lockId2).totalAmount, 8_000e18);

        // Cross-program proof replay fails on a second program with the same root.
        vm.prank(teamA);
        uint256 progId2 = hub.addProgram(
            vaultId, address(merkleProgram), address(daoTok), 50_000e18, 0, endTs, ""
        );
        vm.prank(teamA);
        merkleProgram.proposeRoot(progId2, root2, bytes32(0));
        vm.expectRevert(MerkleIncentiveProgram.InvalidProof.selector);
        merkleProgram.claim(progId2, alice, 18_000e18, proofA1);
    }

    // -------------------------------------------------------------------------
    // SignedIncentiveProgram (EIP-712 EOA + ERC-1271 Signers, Caps & Replay Guard)
    // -------------------------------------------------------------------------

    function testSignedProgramEip712VouchersCapsAndErc1271Signer() public {
        uint256 vaultId = hub.createVault(teamA, IncentiveHub.LaunchKind.NONE, 0);
        vm.startPrank(teamA);
        hub.fundVault(vaultId, address(usdc), 100_000e6);
        uint64 endTs = uint64(vm.getBlockTimestamp() + 30 days);
        uint256 progId = hub.addProgram(
            vaultId,
            address(signedProgram),
            address(usdc),
            50_000e6,
            0,
            endTs,
            abi.encode(
                SignedIncentiveProgram.InitParams({
                    signer: signer, maxPerClaim: 2_000e6, cliffDuration: 0, vestingDuration: 0
                })
            )
        );
        vm.stopPrank();

        // Valid voucher for 1,500 USDC.
        SignedIncentiveProgram.Voucher memory v = SignedIncentiveProgram.Voucher({
            programId: progId,
            recipient: alice,
            amount: 1_500e6,
            nonce: 1,
            deadline: uint64(vm.getBlockTimestamp() + 1 days)
        });
        bytes memory sig = _signVoucher(v, signerPk);

        vm.prank(relayer);
        signedProgram.claim(v, sig);
        assertEq(usdc.balanceOf(alice), 1_500e6);

        // Replay reverts.
        vm.expectRevert(SignedIncentiveProgram.NonceAlreadyUsed.selector);
        signedProgram.claim(v, sig);

        // Voucher exceeding maxPerClaim reverts.
        SignedIncentiveProgram.Voucher memory tooBig = SignedIncentiveProgram.Voucher({
            programId: progId,
            recipient: bob,
            amount: 2_500e6,
            nonce: 2,
            deadline: uint64(vm.getBlockTimestamp() + 1 days)
        });
        bytes memory tooBigSig = _signVoucher(tooBig, signerPk);
        vm.expectRevert(SignedIncentiveProgram.ExceedsMaxPerClaim.selector);
        signedProgram.claim(tooBig, tooBigSig);

        // Rotate signer to an ERC-1271 smart contract wallet and verify signature works!
        MockERC1271Signer smartSigner = new MockERC1271Signer(signer);
        vm.prank(teamA);
        signedProgram.setSigner(progId, address(smartSigner));

        SignedIncentiveProgram.Voucher memory v2 = SignedIncentiveProgram.Voucher({
            programId: progId,
            recipient: bob,
            amount: 1_000e6,
            nonce: 3,
            deadline: uint64(vm.getBlockTimestamp() + 1 days)
        });
        bytes memory sig2 = _signVoucher(v2, signerPk);
        signedProgram.claim(v2, sig2);
        assertEq(usdc.balanceOf(bob), 1_000e6);
    }

    // -------------------------------------------------------------------------
    // Adversarial Tests: Budget Isolation, Pause Immunity & Reclaim Window
    // -------------------------------------------------------------------------

    function testMaliciousProgramCannotBlockPauseOrOverdrawOtherBudgets() public {
        uint256 vaultA = hub.createVault(teamA, IncentiveHub.LaunchKind.NONE, 0);
        uint256 vaultB = hub.createVault(teamB, IncentiveHub.LaunchKind.NONE, 0);

        vm.prank(teamA);
        hub.fundVault(vaultA, address(daoTok), 100_000e18);
        vm.prank(teamB);
        hub.fundVault(vaultB, address(daoTok), 200_000e18);

        vm.prank(curator);
        hub.setVaultProgramApproved(vaultA, address(evilProgram), true);

        uint64 endTs = uint64(vm.getBlockTimestamp() + 10 days);
        vm.prank(teamA);
        uint256 evilId = hub.addProgram(
            vaultA, address(evilProgram), address(daoTok), 10_000e18, 0, endTs, ""
        );

        // Evil program cannot draw even 1 wei above its 10,000 allocation (vaultA unallocated & vaultB safe).
        vm.expectRevert(IncentiveHub.BudgetExceeded.selector);
        evilProgram.attemptDrain(evilId, attacker, 10_001e18);

        // Evil program draws 4,000; manager spots abuse and pauses it immediately despite reverting hook!
        evilProgram.attemptDrain(evilId, attacker, 4_000e18);
        vm.prank(teamA);
        hub.setProgramActive(evilId, false);
        assertFalse(hub.programOf(evilId).active);

        vm.expectRevert(IncentiveHub.ProgramInactive.selector);
        evilProgram.attemptDrain(evilId, attacker, 1e18);

        // Manager cannot reclaim before endTime + CLAIM_GRACE; after it, exact 6,000 unused returns to vaultA.
        vm.warp(endTs);
        vm.prank(teamA);
        vm.expectRevert(IncentiveHub.ProgramNotEnded.selector);
        hub.reclaimUnused(evilId);

        vm.warp(endTs + hub.CLAIM_GRACE());
        vm.prank(teamA);
        uint256 unused = hub.reclaimUnused(evilId);
        assertEq(unused, 6_000e18);
        assertEq(hub.unallocated(vaultA, address(daoTok)), 96_000e18);
        assertEq(hub.unallocated(vaultB, address(daoTok)), 200_000e18);

        // Manager withdraws unallocated safely; vaultB funds untouched.
        vm.prank(teamA);
        hub.withdrawUnallocated(vaultA, address(daoTok), teamA, 96_000e18);
        assertEq(daoTok.balanceOf(address(hub)), 200_000e18);
    }

    // -------------------------------------------------------------------------
    // Fuzz Test: Multi-Vault & Multi-Program Solvency Conservation
    // -------------------------------------------------------------------------

    function testFuzzMultiVaultProgramBudgetSolvency(
        uint96 fundA,
        uint96 fundB,
        uint16 allocPctA,
        uint16 spendPctA,
        uint16 addPctA
    ) public {
        uint256 fA = bound(uint256(fundA), 10e18, 500_000e18);
        uint256 fB = bound(uint256(fundB), 10e18, 500_000e18);
        uint256 bA = fA * bound(uint256(allocPctA), 100, 5000) / 10_000;
        uint256 addA = (fA - bA) * bound(uint256(addPctA), 0, 5000) / 10_000;
        uint256 sA = (bA + addA) * bound(uint256(spendPctA), 1, 10_000) / 10_000;

        uint256 vaultA = hub.createVault(teamA, IncentiveHub.LaunchKind.NONE, 0);
        uint256 vaultB = hub.createVault(teamB, IncentiveHub.LaunchKind.NONE, 0);

        vm.prank(teamA);
        hub.fundVault(vaultA, address(daoTok), fA);
        vm.prank(teamB);
        hub.fundVault(vaultB, address(daoTok), fB);

        uint64 endTs = uint64(vm.getBlockTimestamp() + 14 days);
        vm.startPrank(teamA);
        uint256 progId = hub.addProgram(
            vaultA,
            address(signedProgram),
            address(daoTok),
            bA,
            0,
            endTs,
            abi.encode(SignedIncentiveProgram.InitParams(signer, 0, 0, 0))
        );
        if (addA != 0) hub.increaseProgramBudget(progId, addA);
        vm.stopPrank();

        SignedIncentiveProgram.Voucher memory v = SignedIncentiveProgram.Voucher({
            programId: progId, recipient: alice, amount: sA, nonce: 1, deadline: endTs
        });
        signedProgram.claim(v, _signVoucher(v, signerPk));

        vm.warp(endTs + hub.CLAIM_GRACE());
        vm.prank(teamA);
        hub.reclaimUnused(progId);

        assertEq(hub.unallocated(vaultA, address(daoTok)), fA - sA);
        assertEq(hub.unallocated(vaultB, address(daoTok)), fB);
        assertEq(daoTok.balanceOf(address(hub)), (fA - sA) + fB);
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function _signVoucher(SignedIncentiveProgram.Voucher memory v, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = signedProgram.voucherDigest(v);
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, vv);
    }
}
