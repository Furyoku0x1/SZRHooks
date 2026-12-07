// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexFairLaunch } from "./IndexFairLaunch.sol";
import { TeamTokenLocker } from "./TeamTokenLocker.sol";
import { V4FairLaunch } from "./V4FairLaunch.sol";
import { IIncentiveProgram } from "./interfaces/IIncentiveProgram.sol";

/// @notice Generic, modular incentive vault & program registry for SZR fair launches and DAOs.
/// @dev Separates reward custody & budget enforcement from custom incentive logic:
///   1. **Vaults without upfront programs:** Any team can create a vault (standalone or linked to
///      an `IndexFairLaunch` / `V4FairLaunch` campaign) and fund it with one or more plain ERC-20
///      tokens immediately—without choosing any incentive programs at deployment.
///   2. **Curated & bespoke custom programs:** The protocol `curator` can globally approve reusable
///      custom `IIncentiveProgram` contracts (`setProgramApproved`) for any team to run, OR approve
///      a bespoke program exclusively for one team's vault (`setVaultProgramApproved`).
///   3. **Attach programs anytime later:** A vault `manager` can attach one or more approved
///      programs at any time (`addProgram`), each with its own strictly isolated token budget and
///      `[startTime, endTime + CLAIM_GRACE)` window.
///   4. **Hard solvency isolation:** A program can ONLY call `payout()` or `payoutLocked()` for its
///      own `programId`, strictly bounded to `allocated - spent`. Even a buggy custom program
///      cannot touch another program's budget or another team's vault, and pausing (`setProgramActive`)
///      can never be blocked by a reverting program contract.
contract IncentiveHub is ReentrancyGuardTransient {
    enum LaunchKind {
        NONE,
        INDEX_FAIR_LAUNCH,
        V4_FAIR_LAUNCH
    }

    struct Vault {
        address manager;
        address pendingManager;
        LaunchKind launchKind;
        uint256 launchId;
    }

    struct ProgramSlot {
        uint256 vaultId;
        address program;
        address token;
        uint128 allocated;
        uint128 spent;
        uint64 startTime;
        uint64 endTime;
        bool active;
        bool reclaimed;
    }

    /// Gas cap for best-effort `onProgramActiveChanged` notifications so a reverting/gas-burning
    /// custom program can never block a manager from pausing it.
    uint256 internal constant NOTIFY_GAS = 50_000;
    /// Payouts stay open this long after `endTime`, and the budget cannot be reclaimed before
    /// then, so rewards earned up to `endTime` (e.g. a final Merkle root) can still be claimed.
    uint64 public constant CLAIM_GRACE = 30 days;

    /// Optional immutable `TeamTokenLocker` enabling programs to issue vested payouts directly.
    address public immutable locker;
    /// Optional immutable `IndexFairLaunch` for verified launch-linked vaults.
    address public immutable indexFairLaunch;
    /// Optional immutable `V4FairLaunch` for verified launch-linked vaults.
    address public immutable v4FairLaunch;

    /// Protocol curator controlling global and per-vault program approvals (two-step transfer).
    address public curator;
    address public pendingCurator;
    /// If true, any contract implementing `IIncentiveProgram` may be attached without approval.
    bool public openPrograms;

    mapping(address program => bool) public approvedPrograms;
    mapping(uint256 vaultId => mapping(address program => bool)) public vaultApprovedPrograms;

    uint256 public vaultCount;
    mapping(uint256 vaultId => Vault) internal _vaults;
    /// Unallocated token balance per vault (available to allocate to programs or withdraw).
    mapping(uint256 vaultId => mapping(address token => uint256)) public unallocated;

    uint256 public programCount;
    mapping(uint256 programId => ProgramSlot) internal _programs;

    error ZeroAddress();
    error ZeroAmount();
    error NotCurator();
    error NotNominee();
    error NotManager();
    error NotProgram();
    error UnknownVault();
    error UnknownProgram();
    error InvalidLauncher();
    error InvalidProgram();
    error ProgramNotApproved();
    error InvalidWindow();
    error ProgramInactive();
    error ProgramNotStarted();
    error ProgramEnded();
    error ProgramNotEnded();
    error AlreadyReclaimed();
    error InsufficientBalance();
    error BudgetExceeded();
    error AmountOverflow();
    error LockerNotSet();
    error TransferMismatch();

    event CuratorNominated(address indexed nominee);
    event CuratorChanged(address indexed previous, address indexed current);
    event OpenProgramsSet(bool open);
    event ProgramApproved(address indexed program, bool approved);
    event VaultProgramApproved(uint256 indexed vaultId, address indexed program, bool approved);

    event VaultCreated(
        uint256 indexed vaultId,
        address indexed manager,
        LaunchKind launchKind,
        uint256 launchId
    );
    event VaultManagerNominated(uint256 indexed vaultId, address indexed nominee);
    event VaultManagerChanged(
        uint256 indexed vaultId, address indexed previous, address indexed current
    );
    event VaultFunded(
        uint256 indexed vaultId, address indexed token, address indexed sender, uint256 amount
    );
    event VaultWithdrawn(
        uint256 indexed vaultId, address indexed token, address indexed to, uint256 amount
    );

    event ProgramAdded(
        uint256 indexed programId,
        uint256 indexed vaultId,
        address indexed program,
        address token,
        uint256 budget,
        uint64 startTime,
        uint64 endTime
    );
    event ProgramBudgetIncreased(
        uint256 indexed programId, uint256 addedBudget, uint256 newBudget
    );
    event ProgramEndTimeSet(uint256 indexed programId, uint64 newEndTime);
    event ProgramActiveSet(uint256 indexed programId, bool active);
    event ProgramUnusedReclaimed(
        uint256 indexed programId,
        uint256 indexed vaultId,
        address indexed token,
        uint256 amount
    );
    event IncentivePaid(
        uint256 indexed programId,
        uint256 indexed vaultId,
        address indexed recipient,
        address token,
        uint256 amount
    );
    event IncentivePaidLocked(
        uint256 indexed programId,
        uint256 indexed vaultId,
        address indexed beneficiary,
        address token,
        uint256 amount,
        uint256 lockId
    );

    /// @param curator_ Protocol curator managing program approvals.
    /// @param locker_ Optional immutable `TeamTokenLocker` for vested payouts (`0x0` if unused).
    /// @param indexFairLaunch_ Optional immutable `IndexFairLaunch` (`0x0` if unused).
    /// @param v4FairLaunch_ Optional immutable `V4FairLaunch` (`0x0` if unused).
    constructor(
        address curator_,
        address locker_,
        address indexFairLaunch_,
        address v4FairLaunch_
    ) {
        if (curator_ == address(0)) revert ZeroAddress();
        curator = curator_;
        locker = locker_;
        indexFairLaunch = indexFairLaunch_;
        v4FairLaunch = v4FairLaunch_;
    }

    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }

    // -------------------------------------------------------------------------
    // Curator Program Registry (Global & Per-Vault Approvals)
    // -------------------------------------------------------------------------

    /// @notice Approves or revokes a reusable `IIncentiveProgram` for all vaults. Curator only.
    function setProgramApproved(address program, bool approved) external nonReentrant {
        _onlyCurator();
        if (program == address(0)) revert ZeroAddress();
        if (approved && program.code.length == 0) revert InvalidProgram();
        approvedPrograms[program] = approved;
        emit ProgramApproved(program, approved);
    }

    /// @notice Approves or revokes a bespoke custom `IIncentiveProgram` specifically for `vaultId`.
    /// Lets the protocol vet and enable a custom team program without opening it to other vaults.
    function setVaultProgramApproved(uint256 vaultId, address program, bool approved)
        external
        nonReentrant
    {
        _onlyCurator();
        _loadVault(vaultId);
        if (program == address(0)) revert ZeroAddress();
        if (approved && program.code.length == 0) revert InvalidProgram();
        vaultApprovedPrograms[vaultId][program] = approved;
        emit VaultProgramApproved(vaultId, program, approved);
    }

    /// @notice Toggles permissionless program attachment across all vaults. Curator only.
    function setOpenPrograms(bool open) external nonReentrant {
        _onlyCurator();
        openPrograms = open;
        emit OpenProgramsSet(open);
    }

    function nominateCurator(address nominee) external nonReentrant {
        _onlyCurator();
        if (nominee == address(0) || nominee == address(this)) revert ZeroAddress();
        pendingCurator = nominee;
        emit CuratorNominated(nominee);
    }

    function acceptCurator() external nonReentrant {
        if (msg.sender != pendingCurator) revert NotNominee();
        address previous = curator;
        curator = msg.sender;
        pendingCurator = address(0);
        emit CuratorChanged(previous, msg.sender);
    }

    // -------------------------------------------------------------------------
    // Team Vault Creation, Funding & Manager Governance
    // -------------------------------------------------------------------------

    /// @notice Creates an incentive vault for a team. Programs do NOT need to be chosen now—
    /// they can be attached at any time later via `addProgram()`.
    /// @param manager Team multisig / governance address controlling this vault.
    /// @param launchKind Optional fair-launch link (`NONE`, `INDEX_FAIR_LAUNCH`, `V4_FAIR_LAUNCH`).
    /// @param launchId Launch ID on the linked launcher (ignored when `launchKind == NONE`).
    /// Only that launch's creator may create a vault linked to it.
    function createVault(address manager, LaunchKind launchKind, uint256 launchId)
        external
        nonReentrant
        returns (uint256 vaultId)
    {
        if (manager == address(0) || manager == address(this)) revert ZeroAddress();
        if (launchKind != LaunchKind.NONE) _verifyLaunchExists(launchKind, launchId);

        vaultId = vaultCount++;
        _vaults[vaultId] = Vault({
            manager: manager,
            pendingManager: address(0),
            launchKind: launchKind,
            launchId: launchKind == LaunchKind.NONE ? 0 : launchId
        });

        emit VaultCreated(
            vaultId, manager, launchKind, launchKind == LaunchKind.NONE ? 0 : launchId
        );
    }

    /// @notice Permissionlessly deposits `amount` of any plain ERC-20 reward `token` into
    /// `vaultId`'s unallocated balance.
    function fundVault(uint256 vaultId, address token, uint256 amount) external nonReentrant {
        _loadVault(vaultId);
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        _pullExact(token, msg.sender, amount);
        unallocated[vaultId][token] += amount;
        emit VaultFunded(vaultId, token, msg.sender, amount);
    }

    /// @notice Withdraws unallocated `token` from `vaultId` to `to`. Never touches funds already
    /// committed to active programs. Manager only.
    function withdrawUnallocated(uint256 vaultId, address token, address to, uint256 amount)
        external
        nonReentrant
    {
        _onlyManager(vaultId);
        if (token == address(0) || to == address(0) || to == address(this)) {
            revert ZeroAddress();
        }
        if (amount == 0) revert ZeroAmount();

        uint256 avail = unallocated[vaultId][token];
        if (amount > avail) revert InsufficientBalance();
        unallocated[vaultId][token] = avail - amount;

        SafeTransferLib.safeTransfer(token, to, amount);
        emit VaultWithdrawn(vaultId, token, to, amount);
    }

    function nominateManager(uint256 vaultId, address nominee) external nonReentrant {
        Vault storage v = _onlyManager(vaultId);
        if (nominee == address(0) || nominee == address(this)) revert ZeroAddress();
        v.pendingManager = nominee;
        emit VaultManagerNominated(vaultId, nominee);
    }

    function acceptManager(uint256 vaultId) external nonReentrant {
        Vault storage v = _loadVault(vaultId);
        if (msg.sender != v.pendingManager) revert NotNominee();
        address previous = v.manager;
        v.manager = msg.sender;
        v.pendingManager = address(0);
        emit VaultManagerChanged(vaultId, previous, msg.sender);
    }

    // -------------------------------------------------------------------------
    // Program Attachment & Lifecycle Management
    // -------------------------------------------------------------------------

    /// @notice Attaches an approved `IIncentiveProgram` to `vaultId` with an isolated token
    /// budget and `[startTime, endTime + CLAIM_GRACE)` payout window. Callable anytime after vault creation.
    function addProgram(
        uint256 vaultId,
        address program,
        address token,
        uint256 budget,
        uint64 startTime,
        uint64 endTime,
        bytes calldata initData
    ) external nonReentrant returns (uint256 programId) {
        Vault storage v = _onlyManager(vaultId);
        if (program == address(0) || token == address(0)) revert ZeroAddress();
        if (program.code.length == 0) revert InvalidProgram();
        if (!isProgramAllowed(vaultId, program)) revert ProgramNotApproved();
        if (budget == 0) revert ZeroAmount();
        if (budget > type(uint128).max) revert AmountOverflow();

        uint64 effectiveStart = startTime == 0 ? uint64(block.timestamp) : startTime;
        if (endTime <= effectiveStart || endTime <= block.timestamp) revert InvalidWindow();

        uint256 avail = unallocated[vaultId][token];
        if (budget > avail) revert InsufficientBalance();
        unallocated[vaultId][token] = avail - budget;

        programId = programCount++;
        _programs[programId] = ProgramSlot({
            vaultId: vaultId,
            program: program,
            token: token,
            allocated: uint128(budget),
            spent: 0,
            startTime: effectiveStart,
            endTime: endTime,
            active: true,
            reclaimed: false
        });

        IIncentiveProgram(program)
            .onProgramAttached(
                programId, vaultId, v.manager, token, budget, effectiveStart, endTime, initData
            );

        emit ProgramAdded(programId, vaultId, program, token, budget, effectiveStart, endTime);
    }

    /// @notice Allocates additional budget from `vaultId`'s unallocated balance to `programId`.
    /// Manager only.
    function increaseProgramBudget(uint256 programId, uint256 addedBudget)
        external
        nonReentrant
    {
        if (addedBudget == 0) revert ZeroAmount();
        ProgramSlot storage s = _loadProgram(programId);
        _onlyManager(s.vaultId);
        if (s.reclaimed) revert AlreadyReclaimed();
        if (block.timestamp >= s.endTime) revert ProgramEnded();
        if (addedBudget > type(uint128).max - s.allocated) revert AmountOverflow();

        uint256 avail = unallocated[s.vaultId][s.token];
        if (addedBudget > avail) revert InsufficientBalance();
        unallocated[s.vaultId][s.token] = avail - addedBudget;

        uint128 newBudget = s.allocated + uint128(addedBudget);
        s.allocated = newBudget;

        IIncentiveProgram(s.program).onBudgetIncreased(programId, addedBudget, newBudget);
        emit ProgramBudgetIncreased(programId, addedBudget, newBudget);
    }

    /// @notice Moves `programId`'s `endTime` to any time from now on, later or earlier. Manager
    /// only. Ending early still leaves users `CLAIM_GRACE` to claim before the budget is freed.
    function setProgramEndTime(uint256 programId, uint64 newEndTime) external nonReentrant {
        ProgramSlot storage s = _loadProgram(programId);
        _onlyManager(s.vaultId);
        if (s.reclaimed) revert AlreadyReclaimed();
        if (newEndTime == s.endTime || newEndTime < block.timestamp) revert InvalidWindow();

        s.endTime = newEndTime;
        emit ProgramEndTimeSet(programId, newEndTime);
    }

    /// @notice Pauses or resumes payouts for `programId` immediately. Manager only.
    /// @dev Updates hub state first and notifies the program with a bounded gas cap ignoring
    /// reverts so a buggy/malicious custom program can never block an emergency pause.
    function setProgramActive(uint256 programId, bool active) external nonReentrant {
        ProgramSlot storage s = _loadProgram(programId);
        _onlyManager(s.vaultId);
        if (s.reclaimed) revert AlreadyReclaimed();

        s.active = active;
        _notifyActiveBestEffort(s.program, programId, active);
        emit ProgramActiveSet(programId, active);
    }

    /// @notice Returns any unspent allocation from an ended program back to the vault's
    /// unallocated balance. Only callable once `endTime + CLAIM_GRACE` has passed. Manager only.
    function reclaimUnused(uint256 programId) external nonReentrant returns (uint256 unused) {
        ProgramSlot storage s = _loadProgram(programId);
        _onlyManager(s.vaultId);
        if (s.reclaimed) revert AlreadyReclaimed();
        if (block.timestamp < uint256(s.endTime) + CLAIM_GRACE) revert ProgramNotEnded();

        s.reclaimed = true;
        s.active = false;
        unused = uint256(s.allocated) - s.spent;
        s.allocated = s.spent;

        if (unused != 0) unallocated[s.vaultId][s.token] += unused;
        emit ProgramUnusedReclaimed(programId, s.vaultId, s.token, unused);
    }

    // -------------------------------------------------------------------------
    // Program-Authorized Payouts (Direct & Vested via TeamTokenLocker)
    // -------------------------------------------------------------------------

    /// @notice Transfers `amount` of `programId`'s reward token directly to `recipient`.
    /// Callable exclusively by `programId`'s attached program contract, strictly capped by budget.
    function payout(uint256 programId, address recipient, uint256 amount)
        external
        nonReentrant
    {
        ProgramSlot storage s = _authorizePayout(programId, recipient, amount);
        SafeTransferLib.safeTransfer(s.token, recipient, amount);
        emit IncentivePaid(programId, s.vaultId, recipient, s.token, amount);
    }

    /// @notice Locks `amount` of `programId`'s reward token into `TeamTokenLocker` for
    /// `beneficiary` with a cliff + linear vesting schedule starting immediately.
    /// Callable exclusively by `programId`'s attached program contract.
    function payoutLocked(
        uint256 programId,
        address beneficiary,
        uint256 amount,
        uint64 cliffDuration,
        uint64 vestingDuration
    ) external nonReentrant returns (uint256 lockId) {
        if (locker == address(0)) revert LockerNotSet();
        ProgramSlot storage s = _authorizePayout(programId, beneficiary, amount);

        address tok = s.token;
        SafeTransferLib.safeApprove(tok, locker, amount);
        lockId = TeamTokenLocker(locker)
            .createLock(
                tok,
                beneficiary,
                amount,
                uint64(block.timestamp),
                cliffDuration,
                vestingDuration,
                false
            );
        SafeTransferLib.safeApprove(tok, locker, 0);

        emit IncentivePaidLocked(programId, s.vaultId, beneficiary, tok, amount, lockId);
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    function isProgramAllowed(uint256 vaultId, address program) public view returns (bool) {
        return
            openPrograms || approvedPrograms[program] || vaultApprovedPrograms[vaultId][program];
    }

    function vaultOf(uint256 vaultId) external view returns (Vault memory) {
        return _vaults[vaultId];
    }

    function programOf(uint256 programId) external view returns (ProgramSlot memory) {
        return _programs[programId];
    }

    function remainingBudget(uint256 programId) external view returns (uint256) {
        ProgramSlot storage s = _loadProgram(programId);
        return uint256(s.allocated) - s.spent;
    }

    /// @notice Live manager of the vault owning `programId`. Programs should query this live so
    /// two-step manager rotations propagate automatically.
    function programManagerOf(uint256 programId) external view returns (address) {
        ProgramSlot storage s = _loadProgram(programId);
        return _vaults[s.vaultId].manager;
    }

    // -------------------------------------------------------------------------
    // Internal Helpers
    // -------------------------------------------------------------------------

    function _authorizePayout(uint256 programId, address recipient, uint256 amount)
        internal
        returns (ProgramSlot storage s)
    {
        if (recipient == address(0) || recipient == address(this)) {
            revert ZeroAddress();
        }
        if (amount == 0) revert ZeroAmount();
        s = _loadProgram(programId);
        if (msg.sender != s.program) revert NotProgram();
        if (!s.active) revert ProgramInactive();
        if (block.timestamp < s.startTime) revert ProgramNotStarted();
        if (block.timestamp >= uint256(s.endTime) + CLAIM_GRACE) revert ProgramEnded();
        if (amount > uint256(s.allocated) - s.spent) revert BudgetExceeded();

        s.spent += uint128(amount);
    }

    function _notifyActiveBestEffort(address program, uint256 programId, bool active) internal {
        bytes memory data =
            abi.encodeCall(IIncentiveProgram.onProgramActiveChanged, (programId, active));
        assembly ("memory-safe") {
            pop(call(NOTIFY_GAS, program, 0, add(data, 0x20), mload(data), 0, 0))
        }
    }

    /// The caller must be the launch's creator (never zero, so unknown launches fail too).
    function _verifyLaunchExists(LaunchKind kind, uint256 launchId) internal view {
        if (kind == LaunchKind.INDEX_FAIR_LAUNCH) {
            if (indexFairLaunch == address(0)) revert InvalidLauncher();
            if (IndexFairLaunch(indexFairLaunch).launchOf(launchId).creator != msg.sender) {
                revert InvalidLauncher();
            }
            return;
        }
        if (kind == LaunchKind.V4_FAIR_LAUNCH) {
            if (v4FairLaunch == address(0)) revert InvalidLauncher();
            if (V4FairLaunch(payable(v4FairLaunch)).launchOf(launchId).creator != msg.sender) {
                revert InvalidLauncher();
            }
            return;
        }
        revert InvalidLauncher();
    }

    function _onlyCurator() internal view {
        if (msg.sender != curator) revert NotCurator();
    }

    function _onlyManager(uint256 vaultId) internal view returns (Vault storage v) {
        v = _loadVault(vaultId);
        if (msg.sender != v.manager) revert NotManager();
    }

    function _loadVault(uint256 vaultId) internal view returns (Vault storage v) {
        if (vaultId >= vaultCount) revert UnknownVault();
        v = _vaults[vaultId];
    }

    function _loadProgram(uint256 programId) internal view returns (ProgramSlot storage s) {
        if (programId >= programCount) revert UnknownProgram();
        s = _programs[programId];
    }

    function _pullExact(address token, address from, uint256 amount) internal {
        uint256 before = SafeTransferLib.balanceOf(token, address(this));
        SafeTransferLib.safeTransferFrom(token, from, address(this), amount);
        if (SafeTransferLib.balanceOf(token, address(this)) != before + amount) {
            revert TransferMismatch();
        }
    }
}
