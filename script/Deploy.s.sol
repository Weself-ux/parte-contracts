// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {GroupVault, GroupVaultFactory} from "../src/GroupVault.sol";

/*
 * Deploys Parte's vault system to Arc.
 *
 * Order matters: the implementation must exist before the factory, because the
 * factory stores it as an immutable and clones from it.
 *
 * The implementation is NEVER initialised. Its constructor sets
 * initialised = true permanently, so nobody can claim admin on the canonical
 * address and emit real-looking events from it. Clones bypass constructors, so
 * they stay initialisable exactly once via the factory.
 *
 * Addresses come from env, never hardcoded — the same script deploys to
 * mainnet with different values and no source change.
 */
contract Deploy is Script {
    /// @dev Arc's USDC ERC-20 interface. 6 decimals. Do not substitute.
    address constant ARC_USDC = 0x3600000000000000000000000000000000000000;

    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address treasury = vm.envAddress("TREASURY_ADDRESS");
        address keeper = vm.envAddress("KEEPER_ADDRESS");

        require(treasury != address(0), "TREASURY_ADDRESS unset");
        require(keeper != address(0), "KEEPER_ADDRESS unset");
        require(treasury != keeper, "treasury and keeper must differ");

        vm.startBroadcast(deployerKey);

        GroupVault implementation = new GroupVault();
        GroupVaultFactory factory =
            new GroupVaultFactory(address(implementation), ARC_USDC, treasury, keeper);

        vm.stopBroadcast();

        console2.log("");
        console2.log("=== PARTE DEPLOYMENT (factory v2, bind/idFor) ===");
        console2.log("Implementation :", address(implementation));
        console2.log("Factory        :", address(factory));
        console2.log("USDC           :", ARC_USDC);
        console2.log("Treasury       :", treasury);
        console2.log("Keeper         :", keeper);
        console2.log("Deployer       :", vm.addr(deployerKey));
        console2.log("Fee (bps)      :", implementation.FEE_BPS());
        console2.log("");
        console2.log("Save both addresses. The implementation is permanently locked.");
    }
}
