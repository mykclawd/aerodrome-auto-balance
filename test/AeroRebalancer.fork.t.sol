// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {AeroRebalancer} from "../src/AeroRebalancer.sol";
import {MinimalSafe} from "./mocks/MinimalSafe.sol";

import {ICLPool} from "../src/interfaces/ICLPool.sol";
import {ICLGauge} from "../src/interfaces/ICLGauge.sol";
import {INonfungiblePositionManager as INPM} from "../src/interfaces/INonfungiblePositionManager.sol";
import {TickMath} from "../src/libraries/TickMath.sol";
import {IAggregatorV3} from "../src/interfaces/IAggregatorV3.sol";
import {ISwapRouter} from "../src/interfaces/ISwapRouter.sol";
import {IERC20Minimal} from "../src/interfaces/IERC20Minimal.sol";

/// @notice End-to-end fork tests against the Aero (aero.xyz) WETH/cbBTC Slipstream pool on Base mainnet.
///         Skips only when BASE_RPC_URL is unset.
contract AeroRebalancerForkTest is Test {
    // Base mainnet — Aero Slipstream (dromos-labs/metadex-slipstream-public deployment-addresses/cl-base.json)
    address internal constant POOL = 0xeC3c3755b9DED4a2960ef50C9b48C1694CE274C2;
    address internal constant GAUGE = 0xAbb3fb6659e05847631896cB87A6D1b8bc0c6D8C;
    address internal constant NPM = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address internal constant SWAP_ROUTER = 0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418;
    // token0 = WETH, token1 = cbBTC
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    int24 internal constant TICK_SPACING = 1;

    MinimalSafe internal safe;
    address internal keeper = address(0xBEEF1);
    bool internal forkAvailable;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        forkAvailable = true;
        safe = new MinimalSafe();
    }

    function _deploy(bool staked) internal returns (AeroRebalancer mod) {
        mod = new AeroRebalancer(
            AeroRebalancer.ConstructorParams({
                safe: address(safe),
                pool: POOL,
                gauge: staked ? GAUGE : address(0),
                npm: NPM,
                swapRouter: SWAP_ROUTER,
                stakeInGauge: staked,
                twapWindow: 600,
                maxTickDeviation: 20,
                maxSlippageBps: 50,
                maxRebalanceLossBps: 30,
                feed0: 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70,
                feed1: 0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F,
                sequencerFeed: 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433
            })
        );
        safe.enableModule(address(mod));
        vm.prank(address(safe));
        mod.setKeeper(keeper, true);
    }

    function _mint(int24 lowerOffset, int24 upperOffset, uint256 fundWeth, uint256 fundCbBTC)
        internal
        returns (uint256 tokenId, int24 lower, int24 upper)
    {
        uint256 w0 = IERC20Minimal(WETH).balanceOf(address(safe));
        uint256 c0 = IERC20Minimal(CBBTC).balanceOf(address(safe));
        deal(WETH, address(safe), w0 + fundWeth, false);
        deal(CBBTC, address(safe), c0 + fundCbBTC, false);

        (, int24 currentTick,,,,) = ICLPool(POOL).slot0();
        lower = currentTick + lowerOffset;
        upper = currentTick + upperOffset;

        safe.execAsSafe(WETH, abi.encodeCall(IERC20Minimal.approve, (NPM, fundWeth)));
        safe.execAsSafe(CBBTC, abi.encodeCall(IERC20Minimal.approve, (NPM, fundCbBTC)));
        bytes memory ret = safe.execAsSafe(
            NPM,
            abi.encodeCall(
                INPM.mint,
                (INPM.MintParams({
                        token0: WETH,
                        token1: CBBTC,
                        tickSpacing: TICK_SPACING,
                        tickLower: lower,
                        tickUpper: upper,
                        amount0Desired: fundWeth,
                        amount1Desired: fundCbBTC,
                        amount0Min: 0,
                        amount1Min: 0,
                        recipient: address(safe),
                        deadline: block.timestamp,
                        sqrtPriceX96: 0
                    }))
            )
        );
        (tokenId,,,) = abi.decode(ret, (uint256, uint128, uint256, uint256));
        safe.execAsSafe(WETH, abi.encodeCall(IERC20Minimal.approve, (NPM, 0)));
        safe.execAsSafe(CBBTC, abi.encodeCall(IERC20Minimal.approve, (NPM, 0)));
    }

    function _stake(uint256 tokenId) internal {
        safe.execAsSafe(NPM, abi.encodeCall(INPM.approve, (GAUGE, tokenId)));
        safe.execAsSafe(GAUGE, abi.encodeCall(ICLGauge.deposit, (tokenId)));
    }

    function _assertCentered(AeroRebalancer mod, AeroRebalancer.RebalanceCtx memory ctx, int24 width) internal view {
        assertEq(ctx.newTokenId, mod.currentTokenId(), "module tracks new tokenId");
        (, int24 tick,,,,) = ICLPool(POOL).slot0();
        (,,,,, int24 newLower, int24 newUpper, uint128 newLiq,,,,) = INPM(NPM).positions(ctx.newTokenId);
        assertTrue(tick >= newLower && tick < newUpper, "new range contains tick");
        assertGt(uint256(newLiq), 0, "liquidity");
        assertEq(int256(newUpper - newLower), int256(width), "width preserved");
        assertEq(IERC20Minimal(WETH).allowance(address(safe), NPM), 0);
        assertEq(IERC20Minimal(CBBTC).allowance(address(safe), NPM), 0);
        assertEq(IERC20Minimal(WETH).allowance(address(safe), SWAP_ROUTER), 0);
        assertEq(IERC20Minimal(CBBTC).allowance(address(safe), SWAP_ROUTER), 0);
        assertGe(ctx.valueAfter, ctx.valueBefore * 9970 / 10_000, "value floor");
    }

    function test_fork_staked_rebalance_priceAboveOldRange() public {
        vm.skip(!forkAvailable);
        AeroRebalancer mod = _deploy(true);
        (uint256 oldId, int24 lo, int24 hi) = _mint(-300, -100, 0, 2e6);
        _stake(oldId);
        vm.prank(address(safe));
        mod.setCurrentTokenId(oldId);

        vm.roll(block.number + 200); // past the gauge's early-unstake penalty window
        vm.prank(keeper, keeper);
        AeroRebalancer.RebalanceCtx memory ctx = mod.rebalance(block.timestamp + 5 minutes);

        assertEq(mod.previewRebalance().reason, AeroRebalancer.Cooldown.selector);
        vm.expectRevert(AeroRebalancer.Cooldown.selector);
        vm.prank(keeper, keeper);
        mod.rebalance(block.timestamp + 5 minutes);
        assertGt(ctx.swapIn, 0, "swap in");
        assertTrue(ICLGauge(GAUGE).stakedContains(address(safe), ctx.newTokenId), "new staked");
        assertFalse(ICLGauge(GAUGE).stakedContains(address(safe), oldId), "old unstaked");
        _assertCentered(mod, ctx, hi - lo);
    }

    function test_fork_staked_rebalance_priceBelowOldRange() public {
        vm.skip(!forkAvailable);
        AeroRebalancer mod = _deploy(true);
        (uint256 oldId, int24 lo, int24 hi) = _mint(100, 300, 5e17, 0);
        _stake(oldId);
        vm.prank(address(safe));
        mod.setCurrentTokenId(oldId);

        vm.roll(block.number + 200);
        vm.prank(keeper, keeper);
        AeroRebalancer.RebalanceCtx memory ctx = mod.rebalance(block.timestamp + 5 minutes);

        assertGt(ctx.swapIn, 0, "swap in");
        assertTrue(ICLGauge(GAUGE).stakedContains(address(safe), ctx.newTokenId), "new staked");
        _assertCentered(mod, ctx, hi - lo);
    }

    function test_fork_staked_revertsInsidePenaltyWindow() public {
        vm.skip(!forkAvailable);
        AeroRebalancer mod = _deploy(true);
        (uint256 oldId,,) = _mint(-300, -100, 0, 2e6);
        _stake(oldId);
        vm.prank(address(safe));
        mod.setCurrentTokenId(oldId);

        AeroRebalancer.PreviewResult memory r = mod.previewRebalance();
        assertEq(r.reason, AeroRebalancer.PenaltyWindow.selector, "preview penalty");
        vm.prank(keeper, keeper);
        vm.expectRevert(AeroRebalancer.PenaltyWindow.selector);
        mod.rebalance(block.timestamp + 5 minutes);
    }

    function test_fork_fees_rebalance_keepsNftInSafe_andIgnoresIdleBalances() public {
        vm.skip(!forkAvailable);
        AeroRebalancer mod = _deploy(false);
        (uint256 oldId, int24 lo, int24 hi) = _mint(100, 300, 5e17, 0);
        vm.prank(address(safe));
        mod.setCurrentTokenId(oldId);

        // idle balances that must not be swept into the new position
        deal(WETH, address(safe), 3e18, false);
        deal(CBBTC, address(safe), 1e8, false);

        vm.prank(keeper, keeper);
        AeroRebalancer.RebalanceCtx memory ctx = mod.rebalance(block.timestamp + 5 minutes);

        assertEq(INPM(NPM).ownerOf(ctx.newTokenId), address(safe), "nft in safe");
        assertGe(IERC20Minimal(WETH).balanceOf(address(safe)), 3e18, "idle WETH untouched");
        assertGe(IERC20Minimal(CBBTC).balanceOf(address(safe)), 1e8, "idle cbBTC untouched");
        _assertCentered(mod, ctx, hi - lo);
    }

    function test_fork_revertsWhenInRange() public {
        vm.skip(!forkAvailable);
        AeroRebalancer mod = _deploy(true);
        (uint256 oldId,,) = _mint(-300, 300, 5e17, 2e6);
        _stake(oldId);
        vm.prank(address(safe));
        mod.setCurrentTokenId(oldId);
        vm.roll(block.number + 200);
        vm.prank(keeper, keeper);
        vm.expectRevert(AeroRebalancer.InRange.selector);
        mod.rebalance(block.timestamp + 5 minutes);
    }

    function test_fork_constructor_rejectsGaugeInFeeMode() public {
        vm.skip(!forkAvailable);
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        new AeroRebalancer(
            AeroRebalancer.ConstructorParams({
                safe: address(safe),
                pool: POOL,
                gauge: GAUGE,
                npm: NPM,
                swapRouter: SWAP_ROUTER,
                stakeInGauge: false,
                twapWindow: 600,
                maxTickDeviation: 20,
                maxSlippageBps: 50,
                maxRebalanceLossBps: 30,
                feed0: 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70,
                feed1: 0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F,
                sequencerFeed: 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433
            })
        );
    }

    function test_allBalancesStaked() public {
        _allBalances(true);
    }

    function test_allBalancesFees() public {
        _allBalances(false);
    }

    function _allBalances(bool staked) internal {
        vm.skip(!forkAvailable);
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), 72595553);
        safe = new MinimalSafe();
        AeroRebalancer mod = _deploy(staked);
        (uint256 id,,) = _mint(100, 200, 1e18, 0);
        if (staked) _stake(id);
        vm.prank(address(safe));
        mod.setCurrentTokenId(id);
        vm.roll(block.number + 200);
        assertTrue(mod.previewRebalance().zeroForOne);
        vm.prank(address(safe));
        mod.setUseAllBalances(true);
        deal(WETH, address(safe), 1e18, false);
        deal(CBBTC, address(safe), 1e7, false);
        AeroRebalancer.PreviewResult memory r = mod.previewRebalance();
        assertTrue(r.canRebalance);
        assertFalse(r.zeroForOne);
        vm.prank(keeper, keeper);
        AeroRebalancer.RebalanceCtx memory ctx = mod.rebalance(block.timestamp + 300);
        assertGt(ctx.valueBefore, 15e6);
        assertEq(ctx.idle0, 0);
        assertEq(ctx.idle1, 0);
        assertLt(IERC20Minimal(WETH).balanceOf(address(safe)), 1e18);
        assertLt(IERC20Minimal(CBBTC).balanceOf(address(safe)), 1e7);
        _assertCentered(mod, ctx, 100);
    }

    function test_configurableWidthStaked() public {
        _checkWidth(true, 120);
    }

    function test_configurableWidthFees() public {
        _checkWidth(false, 150);
    }

    function _checkWidth(bool staked, int24 width) internal {
        vm.skip(!forkAvailable);
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), 72595553);
        safe = new MinimalSafe();
        AeroRebalancer mod = _deploy(staked);
        (uint256 oldId,,) = _mint(100, 200, 1e18, 0);
        if (staked) _stake(oldId);
        vm.startPrank(address(safe));
        mod.setCurrentTokenId(oldId);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setTargetWidth(99);
        mod.setTargetWidth(100);
        mod.setTargetWidth(width);
        mod.setCooldown(180);
        vm.stopPrank();
        assertEq(mod.currentTokenId(), oldId);
        vm.roll(block.number + 200);
        AeroRebalancer.PreviewResult memory r = mod.previewRebalance();
        assertTrue(r.canRebalance);
        assertEq(r.newUpper - r.newLower, width);
        vm.prank(keeper, keeper);
        AeroRebalancer.RebalanceCtx memory ctx = mod.rebalance(block.timestamp + 5 minutes);
        _assertCentered(mod, ctx, width);
        uint256 unlock = block.timestamp + 180;
        assertEq(mod.nextRebalanceAt(), unlock);
        vm.startPrank(address(safe));
        mod.setCooldown(60);
        mod.setTargetWidth(0);
        vm.stopPrank();
        assertEq(mod.nextRebalanceAt(), unlock);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.Cooldown.selector);
    }

    function test_redeployInRangeStaked() public {
        _redeploy(true, 0);
    }

    function test_redeployInRangeFees() public {
        _redeploy(false, 0);
    }

    // Spot sits several ticks from TWAP inside the old range, where a TWAP-only withdrawal minimum would revert.
    function test_redeployInRangeWithSpotAwayFromTwap() public {
        _redeploy(true, 60e18);
    }

    function _swap(address tokenIn, uint256 amount, uint160 limit) internal {
        deal(tokenIn, address(this), amount, false);
        IERC20Minimal(tokenIn).approve(SWAP_ROUTER, amount);
        ISwapRouter(SWAP_ROUTER)
            .exactInputSingle(
                ISwapRouter.ExactInputSingleParams(
                    tokenIn,
                    tokenIn == WETH ? CBBTC : WETH,
                    TICK_SPACING,
                    address(this),
                    type(uint256).max,
                    amount,
                    0,
                    limit
                )
            );
    }

    // Audit 1335 M-1: the market moves, the TWAP lags, and a keeper pushes spot back onto the stale TWAP in its own
    // transaction before calling rebalance. Spot-only gates pass; the recent mean does not.
    function test_keeperCannotRebalanceAtStaleTwap() public {
        _staleTwap(45, 60, 0);
    }

    // Audit 1336 M-1: a move only two seconds old barely shows in a 30-second mean.
    function test_keeperCannotRebalanceSecondsAfterMove() public {
        _staleTwap(2, 60, 0);
    }

    // Audit 1338 M-1: the push lands in the last block of one second and the rebalance in the first of the next.
    function test_keeperCannotRebalanceAcrossSecondBoundary() public {
        _staleTwap(5, 38, 1);
        _staleTwap(2, 60, 1);
        _staleTwap(1, 60, 4);
        _staleTwap(1, 60, 20);
    }

    function _staleTwap(uint256 age, int24 move, uint256 held) internal {
        vm.skip(!forkAvailable);
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), 72595553);
        safe = new MinimalSafe();
        AeroRebalancer mod = _deploy(false);
        (uint256 id,,) = _mint(-50, 50, 1e18, 1e7);
        vm.startPrank(address(safe));
        mod.setCurrentTokenId(id);
        mod.setMaxSlippageBps(50);
        mod.setMaxTickDeviation(20);
        mod.requestRedeploy(uint64(block.timestamp + 1 days));
        vm.stopPrank();
        (uint160 start, int24 t0,,,,) = ICLPool(POOL).slot0();
        assertTrue(mod.previewRebalance().canRebalance, "calm baseline");

        _swap(CBBTC, 1000e8, TickMath.getSqrtRatioAtTick(t0 + move));
        vm.warp(vm.getBlockTimestamp() + age);
        (, int24 moved,,,,) = ICLPool(POOL).slot0();
        assertGe(moved, t0 + move - 1, "market moved");
        _swap(WETH, 100_000e18, start); // keeper's own push, same block as the rebalance
        (, int24 back,,,,) = ICLPool(POOL).slot0();
        assertLe(back, t0 + 1, "spot parked on stale TWAP");
        if (held != 0) vm.warp(vm.getBlockTimestamp() + held);

        assertEq(mod.previewRebalance().reason, AeroRebalancer.TwapDeviation.selector);
        vm.prank(keeper, keeper);
        vm.expectRevert(AeroRebalancer.TwapDeviation.selector);
        mod.rebalance(type(uint256).max);
    }

    // Audit 1337 M-1: a plain-EOA keeper pushes spot in a separate transaction of the same block. It stays inside the
    // TWAP band, so only the in-block limit sees it.
    function test_keeperCannotBracketInSameBlock() public {
        vm.skip(!forkAvailable);
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), 72595553);
        safe = new MinimalSafe();
        AeroRebalancer mod = _deploy(false);
        (uint256 id,,) = _mint(-50, 50, 1e18, 1e7);
        vm.startPrank(address(safe));
        mod.setCurrentTokenId(id);
        mod.setMaxSlippageBps(50);
        mod.requestRedeploy(uint64(block.timestamp + 1 days));
        vm.stopPrank();
        (, int24 t0,,,,) = ICLPool(POOL).slot0();
        assertTrue(mod.previewRebalance().canRebalance, "calm baseline");
        _swap(CBBTC, 1000e8, TickMath.getSqrtRatioAtTick(t0 + 5));
        assertEq(mod.previewRebalance().reason, AeroRebalancer.TwapDeviation.selector);
        vm.prank(keeper, keeper);
        vm.expectRevert(AeroRebalancer.TwapDeviation.selector);
        mod.rebalance(type(uint256).max);
        vm.prank(address(safe)); // the Safe path is covered too
        vm.expectRevert(AeroRebalancer.TwapDeviation.selector);
        mod.rebalance(type(uint256).max);
    }

    // A move inside the current second is invisible to every pool mean. The independent price sees it.
    function test_referencePriceBlocksUnseenMove() public {
        vm.skip(!forkAvailable);
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), 72595553);
        safe = new MinimalSafe();
        AeroRebalancer mod = _deploy(false);
        (uint256 id,,) = _mint(-50, 50, 1e18, 1e7);
        vm.startPrank(address(safe));
        mod.setCurrentTokenId(id);
        mod.requestRedeploy(uint64(block.timestamp + 1 days));
        vm.stopPrank();
        assertTrue(mod.previewRebalance().canRebalance, "calm baseline");
        address feed = mod.FEED0();
        (uint80 a, int256 px, uint256 b, uint256 c, uint80 d) = IAggregatorV3(feed).latestRoundData();
        for (uint256 k = 0; k < 2; ++k) {
            int256 moved = k == 0 ? px * 101 / 100 : px * 99 / 100;
            vm.mockCall(
                feed, abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector), abi.encode(a, moved, b, c, d)
            );
            assertEq(mod.previewRebalance().reason, AeroRebalancer.BadReference.selector);
            vm.prank(keeper, keeper);
            vm.expectRevert(AeroRebalancer.BadReference.selector);
            mod.rebalance(type(uint256).max);
        }
    }

    function _redeploy(bool staked, uint256 push) internal {
        vm.skip(!forkAvailable);
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), 72595553);
        safe = new MinimalSafe();
        uint256 dl = block.timestamp + 5000; // fixed: via-IR may cache block.timestamp across warps
        AeroRebalancer mod = _deploy(staked);
        (uint256 oldId,,) = _mint(-50, 50, 1e18, 1e7);
        if (staked) _stake(oldId);
        vm.startPrank(address(safe));
        mod.setCurrentTokenId(oldId);
        mod.setMaxSlippageBps(50);
        mod.setTargetWidth(600);
        mod.setUseAllBalances(true);
        vm.stopPrank();
        deal(WETH, address(safe), 1e18, false);

        assertEq(mod.previewRebalance().reason, AeroRebalancer.InRange.selector);
        vm.prank(keeper, keeper);
        vm.expectRevert(AeroRebalancer.InRange.selector);
        mod.rebalance(dl);

        vm.prank(keeper, keeper);
        vm.expectRevert(AeroRebalancer.NotSafe.selector);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        vm.prank(address(safe));
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        if (staked) {
            assertEq(mod.previewRebalance().reason, AeroRebalancer.PenaltyWindow.selector);
            vm.roll(block.number + 200);
        }
        if (push != 0) {
            (, int24 t0,,,,) = ICLPool(POOL).slot0();
            deal(WETH, address(this), push, false);
            IERC20Minimal(WETH).approve(SWAP_ROUTER, push);
            ISwapRouter(SWAP_ROUTER)
                .exactInputSingle(
                    ISwapRouter.ExactInputSingleParams(
                        WETH, CBBTC, TICK_SPACING, address(this), block.timestamp, push, 0, 0
                    )
                );
            (, int24 t1,,,,) = ICLPool(POOL).slot0();
            assertLt(t1, t0 - 2, "price moved");
            assertFalse(mod.previewRebalance().canRebalance, "blocked in the same second");
            for (uint256 k = 0; k < 4; ++k) {
                vm.warp(vm.getBlockTimestamp() + 1);
                assertFalse(mod.previewRebalance().canRebalance, "blocked until held");
            }
            vm.warp(vm.getBlockTimestamp() + 2);
        }
        assertTrue(mod.previewRebalance().canRebalance, "eligible");
        vm.prank(keeper, keeper);
        AeroRebalancer.RebalanceCtx memory ctx = mod.rebalance(dl);
        _assertCentered(mod, ctx, 600);
        assertEq(mod.redeployValidUntil(), 0, "one shot");
        assertLt(IERC20Minimal(WETH).balanceOf(address(safe)), 2e16, "deposit deployed");

        vm.warp(block.timestamp + 601);
        vm.prank(keeper, keeper);
        vm.expectRevert(AeroRebalancer.InRange.selector);
        mod.rebalance(dl);
    }

    // Pinned regression for audit 1324: both directions reverted Underinvested before recentering.
    function _size(int24 width, bool sellWeth, uint256 units) internal {
        vm.skip(!forkAvailable);
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), 72595553);
        safe = new MinimalSafe();
        vm.skip(!forkAvailable);
        AeroRebalancer mod = _deploy(true);
        int24 lower = sellWeth ? int24(100) : -100 - width;
        (uint256 oldId,,) = _mint(lower, lower + width, sellWeth ? units * 1e18 : 0, sellWeth ? 0 : units * 3300000);
        _stake(oldId);
        vm.prank(address(safe));
        mod.setCurrentTokenId(oldId);
        vm.roll(block.number + 200);
        vm.prank(keeper, keeper);
        AeroRebalancer.RebalanceCtx memory ctx = mod.rebalance(block.timestamp + 5 minutes);
        _assertCentered(mod, ctx, width);
    }

    function test_size_100_true_100() public {
        _size(100, true, 100);
    }

    function test_size_100_false_100() public {
        _size(100, false, 100);
    }

    function test_size_200_true_100() public {
        _size(200, true, 100);
    }

    function test_size_200_false_100() public {
        _size(200, false, 100);
    }
}
