// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Standard interface implemented by custom incentive programs attached to `IncentiveHub`.
/// @dev A single deployed program contract can serve many vaults and `programId`s simultaneously,
/// or be a bespoke single-team contract approved for one vault via `setVaultProgramApproved`.
/// Programs authorize reward distributions exclusively by calling `IncentiveHub.payout()` or
/// `IncentiveHub.payoutLocked()`, strictly capped by the hub to that `programId`'s budget.
interface IIncentiveProgram {
    /// @notice Called by `IncentiveHub` when a vault attaches this program to `programId`.
    /// @param programId Globally unique campaign attachment ID in `IncentiveHub`.
    /// @param vaultId Owning team vault ID in `IncentiveHub`.
    /// @param manager Current vault manager at attachment time (read live via `hub.programManagerOf`).
    /// @param token ERC-20 reward token allocated to this program instance.
    /// @param budget Initial token budget committed to `programId`.
    /// @param startTime Campaign payout start timestamp.
    /// @param endTime Campaign payout cutoff timestamp (after which unused budget is reclaimable).
    /// @param initData Program-specific ABI-encoded configuration parameters.
    function onProgramAttached(
        uint256 programId,
        uint256 vaultId,
        address manager,
        address token,
        uint256 budget,
        uint64 startTime,
        uint64 endTime,
        bytes calldata initData
    ) external;

    /// @notice Optional notification called when the vault manager adds budget to `programId`.
    function onBudgetIncreased(uint256 programId, uint256 addedBudget, uint256 newBudget)
        external;

    /// @notice Optional best-effort notification called when `programId` is paused or resumed.
    /// @dev Invoked with a bounded gas stipend; reverting here cannot block the manager from
    /// pausing or resuming the program in `IncentiveHub`.
    function onProgramActiveChanged(uint256 programId, bool active) external;
}
