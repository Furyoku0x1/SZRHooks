// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Script, console2 } from "forge-std/Script.sol";
import { IncentiveHub } from "../src/IncentiveHub.sol";
import { MerkleIncentiveProgram } from "../src/programs/MerkleIncentiveProgram.sol";
import { SignedIncentiveProgram } from "../src/programs/SignedIncentiveProgram.sol";

/// @notice Deploys `IncentiveHub` plus the default reusable `MerkleIncentiveProgram` and
/// `SignedIncentiveProgram`, approving both in the hub when the broadcaster is `CURATOR`.
contract DeployIncentives is Script {
    function run()
        external
        returns (
            IncentiveHub hub,
            MerkleIncentiveProgram merkleProgram,
            SignedIncentiveProgram signedProgram
        )
    {
        address curator = vm.envAddress("CURATOR");
        address locker = vm.envOr("TEAM_TOKEN_LOCKER", address(0));
        address indexFairLaunch = vm.envOr("INDEX_FAIR_LAUNCH", address(0));
        address v4FairLaunch = vm.envOr("V4_FAIR_LAUNCH", address(0));
        bool approveDefaults = vm.envOr("APPROVE_DEFAULT_PROGRAMS", false);

        vm.startBroadcast();
        hub = new IncentiveHub(curator, locker, indexFairLaunch, v4FairLaunch);
        merkleProgram = new MerkleIncentiveProgram(hub);
        signedProgram = new SignedIncentiveProgram(hub);
        if (approveDefaults) {
            hub.setProgramApproved(address(merkleProgram), true);
            hub.setProgramApproved(address(signedProgram), true);
        }
        vm.stopBroadcast();

        console2.log("IncentiveHub:           ", address(hub));
        console2.log("MerkleIncentiveProgram: ", address(merkleProgram));
        console2.log("SignedIncentiveProgram: ", address(signedProgram));
        console2.log("Curator:                ", curator);
        console2.log("TeamTokenLocker:        ", locker);
    }
}
