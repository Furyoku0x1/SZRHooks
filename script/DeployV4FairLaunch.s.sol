// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Script, console2 } from "forge-std/Script.sol";
import { V4FairLaunch } from "../src/V4FairLaunch.sol";
import {
    IPermit2,
    IV4PoolManager,
    IV4PositionManager,
    IWETH
} from "../src/interfaces/IV4PoolManager.sol";

/// @notice Deploys `V4FairLaunch` bound to Uniswap v4 `PoolManager`, optional `WETH`, and SZR
/// `PROTOCOL` fee recipient.
contract DeployV4FairLaunch is Script {
    function run() external returns (V4FairLaunch launcher) {
        address poolManager = vm.envAddress("V4_POOL_MANAGER");
        address weth = vm.envOr("WETH", address(0));
        address protocol = vm.envAddress("PROTOCOL");
        // Both optional: leave unset to deploy without integrator-locker (NFT) launches.
        address positionManager = vm.envOr("V4_POSITION_MANAGER", address(0));
        address permit2 = vm.envOr("PERMIT2", address(0));

        vm.startBroadcast();
        launcher = new V4FairLaunch(
            IV4PoolManager(poolManager),
            IWETH(weth),
            protocol,
            IV4PositionManager(positionManager),
            IPermit2(permit2)
        );
        vm.stopBroadcast();

        console2.log("V4FairLaunch:   ", address(launcher));
        console2.log("V4 PoolManager: ", poolManager);
        console2.log("WETH:           ", weth);
        console2.log("Protocol:       ", protocol);
        console2.log("PositionManager:", positionManager);
        console2.log("Permit2:        ", permit2);
    }
}
