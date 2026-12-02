# SZRHooks

Specialized hooks built for SZR's multi-token weighted pools (`IndexPool`), focused on capabilities that **3–8 tokens sharing one invariant surface** ($\prod_{i=1}^N b_i^{w_i} = K$) unlock that 2-token AMMs like Uniswap v4 cannot natively achieve without fragmenting into $\binom{N}{2} = 28$ separate pools.

---

## Hook Roadmap & Complexity Ranking

| Priority / Complexity | Hook | Target Chains | Custody | Can Block Swaps? | Spec |
| :---: | :--- | :--- | :---: | :---: | :--- |
| **1 — Low** | **Live Proof-of-Backing Quarantine** | Elysium (HyperCore `0x0801`) | None | Yes (per-token surgical quarantine) | [docs/01-proof-of-backing-quarantine-hook.md](docs/01-proof-of-backing-quarantine-hook.md) |
| **2 — Medium** | **Multi-Currency DAO Treasury & Dip-Buyback** | All chains (Robinhood, Arbitrum, Base, BNB, Elysium) | DAO revenue buffer only | No (fail-silent) | [docs/02-multi-currency-dao-treasury-hook.md](docs/02-multi-currency-dao-treasury-hook.md) |
| **3 — High** *(Medium for 3A)* | **Dynamic Spread-Fee, Timeboost BBO Shield & $O(N)$ Rebalancer** | Elysium (HyperCore `0x080e` + `0x0807` + v4) | None | Direct-bypass & extreme halts only (users always trade via `DynamicFeeRouter`) | [docs/03-timeboost-bbo-shield-and-rebalancer-hook.md](docs/03-timeboost-bbo-shield-and-rebalancer-hook.md) |

### Shared Technical Reference
- **[docs/00-index-hook-architecture.md](docs/00-index-hook-architecture.md)** — `IndexPool` & `IIndexHook` execution semantics, gas envelope math, approval & blocking rules, `donate()` 3-day streaming mechanics, and the shared `IHyperCoreReader` abstraction for Elysium (`CoreWire` inbox bridge today → native ArbOS HyperCore precompiles upon upgrade).

---

## Composability Overview

- **Standalone All-Chain Product:** Hook #2 (**Multi-Currency DAO Treasury**) requires no external oracles, precompiles, or v4 pools—it can be built, tested, and shipped immediately across every chain where `IndexPoolFactory` deploys.
- **Unified Elysium Flagship (`ElysiumIndexShield`):** Hook #1 (**Proof-of-Backing Quarantine**) and Phase 3A of Hook #3 (**Timeboost BBO Shield + Spread Quarantine**) are both 100% synchronous read-only precompile hooks with zero custody risk. They share `IHyperCoreReader` and compose cleanly into one lightweight Elysium hook, with Phase 3B ($O(N)$ global v4 rebalancing) layered on top.
- **Revenue Alignment with SZR:** Every hook operates strictly through `IndexPool.swap()` (15% swap-fee protocol cut → `SzrTreasury`/`RemoteTreasury`) and `IndexPool.donate()` (30% donation protocol cut → `SzrTreasury`/`RemoteTreasury`), aligning external pool adoption directly with SZR protocol revenue and `IndexPositions` yield harvesting.

---

## Foundry Commands

```shell
forge build
forge test
forge fmt
forge snapshot
```
