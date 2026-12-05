// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {PersonalVault, PersonalVaultFactory} from "../src/PersonalVault.sol";

/*
 * Deploys Parte's PersonalVault system to Arc.
 *
 * Separate from Deploy.s.sol on purpose: GroupVault's factory is already live
 * and proven (0x1D1945CD...). This script must never redeploy it.
 *
 * Order: implementation first, then factory (which stores it as immutable and
 * clones from it). The implementation is never initialised - its clones are,
 * once each, via the factory.
 *
 * No keeper: a personal vault has no grace-close and no keeper role. The owner
 * controls every path. Addresses come from env, never hardcoded.
 */
contract DeployPersonal is Script {
    /// @dev Arc's USDC ERC-20 interface. 6 decimals. Do not substitute.
    address constant ARC_USDC = 0x3600000000000000000000000000000000000000;

    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address treasury = vm.envAddress("TREASURY_ADDRESS");
        require(treasury != address(0), "TREASURY_ADDRESS unset");

        vm.startBroadcast(deployerKey);
        PersonalVault implementation = new PersonalVault();
        PersonalVaultFactory factory =
            new PersonalVaultFactory(address(implementation), ARC_USDC, treasury);
        vm.stopBroadcast();

        console2.log("");
        console2.log("=== PARTE PERSONAL VAULT v2 DEPLOYMENT ===");
        console2.log("Implementation :", address(implementation));
        console2.log("Factory        :", address(factory));
        console2.log("USDC           :", ARC_USDC);
        console2.log("Treasury       :", treasury);
        console2.log("Deployer       :", vm.addr(deployerKey));
        console2.log("Fee (bps)      :", implementation.FEE_BPS());
        console2.log("");
        console2.log("Save both addresses. The implementation is permanently locked.");
    }
}
