# FlashLoanExecutor

An atomic arbitrage executor for Polygon PoS, built with a security-first approach and a Foundry test suite. Extracted as a standalone, auditable reference from a larger (now-archived) trading project.

> **Honest context:** this contract was engineered carefully but the underlying strategy proved unprofitable on real market data — [I wrote up why](#background). I'm publishing the contract because the engineering stands on its own as a reference for atomic flash-loan execution and defensive Solidity patterns, not as a money-making tool. Treat it as a study piece, **not** production-ready deployment code.

## What it does

A single owner-triggered call executes a two-leg arbitrage atomically, funded by a flash loan and reverting entirely on any shortfall:

1. `requestArbitrage(p)` — `onlyOwner` entrypoint.
2. Balancer V2 Vault `flashLoan()` → `receiveFlashLoan(this)` — 0% premium loan.
3. Uniswap V4 `PoolManager.unlock()` → `unlockCallback(this)` — Leg A swap via flash accounting (`sync`/`settle`/`take`).
4. QuickSwap V2 Router `swapExactTokensForTokens(...)` — Leg B swap.
5. Profit guard: final balance must be `≥ principal + premium + amountOutMin`, or the whole trade reverts.

## Security invariants

The contract is written around a small set of explicit invariants, each covered by a negative test:

- **Owner-gated entry.** `onlyOwner` guards `requestArbitrage`.
- **Callback spoofing prevented.** `_isInitiating` is only true between `requestArbitrage` and `vault.flashLoan`, so an attacker cannot spoof `receiveFlashLoan()` by calling `vault.flashLoan(recipient = this, ...)` themselves with malicious `userData` — any unsolicited callback reverts.
- **No `delegatecall` in the V4 callback.** Swap parameters are decoded statically into typed memory structs and passed to `PoolManager.swap` directly.
- **No dangling allowances.** The QuickSwap V2 leg uses `forceApprove(amount) → swap → forceApprove(0)`.
- **Atomic profit guard.** A shortfall reverts the entire transaction; no partial state survives.

## Tests

Foundry suite covering the security guards, split into two groups:

- **Unit guards** (run everywhere, no fork needed): caller checks on `receiveFlashLoan` / `unlockCallback`, and the owner gate on `requestArbitrage`.
- **Fork-dependent** (need real Polygon infrastructure): the initiator-spoofing guard and the profit guard drive the actual Balancer Vault, so they **skip automatically unless `POLYGON_RPC_URL` is set** (`block.chainid` check in each). The mainnet-fork happy-path stays skipped pending a Uniswap V4 pool-imbalancing helper.

```bash
forge install foundry-rs/forge-std OpenZeppelin/openzeppelin-contracts@v5.1.0
forge build
forge test                                                 # 3 unit guards pass; fork tests skip
POLYGON_RPC_URL=https://polygon-rpc.com forge test         # runs the fork tests too
```

Default `forge test` (and CI) is green: **3 passed, 3 skipped, 0 failed**.

> The contract is byte-for-byte as extracted. The only adaptation is in the test harness: the fork-dependent cases skip gracefully instead of failing when no RPC is configured.

## Known limitations (read before reusing)

- The mainnet-fork happy-path is not exercised end-to-end; the profitable route was never validated against a live PoolManager.
- V4 pools with native currency (`address(0)`) are not supported by the settle/take path.
- Infrastructure addresses are Polygon-specific and should be re-verified against official releases before any deployment.
- This was never deployed to mainnet. No audit has been performed. **Do not deploy with real funds.**

## Background

This contract came out of a personal project where I tried to build an autonomous arbitrage bot. Across ~890,000 market observations it never once found a net-profitable opportunity — the edge simply wasn't there for a retail operator. The full write-up: **[Why my autonomous trading bot made €0 (with the 890k data points)](https://www.linkedin.com/posts/alvaro-manso-rojas_mont%C3%A9-un-bot-para-ganar-dinero-solo-en-dos-share-7484556919395991552-zoYa)**.

## License

MIT — see [LICENSE](./LICENSE).
