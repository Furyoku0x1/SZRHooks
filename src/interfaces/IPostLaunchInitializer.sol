// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { V4PoolKey } from "./IV4PoolManager.sol";

/// @notice Optional callback interface for custom post-launch `IIndexHook`s activated atomically
/// when an `IndexFairLaunch` campaign graduates and starts its `IndexPool`.
interface IPostLaunchInitializer {
    function onLaunchGraduated(address indexPool, uint256 lpShares, bytes calldata initData)
        external;
}

/// @notice Optional callback interface for Uniswap v4 Hooks activated atomically when a
/// `V4FairLaunch` campaign graduates, initializes its v4 pool, and adds locked LP.
interface IV4PostLaunchInitializer {
    function onV4LaunchGraduated(
        V4PoolKey calldata key,
        uint256 launchId,
        address newToken,
        uint128 liquidity,
        uint160 sqrtPriceX96,
        bytes calldata initData
    ) external;
}
