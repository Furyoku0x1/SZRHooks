# SZRHooks

Specialized hooks built for SZR's multi-token weighted pools (`IndexPool`), focused on capabilities that **3–8 tokens sharing one invariant surface** ($\prod_{i=1}^N b_i^{w_i} = K$) unlock that 2-token AMMs like Uniswap v4 cannot natively achieve without fragmenting into $\binom{N}{2} = 28$ separate pools.

---

## Hook Roadmap & Complexity Ranking

| Priority / Complexity | Hook | Status | Target Chains | Custody | Can Block Swaps? | Spec |
| :---: | :--- | :---: | :--- | :---: | :---: | :--- |
| **1 — Low** | **Live Proof-of-Backing Quarantine** | Spec | Elysium (HyperCore `0x0801`) | None | Yes (per-token surgical quarantine) | [docs/01-proof-of-backing-quarantine-hook.md](docs/01-proof-of-backing-quarantine-hook.md) |
| **2 — Medium** | **Multi-Currency DAO Treasury, Dip-Buyback & LP Staking Rewards** *(+ Locked POL & `V4PermanentLpFeeder`)* | **Implemented (34 tests)** | All chains (Robinhood, Arbitrum, Base, BNB, Elysium) | DAO revenue buffer + optional locked POL + LP staking gauge | No (fail-silent) | [docs/02-multi-currency-dao-treasury-hook.md](docs/02-multi-currency-dao-treasury-hook.md) |
| **2.5 — Medium-High** | **Single-Sided Fair Launch (`IndexFairLaunch` + `V4FairLaunch`)** | **Implemented (17 tests)** | All chains (SZR `IndexPool` + Uniswap v4 Pools & Hooks) | Pre-graduation launch escrow + optional locked LP | N/A (bootstraps & activates post-launch `IIndexHook` or Uniswap v4 Hook atomically) | [docs/04-fair-launch-hook.md](docs/04-fair-launch-hook.md) |
| **2.6 — Medium** | **Fair Launch Companion Suite (`TeamTokenLocker` + `IncentiveHub` & Custom `IIncentiveProgram`s)** | **Implemented (13 tests)** | All chains (standalone + `IndexFairLaunch` / `V4FairLaunch` integration) | Strictly non-revocable team token vesting + isolated per-program incentive vaults | N/A (standalone escrow & pluggable custom programs) | [docs/05-team-locker-and-incentives.md](docs/05-team-locker-and-incentives.md) |
| **3 — High** *(Medium for 3A)* | **Dynamic Spread-Fee, Timeboost BBO Shield & $O(N)$ Rebalancer** | Spec | Elysium (HyperCore `0x080e` + `0x0807` + v4) | None | Direct-bypass & extreme halts only (users always trade via `DynamicFeeRouter`) | [docs/03-timeboost-bbo-shield-and-rebalancer-hook.md](docs/03-timeboost-bbo-shield-and-rebalancer-hook.md) |

### Shared Technical Reference
- **[docs/00-index-hook-architecture.md](docs/00-index-hook-architecture.md)** — `IndexPool` & `IIndexHook` execution semantics, gas envelope math, approval & blocking rules, `donate()` 3-day streaming mechanics, and the shared `IHyperCoreReader` abstraction for Elysium (`CoreWire` inbox bridge today → native ArbOS HyperCore precompiles upon upgrade).

---

## Composability Overview

- **End-to-End All-Chain Launch Stack:** Hook #4 (**`IndexFairLaunch`**) lets any team launch a brand-new token with **100% 1-sided token inventory ($0 upfront quote capital)** across a multi-currency bonding curve, then atomically graduate into a live `IndexPool` with **Hook #2 (`DaoTreasuryHook`)** already configured, launch fees pre-funding the dip-buyback buffers, and minted `IDX` POL permanently locked to self-fund buybacks from LP swap fees forever.
- **Standalone All-Chain Product:** Hook #2 (**Multi-Currency DAO Treasury** + optional **`V4PermanentLpFeeder`**) requires no external oracles or precompiles—implemented and verified across 30 unit & fuzz tests in `src/DaoTreasuryHook.sol` and `src/V4PermanentLpFeeder.sol`.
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
