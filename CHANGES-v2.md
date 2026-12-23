# v2 changes: Aerodrome → Aero (aero.xyz)

Legacy contract: tag `v1-aerodrome-legacy` (`src/AerodromeRebalancer.sol`). v2 contract: `src/AeroRebalancer.sol`.

## Integration changes

- **New target deployment.** WETH/cbBTC pool `0xeC3c3755…74C2` (tick spacing 1, dynamic fee), CLFactory `0x9CB22058…7a76`,
  NonfungiblePositionManager `0x4857DB57…C60b`, CLGauge `0xAbb3fb66…6D8C`, SwapRouter `0x9Ee35Bf1…D418`.
- **Swap path.** Universal Router + hard-coded legacy factory flags (`AERODROME_CL_FACTORY_2/3`) replaced by the
  Slipstream `SwapRouter.exactInputSingle` of the pool's own factory, with an exact-amount approval reset to zero.
- **Same-factory verification.** Constructor checks `factory.getPool(token0, token1, tickSpacing) == pool`,
  `npm.factory() == pool.factory()`, `swapRouter.factory() == pool.factory()`, and in AERO mode
  `pool.gauge() == gauge`, `gauge.pool() == pool`, `gauge.nft() == npm`.
- **Two reward modes (immutable `STAKED`).** `aero` stakes the NFT in the gauge; `fees` keeps it in the Safe and
  compounds collected swap fees. Fee mode rejects a non-zero gauge.

## Safety changes

- **Early-unstake penalty guard.** The new gauge forfeits accrued AERO when a position is withdrawn within
  `minStakeBlocks` of deposit (150 blocks, 100% penalty on Base at time of writing). `rebalance` reverts
  `PenaltyWindow` inside that window; `previewRebalance` reports it.
- **Idle Safe balances are no longer swept.** v1 redeployed the Safe's entire WETH/cbBTC balance on every rebalance.
  v2 snapshots balances first, redeploys only what the position released, and reverts `IdleBalanceSpent` if the
  Safe ends with less of either token than it started with. The value floor counts only this rebalance's dust.
- **Custody check on every rebalance** (staked for the Safe, or owned by the Safe), not only in `setCurrentTokenId`.
- **Module-enabled check moved to the top of `rebalance`** (`ModuleDisabled`), and `previewRebalance` reports it.
- **Swap output check.** Reverts if the router spent more than `amountIn` or delivered less than `minOut`.
- **Distinct `NotKeeper` error** for unauthorized `rebalance` callers.
- **TWAP window bounded to 300–1,800 s** (was any non-zero value).
- **New-range tick bounds** checked against `TickMath.MIN_TICK`/`MAX_TICK`.
- **Stricter approve return decoding** (`ret.length == 32`).

## Audit loop

See the "Audit log" section below (appended as each onedollaraudit.com report is triaged).

## Audit log

## Audit 1321 follow-up

- Each successful rebalance starts a cooldown of one configured TWAP window. This limits frequency, not cumulative losses. Monitor turnover and pause on unexpected activity.
- Spot and TWAP must exit on the same side, and the replacement range must contain both. Expect delayed re-entry on short moves. The swap minimum uses the higher of the spot and TWAP quotes before slippage.
- The loss floor protects the greater of the principal estimate and actual proceeds including fees. Unused dust stays idle in the Safe.
- Start with zero allowances for both tokens to the router and position manager. Revoke existing allowances separately; the module rejects rather than overwrites them.
- Before enabling, check oracle coverage, Safe NFT support, gauge status and keeper permissions. Pause before disabling; review or revoke keepers before re-enabling. A changed gauge requires a replacement module. The Safe must retain a manual exit path.

## Audit 1322 and 1324 follow-up

- Added the Safe-reset cumulative loss budget, minimum 100-tick width, tighter deviation gate and 95% reinvestment floor. The preview checks allowances and budget exhaustion but is not a full simulation.
- Audit 1324 identified price impact from our own swap. At Base block 72595553, staked 100 WETH and 3.3 cbBTC fixtures each failed at both 100 and 200 ticks. After the swap, recheck the observed tick against TWAP and recenter before minting. The event retains the entry tick. The preview estimates the pre-swap range; use a full keeper simulation for execution.
- All four regression cases passed with the change. Larger trades and thinner markets can still revert. Do not retry a failed simulation blindly or relax the 95% floor. The pinned tests need an archive-capable Base provider.

