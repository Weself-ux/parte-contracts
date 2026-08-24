// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
 * IWeselfVaultFactory
 *
 * SPINE-OWNED. Vendored local copy so Safemi can compile today, byte-exact from
 * Weself-ux/spine-contracts@main. Per the ownership ruling, interfaces consumed
 * by 2+ products live under @weself/. When a Solidity package ships, DELETE THIS
 * FILE and import instead. Do NOT change signatures here - propose changes to
 * the spine chat. A signature that drifts from the spine's routes funds to an
 * address nobody controls, with no on-chain error.
 *
 * Implemented by every product factory that deploys per-user or per-group CREATE2
 * clones: SafemiFactory, GroupVaultFactory, and any successor. The spine does NOT
 * duplicate salt derivation - PolicyExecutor's destination allowlist calls
 * predictVault() on the registered factory, so there is exactly one source of
 * truth per product and no way for the spine and a factory to disagree about an
 * address.
 */
interface IWeselfVaultFactory {
    /// @notice Deterministic clone address for `id`, whether or not it is deployed.
    /// @param id The product's own key: weself_id for per-user vaults, groupId for groups.
    /// @dev MUST be pure with respect to chain state and MUST NOT revert for an
    ///      undeployed id. The spine watches addresses before they exist.
    function predictVault(bytes32 id) external view returns (address);

    /// @notice Whether the clone for `id` has been deployed yet.
    function isDeployed(bytes32 id) external view returns (bool);

    /// @notice True only if `account` is the SOLE owner of the vault for `id`.
    /// @dev Load-bearing. PolicyExecutor calls this before every autonomous move, so
    ///      it enforces two rulings at once: money can only reach a vault the user
    ///      alone owns, and no standing rule can ever fund a multi-party pool.
    ///      Safemi: true iff id is that account's own weself_id.
    ///      Parte:  true iff the vault is a group-of-one owned by account. Any group
    ///              with a second member MUST return false, permanently.
    ///      MUST NOT revert for an undeployed id.
    function isSoleOwner(bytes32 id, address account) external view returns (bool);

    /// @notice Deploy the clone for `id`. MUST be idempotent: return the existing
    ///         address rather than reverting if already deployed.
    /// @dev Lets a deposit land before the user has ever opened the product.
    function ensureVault(bytes32 id) external returns (address);
}
