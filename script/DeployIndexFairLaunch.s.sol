// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Script, console2 } from "forge-std/Script.sol";
import { IndexFairLaunch } from "../src/IndexFairLaunch.sol";
import { IIndexPoolFactory } from "../src/interfaces/IIndexPool.sol";

/// @notice Deploys `IndexFairLaunch` bound to `INDEX_POOL_FACTORY`.
contract DeployIndexFairLaunch is Script {
    function run() external returns (IndexFairLaunch launcher) {
        address factory = vm.envAddress("INDEX_POOL_FACTORY");

        vm.startBroadcast();
        launcher = new IndexFairLaunch(IIndexPoolFactory(factory));
        vm.stopBroadcast();

        console2.log("IndexFairLaunch: ", address(launcher));
        console2.log("Factory:         ", factory);
        console2.log("Protocol:        ", launcher.protocol());
    }
}
