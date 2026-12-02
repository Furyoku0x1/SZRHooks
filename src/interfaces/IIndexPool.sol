// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

interface IIndexPoolFactory {
    function isPool(address pool) external view returns (bool);
    function protocol() external view returns (address);
    function create(
        string memory name,
        string memory symbol,
        address[] memory tokens,
        uint256[] memory weights,
        uint256 swapFee,
        address hook,
        uint32 hookGas
    ) external returns (address pool);
}

interface IIndexPool {
    function creator() external view returns (address);
    function hook() external view returns (address);
    function started() external view returns (bool);
    function swapFee() external view returns (uint256);
    function tokens() external view returns (address[] memory);
    function weights() external view returns (uint256[] memory);
    function balances() external view returns (uint256[] memory);

    function start(uint256[] calldata amounts, uint256 shares, uint256 deadline) external;

    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn,
        uint256 limit,
        address recipient,
        uint256 deadline
    ) external returns (uint256 amountIn, uint256 amountOut);

    function donate(address token, uint256 amount) external;
    function growthIndex() external view returns (uint256);
    function exit(
        uint256 shares,
        uint256[] calldata minOut,
        address[] calldata deferring,
        uint256 deadline
    ) external;
}

interface IERC20Decimals {
    function decimals() external view returns (uint8);
}
