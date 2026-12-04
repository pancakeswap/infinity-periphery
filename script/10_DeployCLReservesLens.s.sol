// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import {BaseScript} from "./BaseScript.sol";
import {CLReservesLens} from "../src/pool-cl/lens/CLReservesLens.sol";
import {Create3Factory} from "pancake-create3-factory/src/Create3Factory.sol";

/**
 * Pre-req: foundry on stable (1.0) otherwise verify will fail: ref https://github.com/foundry-rs/foundry/issues/9698
 *
 * CLReservesLens has no constructor arguments: it reads the pool manager from each PoolKey, so the same contract
 * serves every CLPoolManager on a chain.
 *
 * Step 1: Deploy
 * forge script script/10_DeployCLReservesLens.s.sol:DeployCLReservesLensScript -vvv \
 *     --rpc-url $RPC_URL \
 *     --broadcast \
 *     --slow \
 *     --verify
 */
contract DeployCLReservesLensScript is BaseScript {
    function getDeploymentSalt() public pure override returns (bytes32) {
        return keccak256("INFINITY-PERIPHERY/CLReservesLens/1.0.0");
    }

    function run() public {
        Create3Factory factory = Create3Factory(getAddressFromConfig("create3Factory"));

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(deployerPrivateKey);

        bytes memory creationCode = type(CLReservesLens).creationCode;
        address clReservesLens =
            factory.deploy(getDeploymentSalt(), creationCode, keccak256(creationCode), 0, new bytes(0), 0);

        emit log_named_address("CLReservesLens", clReservesLens);

        vm.stopBroadcast();
    }
}
