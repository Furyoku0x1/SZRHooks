// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Script, console2 } from "forge-std/Script.sol";
import { DaoTreasuryHook } from "../src/DaoTreasuryHook.sol";
import { V4PermanentLpFeeder } from "../src/V4PermanentLpFeeder.sol";
import { IV4PoolManager, IWETH } from "../src/interfaces/IV4PoolManager.sol";

/// @notice Deploys `V4PermanentLpFeeder` wired to a chain's Uniswap v4 `PoolManager`,
/// `DaoTreasuryHook`, and optional `WETH` wrapper (set `WETH=0x0` if unused).
contract DeployV4PermanentLpFeeder is Script {
    function run() external returns (V4PermanentLpFeeder feeder) {
        address poolManager = vm.envAddress("V4_POOL_MANAGER");
        address hook = vm.envAddress("DAO_TREASURY_HOOK");
        address weth = vm.envOr("WETH", address(0));

        vm.startBroadcast();
        feeder = new V4PermanentLpFeeder(
            IV4PoolManager(poolManager), DaoTreasuryHook(hook), IWETH(weth)
        );
        vm.stopBroadcast();

        console2.log("V4PermanentLpFeeder:", address(feeder));
        console2.log("V4 PoolManager:     ", poolManager);
        console2.log("DaoTreasuryHook:    ", hook);
        console2.log("WETH:               ", weth);
    }
}
