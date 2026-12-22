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
- **Minimum TWAP window of 60 s** (was any non-zero value).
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

## Dedicated-vault configuration (PR 2, unaudited until noted below)

- `setTargetWidth`, `setCooldown` and `setUseAllBalances` are Safe-only settings, so width and capital use change without a new deployment. Width floor is 50 ticks: below that the range is too close to the deviation gate to mint reliably, and 30-day replays lost most at narrow widths.
- `requestRedeploy(true)` allows one rebalance while the position is still in range. At wide settings price may not leave the range for weeks, which would otherwise delay a new width, a deposit or leftovers. It replaces only the exit condition; spot must be within half the effective deviation of TWAP both ways, and every other check still applies.
- Withdrawal minimums now use the lower of the spot and TWAP amounts. In range the token mix moves with every tick, so a TWAP-only minimum rejects honest withdrawals. The out-of-range path is unchanged because both prices sit on the same side.
