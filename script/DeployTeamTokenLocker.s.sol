// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Script, console2 } from "forge-std/Script.sol";
import { TeamTokenLocker } from "../src/TeamTokenLocker.sol";

/// @notice Deploys `TeamTokenLocker` bound to optional immutable `INDEX_FAIR_LAUNCH` and
/// `V4_FAIR_LAUNCH` contracts (set either to `0x0` if unused on this chain).
contract DeployTeamTokenLocker is Script {
    function run() external returns (TeamTokenLocker locker) {
        address indexFairLaunch = vm.envOr("INDEX_FAIR_LAUNCH", address(0));
        address v4FairLaunch = vm.envOr("V4_FAIR_LAUNCH", address(0));

        vm.startBroadcast();
        locker = new TeamTokenLocker(indexFairLaunch, v4FairLaunch);
        vm.stopBroadcast();

        console2.log("TeamTokenLocker:  ", address(locker));
        console2.log("IndexFairLaunch:  ", indexFairLaunch);
        console2.log("V4FairLaunch:     ", v4FairLaunch);
    }
}
