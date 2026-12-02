// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Optional callback interface for custom post-launch hooks activated atomically when an
/// `IndexFairLaunch` campaign graduates and starts its `IndexPool`.
interface IPostLaunchInitializer {
    function onLaunchGraduated(address indexPool, uint256 lpShares, bytes calldata initData)
        external;
}
