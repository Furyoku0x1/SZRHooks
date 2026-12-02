// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Script } from "forge-std/Script.sol";
import { IIndexPoolFactory } from "../src/interfaces/IIndexPool.sol";
import { DaoTreasuryHook } from "../src/DaoTreasuryHook.sol";

/// @notice Deploys `DaoTreasuryHook` bound to an `IndexPoolFactory`.
contract DeployDaoTreasuryHook is Script {
    error MissingFactory();

    function run() external returns (DaoTreasuryHook hook) {
        return run(IIndexPoolFactory(vm.envAddress("INDEX_POOL_FACTORY")));
    }

    function run(IIndexPoolFactory factory) public returns (DaoTreasuryHook hook) {
        if (address(factory).code.length == 0) revert MissingFactory();
        vm.startBroadcast();
        hook = new DaoTreasuryHook(factory);
        vm.stopBroadcast();
        console2.log("DAO_TREASURY_HOOK", address(hook));
        console2.log("INDEX_POOL_FACTORY", address(factory));
        console2.logBytes32(address(hook).codehash);
    }
}