## Audit 1325 follow-up

- The default per-call loss cap is now 30 bps. The cumulative TWAP-relative budget remains 100 bps, counted in ppm (100 ppm = 1 bp). Read lossUsedPpm() and interpret BudgetReset in ppm. Even an honest trend can consume budget. Neither limit guarantees realized execution costs or total portfolio returns.
- Entry and preview allow only half the deviation band in the direction of the expected swap (10 ticks at defaults), leaving headroom within the unchanged 20-tick post-swap limit. Extreme impact still reverts deliberately. Simulate before submitting.
- Use a dedicated keeper, monitor budget and idle funds, and review pending transactions before resetting. Do not automate resets. Verify dependencies and build artifacts before deployment.

## Dedicated-vault configuration (PR 2)

- `setTargetWidth`, `setCooldown` and `setUseAllBalances` are Safe-only settings, so width and capital use change without a new deployment. Width floor is 100 ticks: narrower ranges leave more leftovers, spend the loss budget faster, sit closer to the deviation gate, and 30-day replays lost most at narrow widths.
- `requestRedeploy(validUntil)` allows one rebalance while the position is still in range. At wide settings price may not leave the range for weeks, which would otherwise delay a new width, a deposit or leftovers. It replaces only the exit condition; spot must be within half the effective deviation of TWAP both ways, and every other check still applies.
- Withdrawal minimums now use the lower of the spot and TWAP amounts. In range the token mix moves with every tick, so a TWAP-only minimum rejects honest withdrawals. The out-of-range path is unchanged because both prices sit on the same side.

### Audit 1335 (ccd73a2): 0 critical, 0 high, 1 medium, 9 low

- **M-1 fixed.** All price gates read spot inside the caller's transaction, so a hostile keeper could push spot back onto a lagging TWAP and make the Safe trade at the stale price without the loss budget noticing. A 30-second mean must now agree with the TWAP as well. Covered by a fork test that performs the push and a unit test of the exact boundary.
- **Fixed:** L-1 (request expires, is cleared by configuration changes, only waives the exit conditions), L-2 and I-11 (TWAP window 300 to 1,800 s everywhere), L-3 (more observation slots than window seconds; the pool can store one per second), L-4 (dust swaps skipped), L-5 (documentation), L-8 (floors: 4 ticks, 8 bps slippage, 5 bps loss), I-1 (preview sizes at spot), I-3 (comment), I-5 (budget checked first), I-7 (allowances checked when registering), I-13 (post-swap gate also keyed on output).
- **Accepted:** L-6 (outages) is a keeper rule, since the keeper already refuses to act when an independent price disagrees; L-7 (oversized one-sided deposits) is documented and far above this vault's size; L-9 is handled by deploying with no keepers; I-2, I-4, I-6, I-8, I-9, I-10, I-12 are documented trade-offs or not reachable on Base.

### Audit 1336 (e53032d): 0 critical, 0 high, 1 medium, 6 low

- **M-1 fixed.** The 30-second mean could not see a move from the last few seconds or the current one. Three layers now cover it: the last completed second must agree with TWAP too; the TWAP must be within 40 bps of the Chainlink ETH/BTC ratio; and a keeper must be a plain EOA, so it cannot push, rebalance and unwind atomically. Over 30 days the pool's 10-minute mean was a median of 6 and a 99th percentile of 33 ticks from Chainlink at evenly spaced samples, so the 40 bps limit mostly stops rebalances during fast moves, as intended. Fork tests cover moves 45 s old, 2 s old, and one that only the reference price can see.
- This also closes the outage gap accepted after 1335 (L-6), on-chain rather than by keeper rule.
- **Fixed:** L-1 (every risk, keeper and budget change clears a request; none while paused), L-2 (absolute expiry), L-5 (cannot expire inside a running cooldown), L-6 (TWAP must sit in the middle half of the new range), I-1 (per-call loss cap at most 50 bps), I-3 in part (preview shares every start condition).
- **Reduced and accepted:** L-3 and L-4 shrink with width, so the floor is back to 100 ticks. This vault runs `useAllBalances`, which redeploys leftovers. I-2, I-4, I-5, I-6 and I-7 are documented or not reachable here.

### Audit 1337 (22dd66c): 0 critical, 0 high, 2 medium, 8 low

