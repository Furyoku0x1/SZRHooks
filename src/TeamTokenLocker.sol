// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexFairLaunch } from "./IndexFairLaunch.sol";
import { V4FairLaunch } from "./V4FairLaunch.sol";

/// @notice Strictly non-revocable team token locker supporting cliff, linear vesting, permanent
/// locks, and optional SZR Fair Launch (`IndexFairLaunch` / `V4FairLaunch`) lifecycle coupling.
/// @dev Design guarantees:
///   - **Non-revocable:** Zero admin/owner keys and zero revoke functions. Once locked (and
///     graduated for launch-linked locks), tokens can only be claimed by `beneficiary` according
///     to the on-chain cliff + linear vesting schedule.
///   - **Trusted launcher binding:** Launch-linked locks query only the immutable
///     `indexFairLaunch` and `v4FairLaunch` addresses set at construction, preventing fake
///     launcher contracts from spoofing `EXPIRED` state to bypass a lock.
///   - **Launch-linked lifecycle:** Teams can lock their allocation while a fair launch is
///     `ACTIVE`. Vesting starts only once the launch, or any other launch of the same token on a
///     trusted launcher, reaches `GRADUATED` (via permissionless
///     `activate()` or automatically on the beneficiary's first `claim()`). If the launch misses
///     its target and reaches `EXPIRED`, `depositor` can pull tokens back via `reclaimOnExpiry()`.
///   - **Exact accounting:** Every deposit verifies exact received balance (`after - before`),
///     rejecting fee-on-transfer tokens and strictly isolating locks across all teams and tokens.
contract TeamTokenLocker is ReentrancyGuardTransient {
    enum LaunchKind {
        NONE,
        INDEX_FAIR_LAUNCH,
        V4_FAIR_LAUNCH
    }

    struct Lock {
        address token;
        address depositor;
        address beneficiary;
        address pendingBeneficiary;
        LaunchKind launchKind;
        bool activated;
        bool reclaimed;
        bool permanent;
        uint64 startTime;
        uint64 cliffDuration;
        uint64 vestingDuration;
        uint128 totalAmount;
        uint128 claimed;
        uint256 launchId;
    }

    /// Maximum single cliff or linear vesting duration (100 years).
    uint64 public constant MAX_DURATION = 100 * 365 days;

    /// Trusted immutable `IndexFairLaunch` contract (may be `address(0)` if unused on this chain).
    address public immutable indexFairLaunch;
    /// Trusted immutable `V4FairLaunch` contract (may be `address(0)` if unused on this chain).
    address public immutable v4FairLaunch;

    uint256 public lockCount;
    mapping(uint256 lockId => Lock) internal _locks;

    error ZeroAddress();
    error ZeroAmount();
    error UnknownLock();
    error InvalidSchedule();
    error InvalidLauncher();
    error TokenMismatch();
    error LaunchNotGraduated();
    error LaunchNotExpired();
    error LaunchAlreadyExpired();
    error AlreadyActivated();
    error AlreadyReclaimed();
    error LockPermanent();
    error NotBeneficiary();
    error NotNominee();
    error NotDepositor();
    error NothingToClaim();
    error AmountOverflow();
    error TransferMismatch();

    event LockCreated(
        uint256 indexed lockId,
        address indexed token,
        address indexed beneficiary,
        address depositor,
        uint256 amount,
        uint64 startTime,
        uint64 cliffDuration,
        uint64 vestingDuration,
        bool permanent,
        LaunchKind launchKind,
        uint256 launchId
    );
    event LockActivated(uint256 indexed lockId, uint64 startTime);
    event LockClaimed(uint256 indexed lockId, address indexed to, uint256 amount);
    event LockToppedUp(
        uint256 indexed lockId, address indexed sender, uint256 added, uint256 newTotal
    );
    event LockExtended(uint256 indexed lockId, uint64 cliffDuration, uint64 vestingDuration);
    event LockLockedPermanently(uint256 indexed lockId, uint256 permanentlyLockedAmount);
    event LockReclaimedOnExpiry(uint256 indexed lockId, address indexed to, uint256 amount);
    event BeneficiaryNominated(uint256 indexed lockId, address indexed nominee);
    event BeneficiaryChanged(
        uint256 indexed lockId, address indexed previous, address indexed current
    );

    /// @param indexFairLaunch_ Optional immutable `IndexFairLaunch` address (`0x0` if unused).
    /// @param v4FairLaunch_ Optional immutable `V4FairLaunch` address (`0x0` if unused).
    constructor(address indexFairLaunch_, address v4FairLaunch_) {
        indexFairLaunch = indexFairLaunch_;
        v4FairLaunch = v4FairLaunch_;
    }

    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }

    // -------------------------------------------------------------------------
    // Lock Creation
    // -------------------------------------------------------------------------

    /// @notice Creates a standalone, strictly non-revocable token lock with cliff + linear vesting.
    /// @param token Plain ERC-20 token to lock.
    /// @param beneficiary Address entitled to claim vested tokens.
    /// @param amount Exact token amount to lock.
    /// @param startTime Vesting clock start (`0` = `block.timestamp`; must be `>= block.timestamp`).
    /// @param cliffDuration Seconds from `startTime` until cliff unlocks (`0` = no cliff).
    /// @param vestingDuration Seconds of linear vesting after cliff (`0` = 100% cliff unlock).
    /// @param permanent If true, tokens are permanently and irreversibly locked forever.
    function createLock(
        address token,
        address beneficiary,
        uint256 amount,
        uint64 startTime,
        uint64 cliffDuration,
        uint64 vestingDuration,
        bool permanent
    ) external nonReentrant returns (uint256 lockId) {
        _validateCommon(token, beneficiary, amount, cliffDuration, vestingDuration, permanent);
        uint64 effectiveStart = startTime == 0 ? uint64(block.timestamp) : startTime;
        if (effectiveStart < block.timestamp) revert InvalidSchedule();
        if (!permanent && cliffDuration == 0 && vestingDuration == 0) {
            if (effectiveStart == block.timestamp) revert InvalidSchedule();
        }

        _pullExact(token, msg.sender, amount);

        lockId = lockCount++;
        _locks[lockId] = Lock({
            token: token,
            depositor: msg.sender,
            beneficiary: beneficiary,
            pendingBeneficiary: address(0),
            launchKind: LaunchKind.NONE,
            activated: true,
            reclaimed: false,
            permanent: permanent,
            startTime: effectiveStart,
            cliffDuration: permanent ? 0 : cliffDuration,
            vestingDuration: permanent ? 0 : vestingDuration,
            totalAmount: uint128(amount),
            claimed: 0,
            launchId: 0
        });

        emit LockCreated(
            lockId,
            token,
            beneficiary,
            msg.sender,
            amount,
            effectiveStart,
            permanent ? 0 : cliffDuration,
            permanent ? 0 : vestingDuration,
            permanent,
            LaunchKind.NONE,
            0
        );
    }

    /// @notice Creates a strictly non-revocable lock coupled to a trusted `IndexFairLaunch` or
    /// `V4FairLaunch` campaign. Vesting starts only when the launch graduates; if the launch
    /// expires without graduating, `depositor` can reclaim 100% via `reclaimOnExpiry()`.
    function createLaunchLock(
        LaunchKind launchKind,
        uint256 launchId,
        address token,
        address beneficiary,
        uint256 amount,
        uint64 cliffDuration,
        uint64 vestingDuration,
        bool permanent
    ) external nonReentrant returns (uint256 lockId) {
        if (launchKind == LaunchKind.NONE) revert InvalidLauncher();
        _validateCommon(token, beneficiary, amount, cliffDuration, vestingDuration, permanent);
        if (!permanent && cliffDuration == 0 && vestingDuration == 0) revert InvalidSchedule();

        (address launchToken, uint8 launchState) = _queryLaunch(launchKind, launchId);
        if (launchToken != token) revert TokenMismatch();
        if (launchState == 2) revert LaunchAlreadyExpired();

        bool graduated = launchState == 1;
        uint64 effectiveStart = graduated ? uint64(block.timestamp) : 0;

        _pullExact(token, msg.sender, amount);

        lockId = lockCount++;
        _locks[lockId] = Lock({
            token: token,
            depositor: msg.sender,
            beneficiary: beneficiary,
            pendingBeneficiary: address(0),
            launchKind: launchKind,
            activated: graduated,
            reclaimed: false,
            permanent: permanent,
            startTime: effectiveStart,
            cliffDuration: permanent ? 0 : cliffDuration,
            vestingDuration: permanent ? 0 : vestingDuration,
            totalAmount: uint128(amount),
            claimed: 0,
            launchId: launchId
        });

        emit LockCreated(
            lockId,
            token,
            beneficiary,
            msg.sender,
            amount,
            effectiveStart,
            permanent ? 0 : cliffDuration,
            permanent ? 0 : vestingDuration,
            permanent,
            launchKind,
            launchId
        );
        if (graduated) emit LockActivated(lockId, effectiveStart);
    }

    // -------------------------------------------------------------------------
    // Activation, Claiming & Expiry Reclaim
    // -------------------------------------------------------------------------

    /// @notice Permissionlessly starts the vesting clock for a launch-linked lock once its
    /// fair launch has reached `GRADUATED`.
    function activate(uint256 lockId) external nonReentrant {
        Lock storage l = _loadLock(lockId);
        if (l.reclaimed) revert AlreadyReclaimed();
        if (l.activated) revert AlreadyActivated();

        (, uint8 launchState) = _queryLaunch(l.launchKind, l.launchId);
        if (launchState != 1) revert LaunchNotGraduated();

        l.activated = true;
        l.startTime = uint64(block.timestamp);
        emit LockActivated(lockId, l.startTime);
    }

    /// @notice Claims all currently vested, unclaimed tokens to `to`. Beneficiary only.
    /// Automatically activates a graduated launch-linked lock if not yet activated.
    function claim(uint256 lockId, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        Lock storage l = _loadLock(lockId);
        if (msg.sender != l.beneficiary) revert NotBeneficiary();
        if (l.reclaimed) revert AlreadyReclaimed();

        if (!l.activated) {
            (, uint8 launchState) = _queryLaunch(l.launchKind, l.launchId);
            if (launchState != 1) revert LaunchNotGraduated();
            l.activated = true;
            l.startTime = uint64(block.timestamp);
            emit LockActivated(lockId, l.startTime);
            // Nothing can have vested yet; return so the activation is kept, not reverted away.
            return 0;
        }

        amount = _claimable(l);
        if (amount == 0) revert NothingToClaim();

        l.claimed += uint128(amount);
        SafeTransferLib.safeTransfer(l.token, to, amount);
        emit LockClaimed(lockId, to, amount);
    }

    /// @notice Reclaims 100% of tokens from a launch-linked lock if its fair launch expired
    /// without graduating. Depositor only; strictly pull-based.
    function reclaimOnExpiry(uint256 lockId, address to)
        external
        nonReentrant
        returns (uint256 amount)
    {
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        Lock storage l = _loadLock(lockId);
        if (l.launchKind == LaunchKind.NONE) revert InvalidLauncher();
        if (msg.sender != l.depositor) revert NotDepositor();
        if (l.reclaimed) revert AlreadyReclaimed();
        if (l.activated) revert AlreadyActivated();

        (, uint8 launchState) = _queryLaunch(l.launchKind, l.launchId);
        if (launchState != 2) revert LaunchNotExpired();

        l.reclaimed = true;
        amount = l.totalAmount;
        SafeTransferLib.safeTransfer(l.token, to, amount);
        emit LockReclaimedOnExpiry(lockId, to, amount);
    }

    // -------------------------------------------------------------------------
    // Lock Extensions, Top-Ups & Beneficiary Transfer
    // -------------------------------------------------------------------------

    /// @notice Permissionlessly adds more tokens to an existing non-reclaimed lock under the
    /// exact same vesting schedule.
    function topUpLock(uint256 lockId, uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Lock storage l = _loadLock(lockId);
        if (l.reclaimed) revert AlreadyReclaimed();
        if (!l.activated && l.launchKind != LaunchKind.NONE) {
            (, uint8 launchState) = _queryLaunch(l.launchKind, l.launchId);
            if (launchState == 2) revert LaunchAlreadyExpired();
        }
        if (amount > type(uint128).max - l.totalAmount) revert AmountOverflow();

        _pullExact(l.token, msg.sender, amount);
        uint128 newTotal = l.totalAmount + uint128(amount);
        l.totalAmount = newTotal;
        emit LockToppedUp(lockId, msg.sender, amount, newTotal);
    }

    /// @notice Extends `cliffDuration` and/or `vestingDuration` strictly forward (never shorter).
    /// Beneficiary only.
    function extendLock(uint256 lockId, uint64 newCliffDuration, uint64 newVestingDuration)
        external
        nonReentrant
    {
        Lock storage l = _loadLock(lockId);
        if (msg.sender != l.beneficiary) revert NotBeneficiary();
        if (l.reclaimed) revert AlreadyReclaimed();
        if (l.permanent) revert LockPermanent();
        if (newCliffDuration > MAX_DURATION || newVestingDuration > MAX_DURATION) {
            revert InvalidSchedule();
        }
        if (newCliffDuration < l.cliffDuration || newVestingDuration < l.vestingDuration) {
            revert InvalidSchedule();
        }
        if (newCliffDuration == l.cliffDuration && newVestingDuration == l.vestingDuration) {
            revert InvalidSchedule();
        }

        l.cliffDuration = newCliffDuration;
        l.vestingDuration = newVestingDuration;
        emit LockExtended(lockId, newCliffDuration, newVestingDuration);
    }

    /// @notice Permanently and irreversibly locks all remaining unclaimed tokens in `lockId`.
    /// Beneficiary only.
    function lockPermanently(uint256 lockId) external nonReentrant {
        Lock storage l = _loadLock(lockId);
        if (msg.sender != l.beneficiary) revert NotBeneficiary();
        if (l.reclaimed) revert AlreadyReclaimed();
        if (l.permanent) revert LockPermanent();
        uint256 remaining = uint256(l.totalAmount) - l.claimed;
        if (remaining == 0) revert NothingToClaim();

        l.permanent = true;
        emit LockLockedPermanently(lockId, remaining);
    }

    /// @notice Step 1 of beneficiary transfer: current beneficiary nominates `nominee`.
    function nominateBeneficiary(uint256 lockId, address nominee) external nonReentrant {
        if (nominee == address(0) || nominee == address(this)) revert ZeroAddress();
        Lock storage l = _loadLock(lockId);
        if (msg.sender != l.beneficiary) revert NotBeneficiary();
        if (l.reclaimed) revert AlreadyReclaimed();
        l.pendingBeneficiary = nominee;
        emit BeneficiaryNominated(lockId, nominee);
    }

    /// @notice Step 2 of beneficiary transfer: nominated address accepts beneficiary rights.
    function acceptBeneficiary(uint256 lockId) external nonReentrant {
        Lock storage l = _loadLock(lockId);
        if (l.reclaimed) revert AlreadyReclaimed();
        if (msg.sender != l.pendingBeneficiary) revert NotNominee();
        address previous = l.beneficiary;
        l.beneficiary = msg.sender;
        l.pendingBeneficiary = address(0);
        emit BeneficiaryChanged(lockId, previous, msg.sender);
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    function lockOf(uint256 lockId) external view returns (Lock memory) {
        return _locks[lockId];
    }

    /// @notice Total tokens vested so far under `lockId`'s current schedule.
    function vestedAmount(uint256 lockId) external view returns (uint256) {
        return _vested(_loadLock(lockId));
    }

    /// @notice Tokens currently claimable by `beneficiary` right now.
    function claimableAmount(uint256 lockId) external view returns (uint256) {
        return _claimable(_loadLock(lockId));
    }

    // -------------------------------------------------------------------------
    // Internal Helpers
    // -------------------------------------------------------------------------

    function _vested(Lock storage l) internal view returns (uint256) {
        if (l.reclaimed || !l.activated) return 0;
        if (l.permanent) return l.claimed;

        uint256 cliffEnd = uint256(l.startTime) + l.cliffDuration;
        if (block.timestamp < cliffEnd) return 0;
        if (l.vestingDuration == 0) return l.totalAmount;

        uint256 vestingEnd = cliffEnd + l.vestingDuration;
        if (block.timestamp >= vestingEnd) return l.totalAmount;

        return FixedPointMathLib.fullMulDiv(
            l.totalAmount, block.timestamp - cliffEnd, l.vestingDuration
        );
    }

    function _claimable(Lock storage l) internal view returns (uint256) {
        uint256 vested = _vested(l);
        return vested > l.claimed ? vested - l.claimed : 0;
    }

    function _queryLaunch(LaunchKind kind, uint256 launchId)
        internal
        view
        returns (address newToken, uint8 state)
    {
        if (kind == LaunchKind.INDEX_FAIR_LAUNCH) {
            if (indexFairLaunch == address(0)) revert InvalidLauncher();
            IndexFairLaunch.LaunchConfig memory cfg =
                IndexFairLaunch(indexFairLaunch).launchOf(launchId);
            if (cfg.newToken == address(0)) revert InvalidLauncher();
            return (cfg.newToken, _state(cfg.newToken, uint8(cfg.state)));
        }
        if (kind == LaunchKind.V4_FAIR_LAUNCH) {
            if (v4FairLaunch == address(0)) revert InvalidLauncher();
            V4FairLaunch.V4LaunchConfig memory cfg =
                V4FairLaunch(payable(v4FairLaunch)).launchOf(launchId);
            if (cfg.newToken == address(0)) revert InvalidLauncher();
            return (cfg.newToken, _state(cfg.newToken, uint8(cfg.state)));
        }
        revert InvalidLauncher();
    }

    /// A token that graduated in ANY launch on either trusted launcher counts as graduated, so a
    /// lock linked to a throwaway launch of the same token vests instead of becoming reclaimable.
    function _state(address token, uint8 state) internal view returns (uint8) {
        if (
            (indexFairLaunch != address(0)
                    && IndexFairLaunch(indexFairLaunch).tokenGraduated(token))
                || (v4FairLaunch != address(0)
                    && V4FairLaunch(payable(v4FairLaunch)).tokenGraduated(token))
        ) return 1;
        return state;
    }

    function _validateCommon(
        address token,
        address beneficiary,
        uint256 amount,
        uint64 cliffDuration,
        uint64 vestingDuration,
        bool permanent
    ) internal view {
        if (token == address(0) || beneficiary == address(0) || beneficiary == address(this)) {
            revert ZeroAddress();
        }
        if (amount == 0) revert ZeroAmount();
        if (amount > type(uint128).max) revert AmountOverflow();
        if (!permanent) {
            if (cliffDuration > MAX_DURATION || vestingDuration > MAX_DURATION) {
                revert InvalidSchedule();
            }
        }
    }

    function _loadLock(uint256 lockId) internal view returns (Lock storage l) {
        if (lockId >= lockCount) revert UnknownLock();
        l = _locks[lockId];
    }

    function _pullExact(address token, address from, uint256 amount) internal {
        uint256 before = SafeTransferLib.balanceOf(token, address(this));
        SafeTransferLib.safeTransferFrom(token, from, address(this), amount);
        if (SafeTransferLib.balanceOf(token, address(this)) != before + amount) {
            revert TransferMismatch();
        }
    }
}
