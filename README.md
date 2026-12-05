# parte-contracts

Smart contracts for **Parte** — the payments product in the Weself ecosystem on
Arc (Circle's L1). Move money between people and to the people they owe: group
splitting, cross-border payments, bill pay, merchant checkout, and single-user
spending. USDC-only, non-custodial, deployed as CREATE2 clones.

> **Testnet only.** Everything here runs on Arc Testnet (chain 5042002). Nothing
> is on mainnet. Do not use with real funds.

## Contracts

**GroupVault** — a shared pool many people fund together. An admin directs
spending out to payees; unspent funds return pro-rata to each contributor's
origin address on close. Immutable, non-custodial, no admin withdrawal path.
Multi-party by definition: a standing rule can never fund one.

**PersonalVault** — a single user's own spending balance. The hub for bill pay,
merchant payment, solo marketplace orders, sending money to a person, and
spend-and-save. Method-based fees: `spend()` to an external payee charges 25 bps;
`withdrawFlex()` (cashing out to your own wallet, or moving to your own savings)
is free. Sole-owned, so the user's own automated rules may route into it.

Each vault ships with a factory using the ecosystem `bind` / `idFor` pattern:
the owner is embedded in the CREATE2 salt (`keccak256(abi.encode(id, owner))`),
so an address can only ever be deployed by its real owner — front-running the
address a group or user was given is impossible.

## Live deployments (Arc Testnet, chain 5042002)

| Contract | Address | Block |
| --- | --- | --- |
| GroupVault impl v2 | `0x05f839c529Ac7FdD76192D5f1E0B690aBE25716E` | 58374151 |
| GroupVaultFactory v2 | `0x1D1945CDaC2F72a1E4a70258729dBE8FEf904674` | 58374151 |
| PersonalVault impl v2 | `0x1570f2f8DEcf4E610d8F3A4C3b1Ca1B9565e08ad` | Locked impl + `_syncFlex` |
| PersonalVaultFactory v2 | `0xeb835aB92C27ebb141BAd371306f80EbfD89C7b6` | Allowlisted on `PolicyExecutor` v1.1 |
| ClaimReceiver impl | `0x987c0ac5A80e0B21c80dA4ecFAc0cC62265eedEC` | Locked impl + `PullPayment` isolation |
| ClaimReceiverFactory | `0xdC471109b629372Fe9A345d6AbcD73af8F1D9C71` | Per-claim CREATE2 receive addresses |

USDC (Arc ERC-20): `0x3600000000000000000000000000000000000000` (6 decimals).

## Build & test
forge build
forge test
forge coverage


## Coverage notes

`GroupVault.sol` carries three deliberately uncovered branches, documented in
`test/GroupVault.t.sol`:

- `HARD_CEILING` check in `approveExtension` — mathematically unreachable
  (`2 × 30d` extensions `< 90d` ceiling), retained as defence-in-depth.
- Two revert branches (`addApprover` admin check, `_withdrawClaimable` empty
  check) are behaviorally covered by tests but mis-credited by the coverage tool.

`PersonalVault.sol` is fully covered.

## License

MIT — see [LICENSE](./LICENSE).
