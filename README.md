# Aero Auto-Balance

`AeroRebalancer` is a [**Gnosis Safe module**](https://docs.safe.global/advanced/smart-account-modules) for **Base**. It centers an **Aero (aero.xyz) Slipstream** concentrated-liquidity position on the pool's current tick by withdrawing liquidity, swapping as needed, minting a new position with the **current width by default or a Safe-selected width**, and enforcing TWAP-deviation, slippage, deadline, idle-balance, and LP-principal value-floor checks. `rebalance(deadline)` is callable by the Safe and Safe-allowlisted keepers; configuring the Safe, enabling the module, and setting strategy parameters stays with Safe owners.

## Watch the 2-minute explainer

<a href="https://reports.mykclawd.xyz/videos/aero-v2-pilot-explainer.mp4"><img src="docs/explainer-preview.gif" width="300" alt="Animated preview: a robot moves a block of BTC and ETH to follow a boat, which stands for the price, while AERO rains down. Click to watch the video."></a>

[▶ Watch with sound](https://reports.mykclawd.xyz/videos/aero-v2-pilot-explainer.mp4)

It explains the range, the rebalance, why each move costs money, and why wider ranges move less often.

**Update, Dec 23, 2026:** the video says 600 ticks finished slightly ahead of holding in a 30-day replay. That was a single starting time. Averaged over 12 start times, 600 finished about 1.5% behind holding, with results from about 4% behind to slightly ahead. See the [daily scoreboard](https://mykclawd.xyz/aero) for current numbers. Replays are not a promise of future results.

## How it works

Each deployment picks one immutable reward mode:

- **`aero`** (`stakeInGauge = true`): the position NFT is staked in the pool's CLGauge and earns AERO. The module refuses to unstake inside the gauge's early-unstake penalty window (currently 150 blocks with a 100% penalty on accrued AERO) and reports `PenaltyWindow` from `previewRebalance()`.
- **`fees`** (`stakeInGauge = false`): the NFT stays in the Safe and earns swap fees; collected fees are compounded into the new position.

One-leg swaps go through the Slipstream `SwapRouter` of the same factory as the pool (`exactInputSingle`), approved for the exact input and reset to zero afterwards. By default, only the tokens the tracked position releases are redeployed.

### Dedicated vaults

Only the Safe can call `setUseAllBalances(true)`. Enable this only if **all current and future WETH and cbBTC in this Safe belong to this strategy**. Each eligible rebalance includes both balances, including previous leftovers, in swap sizing and the protected starting value. This also increases the absolute capital exposed to the percentage loss limits. AERO and native ETH are not swept.

This does not trigger an immediate deposit. Unused amounts may remain until the next successful rebalance; use `requestRedeploy(validUntil)` to put them to work without waiting for price to leave the range. A deposit too large for one swap within the oracle band blocks every rebalance, including ordinary out-of-range ones, until the Safe turns the mode off, removes the surplus or balances it by hand. Use `setUseAllBalances(false)` to reserve idle balances again; this does not withdraw deployed capital.

The bundled deploy script targets the **Base mainnet Aero WETH/cbBTC** Slipstream **tick-spacing-1** pool `0xeC3c…74C2`, with gauge, position manager, and router addresses from [`dromos-labs/metadex-slipstream-public`](https://github.com/dromos-labs/metadex-slipstream-public/blob/main/deployment-addresses/cl-base.json). The constructor cross-checks reported factory and gauge links. Verify the deployment addresses independently: a factory getter is not proof of provenance.

The legacy Aerodrome (pre-Oct-2026) version is preserved at tag `v1-aerodrome-legacy`; see [`CHANGES-v2.md`](CHANGES-v2.md).

## Prerequisites

- [Foundry](https://book.getfoundry.sh/getting-started/installation) (`forge`, `cast`)
- Solidity **0.8.28** and **via IR** enabled (already set in `foundry.toml`)
- Optional: a Base mainnet RPC URL for deployment and fork tests

## Clone and install dependencies

This project uses Foundry remappings for `forge-std`, OpenZeppelin, and Safe contracts. If `lib/` is missing (it is listed in `.gitignore` in this repo), install dependencies from the repository root:

```bash
forge install foundry-rs/forge-std --no-commit
forge install OpenZeppelin/openzeppelin-contracts --no-commit
forge install safe-global/safe-smart-account --no-commit
```

Build:

```bash
forge build
```

## Environment variables

Copy the example env file and fill in values:

```bash
cp .env.example .env
```

| Variable | Purpose |
|----------|---------|
| `BASE_RPC_URL` | Base RPC (e.g. `https://mainnet.base.org` or your provider) |
| `BASESCAN_API_KEY` | Optional—verification / explorer tooling if you use it |
| `SAFE_ADDRESS` | The Gnosis Safe that will own positions and enable this module; read by [`DeployAeroRebalancer.s.sol`](script/DeployAeroRebalancer.s.sol) via `vm.envAddress` |
| `REWARD_MODE` | Optional `aero` (default, stake in gauge) or `fees` (unstaked, earn swap fees) |

Never commit `.env`. With Foundry’s default behavior, **`forge script` loads `.env` from the repo root** when present, so `SAFE_ADDRESS` and `BASE_RPC_URL` are picked up automatically for the commands below—you can still override with `export` or inline flags.

**Do not store the deployer private key in `.env` for this workflow.** Supply it only through a CLI wallet flag (next section).

## Tests

Unit tests (mocks, no RPC):

```bash
forge test
```

Fork tests ([`test/AeroRebalancer.fork.t.sol`](test/AeroRebalancer.fork.t.sol)) exercise Base mainnet state. They **skip** if `BASE_RPC_URL` is unset. A configured but unavailable RPC fails the suite:

```bash
export BASE_RPC_URL=https://mainnet.base.org
forge test --match-contract AeroRebalancerForkTest
```

## Deploy the module

From the repo root: put **`SAFE_ADDRESS`** (and usually **`BASE_RPC_URL`**) in `.env`—there is **no `DEPLOYER_PRIVATE_KEY` (or any deploy key) in `.env`** for this project. The deployer identity is passed only when you run `forge script`, via a wallet flag below.

Deployer **pays gas** and sends the contract creation transaction; the **module’s `SAFE` immutable** is set from `SAFE_ADDRESS`. The deploy account does not need to be a Safe signer, but it must be funded with Base ETH for `--broadcast`.

| Input | Where it comes from |
|-------|---------------------|
| `SAFE_ADDRESS` | `.env` (or shell), read inside the script |
| `BASE_RPC_URL` | `.env` or `--rpc-url` |
| `BASESCAN_API_KEY` | `.env` or shell, used by Foundry when `--verify` is passed |
| Deployer signing key | **CLI only**—[`--private-key`](https://book.getfoundry.sh/reference/forge/forge-script#wallet-options), [`--keystore`](https://book.getfoundry.sh/reference/forge/forge-script#wallet-options), [`--ledger`](https://book.getfoundry.sh/reference/forge/forge-script#wallet-options), [`--interactive`](https://book.getfoundry.sh/reference/forge/forge-script#wallet-options), etc.—not from `.env` |

**Simulate locally** (dry run—no transactions sent on-chain). No wallet flags are required; Forge estimates gas only.

```bash
forge script script/DeployAeroRebalancer.s.sol:DeployAeroRebalancer \
  --rpc-url "$BASE_RPC_URL"
```

**Broadcast to Base** (deploy for real). **`--broadcast` requires a signer** (`--private-key`, keystore, hardware wallet, etc.). Typical pattern: define a **shell-only** variable for the session (not in `.env`), then pass it into Foundry:

```bash
# Use a throwaway shell variable; never commit this line or add it to `.env`.
DEPLOY_PK='<hex_private_key>'

forge script script/DeployAeroRebalancer.s.sol:DeployAeroRebalancer \
  --rpc-url "$BASE_RPC_URL" \
  --broadcast \
  --verify \
  --private-key "$DEPLOY_PK"
```


The `--verify` flag uses the `base` explorer configuration in [`foundry.toml`](foundry.toml) and the `BASESCAN_API_KEY` environment variable. You can instead pass `--private-key <hex_private_key>` inline, or use `--keystore`, `--ledger`, `--interactive`, etc.—see [`forge script` wallet options](https://book.getfoundry.sh/reference/forge/forge-script#wallet-options). Raw keys can end up in **shell history** and process listings; keystores or hardware wallets are safer when you can use them.

On success, `forge script` prints the deployed contract address and writes run artifacts under `broadcast/` (ignored by git). The script also **logs** the module address, configured Safe.

### Enable on the Safe (required)

After deployment, **Safe owners** must:

1. **Enable the module** – e.g. `Safe.enableModule(<deployed AeroRebalancer address>)` via Safe UI or a transaction you craft.
2. **Register the position NFT** – the module tracks one Slipstream NFT at a time. From the Safe, call `setCurrentTokenId(tokenId)` on the deployed contract. Preconditions on-chain enforce that:
   - the NFT matches this pool’s `token0` / `token1` and tick spacing;
   - liquidity is non-zero;
   - in `aero` mode the NFT is **staked in the gauge** for this Safe (`NotStaked` otherwise); in `fees` mode the Safe owns the NFT (`NotOwned` otherwise).

Liquidity withdrawals and swaps are executed **through the Safe** via `execTransactionFromModuleReturnData`; start with zero WETH and cbBTC allowances to both the NPM and router. The module manages approvals during the transaction.

### Optional configuration (Safe-only calls)

Configurable via Safe-originated transactions on the module (see [`src/AeroRebalancer.sol`](src/AeroRebalancer.sol)):

- `setKeeper(keeper, allowed)` – allow plain EOAs to call `rebalance(deadline)` (the Safe can always call it). There are no deploy-time keepers.
- `setTwapWindow`, `setMaxTickDeviation`, `setMaxSlippageBps`, `setMaxRebalanceLossBps`
- `pause` / `unpause`

Anyone can call **`previewRebalance()`** view to see whether `rebalance(deadline)` would succeed and why not. Keepers should pass a near-term deadline, for example `block.timestamp + 5 minutes`, so stale queued transactions fail instead of executing later.

### Other pools / networks

[`DeployAeroRebalancer.s.sol`](script/DeployAeroRebalancer.s.sol) is hard-coded for the Base Aero WETH/cbBTC tick-spacing-1 pool, gauge, position manager, and SwapRouter. Deploying against another SlipStream deployment requires deploying with your own constructor parameters (`pool`, `gauge`, `npm`, `swapRouter`, and risk parameters)—for example via a script you derive from that file or directly in Solidity. The constructor rejects a router or position manager from a different factory than the pool.

## Using this codebase in another Foundry project

Treat it as a normal dependency:

```bash
forge install <your-git-remote>/aerodrome-auto-balance --no-commit
```

Add remappings that match this repo’s `foundry.toml` (paths under `lib/aerodrome-auto-balance/...` depend on the install path), then import `AeroRebalancer` from the installed `src` path.

## License

SPDX-License-Identifier: MIT (see contract headers).

## Operating limits after audit 1322

This revision requires a new module deployment and Safe authorization. Merging does not change an existing module. The previous audits do not cover this revision.

- Only the Safe can call `setTargetWidth(int24)`. Use total width in ticks, not half-width or the pool’s fixed tick spacing. Tracked and target widths must be 100–20,000 ticks and aligned to pool spacing. On Base CL1, 100 ticks spans about 1% in total. A narrow range may fail the existing TWAP or reinvestment checks.
- Setting a target does not trade or change the current NFT. The next eligible rebalance uses it and it persists. Set `0` to inherit the then-current NFT width, not necessarily the original 100 ticks. Preview estimates the new range before price impact.
- Only the Safe can call `requestRedeploy(uint64 validUntil)` (absolute timestamp, at most one day ahead; 0 cancels). Until then it allows one rebalance without a TWAP-confirmed exit from the range, so a new width takes effect promptly. Deposits and leftovers are included only with `setUseAllBalances(true)`. Spot must be within half the effective deviation of TWAP in both directions; every other check is unchanged. Changing any setting except the cooldown, pausing, registering a position or a successful rebalance clears it, so make it the last call of a configuration batch.
- Every start needs spot, and the closing tick of each of the last 30 seconds, within half the effective deviation of TWAP in both directions. Spot must also be within 2 ticks of each of the last 5 seconds, so a pushed price has to be in place at five second boundaries in a row. Over 30 days this passed about 80% of the time at evenly spaced samples; the keeper retries.
- TWAP and spot must each be within 40 bps of the Chainlink ETH/USD and BTC/USD ratio. This fails closed when an answer is over 25 minutes old or predates the last sequencer status change, when the L2 sequencer feed reports an outage, and after recovery until one TWAP window has passed and both feeds have published again. The Safe can always exit by hand.
- All times are L2 block time. After a sequencer stall, catch-up blocks can carry old timestamps in which every check looks fresh. No contract can detect that, so a keeper must not send while the chain head lags real time, must use short deadlines and must drop pending transactions on a stall. Pause the module during a Base incident.
- Keepers must be plain EOAs sending direct transactions; contracts and accounts with delegated code (EIP-7702) are rejected. This removes atomic, flash-funded sandwiches, not same-block ordering. Treat a keeper key as able to spend the loss budget, plus the residual described under audit 1339 in `CHANGES-v2.md`. That residual only pays against a vault worth millions; review the design before holding that much. Prefer `requestRedeploy` plus a keeper over a Safe-signed `rebalance`: signatures for the latter can be executed by anyone, at a moment they choose, until its deadline. Never allowlist the L2 alias of an L1 contract.
- No other module or fallback handler on the Safe may be able to call this module as the Safe.
- Only the Safe can call `setCooldown(uint32)` with 60–86,400 seconds. It initializes from the constructor TWAP window and then changes independently. A running cooldown keeps its deadline. The gauge penalty window and keeper polling interval still apply.

The deployment uses 600 seconds for TWAP and cooldown, a 20-tick deviation gate and 50 bps slippage. Effective deviation cannot exceed half the numerical slippage setting in ticks. Fees and impact can still cause a revert. Simulate from the keeper before sending; preview is not an execution guarantee.

The new NFT alone must hold at least 95% of the protected starting value at TWAP. A transaction that would leave more behind without offsetting gains reverts. Reduce position size or widen the range if this persists.

Monitor lossUsedPpm. Each positive TWAP-relative loss rounds up to one part per million; gains do not refund it. At 10,000 ppm (100 bps) total the module stops. A call exceeding the remainder reverts even before the counter reaches 10,000 ppm. Only the Safe can call resetLossBudget() after reviewing performance. This is a sum of per-call loss rates, not a portfolio drawdown limit. It excludes gas, time out of range and market moves between transactions.
