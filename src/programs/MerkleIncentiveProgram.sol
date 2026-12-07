// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { MerkleProofLib } from "solady/utils/MerkleProofLib.sol";
import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { IncentiveHub } from "../IncentiveHub.sol";
import { IIncentiveProgram } from "../interfaces/IIncentiveProgram.sol";

/// @notice Reusable cumulative Merkle-root incentive program for `IncentiveHub`.
/// @dev One deployment serves unlimited vaults and `programId`s. Teams (or their designated
/// `distributor` indexer) publish cumulative Merkle roots rewarding ANY activity they choose—
/// trading volume, LP depth, holding duration, quests, referrals, or leaderboard epochs.
/// Supports an optional `rootDelay` public verification timelock and optional vested payouts
/// routed straight into `TeamTokenLocker` via `IncentiveHub.payoutLocked()`.
contract MerkleIncentiveProgram is IIncentiveProgram, ReentrancyGuardTransient {
    struct InitParams {
        /// Extra address authorized to propose Merkle roots (`0x0` = live vault manager only).
        address distributor;
        /// Optional delay in seconds before a newly proposed root becomes claimable (`0` = instant).
        uint64 rootDelay;
        /// Optional cliff duration for vested reward claims (`0` with `vestingDuration == 0` = liquid).
        uint64 cliffDuration;
        /// Optional linear vesting duration after cliff for vested reward claims.
        uint64 vestingDuration;
    }

    struct ProgramConfig {
        bool initialized;
        address distributor;
        uint64 rootDelay;
        uint64 cliffDuration;
        uint64 vestingDuration;
        uint64 epoch;
        bytes32 merkleRoot;
        bytes32 pendingRoot;
        bytes32 pendingMetadataHash;
        uint64 rootReadyAt;
    }

    uint64 public constant MAX_ROOT_DELAY = 7 days;
    uint64 public constant MAX_VESTING_DURATION = 100 * 365 days;

    IncentiveHub public immutable hub;

    mapping(uint256 programId => ProgramConfig) internal _configs;
    mapping(uint256 programId => mapping(address account => uint256)) public claimed;

    error ZeroAddress();
    error NotHub();
    error NotManager();
    error NotDistributor();
    error AlreadyInitialized();
    error UnknownProgram();
    error InvalidConfig();
    error ZeroRoot();
    error NoPendingRoot();
    error RootNotReady();
    error NoActiveRoot();
    error InvalidProof();
    error NothingToClaim();

    event ProgramConfigured(
        uint256 indexed programId,
        address indexed distributor,
        uint64 rootDelay,
        uint64 cliffDuration,
        uint64 vestingDuration
    );
    event DistributorSet(uint256 indexed programId, address indexed distributor);
    event RootProposed(
        uint256 indexed programId, bytes32 indexed root, bytes32 metadataHash, uint64 readyAt
    );
    event RootActivated(
        uint256 indexed programId,
        uint64 indexed epoch,
        bytes32 indexed root,
        bytes32 metadataHash
    );
    event PendingRootCancelled(uint256 indexed programId, bytes32 indexed cancelledRoot);
    event Claimed(
        uint256 indexed programId,
        address indexed account,
        uint256 amount,
        uint256 cumulativeAmount,
        uint256 lockId
    );

    constructor(IncentiveHub hub_) {
        if (address(hub_) == address(0)) revert ZeroAddress();
        hub = hub_;
    }

    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }

    // -------------------------------------------------------------------------
    // IIncentiveProgram Callbacks
    // -------------------------------------------------------------------------

    /// @inheritdoc IIncentiveProgram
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
        if (msg.sender != address(hub)) revert NotHub();
        ProgramConfig storage cfg = _configs[programId];
        if (cfg.initialized) revert AlreadyInitialized();

        InitParams memory p;
        if (initData.length != 0) p = abi.decode(initData, (InitParams));
        if (p.rootDelay > MAX_ROOT_DELAY) revert InvalidConfig();
        if (p.cliffDuration > MAX_VESTING_DURATION || p.vestingDuration > MAX_VESTING_DURATION)
        {
            revert InvalidConfig();
        }
        if ((p.cliffDuration != 0 || p.vestingDuration != 0) && hub.locker() == address(0)) {
            revert InvalidConfig();
        }

        // Zero is stored as-is: the live manager can always propose, so a handover carries over.
        address dist = p.distributor;
        cfg.initialized = true;
        cfg.distributor = dist;
        cfg.rootDelay = p.rootDelay;
        cfg.cliffDuration = p.cliffDuration;
        cfg.vestingDuration = p.vestingDuration;

        emit ProgramConfigured(programId, dist, p.rootDelay, p.cliffDuration, p.vestingDuration);
    }

    /// @inheritdoc IIncentiveProgram
    function onBudgetIncreased(uint256, uint256, uint256) external view override {
        if (msg.sender != address(hub)) revert NotHub();
    }

    /// @inheritdoc IIncentiveProgram
    function onProgramActiveChanged(uint256, bool) external view override {
        if (msg.sender != address(hub)) revert NotHub();
    }

    // -------------------------------------------------------------------------
    // Root Management & Claims
    // -------------------------------------------------------------------------

    /// @notice Updates the address authorized to propose Merkle roots for `programId`.
    /// Vault manager only (read live from `IncentiveHub`).
    function setDistributor(uint256 programId, address newDistributor) external nonReentrant {
        if (newDistributor == address(0)) revert ZeroAddress();
        ProgramConfig storage cfg = _loadConfig(programId);
        if (msg.sender != hub.programManagerOf(programId)) revert NotManager();
        cfg.distributor = newDistributor;
        emit DistributorSet(programId, newDistributor);
    }

    /// @notice Proposes a new cumulative Merkle root. Activates immediately when `rootDelay == 0`;
    /// otherwise queues until `block.timestamp + rootDelay`. Distributor or vault manager only.
    function proposeRoot(uint256 programId, bytes32 newRoot, bytes32 metadataHash)
        external
        nonReentrant
    {
        if (newRoot == bytes32(0)) revert ZeroRoot();
        ProgramConfig storage cfg = _loadConfig(programId);
        if (msg.sender != cfg.distributor && msg.sender != hub.programManagerOf(programId)) {
            revert NotDistributor();
        }

        if (cfg.rootDelay == 0) {
            cfg.merkleRoot = newRoot;
            cfg.pendingRoot = bytes32(0);
            cfg.pendingMetadataHash = bytes32(0);
            cfg.rootReadyAt = 0;
            uint64 nextEpoch = ++cfg.epoch;
            emit RootActivated(programId, nextEpoch, newRoot, metadataHash);
            return;
        }

        uint64 readyAt = uint64(block.timestamp) + cfg.rootDelay;
        cfg.pendingRoot = newRoot;
        cfg.pendingMetadataHash = metadataHash;
        cfg.rootReadyAt = readyAt;
        emit RootProposed(programId, newRoot, metadataHash, readyAt);
    }

    /// @notice Permissionlessly activates a queued Merkle root once `rootDelay` has elapsed.
    function activateRoot(uint256 programId) external nonReentrant {
        ProgramConfig storage cfg = _loadConfig(programId);
        bytes32 pending = cfg.pendingRoot;
        if (pending == bytes32(0)) revert NoPendingRoot();
        if (block.timestamp < cfg.rootReadyAt) revert RootNotReady();

        bytes32 meta = cfg.pendingMetadataHash;
        cfg.merkleRoot = pending;
        cfg.pendingRoot = bytes32(0);
        cfg.pendingMetadataHash = bytes32(0);
        cfg.rootReadyAt = 0;
        uint64 nextEpoch = ++cfg.epoch;
        emit RootActivated(programId, nextEpoch, pending, meta);
    }

    /// @notice Cancels a queued pending root before activation. Vault manager only.
    function cancelPendingRoot(uint256 programId) external nonReentrant {
        ProgramConfig storage cfg = _loadConfig(programId);
        if (msg.sender != hub.programManagerOf(programId)) revert NotManager();
        bytes32 pending = cfg.pendingRoot;
        if (pending == bytes32(0)) revert NoPendingRoot();
        cfg.pendingRoot = bytes32(0);
        cfg.pendingMetadataHash = bytes32(0);
        cfg.rootReadyAt = 0;
        emit PendingRootCancelled(programId, pending);
    }

    /// @notice Claims incremental rewards for `account` against the active cumulative Merkle root.
    /// Callable by `account` or any relayer (tokens/locks always go to `account`).
    function claim(
        uint256 programId,
        address account,
        uint256 cumulativeAmount,
        bytes32[] calldata proof
    ) external nonReentrant returns (uint256 owed, uint256 lockId) {
        if (account == address(0)) revert ZeroAddress();
        ProgramConfig storage cfg = _loadConfig(programId);
        bytes32 root = cfg.merkleRoot;
        if (root == bytes32(0)) revert NoActiveRoot();

        bytes32 leaf = leafOf(programId, account, cumulativeAmount);
        if (!MerkleProofLib.verifyCalldata(proof, root, leaf)) revert InvalidProof();

        uint256 alreadyClaimed = claimed[programId][account];
        if (cumulativeAmount <= alreadyClaimed) revert NothingToClaim();
        owed = cumulativeAmount - alreadyClaimed;

        claimed[programId][account] = cumulativeAmount;

        if (cfg.cliffDuration != 0 || cfg.vestingDuration != 0) {
            lockId = hub.payoutLocked(
                programId, account, owed, cfg.cliffDuration, cfg.vestingDuration
            );
        } else {
            hub.payout(programId, account, owed);
        }

        emit Claimed(programId, account, owed, cumulativeAmount, lockId);
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    function configOf(uint256 programId) external view returns (ProgramConfig memory) {
        return _configs[programId];
    }

    /// @notice Double-hashed, `programId`-domain-separated leaf matching standard Merkle trees
    /// while preventing second-preimage and cross-program replay attacks.
    function leafOf(uint256 programId, address account, uint256 cumulativeAmount)
        public
        pure
        returns (bytes32)
    {
        return keccak256(
            bytes.concat(keccak256(abi.encode(programId, account, cumulativeAmount)))
        );
    }

    function _loadConfig(uint256 programId) internal view returns (ProgramConfig storage cfg) {
        cfg = _configs[programId];
        if (!cfg.initialized) revert UnknownProgram();
    }
}
