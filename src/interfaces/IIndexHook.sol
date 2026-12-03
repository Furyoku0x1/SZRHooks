// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice What an `IndexPool` calls around every swap that its hook did not make itself.
interface IIndexHook {
    /// The one failure an approved hook may use to refuse a swap, from `beforeSwap` only.
    error Blocked();

    /// Called by the pool before a swap is priced. `sender` is the swap's caller.
    function beforeSwap(address sender, address tokenIn, address tokenOut) external;

    /// Called by the pool after a swap is settled.
    function afterSwap(
        address sender,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    ) external;
}

/// @notice Optional interface a hook may implement to ask its pools to call it on one side of
/// a swap only. The pool reads it once, in its constructor.
interface IIndexHookCalls {
    /// 1 for `beforeSwap` only, 2 for `afterSwap` only; anything else means both.
    function indexHookCalls() external view returns (uint256);
}