The audit confirms the stale-TWAP attack of 1335 and 1336 no longer works.

- **M-1 fixed.** A keeper could still push spot within the band in a separate transaction of the same block (about 17 bps of capital per call, mostly recorded). Spot must now be within 2 ticks of the last completed second. This applies to every caller, which also closes L-1 (a relayed Safe transaction).
- **M-2 reduced, remainder accepted.** After a sequencer stall, catch-up blocks carry old timestamps, so every on-chain freshness check can pass at pre-stall prices. The EVM has no real clock, so no contract can rule this out. On-chain: feed answers must be under 25 minutes old and postdate the last sequencer change. Off-chain: the keeper refuses to send when the chain head lags real time and uses short deadlines. Rejecting zero-gas-price deposit transactions was considered and left out: it would also reject ordinary call simulation, which the keeper depends on.
- **Fixed:** L-2 (feed age; measured maximum over 30 days was 1,207 s), L-3 (preview checks custody, liquidity and the middle-half rule), L-4 (a request needs a 5-minute usable window), L-5 (one symmetric start band, half the effective deviation), L-6 (deploy-time keepers removed), L-7 (the only external dependency, a reentrancy guard, is now in the contract; test libraries do not affect the bytecode), L-8 (deviation setting capped at 24 ticks, below the middle-half rule).
- **Informational items** are documented in the README or accepted. A sustained cbBTC/BTC basis above 40 bps, or a retired feed, stops the module and needs a replacement; that is the intended failure direction.

### Audit 1338 (a26c586): 0 critical, 0 high, 1 medium, 4 low

- **M-1 fixed.** "The last completed second" was still one value that a keeper could set with a push in the previous block. The module now reads the closing tick of each of the last 30 seconds: every one must be near TWAP, so a market that has moved away is seen at full size however recent the move, and spot must match each of the last 5, so a push must be held against arbitrage. Spot, not only TWAP, must also agree with Chainlink. Fork tests replay the reported trace with the push held for 1, 4 and 20 seconds.
- **Residual, accepted.** A real move and its reversal inside single seconds, repeated for 5 seconds against arbitrage and before Chainlink updates, remains invisible. So does the TWAP-relative part of the mark, about 5 bps of capital per call.
- **L-1** closed by the same check; the README recommends `requestRedeploy` over a Safe-signed `rebalance`. **L-2:** a dead position id can be cleared with `setCurrentTokenId(0)`; the keeper simulates the real call, not only the preview. **L-3** and **L-4** accepted: the floors are documented, the deployed settings are far from them, and blocking the module by donation costs the attacker the donation. This vault is staked, so third parties cannot add to its NFT.

### Audit 1339 (8d3c9ca): 0 critical, 0 high, 1 medium, 5 low. Contract frozen here.

`src/AeroRebalancer.sol` is unchanged since this audit; only documentation changed afterwards. The audit found no way for a keeper or third party to take the Safe's funds, and confirmed the 1338 fix is correct as written.

- **M-1 accepted.** The audit classes it as an accepted trade-off whose cost was understated. The module sees the closing tick of each second, so a hostile keeper does not have to hold a price for 5 seconds; it has to win the last block of one second and the first block of the next, five times in a row for the in-band case and thirty times for a stale TWAP. The comments in the contract say "held against arbitrage", which overstates it. Worst case for the thirty-placement path is about 28 bps of capital, bounded by the Chainlink limit and mostly not recorded by the loss budget. The audit estimates that path costs a few thousand dollars per attempt regardless of vault size, so it pays only against a vault of several million dollars. The keeper here is the owner's own wallet.
- **L-1 accepted.** The unrecorded part of a legitimate call can reach about 7.5 bps, not 5, for a vault large enough to move the pool 30 ticks (about 7.5 cbBTC). This vault is far smaller.
- **L-2 accepted.** During a sequencer stall a hostile keeper could force-include a call from L1. Owners can force-include `pause()` the same way.
- **L-3 procedural.** `targetWidth` survives registering a new position. Set the width in the same batch as `setCurrentTokenId`.
- **L-4 accepted.** Blocking rebalances by nudging the price costs the attacker thousands of dollars per hour and gains nothing.
- **L-5 accepted.** The preview can revert on a burned position or miss a budget overrun. The keeper simulates the real call before sending.
