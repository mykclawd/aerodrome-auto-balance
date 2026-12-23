// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

import {ISafe} from "./interfaces/ISafe.sol";
import {ICLPool} from "./interfaces/ICLPool.sol";
import {ICLFactory} from "./interfaces/ICLFactory.sol";
import {ICLGauge} from "./interfaces/ICLGauge.sol";
import {ICLGaugeFactory} from "./interfaces/ICLGaugeFactory.sol";
import {INonfungiblePositionManager as INPM} from "./interfaces/INonfungiblePositionManager.sol";
import {ISwapRouter} from "./interfaces/ISwapRouter.sol";
import {IERC20Minimal} from "./interfaces/IERC20Minimal.sol";
import {IAggregatorV3} from "./interfaces/IAggregatorV3.sol";

import {TickMath} from "./libraries/TickMath.sol";
import {LiquidityAmounts} from "./libraries/LiquidityAmounts.sol";
import {OracleLibrary} from "./libraries/OracleLibrary.sol";
import {FullMath} from "./libraries/FullMath.sol";
import {FixedPoint96} from "./libraries/FixedPoint96.sol";

/// @title AeroRebalancer
/// @notice Gnosis Safe module that rebalances the Safe's Aero (aero.xyz) Slipstream concentrated-liquidity
///         position so it is always centered on the current pool tick.
///         Two immutable reward modes:
///           - STAKED == true  ("AERO rewards"): the position NFT lives in the pool's CLGauge and earns AERO.
///           - STAKED == false ("swap fees"):    the position NFT stays in the Safe and earns swap fees,
///                                               which are compounded into the new position on rebalance.
///         `rebalance(deadline)` is callable by the Safe and Safe-allowlisted keepers. Every external call
///         routed through the Safe is locked to immutable target contracts and to the minimum sequence of
///         operations required to keep the position in range. By default only position proceeds are used. Dedicated
///         vaults may opt into reinvesting both pool-token balances on every rebalance.
contract AeroRebalancer is ReentrancyGuard {
    /* -------------------------------------------------------------------------- */
    /*                                  Constants                                  */
    /* -------------------------------------------------------------------------- */

    uint256 public constant BPS_DENOM = 10_000;
    uint16 public constant MAX_ALLOWED_SLIPPAGE_BPS = 500;
    uint16 public constant MAX_ALLOWED_LOSS_BPS = 50;
    int24 public constant MAX_ALLOWED_TICK_DEVIATION = 1000;
    uint32 public constant MIN_TWAP_WINDOW = 300;
    uint32 public constant MAX_TWAP_WINDOW = 1800;
    /// @dev Short mean that must agree with the TWAP. A swap in the caller's own transaction cannot move it.
    uint32 public constant RECENT_WINDOW = 30;
    /// @dev Largest accepted distance between the TWAP and the Chainlink token0/token1 price.
    uint256 public constant MAX_REFERENCE_DEVIATION_BPS = 40;
    uint256 public constant MAX_FEED_AGE = 1 hours;
    int24 public constant MIN_TICK_DEVIATION = 4;
    uint16 public constant MIN_SLIPPAGE_BPS = 8;
    uint16 public constant MIN_LOSS_BPS = 5;
    uint32 public constant MAX_REDEPLOY_TTL = 1 days;

    /* -------------------------------------------------------------------------- */
    /*                                  Immutables                                 */
    /* -------------------------------------------------------------------------- */

    address public immutable SAFE;
    address public immutable POOL;
    address public immutable GAUGE; // address(0) when STAKED == false
    address public immutable GAUGE_FACTORY; // address(0) when STAKED == false
    address public immutable NPM;
    address public immutable SWAP_ROUTER;
    address public immutable POOL_FACTORY;
    address public immutable TOKEN0;
    address public immutable TOKEN1;
    int24 public immutable TICK_SPACING;
    bool public immutable STAKED;
    address public immutable FEED0; // Chainlink token0 / USD
    address public immutable FEED1; // Chainlink token1 / USD, same decimals as FEED0
    address public immutable SEQUENCER_FEED; // Chainlink L2 sequencer uptime
    uint256 internal immutable UNIT0; // one whole token0
    uint256 internal immutable UNIT1; // one whole token1

    /* -------------------------------------------------------------------------- */
    /*                                Mutable state                                */
    /* -------------------------------------------------------------------------- */

    uint256 public currentTokenId;
    uint32 public twapWindow;
    int24 public maxTickDeviation;
    error LossBudget();
    error Underinvested();
    event BudgetReset(uint256 previous);
    uint256 public lossUsedPpm;
    uint256 public constant LOSS_LIMIT_BPS = 100;
    /// @dev Hard floor for any range the module tracks or mints. Narrow ranges rebalance more often and spend
    ///      the loss budget faster; the Safe chooses the operating width with `setTargetWidth`.
    int24 public constant MIN_WIDTH = 100;
    int24 public constant MAX_WIDTH = 20_000;
    uint32 public constant MIN_COOLDOWN = 60;
    uint32 public constant MAX_COOLDOWN = 1 days;
    error Cooldown();
    error UnconfirmedExit();
    uint256 public nextRebalanceAt;
    /// @notice Width (in ticks) used for the next minted range. 0 keeps the current position's width.
    int24 public targetWidth;
    bool public useAllBalances;
    /// @notice Last timestamp at which a one-shot Safe redeploy request may be used; 0 when there is none.
    uint64 public redeployValidUntil;
    event RedeployRequestSet(uint64 validUntil);
    event UseAllBalancesSet(bool enabled);
    /// @notice Minimum seconds between successful rebalances.
    uint32 public cooldown;
    event TargetWidthSet(int24 previous, int24 current);
    event CooldownSet(uint32 previous, uint32 current);

    uint16 public maxSlippageBps;
    uint16 public maxRebalanceLossBps;
    bool public paused;
    mapping(address => bool) public keepers;

    /* -------------------------------------------------------------------------- */
    /*                                   Errors                                    */
    /* -------------------------------------------------------------------------- */

    error ZeroAddress();
    error ConfigMismatch();
    error NotSafe();
    error NotKeeper();
    error KeeperNotEOA();
    error BadReference();
    error ModuleDisabled();
    error IsPaused();
    error InRange();
    error TwapDeviation();
    error WidthChanged();
    error NotInRange();
    error NotStaked();
    error NotOwned();
    error PenaltyWindow();
    error StaleApproval();
    error IdleBalanceSpent();
    error ValueFloor();
    error SafeCallFailed();
    error TokenIdUnset();
    error InvalidParam();
    error ExecFailed();

    /* -------------------------------------------------------------------------- */
    /*                                   Events                                    */
    /* -------------------------------------------------------------------------- */

    event Rebalanced(
        uint256 indexed oldTokenId,
        uint256 indexed newTokenId,
        int24 currentTick,
        int24 newTickLower,
        int24 newTickUpper,
        uint256 valueBefore,
        uint256 valueAfter,
        uint256 swapIn,
        uint256 swapOut
    );
    event PausedSet(bool paused);
    event CurrentTokenIdSet(uint256 indexed previous, uint256 indexed current);
    event TwapWindowSet(uint32 previous, uint32 current);
    event MaxTickDeviationSet(int24 previous, int24 current);
    event MaxSlippageBpsSet(uint16 previous, uint16 current);
    event MaxRebalanceLossBpsSet(uint16 previous, uint16 current);
    event KeeperSet(address indexed keeper, bool allowed);

    /* -------------------------------------------------------------------------- */
    /*                                  Modifiers                                  */
    /* -------------------------------------------------------------------------- */

    modifier onlySafe() {
        if (msg.sender != SAFE) revert NotSafe();
        _;
    }

    modifier onlyKeeperOrSafe() {
        if (msg.sender != SAFE) {
            if (!keepers[msg.sender]) revert NotKeeper();
            // A keeper must send a plain transaction. Through a contract, or an account with delegated code, it could
            // move the pool, rebalance and move it back in one atomic step.
            if (msg.sender != tx.origin || msg.sender.code.length != 0) revert KeeperNotEOA();
        }
        _;
    }

    /* -------------------------------------------------------------------------- */
    /*                                 Constructor                                 */
    /* -------------------------------------------------------------------------- */

    struct ConstructorParams {
        address safe;
        address pool;
        address gauge; // must be pool.gauge() when stakeInGauge, address(0) otherwise
        address npm;
        address swapRouter;
        bool stakeInGauge;
        address[] initialKeepers;
        uint32 twapWindow;
        int24 maxTickDeviation;
        uint16 maxSlippageBps;
        uint16 maxRebalanceLossBps;
        address feed0;
        address feed1;
        address sequencerFeed;
    }

    constructor(ConstructorParams memory p) {
        if (p.safe == address(0) || p.pool == address(0) || p.npm == address(0) || p.swapRouter == address(0)) {
            revert ZeroAddress();
        }
        if (
            p.twapWindow < MIN_TWAP_WINDOW || p.twapWindow > MAX_TWAP_WINDOW
                || p.maxSlippageBps > MAX_ALLOWED_SLIPPAGE_BPS || p.maxRebalanceLossBps > MAX_ALLOWED_LOSS_BPS
                || p.maxTickDeviation < MIN_TICK_DEVIATION || p.maxSlippageBps < MIN_SLIPPAGE_BPS
                || p.maxRebalanceLossBps < MIN_LOSS_BPS || p.maxTickDeviation > MAX_ALLOWED_TICK_DEVIATION
        ) {
            revert InvalidParam();
        }

        SAFE = p.safe;
        POOL = p.pool;
        NPM = p.npm;
        SWAP_ROUTER = p.swapRouter;
        STAKED = p.stakeInGauge;

        // Defense-in-depth: read pool, confirm every periphery contract belongs to the same factory.
        ICLPool poolI = ICLPool(p.pool);
        address factory = poolI.factory();
        POOL_FACTORY = factory;
        TOKEN0 = poolI.token0();
        TOKEN1 = poolI.token1();
        TICK_SPACING = poolI.tickSpacing();
        if (TICK_SPACING <= 0) revert InvalidParam();
        if (factory == address(0) || ICLFactory(factory).getPool(TOKEN0, TOKEN1, TICK_SPACING) != p.pool) {
            revert ConfigMismatch();
        }
        if (INPM(p.npm).factory() != factory || ISwapRouter(p.swapRouter).factory() != factory) {
            revert ConfigMismatch();
        }

        if (p.stakeInGauge) {
            if (p.gauge == address(0)) revert ZeroAddress();
            if (poolI.gauge() != p.gauge || ICLGauge(p.gauge).pool() != p.pool || ICLGauge(p.gauge).nft() != p.npm) {
                revert ConfigMismatch();
            }
            address gaugeFactory = ICLGauge(p.gauge).gaugeFactory();
            if (gaugeFactory == address(0)) revert ConfigMismatch();
            GAUGE = p.gauge;
            GAUGE_FACTORY = gaugeFactory;
        } else {
            if (p.gauge != address(0)) revert ConfigMismatch();
        }

        if (IAggregatorV3(p.feed0).decimals() != IAggregatorV3(p.feed1).decimals()) revert ConfigMismatch();
        FEED0 = p.feed0;
        FEED1 = p.feed1;
        SEQUENCER_FEED = p.sequencerFeed;
        UNIT0 = 10 ** IERC20Minimal(TOKEN0).decimals();
        UNIT1 = 10 ** IERC20Minimal(TOKEN1).decimals();
        _validateTwapWindow(poolI, p.twapWindow);
        if (_referenceReason(OracleLibrary.consult(p.pool, p.twapWindow), p.twapWindow) != bytes4(0)) {
            revert BadReference();
        }

        twapWindow = p.twapWindow;
        cooldown = p.twapWindow; // v2 behavior: one TWAP window between rebalances
        maxTickDeviation = p.maxTickDeviation;
        maxSlippageBps = p.maxSlippageBps;
        maxRebalanceLossBps = p.maxRebalanceLossBps;

        for (uint256 i = 0; i < p.initialKeepers.length; ++i) {
            address keeper = p.initialKeepers[i];
            if (keeper != address(0) && !keepers[keeper]) {
                keepers[keeper] = true;
                emit KeeperSet(keeper, true);
            }
        }
    }

    /* -------------------------------------------------------------------------- */
    /*                              Safe-only setters                              */
    /* -------------------------------------------------------------------------- */

    function resetLossBudget() external onlySafe {
        _setRedeploy(0);
        emit BudgetReset(lossUsedPpm);
        lossUsedPpm = 0;
    }

    function _chargeLoss(uint256 beforeValue, uint256 afterValue) internal {
        if (beforeValue == 0 || lossUsedPpm >= LOSS_LIMIT_BPS * 100) revert LossBudget();
        if (afterValue >= beforeValue) return;
        lossUsedPpm += FullMath.mulDivRoundingUp(beforeValue - afterValue, 1e6, beforeValue);
        if (lossUsedPpm > LOSS_LIMIT_BPS * 100) revert LossBudget();
    }

    // Leave a margin for pool fees, rounding and price impact; never relax swap minimums.
    function effectiveDeviation() public view returns (int24) {
        int24 cap = int24(uint24(maxSlippageBps / 2));
        return maxTickDeviation < cap ? maxTickDeviation : cap;
    }

    function setCurrentTokenId(uint256 newId) external onlySafe {
        if (newId == 0) revert InvalidParam();
        (,, address token0, address token1, int24 spacing, int24 tickLower, int24 tickUpper, uint128 liq,,,,) =
            INPM(NPM).positions(newId);
        if (
            token0 != TOKEN0 || token1 != TOKEN1 || spacing != TICK_SPACING || liq == 0
                || tickUpper - tickLower < MIN_WIDTH || tickUpper - tickLower > MAX_WIDTH
                || (tickLower % TICK_SPACING) != 0 || (tickUpper % TICK_SPACING) != 0
        ) revert ConfigMismatch();
        _requireCustody(newId);
        if (!_allowancesClear()) revert StaleApproval();
        _setRedeploy(0); // a request belongs to the position it was made for
        emit CurrentTokenIdSet(currentTokenId, newId);
        currentTokenId = newId;
    }

    /// @notice Opt a dedicated Safe into using all current and future pool-token balances.
    function setUseAllBalances(bool enabled) external onlySafe {
        _setRedeploy(0);
        useAllBalances = enabled;
        emit UseAllBalancesSet(enabled);
    }

    /// @notice Set the width of the next minted range. Takes effect at the next rebalance (see `requestRedeploy`);
    ///         0 restores "keep the current position's width".
    function setTargetWidth(int24 newWidth) external onlySafe {
        if (newWidth != 0 && (newWidth < MIN_WIDTH || newWidth > MAX_WIDTH || newWidth % TICK_SPACING != 0)) {
            revert InvalidParam();
        }
        _setRedeploy(0);
        emit TargetWidthSet(targetWidth, newWidth);
        targetWidth = newWidth;
    }

    /// @notice Until `validUntil`, allow one rebalance without waiting for a TWAP-confirmed exit from the range, so a
    ///         new width takes effect promptly. Deposits and leftovers are included only with `useAllBalances`.
    ///         0 cancels. The expiry is absolute so that a signed but unsent Safe transaction cannot be used later.
    ///         Every other check still applies. Changing any setting except the cooldown, pausing, registering a
    ///         position or a successful rebalance clears it, so make this the last call of a configuration batch.
    function requestRedeploy(uint64 validUntil) external onlySafe {
        if (validUntil != 0) {
            if (paused) revert IsPaused();
            if (currentTokenId == 0) revert TokenIdUnset();
            if (validUntil <= block.timestamp || validUntil > block.timestamp + MAX_REDEPLOY_TTL) {
                revert InvalidParam();
            }
            if (validUntil < nextRebalanceAt) revert Cooldown();
        }
        _setRedeploy(validUntil);
    }

    function _setRedeploy(uint64 validUntil) internal {
        if (redeployValidUntil == validUntil) return;
        redeployValidUntil = validUntil;
        emit RedeployRequestSet(validUntil);
    }

    /// @notice Set the minimum time between successful rebalances. Does not shorten a cooldown already running.
    function setCooldown(uint32 newCooldown) external onlySafe {
        if (newCooldown < MIN_COOLDOWN || newCooldown > MAX_COOLDOWN) revert InvalidParam();
        emit CooldownSet(cooldown, newCooldown);
        cooldown = newCooldown;
    }

    function setTwapWindow(uint32 newWindow) external onlySafe {
        if (newWindow < MIN_TWAP_WINDOW || newWindow > MAX_TWAP_WINDOW) revert InvalidParam();
        _validateTwapWindow(ICLPool(POOL), newWindow);
        _setRedeploy(0);
        emit TwapWindowSet(twapWindow, newWindow);
        twapWindow = newWindow;
    }

    function setMaxTickDeviation(int24 newDeviation) external onlySafe {
        if (newDeviation < MIN_TICK_DEVIATION || newDeviation > MAX_ALLOWED_TICK_DEVIATION) revert InvalidParam();
        _setRedeploy(0);
        emit MaxTickDeviationSet(maxTickDeviation, newDeviation);
        maxTickDeviation = newDeviation;
    }

    function setMaxSlippageBps(uint16 newBps) external onlySafe {
        if (newBps < MIN_SLIPPAGE_BPS || newBps > MAX_ALLOWED_SLIPPAGE_BPS) revert InvalidParam();
        _setRedeploy(0);
        emit MaxSlippageBpsSet(maxSlippageBps, newBps);
        maxSlippageBps = newBps;
    }

    function setMaxRebalanceLossBps(uint16 newBps) external onlySafe {
        if (newBps < MIN_LOSS_BPS || newBps > MAX_ALLOWED_LOSS_BPS) revert InvalidParam();
        _setRedeploy(0);
        emit MaxRebalanceLossBpsSet(maxRebalanceLossBps, newBps);
        maxRebalanceLossBps = newBps;
    }

    function setKeeper(address keeper, bool allowed) external onlySafe {
        if (keeper == address(0)) revert ZeroAddress();
        _setRedeploy(0);
        keepers[keeper] = allowed;
        emit KeeperSet(keeper, allowed);
    }

    function pause() external onlySafe {
        _setRedeploy(0);
        paused = true;
        emit PausedSet(true);
    }

    function unpause() external onlySafe {
        paused = false;
        emit PausedSet(false);
    }

    /* -------------------------------------------------------------------------- */
    /*                                   Rebalance                                  */
    /* -------------------------------------------------------------------------- */

    struct RebalanceCtx {
        uint256 tokenId;
        uint160 sqrtPriceX96;
        int24 currentTick;
        int24 twapTick;
        uint160 twapSqrtX96;
        int24 oldLower;
        int24 oldUpper;
        uint128 oldLiquidity;
        int24 newLower;
        int24 newUpper;
        uint160 newSqrtA;
        uint160 newSqrtB;
        uint256 valueBefore;
        uint256 valueAfter;
        uint256 swapIn;
        uint256 swapOut;
        uint256 newTokenId;
        uint256 amount0ToUse;
        uint256 amount1ToUse;
        uint256 idle0; // reserved token0 balance
        uint256 idle1; // reserved token1 balance
    }

    function rebalance(uint256 deadline) external nonReentrant onlyKeeperOrSafe returns (RebalanceCtx memory ctx) {
        if (paused) revert IsPaused();
        if (deadline < block.timestamp) revert InvalidParam();
        if (!isModuleEnabled()) revert ModuleDisabled();

        if (lossUsedPpm >= LOSS_LIMIT_BPS * 100) revert LossBudget();
        if (block.timestamp < nextRebalanceAt) revert Cooldown();
        nextRebalanceAt = block.timestamp + cooldown;
        ctx.tokenId = currentTokenId;
        if (ctx.tokenId == 0) revert TokenIdUnset();

        _readPoolAndPosition(ctx);
        _checkTwapAndOutOfRange(ctx);
        if (STAKED && _inPenaltyWindow(ctx.tokenId)) revert PenaltyWindow();
        _computeNewTicks(ctx);
        if (!_allowancesClear()) revert StaleApproval();

        ctx.valueBefore = _snapshotValue(ctx, ctx.oldLiquidity);
        uint256 start0 = _safeBalance(TOKEN0);
        uint256 start1 = _safeBalance(TOKEN1);
        if (useAllBalances) {
            // Protect the contributed capital in addition to the position principal.
            ctx.valueBefore += start1 + _token0ToToken1(start0, ctx.twapSqrtX96);
        } else {
            ctx.idle0 = start0;
            ctx.idle1 = start1;
        }

        // 1) unstake (gauge claims AERO to the Safe and returns the NFT to the Safe)
        if (STAKED) _safeExec(GAUGE, abi.encodeCall(ICLGauge.withdraw, (ctx.tokenId)));

        // 2) drain liquidity from old NFT, collect principal + any fees, burn the empty NFT
        _safeExec(
            NPM,
            abi.encodeCall(
                INPM.decreaseLiquidity,
                (INPM.DecreaseLiquidityParams({
                        tokenId: ctx.tokenId,
                        liquidity: ctx.oldLiquidity,
                        amount0Min: _withdrawAmountMin(ctx, true),
                        amount1Min: _withdrawAmountMin(ctx, false),
                        deadline: deadline
                    }))
            )
        );
        _safeExec(
            NPM,
            abi.encodeCall(
                INPM.collect,
                (INPM.CollectParams({
                        tokenId: ctx.tokenId,
                        recipient: SAFE,
                        amount0Max: type(uint128).max,
                        amount1Max: type(uint128).max
                    }))
            )
        );
        _safeExec(NPM, abi.encodeCall(INPM.burn, (ctx.tokenId)));

        // Exclude only balances reserved by the Safe.
        ctx.amount0ToUse = _safeBalance(TOKEN0) - ctx.idle0;
        ctx.amount1ToUse = _safeBalance(TOKEN1) - ctx.idle1;

        // Protect all proceeds including fees, without weakening the principal baseline.
        uint256 released = ctx.amount1ToUse + _token0ToToken1(ctx.amount0ToUse, ctx.twapSqrtX96);
        if (released > ctx.valueBefore) ctx.valueBefore = released;

        // 3) one-leg swap to balance, if needed
        _balanceAndSwap(ctx, deadline);

        // A large swap can change the mix required by the original target.
        // Recenter at the observed tick, but never relax the oracle or width guards.
        if (ctx.swapIn != 0 || ctx.swapOut != 0) {
            (, int24 afterTick,,,,) = ICLPool(POOL).slot0();
            int24 distance = afterTick > ctx.twapTick ? afterTick - ctx.twapTick : ctx.twapTick - afterTick;
            if (distance > effectiveDeviation()) revert TwapDeviation();
            if (afterTick != ctx.currentTick) {
                int24 entryTick = ctx.currentTick;
                ctx.currentTick = afterTick;
                _computeNewTicks(ctx);
                ctx.currentTick = entryTick; // retain the entry tick for the event
            }
        }

        // 4) mint new position; NPM refunds dust to the Safe
        ctx.newTokenId = _mintNewPosition(ctx, deadline);

        // 5) re-stake into the gauge
        if (STAKED) {
            _safeExec(NPM, abi.encodeCall(INPM.approve, (GAUGE, ctx.newTokenId)));
            _safeExec(GAUGE, abi.encodeCall(ICLGauge.deposit, (ctx.newTokenId)));
        }

        // 6) post-state invariants
        _enforcePostInvariants(ctx);
        _chargeLoss(ctx.valueBefore, ctx.valueAfter);

        _setRedeploy(0);
        emit CurrentTokenIdSet(ctx.tokenId, ctx.newTokenId);
        currentTokenId = ctx.newTokenId;

        emit Rebalanced(
            ctx.tokenId,
            ctx.newTokenId,
            ctx.currentTick,
            ctx.newLower,
            ctx.newUpper,
            ctx.valueBefore,
            ctx.valueAfter,
            ctx.swapIn,
            ctx.swapOut
        );
    }

    /* -------------------------------------------------------------------------- */
    /*                              Internal helpers                                */
    /* -------------------------------------------------------------------------- */

    function _requireCustody(uint256 tokenId) internal view {
        if (STAKED) {
            if (!ICLGauge(GAUGE).stakedContains(SAFE, tokenId)) revert NotStaked();
        } else {
            if (INPM(NPM).ownerOf(tokenId) != SAFE) revert NotOwned();
        }
    }

    /// @dev True while unstaking `tokenId` would forfeit accrued AERO under the gauge's early-unstake penalty.
    function _inPenaltyWindow(uint256 tokenId) internal view returns (bool) {
        ICLGaugeFactory.PenaltyConfig memory cfg = ICLGaugeFactory(GAUGE_FACTORY).effectivePenaltyConfig(GAUGE);
        if (cfg.penaltyRate == 0 || cfg.minStakeBlocks == 0) return false;
        return block.number < ICLGauge(GAUGE).depositBlock(tokenId) + cfg.minStakeBlocks;
    }

    function _readPoolAndPosition(RebalanceCtx memory ctx) internal view {
        (ctx.sqrtPriceX96, ctx.currentTick,,,,) = ICLPool(POOL).slot0();
        (,,,,, ctx.oldLower, ctx.oldUpper, ctx.oldLiquidity,,,,) = INPM(NPM).positions(ctx.tokenId);
        if (ctx.oldLiquidity == 0) revert InvalidParam();
        _requireCustody(ctx.tokenId);
    }

    function _checkTwapAndOutOfRange(RebalanceCtx memory ctx) internal view {
        ctx.twapTick = OracleLibrary.consult(POOL, twapWindow);
        bytes4 reason = _startReason(ctx.currentTick, ctx.twapTick, ctx.oldLower, ctx.oldUpper);
        if (reason == InRange.selector) revert InRange();
        if (reason == TwapDeviation.selector) revert TwapDeviation();
        if (reason == BadReference.selector) revert BadReference();
        if (reason == UnconfirmedExit.selector) revert UnconfirmedExit();
        ctx.twapSqrtX96 = TickMath.getSqrtRatioAtTick(ctx.twapTick);
    }

    /// @dev Every condition for starting, shared by `rebalance` and `previewRebalance`.
    function _startReason(int24 spot, int24 avg, int24 lower, int24 upper) internal view returns (bytes4 reason) {
        reason = _entryReason(spot, avg, lower, upper);
        if (reason != bytes4(0)) return reason;
        if (!_marketCalm(avg)) return TwapDeviation.selector;
        return _referenceReason(avg, twapWindow);
    }

    /// @dev Spot is set by whoever trades last, including a keeper, so on its own it cannot show that the market agrees
    ///      with the TWAP. If it does not, the Safe could trade at a stale price that the loss limits, also valued at
    ///      TWAP, never see. Require the last 30 seconds and the last completed second to agree as well. Neither can
    ///      see a move inside the current second; `_referenceReason` and the plain-EOA keeper rule cover that.
    function _marketCalm(int24 avg) internal view returns (bool) {
        int24 limit = effectiveDeviation() / 2;
        int24 gap = OracleLibrary.consult(POOL, RECENT_WINDOW) - avg;
        int24 last = OracleLibrary.consult(POOL, 1) - avg;
        return gap >= -limit && gap <= limit && last >= -limit && last <= limit;
    }

    /// @dev Compare the TWAP with a price that does not come from the pool. Fails closed on stale feeds and until one
    ///      full TWAP window has passed since the sequencer came back.
    function _referenceReason(int24 avg, uint32 window) internal view returns (bytes4) {
        (, int256 down, uint256 since,,) = IAggregatorV3(SEQUENCER_FEED).latestRoundData();
        if (down != 0 || since == 0 || block.timestamp < since + window) return BadReference.selector;
        (, int256 p0,, uint256 t0,) = IAggregatorV3(FEED0).latestRoundData();
        (, int256 p1,, uint256 t1,) = IAggregatorV3(FEED1).latestRoundData();
        if (p0 <= 0 || p1 <= 0 || block.timestamp > t0 + MAX_FEED_AGE || block.timestamp > t1 + MAX_FEED_AGE) {
            return BadReference.selector;
        }
        uint256 ref = FullMath.mulDiv(uint256(p0), UNIT1, uint256(p1));
        uint256 quote = _token0ToToken1(UNIT0, TickMath.getSqrtRatioAtTick(avg));
        uint256 gap = quote > ref ? quote - ref : ref - quote;
        return gap * BPS_DENOM > ref * MAX_REFERENCE_DEVIATION_BPS ? BadReference.selector : bytes4(0);
    }

    /// @dev Why a rebalance may not start now, or 0 if it may. Shared by `rebalance` and `previewRebalance`.
    function _entryReason(int24 spot, int24 avg, int24 lower, int24 upper) internal view returns (bytes4) {
        bytes4 reason;
        if (spot >= lower && spot < upper) reason = InRange.selector;
        else if (!_entryAllowed(spot, avg, spot >= upper)) reason = TwapDeviation.selector;
        else if (!_confirmedExit(spot, avg, lower, upper)) reason = UnconfirmedExit.selector;
        // A Safe request replaces the exit condition, never the oracle check. With no exit side to imply the swap
        // direction, spot must be close to TWAP both ways. A normally eligible rebalance is never delayed by it.
        if ((reason == InRange.selector || reason == UnconfirmedExit.selector) && block.timestamp <= redeployValidUntil)
        {
            int24 limit = effectiveDeviation() / 2;
            int24 move = spot - avg;
            reason = move >= -limit && move <= limit ? bytes4(0) : TwapDeviation.selector;
        }
        return reason;
    }

    // Reserve at least half the deviation band when the swap would extend the move.
    function _entryAllowed(int24 spot, int24 avg, bool upperExit) internal view returns (bool) {
        int24 limit = effectiveDeviation();
        int24 signedMove = upperExit ? spot - avg : avg - spot;
        return signedMove >= -limit && signedMove <= limit / 2;
    }

    function _confirmedExit(int24 spot, int24 avg, int24 lower, int24 upper) internal pure returns (bool) {
        return (spot < lower && avg < lower) || (spot >= upper && avg >= upper);
    }

    /// @dev Width for the next range: the Safe's target if set, otherwise the current position's width.
    function _nextWidth(int24 oldLower, int24 oldUpper) internal view returns (int24) {
        int24 w = targetWidth;
        return w != 0 ? w : oldUpper - oldLower;
    }

    /// @dev Recenter on `currentTick` at `_nextWidth`. Aligns to TICK_SPACING grid.
    function _computeNewTicks(RebalanceCtx memory ctx) internal view {
        int24 width = _nextWidth(ctx.oldLower, ctx.oldUpper);
        (int24 lower, int24 upper) = _centeredRange(ctx.currentTick, width);
        if (upper - lower != width || width < MIN_WIDTH) revert WidthChanged();
        if (!(ctx.currentTick >= lower && ctx.currentTick < upper)) revert NotInRange();
        if (lower < TickMath.MIN_TICK || upper > TickMath.MAX_TICK) revert NotInRange();
        // Keep the TWAP in the middle half, so a pushed spot cannot leave the new range about to exit again.
        if (ctx.twapTick < lower + width / 4 || ctx.twapTick >= upper - width / 4) revert NotInRange();
        ctx.newLower = lower;
        ctx.newUpper = upper;
        ctx.newSqrtA = TickMath.getSqrtRatioAtTick(lower);
        ctx.newSqrtB = TickMath.getSqrtRatioAtTick(upper);
    }

    function _centeredRange(int24 tick, int24 width) internal view returns (int24 lower, int24 upper) {
        lower = _floorToSpacing(tick - width / 2);
        upper = lower + width; // width is a multiple of TICK_SPACING (aligned position or validated target)
        if (tick >= upper) {
            lower += TICK_SPACING;
            upper += TICK_SPACING;
        }
    }

    /// @dev Floor toward negative infinity, snapped to TICK_SPACING multiple.
    function _floorToSpacing(int24 t) internal view returns (int24) {
        int24 spacing = TICK_SPACING;
        int24 q = t / spacing;
        if (t < 0 && (t % spacing != 0)) q -= 1;
        return q * spacing;
    }

    /// @dev Token1-denominated value of the old position's LP principal, priced at the *TWAP* sqrt price.
    function _snapshotValue(RebalanceCtx memory ctx, uint128 liquidity) internal pure returns (uint256 value) {
        (uint256 a0, uint256 a1) = LiquidityAmounts.getAmountsForLiquidity(
            ctx.twapSqrtX96,
            TickMath.getSqrtRatioAtTick(ctx.oldLower),
            TickMath.getSqrtRatioAtTick(ctx.oldUpper),
            liquidity
        );
        value = a1 + _token0ToToken1(a0, ctx.twapSqrtX96);
    }

    /// @dev Token1-denominated value of the new position plus the rebalance's leftover dust, at TWAP price.
    function _valueAtNewRange(RebalanceCtx memory ctx, uint128 liquidity, uint256 dust0, uint256 dust1)
        internal
        pure
        returns (uint256 value)
    {
        (uint256 a0, uint256 a1) =
            LiquidityAmounts.getAmountsForLiquidity(ctx.twapSqrtX96, ctx.newSqrtA, ctx.newSqrtB, liquidity);
        value = dust1 + a1 + _token0ToToken1(dust0 + a0, ctx.twapSqrtX96);
    }

    /// @dev token1 = token0 * (sqrtP^2 / 2^192)
    function _token0ToToken1(uint256 amount0, uint160 sqrtPriceX96) internal pure returns (uint256) {
        uint256 step = FullMath.mulDiv(amount0, sqrtPriceX96, FixedPoint96.Q96);
        return FullMath.mulDiv(step, sqrtPriceX96, FixedPoint96.Q96);
    }

    function _token1ToToken0(uint256 amount1, uint160 sqrtPriceX96) internal pure returns (uint256) {
        uint256 step = FullMath.mulDiv(amount1, FixedPoint96.Q96, sqrtPriceX96);
        return FullMath.mulDiv(step, FixedPoint96.Q96, sqrtPriceX96);
    }

    /// @dev If one side is in surplus relative to the new range's token ratio, swap part of it.
    function _balanceAndSwap(RebalanceCtx memory ctx, uint256 deadline) internal {
        (bool shouldSwap, bool zeroForOne, uint256 amountIn,) = _rangeRatioSwap(ctx, ctx.amount0ToUse, ctx.amount1ToUse);
        if (shouldSwap) {
            // Added capital can reverse the direction inferred from the exit side.
            if (!_entryAllowed(ctx.currentTick, ctx.twapTick, !zeroForOne)) revert TwapDeviation();
            _swapExact(ctx, zeroForOne, amountIn, deadline);
        }
    }

    function _rangeRatioSwap(RebalanceCtx memory ctx, uint256 b0, uint256 b1)
        internal
        view
        returns (bool shouldSwap, bool zeroForOne, uint256 amountIn, uint256 expectedOut)
    {
        (uint256 ref0, uint256 ref1) =
            LiquidityAmounts.getAmountsForLiquidity(ctx.sqrtPriceX96, ctx.newSqrtA, ctx.newSqrtB, uint128(1e18));
        if (ref0 == 0 || ref1 == 0) return (false, false, 0, 0);

        uint256 ref0In1 = _token0ToToken1(ref0, ctx.twapSqrtX96);
        uint256 totalRefIn1 = ref0In1 + ref1;
        if (totalRefIn1 == 0) return (false, false, 0, 0);

        uint256 totalIn1 = b1 + _token0ToToken1(b0, ctx.twapSqrtX96);
        if (totalIn1 == 0) return (false, false, 0, 0);

        uint256 target1 = FullMath.mulDiv(totalIn1, ref1, totalRefIn1);
        if (b1 > target1) {
            amountIn = b1 - target1;
            if (_isDust(amountIn, amountIn, totalIn1)) return (false, false, 0, 0);
            expectedOut = _token1ToToken0(amountIn, ctx.twapSqrtX96);
            return (expectedOut > 0, false, amountIn, expectedOut);
        }

        uint256 missing1 = target1 - b1;
        amountIn = _token1ToToken0(missing1, ctx.twapSqrtX96);
        if (amountIn > b0) amountIn = b0;
        if (_isDust(amountIn, missing1, totalIn1)) return (false, true, 0, 0);
        expectedOut = _token0ToToken1(amountIn, ctx.twapSqrtX96);
        return (amountIn > 0 && expectedOut > 0, true, amountIn, expectedOut);
    }

    /// @dev Skip a swap worth under 1 bp of the capital, or so few raw units that the pool's whole-unit fee rounding
    ///      alone would break the slippage minimum and revert the rebalance.
    function _isDust(uint256 amountIn, uint256 valueIn1, uint256 totalIn1) internal view returns (bool) {
        return valueIn1 * BPS_DENOM < totalIn1 || amountIn * maxSlippageBps < 2 * BPS_DENOM;
    }

    /// @dev Exact-input single-pool swap through the Slipstream SwapRouter of the same factory. The router is
    ///      approved for exactly `amountIn` and the approval is reset to zero right after the swap.
    function _swapExact(RebalanceCtx memory ctx, bool zeroForOne, uint256 amountIn, uint256 deadline) internal {
        if (amountIn == 0) return;
        address tokenIn = zeroForOne ? TOKEN0 : TOKEN1;
        address tokenOut = zeroForOne ? TOKEN1 : TOKEN0;

        uint256 expectedOut =
            zeroForOne ? _token0ToToken1(amountIn, ctx.twapSqrtX96) : _token1ToToken0(amountIn, ctx.twapSqrtX96);
        uint256 spotOut =
            zeroForOne ? _token0ToToken1(amountIn, ctx.sqrtPriceX96) : _token1ToToken0(amountIn, ctx.sqrtPriceX96);
        if (spotOut > expectedOut) expectedOut = spotOut;
        if (expectedOut == 0) return;
        uint256 minOut = expectedOut * (BPS_DENOM - maxSlippageBps) / BPS_DENOM;
        if (minOut == 0) return;

        uint256 preIn = _safeBalance(tokenIn);
        uint256 preOut = _safeBalance(tokenOut);

        _safeApprove(tokenIn, SWAP_ROUTER, amountIn);
        _safeExec(
            SWAP_ROUTER,
            abi.encodeCall(
                ISwapRouter.exactInputSingle,
                (ISwapRouter.ExactInputSingleParams({
                        tokenIn: tokenIn,
                        tokenOut: tokenOut,
                        tickSpacing: TICK_SPACING,
                        recipient: SAFE,
                        deadline: deadline,
                        amountIn: amountIn,
                        amountOutMinimum: minOut,
                        sqrtPriceLimitX96: 0
                    }))
            )
        );
        _safeApprove(tokenIn, SWAP_ROUTER, 0);

        uint256 spentIn = preIn - _safeBalance(tokenIn);
        uint256 amountOut = _safeBalance(tokenOut) - preOut;
        if (spentIn > amountIn || amountOut < minOut) revert ValueFloor();

        if (zeroForOne) {
            ctx.amount0ToUse -= spentIn;
            ctx.amount1ToUse += amountOut;
        } else {
            ctx.amount1ToUse -= spentIn;
            ctx.amount0ToUse += amountOut;
        }
        ctx.swapIn = spentIn;
        ctx.swapOut = amountOut;
    }

    function _mintNewPosition(RebalanceCtx memory ctx, uint256 deadline) internal returns (uint256 newTokenId) {
        uint256 b0 = ctx.amount0ToUse;
        uint256 b1 = ctx.amount1ToUse;

        // Mint-side mins should match the pool state NPM will actually use after the balancing swap.
        (uint160 spotSqrtX96,,,,,) = ICLPool(POOL).slot0();
        uint160 mintSqrtX96 = _clampSqrtToRange(spotSqrtX96, ctx.newSqrtA, ctx.newSqrtB);
        uint128 expectedL = LiquidityAmounts.getLiquidityForAmounts(mintSqrtX96, ctx.newSqrtA, ctx.newSqrtB, b0, b1);
        if (expectedL == 0) revert InvalidParam();
        (uint256 expA0, uint256 expA1) =
            LiquidityAmounts.getAmountsForLiquidity(mintSqrtX96, ctx.newSqrtA, ctx.newSqrtB, expectedL);
        uint256 a0Min = expA0 * (BPS_DENOM - maxSlippageBps) / BPS_DENOM;
        uint256 a1Min = expA1 * (BPS_DENOM - maxSlippageBps) / BPS_DENOM;

        _safeApprove(TOKEN0, NPM, b0);
        _safeApprove(TOKEN1, NPM, b1);

        bytes memory ret = _safeExec(
            NPM,
            abi.encodeCall(
                INPM.mint,
                (INPM.MintParams({
                        token0: TOKEN0,
                        token1: TOKEN1,
                        tickSpacing: TICK_SPACING,
                        tickLower: ctx.newLower,
                        tickUpper: ctx.newUpper,
                        amount0Desired: b0,
                        amount1Desired: b1,
                        amount0Min: a0Min,
                        amount1Min: a1Min,
                        recipient: SAFE,
                        deadline: deadline,
                        sqrtPriceX96: 0
                    }))
            )
        );
        (newTokenId,,,) = abi.decode(ret, (uint256, uint128, uint256, uint256));

        _safeApprove(TOKEN0, NPM, 0);
        _safeApprove(TOKEN1, NPM, 0);
    }

    function _enforcePostInvariants(RebalanceCtx memory ctx) internal view {
        // custody & in range
        _requireCustody(ctx.newTokenId);
        (,,,,, int24 mintedLower, int24 mintedUpper, uint128 mintedLiquidity,,,,) = INPM(NPM).positions(ctx.newTokenId);
        if (mintedLiquidity == 0) revert InvalidParam();
        if (mintedLower != ctx.newLower || mintedUpper != ctx.newUpper) revert NotInRange();
        (, int24 finalTick,,,,) = ICLPool(POOL).slot0();
        if (!(finalTick >= mintedLower && finalTick < mintedUpper)) revert NotInRange();

        if (!_allowancesClear()) revert StaleApproval();

        // reserved balances must be untouched
        uint256 bal0 = _safeBalance(TOKEN0);
        uint256 bal1 = _safeBalance(TOKEN1);
        if (bal0 < ctx.idle0 || bal1 < ctx.idle1) revert IdleBalanceSpent();

        // Count the freshly minted LP and the dust this rebalance left behind (not the idle balances).
        ctx.valueAfter = _valueAtNewRange(ctx, mintedLiquidity, bal0 - ctx.idle0, bal1 - ctx.idle1);
        uint256 floor = FullMath.mulDivRoundingUp(ctx.valueBefore, BPS_DENOM - maxRebalanceLossBps, BPS_DENOM);
        if (ctx.valueAfter < floor) revert ValueFloor();
        if (_valueAtNewRange(ctx, mintedLiquidity, 0, 0) * 100 < ctx.valueBefore * 95) revert Underinvested();
    }

    function _allowancesClear() internal view returns (bool) {
        // no leftover approvals to router or NPM for either token
        return !(IERC20Minimal(TOKEN0).allowance(SAFE, NPM) != 0 || IERC20Minimal(TOKEN1).allowance(SAFE, NPM) != 0
                || IERC20Minimal(TOKEN0).allowance(SAFE, SWAP_ROUTER) != 0
                || IERC20Minimal(TOKEN1).allowance(SAFE, SWAP_ROUTER) != 0);
    }

    /// @dev Withdrawal minimum from the lower of the spot and TWAP amounts. The NPM withdraws at the same spot price, so
    ///      this only guards against an NPM that returns less than the pool state implies. Value is protected by the
    ///      baseline in `rebalance` (raised to actual proceeds), the oracle checks and the loss limits.
    function _withdrawAmountMin(RebalanceCtx memory ctx, bool amount0) internal view returns (uint256) {
        uint160 a = TickMath.getSqrtRatioAtTick(ctx.oldLower);
        uint160 b = TickMath.getSqrtRatioAtTick(ctx.oldUpper);
        (uint256 t0, uint256 t1) = LiquidityAmounts.getAmountsForLiquidity(ctx.twapSqrtX96, a, b, ctx.oldLiquidity);
        (uint256 s0, uint256 s1) = LiquidityAmounts.getAmountsForLiquidity(ctx.sqrtPriceX96, a, b, ctx.oldLiquidity);
        uint256 expected = amount0 ? (t0 < s0 ? t0 : s0) : (t1 < s1 ? t1 : s1);
        return expected * (BPS_DENOM - maxSlippageBps) / BPS_DENOM;
    }

    function _clampSqrtToRange(uint160 sqrtPriceX96, uint160 sqrtA, uint160 sqrtB) internal pure returns (uint160) {
        if (sqrtPriceX96 < sqrtA) return sqrtA;
        if (sqrtPriceX96 >= sqrtB) return sqrtB - 1;
        return sqrtPriceX96;
    }

    function _validateTwapWindow(ICLPool poolI, uint32 window) internal view {
        if (window == 0) revert InvalidParam();
        // The pool stores at most one observation per second, so more slots than seconds guarantees the window stays
        // readable however busy the pool gets. `consult` checks that the history exists now.
        (,,, uint16 observationCardinality,,) = poolI.slot0();
        if (observationCardinality <= window) revert InvalidParam();
        OracleLibrary.consult(address(poolI), window);
    }

    function _safeApprove(address token, address spender, uint256 amount) internal {
        bytes memory ret = _safeExec(token, abi.encodeCall(IERC20Minimal.approve, (spender, amount)));
        if (ret.length > 0 && (ret.length != 32 || !abi.decode(ret, (bool)))) revert ExecFailed();
    }

    function _safeBalance(address token) internal view returns (uint256) {
        return IERC20Minimal(token).balanceOf(SAFE);
    }

    function isModuleEnabled() public view returns (bool enabled) {
        (bool ok, bytes memory ret) = SAFE.staticcall(abi.encodeCall(ISafe.isModuleEnabled, (address(this))));
        enabled = ok && ret.length == 32 && abi.decode(ret, (bool));
    }

    function _safeExec(address to, bytes memory data) internal returns (bytes memory ret) {
        bool ok;
        (ok, ret) = ISafe(SAFE).execTransactionFromModuleReturnData(to, 0, data, ISafe.Operation.Call);
        if (!ok) {
            if (ret.length > 0) {
                assembly {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
            revert SafeCallFailed();
        }
    }

    /* -------------------------------------------------------------------------- */
    /*                                   Preview                                    */
    /* -------------------------------------------------------------------------- */

    struct PreviewResult {
        bool canRebalance;
        bytes4 reason; // selector of the would-be revert; 0 if canRebalance == true
        int24 currentTick;
        int24 twapTick;
        int24 newLower;
        int24 newUpper;
        bool zeroForOne;
        uint256 amountIn;
        uint256 expectedAmountOut;
    }

    function previewRebalance() external view returns (PreviewResult memory r) {
        if (paused) {
            r.reason = IsPaused.selector;
            return r;
        }
        if (!isModuleEnabled()) {
            r.reason = ModuleDisabled.selector;
            return r;
        }
        if (lossUsedPpm >= LOSS_LIMIT_BPS * 100) {
            r.reason = LossBudget.selector;
            return r;
        }
        if (block.timestamp < nextRebalanceAt) {
            r.reason = Cooldown.selector;
            return r;
        }
        uint256 tid = currentTokenId;
        if (tid == 0) {
            r.reason = TokenIdUnset.selector;
            return r;
        }

        (uint160 sqrtPriceX96, int24 currentTick,,,,) = ICLPool(POOL).slot0();
        (,,,,, int24 oldLower, int24 oldUpper, uint128 oldL,,,,) = INPM(NPM).positions(tid);
        r.currentTick = currentTick;

        r.twapTick = OracleLibrary.consult(POOL, twapWindow);
        r.reason = _startReason(currentTick, r.twapTick, oldLower, oldUpper);
        if (r.reason != bytes4(0)) return r;
        if (STAKED && _inPenaltyWindow(tid)) {
            r.reason = PenaltyWindow.selector;
            return r;
        }

        (r.newLower, r.newUpper) = _centeredRange(currentTick, _nextWidth(oldLower, oldUpper));
        if (
            r.twapTick < r.newLower || r.twapTick >= r.newUpper
                || !(currentTick >= r.newLower && currentTick < r.newUpper) || r.newLower < TickMath.MIN_TICK
                || r.newUpper > TickMath.MAX_TICK
        ) {
            r.reason = NotInRange.selector;
            return r;
        }

        RebalanceCtx memory ctx;
        ctx.sqrtPriceX96 = sqrtPriceX96;
        ctx.twapSqrtX96 = TickMath.getSqrtRatioAtTick(r.twapTick);
        ctx.newSqrtA = TickMath.getSqrtRatioAtTick(r.newLower);
        ctx.newSqrtB = TickMath.getSqrtRatioAtTick(r.newUpper);

        // simulate the tokens the position would release at spot (before optional Safe contributions)
        (uint256 sim0, uint256 sim1) = LiquidityAmounts.getAmountsForLiquidity(
            ctx.sqrtPriceX96, TickMath.getSqrtRatioAtTick(oldLower), TickMath.getSqrtRatioAtTick(oldUpper), oldL
        );

        if (useAllBalances) {
            sim0 += _safeBalance(TOKEN0);
            sim1 += _safeBalance(TOKEN1);
        }
        (bool shouldSwap, bool zeroForOne, uint256 amountIn, uint256 expectedOut) = _rangeRatioSwap(ctx, sim0, sim1);
        if (shouldSwap) {
            if (!_entryAllowed(currentTick, r.twapTick, !zeroForOne)) {
                r.reason = TwapDeviation.selector;
                return r;
            }
            r.zeroForOne = zeroForOne;
            r.amountIn = amountIn;
            r.expectedAmountOut = expectedOut;
            if (zeroForOne) {
                sim0 -= amountIn;
                sim1 += expectedOut;
            } else {
                sim1 -= amountIn;
                sim0 += expectedOut;
            }
        }

        uint160 mintSqrtX96 = _clampSqrtToRange(sqrtPriceX96, ctx.newSqrtA, ctx.newSqrtB);
        if (LiquidityAmounts.getLiquidityForAmounts(mintSqrtX96, ctx.newSqrtA, ctx.newSqrtB, sim0, sim1) == 0) {
            r.reason = InvalidParam.selector;
            return r;
        }
        if (!_allowancesClear()) {
            r.reason = StaleApproval.selector;
            return r;
        }
        r.canRebalance = true;
    }
}
