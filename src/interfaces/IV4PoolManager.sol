// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Minimal Uniswap v4 PoolKey matching `v4-core/types/PoolKey.sol` ABI layout verbatim.
struct V4PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

/// @notice Minimal Uniswap v4 ModifyLiquidityParams matching `v4-core/interfaces/IPoolManager.sol`.
struct V4ModifyLiquidityParams {
    int24 tickLower;
    int24 tickUpper;
    int256 liquidityDelta;
    bytes32 salt;
}

/// @notice Minimal Uniswap v4 PoolManager interface (exact ABI match to `v4-core`).
interface IV4PoolManager {
    function initialize(V4PoolKey memory key, uint160 sqrtPriceX96)
        external
        returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);

    function modifyLiquidity(
        V4PoolKey memory key,
        V4ModifyLiquidityParams memory params,
        bytes calldata hookData
    ) external returns (int256 callerDelta, int256 feesAccrued);

    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

interface IV4UnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

interface IWETH {
    function deposit() external payable;
}

/// @notice The one call used on Uniswap v4-periphery's `PositionManager`.
interface IV4PositionManager {
    /// `unlockData` is `abi.encode(bytes actions, bytes[] params)`.
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
}

/// @notice The one call used on Permit2, through which `PositionManager` pulls ERC-20s.
interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}
