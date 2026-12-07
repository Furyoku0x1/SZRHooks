// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { EIP712 } from "solady/utils/EIP712.sol";
import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SignatureCheckerLib } from "solady/utils/SignatureCheckerLib.sol";
import { IncentiveHub } from "../IncentiveHub.sol";
import { IIncentiveProgram } from "../interfaces/IIncentiveProgram.sol";

/// @notice Reusable EIP-712 signed-voucher incentive program for `IncentiveHub`.
/// @dev Ideal for instant, event-driven activity rewards—quests, referrals, milestone completions,
/// social campaigns, or partner integrations. Each `programId` has its own rotatable `signer`
/// (EOA or ERC-1271 contract wallet), optional `maxPerClaim` safety cap, replay-protected nonces,
/// and optional vested payouts routed directly into `TeamTokenLocker`.
contract SignedIncentiveProgram is IIncentiveProgram, EIP712, ReentrancyGuardTransient {
    struct InitParams {
        /// Authorized voucher signer (`0x0` = the live vault manager, following handovers).
        address signer;
        /// Optional per-voucher cap (`0` = unlimited up to program budget).
        uint128 maxPerClaim;
        /// Optional cliff duration for vested reward claims (`0` with `vestingDuration == 0` = liquid).
        uint64 cliffDuration;
        /// Optional linear vesting duration after cliff for vested reward claims.
        uint64 vestingDuration;
    }

    struct ProgramConfig {
        bool initialized;
        address signer;
        uint128 maxPerClaim;
        uint64 cliffDuration;
        uint64 vestingDuration;
    }

    struct Voucher {
        uint256 programId;
        address recipient;
        uint256 amount;
        uint256 nonce;
        uint64 deadline;
    }

    bytes32 public constant VOUCHER_TYPEHASH = keccak256(
        "Voucher(uint256 programId,address recipient,uint256 amount,uint256 nonce,uint64 deadline)"
    );
    uint64 public constant MAX_VESTING_DURATION = 100 * 365 days;

    IncentiveHub public immutable hub;

    mapping(uint256 programId => ProgramConfig) internal _configs;
    mapping(uint256 programId => mapping(uint256 nonce => bool)) public usedNonce;

    error ZeroAddress();
    error ZeroAmount();
    error NotHub();
    error NotManager();
    error AlreadyInitialized();
    error UnknownProgram();
    error InvalidConfig();
    error VoucherExpired();
    error NonceAlreadyUsed();
    error ExceedsMaxPerClaim();
    error InvalidSignature();

    event ProgramConfigured(
        uint256 indexed programId,
        address indexed signer,
        uint128 maxPerClaim,
        uint64 cliffDuration,
        uint64 vestingDuration
    );
    event SignerSet(uint256 indexed programId, address indexed signer);
    event MaxPerClaimSet(uint256 indexed programId, uint128 maxPerClaim);
    event VoucherClaimed(
        uint256 indexed programId,
        address indexed recipient,
        uint256 indexed nonce,
        uint256 amount,
        uint256 lockId
    );

    constructor(IncentiveHub hub_) {
        if (address(hub_) == address(0)) revert ZeroAddress();
        hub = hub_;
    }

    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }

    function _domainNameAndVersion()
        internal
        pure
        override
        returns (string memory name, string memory version)
    {
        name = "SZR SignedIncentiveProgram";
        version = "1";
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
        if (p.cliffDuration > MAX_VESTING_DURATION || p.vestingDuration > MAX_VESTING_DURATION)
        {
            revert InvalidConfig();
        }
        if ((p.cliffDuration != 0 || p.vestingDuration != 0) && hub.locker() == address(0)) {
            revert InvalidConfig();
        }

        address sgn = p.signer;
        cfg.initialized = true;
        cfg.signer = sgn;
        cfg.maxPerClaim = p.maxPerClaim;
        cfg.cliffDuration = p.cliffDuration;
        cfg.vestingDuration = p.vestingDuration;

        emit ProgramConfigured(
            programId, sgn, p.maxPerClaim, p.cliffDuration, p.vestingDuration
        );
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
    // Manager Controls & Voucher Claims
    // -------------------------------------------------------------------------

    /// @notice Rotates the authorized EIP-712 voucher signer for `programId`. Vault manager only.
    function setSigner(uint256 programId, address newSigner) external nonReentrant {
        if (newSigner == address(0)) revert ZeroAddress();
        ProgramConfig storage cfg = _loadConfig(programId);
        if (msg.sender != hub.programManagerOf(programId)) revert NotManager();
        cfg.signer = newSigner;
        emit SignerSet(programId, newSigner);
    }

    /// @notice Updates the per-voucher safety cap (`0` = unlimited). Vault manager only.
    function setMaxPerClaim(uint256 programId, uint128 newMaxPerClaim) external nonReentrant {
        ProgramConfig storage cfg = _loadConfig(programId);
        if (msg.sender != hub.programManagerOf(programId)) revert NotManager();
        cfg.maxPerClaim = newMaxPerClaim;
        emit MaxPerClaimSet(programId, newMaxPerClaim);
    }

    /// @notice Redeems a signed EIP-712 reward voucher. Callable by `v.recipient` or any relayer.
    function claim(Voucher calldata v, bytes calldata signature)
        external
        nonReentrant
        returns (uint256 lockId)
    {
        if (v.recipient == address(0)) revert ZeroAddress();
        if (v.amount == 0) revert ZeroAmount();
        if (block.timestamp > v.deadline) revert VoucherExpired();

        ProgramConfig storage cfg = _loadConfig(v.programId);
        if (cfg.maxPerClaim != 0 && v.amount > cfg.maxPerClaim) revert ExceedsMaxPerClaim();
        if (usedNonce[v.programId][v.nonce]) revert NonceAlreadyUsed();

        bytes32 digest = voucherDigest(v);
        address sgn = cfg.signer;
        if (sgn == address(0)) sgn = hub.programManagerOf(v.programId);
        if (!SignatureCheckerLib.isValidSignatureNowCalldata(sgn, digest, signature)) {
            revert InvalidSignature();
        }

        usedNonce[v.programId][v.nonce] = true;

        if (cfg.cliffDuration != 0 || cfg.vestingDuration != 0) {
            lockId = hub.payoutLocked(
                v.programId, v.recipient, v.amount, cfg.cliffDuration, cfg.vestingDuration
            );
        } else {
            hub.payout(v.programId, v.recipient, v.amount);
        }

        emit VoucherClaimed(v.programId, v.recipient, v.nonce, v.amount, lockId);
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    function configOf(uint256 programId) external view returns (ProgramConfig memory) {
        return _configs[programId];
    }

    function domainSeparator() external view returns (bytes32) {
        return _domainSeparator();
    }

    function voucherDigest(Voucher calldata v) public view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                VOUCHER_TYPEHASH, v.programId, v.recipient, v.amount, v.nonce, v.deadline
            )
        );
        return _hashTypedData(structHash);
    }

    function _loadConfig(uint256 programId) internal view returns (ProgramConfig storage cfg) {
        cfg = _configs[programId];
        if (!cfg.initialized) revert UnknownProgram();
    }
}
