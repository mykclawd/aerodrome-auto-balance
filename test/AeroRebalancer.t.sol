// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {AeroRebalancer} from "../src/AeroRebalancer.sol";
import {MockFeed} from "./mocks/MockFeed.sol";
import {IAggregatorV3} from "../src/interfaces/IAggregatorV3.sol";
import {MockPool} from "./mocks/MockPool.sol";
import {MockNPM} from "./mocks/MockNPM.sol";
import {MockGauge} from "./mocks/MockGauge.sol";
import {MinimalSafe} from "./mocks/MinimalSafe.sol";
import {TickMath} from "../src/libraries/TickMath.sol";
import {LiquidityAmounts} from "../src/libraries/LiquidityAmounts.sol";
import {IERC20Minimal} from "../src/interfaces/IERC20Minimal.sol";
import {INonfungiblePositionManager as INPM} from "../src/interfaces/INonfungiblePositionManager.sol";

contract AeroRebalancerTest is Test {
    MockPool internal pool;
    MockNPM internal npm;
    MockGauge internal gaugeMock;
    address internal safe = address(0xCAFE);
    address internal swapRouter = address(0xDEAD);
    address internal token0 = address(0xA);
    address internal token1 = address(0xB);
    int24 internal constant TICK_SPACING = 100;

    AeroRebalancer internal mod;
    MockFeed internal feed0;
    MockFeed internal feed1;
    address internal sequencer = address(0x5E9);
    address internal keeperEOA = address(0xE0A);

    function setUp() public {
        gaugeMock = new MockGauge();
        pool = new MockPool(token0, token1, TICK_SPACING, address(gaugeMock));
        npm = new MockNPM();
        vm.warp(100_000);
        feed0 = new MockFeed(pool);
        feed1 = new MockFeed(MockPool(address(0)));
        _sequencer(0, 1);
        vm.mockCall(token0, abi.encodeWithSelector(IERC20Minimal.decimals.selector), abi.encode(uint8(18)));
        vm.mockCall(token1, abi.encodeWithSelector(IERC20Minimal.decimals.selector), abi.encode(uint8(18)));
        vm.etch(swapRouter, hex"00");
        vm.etch(safe, address(new MinimalSafe()).code);
        mod = _deploy();
        MinimalSafe(payable(safe)).enableModule(address(mod));
        vm.mockCall(token0, abi.encodeWithSelector(IERC20Minimal.allowance.selector), abi.encode(uint256(0)));
        vm.mockCall(token1, abi.encodeWithSelector(IERC20Minimal.allowance.selector), abi.encode(uint256(0)));

        vm.prank(safe);
        mod.setKeeper(keeperEOA, true);
    }

    function _sequencer(int256 down, uint256 since) internal {
        vm.mockCall(
            sequencer,
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), down, since, since, uint80(1))
        );
    }

    function _deploy() internal returns (AeroRebalancer) {
        AeroRebalancer.ConstructorParams memory p = AeroRebalancer.ConstructorParams({
            safe: safe,
            pool: address(pool),
            gauge: address(gaugeMock),
            npm: address(npm),
            swapRouter: swapRouter,
            stakeInGauge: true,
            twapWindow: 600,
            maxTickDeviation: 24,
            maxSlippageBps: 50,
            maxRebalanceLossBps: 30,
            feed0: address(feed0),
            feed1: address(feed1),
            sequencerFeed: sequencer
        });
        return _create(p);
    }

    /// @dev Wire the periphery mocks so the constructor's same-factory and gauge checks pass.
    function _wire(address pool_, address gauge_, address npm_) internal {
        vm.mockCall(npm_, abi.encodeWithSignature("factory()"), abi.encode(MockPool(pool_).factory()));
        vm.mockCall(swapRouter, abi.encodeWithSignature("factory()"), abi.encode(MockPool(pool_).factory()));
        if (gauge_ != address(0) && gauge_.code.length > 0) {
            MockGauge(gauge_).setWiring(pool_, npm_);
        }
    }

    function _create(AeroRebalancer.ConstructorParams memory p) internal returns (AeroRebalancer) {
        _wire(p.pool, p.gauge, p.npm);
        return new AeroRebalancer(p);
    }

    function _setValidPosition(uint256 tokenId, int24 lower, int24 upper, uint128 liq) internal {
        npm.setPositionConfig(tokenId, token0, token1, TICK_SPACING, lower, upper, liq);
        gaugeMock.setStaked(safe, tokenId, true);
    }

    function test_constructor_setsImmutables() public view {
        assertEq(mod.SAFE(), safe);
        assertEq(mod.POOL(), address(pool));
        assertEq(mod.GAUGE(), address(gaugeMock));
        assertEq(mod.NPM(), address(npm));
        assertEq(mod.SWAP_ROUTER(), swapRouter);
        assertEq(mod.POOL_FACTORY(), address(pool));
        assertEq(mod.TOKEN0(), token0);
        assertEq(mod.TOKEN1(), token1);
        assertEq(int256(mod.TICK_SPACING()), int256(TICK_SPACING));
    }

    function test_constructor_revertsOnGaugeMismatch() public {
        MockPool wrongPool = new MockPool(token0, token1, TICK_SPACING, address(0xDEAD));
        AeroRebalancer.ConstructorParams memory p = AeroRebalancer.ConstructorParams({
            safe: safe,
            pool: address(wrongPool),
            gauge: address(gaugeMock),
            npm: address(npm),
            swapRouter: swapRouter,
            stakeInGauge: true,
            twapWindow: 600,
            maxTickDeviation: 24,
            maxSlippageBps: 50,
            maxRebalanceLossBps: 30,
            feed0: address(feed0),
            feed1: address(feed1),
            sequencerFeed: sequencer
        });
        AeroRebalancer.ConstructorParams memory wp = p;
        _wire(wp.pool, wp.gauge, wp.npm);
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        new AeroRebalancer(wp);
    }

    function test_constructor_revertsOnSlippageOverHardCap() public {
        AeroRebalancer.ConstructorParams memory p = AeroRebalancer.ConstructorParams({
            safe: safe,
            pool: address(pool),
            gauge: address(gaugeMock),
            npm: address(npm),
            swapRouter: swapRouter,
            stakeInGauge: true,
            twapWindow: 600,
            maxTickDeviation: 24,
            maxSlippageBps: uint16(501),
            maxRebalanceLossBps: 30,
            feed0: address(feed0),
            feed1: address(feed1),
            sequencerFeed: sequencer
        });
        AeroRebalancer.ConstructorParams memory wp = p;
        _wire(wp.pool, wp.gauge, wp.npm);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        new AeroRebalancer(wp);
    }

    function test_constructor_revertsOnLossOverHardCap() public {
        AeroRebalancer.ConstructorParams memory p = AeroRebalancer.ConstructorParams({
            safe: safe,
            pool: address(pool),
            gauge: address(gaugeMock),
            npm: address(npm),
            swapRouter: swapRouter,
            stakeInGauge: true,
            twapWindow: 600,
            maxTickDeviation: 24,
            maxSlippageBps: 50,
            maxRebalanceLossBps: uint16(51),
            feed0: address(feed0),
            feed1: address(feed1),
            sequencerFeed: sequencer
        });
        AeroRebalancer.ConstructorParams memory wp = p;
        _wire(wp.pool, wp.gauge, wp.npm);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        new AeroRebalancer(wp);
    }

    function test_constructor_revertsOnTickDeviationOverHardCap() public {
        AeroRebalancer.ConstructorParams memory p = AeroRebalancer.ConstructorParams({
            safe: safe,
            pool: address(pool),
            gauge: address(gaugeMock),
            npm: address(npm),
            swapRouter: swapRouter,
            stakeInGauge: true,
            twapWindow: 600,
            maxTickDeviation: int24(25),
            maxSlippageBps: 50,
            maxRebalanceLossBps: 30,
            feed0: address(feed0),
            feed1: address(feed1),
            sequencerFeed: sequencer
        });
        AeroRebalancer.ConstructorParams memory wp = p;
        _wire(wp.pool, wp.gauge, wp.npm);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        new AeroRebalancer(wp);
    }

    function test_constructor_revertsOnZeroTickSpacing() public {
        MockPool zeroSpacingPool = new MockPool(token0, token1, 0, address(gaugeMock));
        AeroRebalancer.ConstructorParams memory p = AeroRebalancer.ConstructorParams({
            safe: safe,
            pool: address(zeroSpacingPool),
            gauge: address(gaugeMock),
            npm: address(npm),
            swapRouter: swapRouter,
            stakeInGauge: true,
            twapWindow: 600,
            maxTickDeviation: 24,
            maxSlippageBps: 50,
            maxRebalanceLossBps: 30,
            feed0: address(feed0),
            feed1: address(feed1),
            sequencerFeed: sequencer
        });
        AeroRebalancer.ConstructorParams memory wp = p;
        _wire(wp.pool, wp.gauge, wp.npm);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        new AeroRebalancer(wp);
    }

    function test_constructor_revertsWhenOracleCardinalityTooLow() public {
        pool.increaseObservationCardinalityNext(1);
        AeroRebalancer.ConstructorParams memory p = AeroRebalancer.ConstructorParams({
            safe: safe,
            pool: address(pool),
            gauge: address(gaugeMock),
            npm: address(npm),
            swapRouter: swapRouter,
            stakeInGauge: true,
            twapWindow: 600,
            maxTickDeviation: 24,
            maxSlippageBps: 50,
            maxRebalanceLossBps: 30,
            feed0: address(feed0),
            feed1: address(feed1),
            sequencerFeed: sequencer
        });
        AeroRebalancer.ConstructorParams memory wp = p;
        _wire(wp.pool, wp.gauge, wp.npm);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        new AeroRebalancer(wp);
    }

    function test_onlySafeOptsInAndOut() public {
        assertFalse(mod.useAllBalances());
        vm.expectRevert(AeroRebalancer.NotSafe.selector);
        mod.setUseAllBalances(true);
        vm.startPrank(safe);
        mod.setUseAllBalances(true);
        assertTrue(mod.useAllBalances());
        mod.setUseAllBalances(false);
        assertFalse(mod.useAllBalances());
        vm.stopPrank();
    }

    function test_widthAndCooldown() public {
        assertEq(mod.targetWidth(), 0);
        assertEq(mod.cooldown(), 600);
        vm.expectRevert(AeroRebalancer.NotSafe.selector);
        mod.setTargetWidth(100);
        vm.expectRevert(AeroRebalancer.NotSafe.selector);
        mod.setCooldown(60);
        vm.startPrank(safe);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setTargetWidth(101); // mock spacing is 100
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setTargetWidth(20100);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setCooldown(59);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setCooldown(86401);
        mod.setTargetWidth(20000);
        assertEq(mod.targetWidth(), 20000);
        mod.setTargetWidth(0);
        assertEq(mod.targetWidth(), 0);
        mod.setCooldown(60);
        assertEq(mod.twapWindow(), 600);
        mod.setTwapWindow(900);
        assertEq(mod.cooldown(), 60);
        vm.stopPrank();
    }

    function test_requestRedeploy_gate() public {
        vm.expectRevert(AeroRebalancer.NotSafe.selector);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.TokenIdUnset.selector);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));

        gaugeMock.setPenalty(150, 1_000_000); // next check after the entry gate, so it marks a passed gate
        _setValidPosition(1, -1000, 1000, 1e18);
        _setValidPosition(2, -1000, 1000, 1e18);
        vm.startPrank(safe);
        mod.setCurrentTokenId(1);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        vm.stopPrank();
        int24 limit = mod.effectiveDeviation() / 2;
        assertEq(limit, 12);
        pool.setTickCumulatives(0, 0); // TWAP at tick 0

        for (int24 side = -1; side <= 1; side += 2) {
            pool.setSlot0(TickMath.getSqrtRatioAtTick(side * (limit + 1)), side * (limit + 1));
            assertEq(mod.previewRebalance().reason, AeroRebalancer.TwapDeviation.selector);
            vm.expectRevert(AeroRebalancer.TwapDeviation.selector);
            vm.prank(keeperEOA, keeperEOA);
            mod.rebalance(block.timestamp);
            pool.setSlot0(TickMath.getSqrtRatioAtTick(side * limit), side * limit);
            assertEq(mod.previewRebalance().reason, AeroRebalancer.PenaltyWindow.selector);
        }

        vm.prank(safe);
        mod.requestRedeploy(0);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.InRange.selector);

        // registering another position drops an outstanding request
        vm.startPrank(safe);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        mod.setCurrentTokenId(2);
        vm.stopPrank();
        assertEq(mod.redeployValidUntil(), 0);
    }

    function _ready() internal {
        gaugeMock.setPenalty(150, 1_000_000); // checked right after the oracle gate, so it marks a passed gate
        _setValidPosition(1, -1000, 1000, 1e18);
        vm.prank(safe);
        mod.setCurrentTokenId(1);
        pool.setSlot0(TickMath.getSqrtRatioAtTick(0), 0);
        pool.setTickCumulatives(0, 0);
    }

    function test_recentMeanMustAgreeWithTwap() public {
        _ready();
        vm.prank(safe);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        for (int24 side = -1; side <= 1; side += 2) {
            pool.setRecentTick(side * 13); // spot sits exactly on TWAP, but the market has been elsewhere
            assertEq(mod.previewRebalance().reason, AeroRebalancer.TwapDeviation.selector);
            vm.expectRevert(AeroRebalancer.TwapDeviation.selector);
            vm.prank(keeperEOA, keeperEOA);
            mod.rebalance(block.timestamp);
            pool.setRecentTick(side * 12);
            assertEq(mod.previewRebalance().reason, AeroRebalancer.PenaltyWindow.selector);
        }
        // the ordinary out-of-range path is covered too
        pool.setSlot0(TickMath.getSqrtRatioAtTick(1500), 1500);
        pool.setTickCumulatives(0, 1500 * 600);
        pool.setRecentTick(1487);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.TwapDeviation.selector);
        pool.setRecentTick(1500);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.PenaltyWindow.selector);
    }

    function test_redeployRequestExpiresAndClears() public {
        _ready();
        vm.warp(1_000_000);
        vm.startPrank(safe);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.requestRedeploy(1_086_401);
        mod.requestRedeploy(1_000_400);
        vm.warp(1_000_400);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.PenaltyWindow.selector);
        vm.warp(1_000_401);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.InRange.selector);

        mod.requestRedeploy(1_000_900);
        mod.setTargetWidth(200);
        assertEq(mod.redeployValidUntil(), 0);
        mod.requestRedeploy(1_000_900);
        mod.setUseAllBalances(true);
        assertEq(mod.redeployValidUntil(), 0);
        mod.requestRedeploy(1_000_900);
        mod.setMaxSlippageBps(60);
        assertEq(mod.redeployValidUntil(), 0);
        mod.requestRedeploy(1_000_900);
        mod.setKeeper(address(0xBEEF), true);
        assertEq(mod.redeployValidUntil(), 0);
        mod.requestRedeploy(1_000_900);
        mod.pause();
        assertEq(mod.redeployValidUntil(), 0);
        vm.expectRevert(AeroRebalancer.IsPaused.selector);
        mod.requestRedeploy(1_000_900);
        mod.unpause();
        vm.expectRevert(AeroRebalancer.Cooldown.selector);
        mod.requestRedeploy(1_000_401); // already expired when executed
        vm.stopPrank();
    }

    function test_marketCalmBand() public {
        AeroRebalancerHarness h = _deployHarness(safe, address(pool), address(gaugeMock), address(npm));
        pool.setRecentTick(0);
        int24 limit = h.effectiveDeviation() / 2;
        for (int24 side = -1; side <= 1; side += 2) {
            pool.setLastTick(side * limit);
            assertTrue(h.calm(side * limit, 0));
            assertFalse(h.calm(side * (limit + 1), 0));
            // a push inside the current second is bounded even when spot stays near TWAP
            pool.setLastTick(0);
            assertTrue(h.calm(side * 2, 0));
            assertFalse(h.calm(side * 3, 0));
        }
    }

    function test_redeployNeedsUsableWindow() public {
        _ready();
        vm.startPrank(safe);
        uint64 t = uint64(block.timestamp);
        vm.expectRevert(AeroRebalancer.Cooldown.selector);
        mod.requestRedeploy(t + 299);
        mod.requestRedeploy(t + 300);
        vm.stopPrank();
    }

    function test_previewReportsCustodyAndLiquidity() public {
        _ready();
        gaugeMock.setStaked(safe, 1, false);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.NotStaked.selector);
        npm.setPositionConfig(1, token0, token1, TICK_SPACING, -1000, 1000, 0);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.InvalidParam.selector);
    }

    function test_feedAnswerMustPostdateSequencerChange() public {
        _ready();
        vm.prank(safe);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        vm.mockCall(
            address(feed1),
            abi.encodeWithSelector(IAggregatorV3.latestRoundData.selector),
            abi.encode(uint80(1), int256(1e18), block.timestamp - 1000, block.timestamp - 1000, uint80(1))
        );
        _sequencer(0, block.timestamp - 1000);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.PenaltyWindow.selector);
        _sequencer(0, block.timestamp - 999);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.BadReference.selector);
    }

    function test_lastSecondMustAgreeWithTwap() public {
        _ready();
        vm.prank(safe);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        pool.setRecentTick(0);
        pool.setLastTick(13);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.TwapDeviation.selector);
        pool.setLastTick(-12);
        pool.setSlot0(TickMath.getSqrtRatioAtTick(-12), -12);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.PenaltyWindow.selector);
    }

    function test_referencePrice() public {
        _ready();
        vm.prank(safe);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        bytes4 bad = AeroRebalancer.BadReference.selector;
        bytes4 ok = AeroRebalancer.PenaltyWindow.selector;
        feed0.set(1.0039e18, false);
        assertEq(mod.previewRebalance().reason, ok);
        feed0.set(1.0042e18, false);
        assertEq(mod.previewRebalance().reason, bad);
        vm.prank(keeperEOA, keeperEOA);
        vm.expectRevert(bad);
        mod.rebalance(block.timestamp);
        feed0.set(0.9958e18, false);
        assertEq(mod.previewRebalance().reason, bad);
        feed0.set(1e18, true); // stale
        assertEq(mod.previewRebalance().reason, bad);
        feed0.set(-1, false);
        assertEq(mod.previewRebalance().reason, bad);
        feed0.set(1e18, false);
        _sequencer(1, 1);
        assertEq(mod.previewRebalance().reason, bad);
        _sequencer(0, block.timestamp - 599);
        assertEq(mod.previewRebalance().reason, bad);
        _sequencer(0, block.timestamp - 600);
        assertEq(mod.previewRebalance().reason, ok);
    }

    function test_keeperMustBePlainEOA() public {
        _ready();
        vm.prank(safe);
        mod.setKeeper(address(this), true);
        vm.expectRevert(AeroRebalancer.KeeperNotEOA.selector);
        mod.rebalance(block.timestamp); // contract keeper
        vm.prank(keeperEOA, address(this));
        vm.expectRevert(AeroRebalancer.KeeperNotEOA.selector);
        mod.rebalance(block.timestamp); // routed through another account
        vm.etch(keeperEOA, hex"ef01000000000000000000000000000000000000000001");
        vm.prank(keeperEOA, keeperEOA);
        vm.expectRevert(AeroRebalancer.KeeperNotEOA.selector);
        mod.rebalance(block.timestamp); // delegated code (EIP-7702)
    }

    function test_parameterBounds() public {
        vm.startPrank(safe);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setTwapWindow(1801);
        pool.increaseObservationCardinalityNext(900);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setTwapWindow(900); // needs more observation slots than seconds
        mod.setTwapWindow(899);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setMaxTickDeviation(3);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setMaxSlippageBps(7);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setMaxRebalanceLossBps(4);
        vm.stopPrank();
    }

    function test_dustSwapIsSkipped() public {
        AeroRebalancerHarness h = _deployHarness(safe, address(pool), address(gaugeMock), address(npm));
        AeroRebalancer.RebalanceCtx memory ctx;
        ctx.sqrtPriceX96 = TickMath.getSqrtRatioAtTick(0);
        ctx.twapSqrtX96 = ctx.sqrtPriceX96;
        ctx.newSqrtA = TickMath.getSqrtRatioAtTick(-300);
        ctx.newSqrtB = TickMath.getSqrtRatioAtTick(300);
        (bool swap_,,,) = h.exposedRangeRatioSwap(ctx, 10_000, 10_300); // 150 raw units: fee rounding breaks minOut
        assertFalse(swap_);
        (swap_,,,) = h.exposedRangeRatioSwap(ctx, 10_300, 10_000);
        assertFalse(swap_);
        (swap_,,,) = h.exposedRangeRatioSwap(ctx, 1e12, 1e12 + 1e8); // 0.5 bp of capital
        assertFalse(swap_);
        (swap_,,,) = h.exposedRangeRatioSwap(ctx, 1e12, 1.01e12);
        assertTrue(swap_);
    }

    function test_setters_revertWhenNotSafe() public {
        vm.expectRevert(AeroRebalancer.NotSafe.selector);
        mod.setTwapWindow(300);

        vm.expectRevert(AeroRebalancer.NotSafe.selector);
        mod.setKeeper(address(0xBEEF), true);
    }

    function test_setters_updateStateWhenSafe() public {
        _setValidPosition(1, -1000, 1000, 1e18);

        vm.startPrank(safe);
        mod.setTwapWindow(900);
        assertEq(uint256(mod.twapWindow()), 900);

        mod.setMaxTickDeviation(18);
        assertEq(int256(mod.maxTickDeviation()), 18);

        mod.setMaxSlippageBps(70);
        assertEq(uint256(mod.maxSlippageBps()), 70);

        mod.setMaxRebalanceLossBps(30);
        assertEq(uint256(mod.maxRebalanceLossBps()), 30);

        mod.setCurrentTokenId(1);
        assertEq(mod.currentTokenId(), 1);

        mod.setKeeper(address(0xBEEF), true);
        assertTrue(mod.keepers(address(0xBEEF)));

        mod.pause();
        assertTrue(mod.paused());
        mod.unpause();
        assertFalse(mod.paused());
        vm.stopPrank();
    }

    function test_setMaxSlippageBps_rejectsOverflow() public {
        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setMaxSlippageBps(uint16(501));
    }

    function test_setMaxRebalanceLossBps_rejectsOverflow() public {
        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setMaxRebalanceLossBps(uint16(51));
    }

    function test_setMaxTickDeviation_rejectsOverflow() public {
        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setMaxTickDeviation(int24(25));
    }

    function test_setTwapWindow_revertsWhenOracleCardinalityTooLow() public {
        pool.increaseObservationCardinalityNext(1);
        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        mod.setTwapWindow(300);
    }

    function test_setCurrentTokenId_zeroClearsAndDisarms() public {
        _ready();
        vm.startPrank(safe);
        mod.requestRedeploy(uint64(block.timestamp + 1 hours));
        mod.setCurrentTokenId(0);
        vm.stopPrank();
        assertEq(mod.currentTokenId(), 0);
        assertEq(mod.redeployValidUntil(), 0);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.TokenIdUnset.selector);
    }

    function test_setCurrentTokenId_revertsOnPoolConfigMismatch() public {
        npm.setPositionConfig(1, token1, token0, TICK_SPACING, -1000, 1000, 1e18);
        gaugeMock.setStaked(safe, 1, true);

        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        mod.setCurrentTokenId(1);
    }

    function test_setCurrentTokenId_revertsWhenNotStaked() public {
        npm.setPositionConfig(1, token0, token1, TICK_SPACING, -1000, 1000, 1e18);

        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.NotStaked.selector);
        mod.setCurrentTokenId(1);
    }

    function test_setCurrentTokenId_revertsOnInvalidTickGeometry() public {
        npm.setPositionConfig(1, token0, token1, TICK_SPACING, 100, 100, 1e18);
        gaugeMock.setStaked(safe, 1, true);

        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        mod.setCurrentTokenId(1);
    }

    function test_setCurrentTokenId_revertsOnUnalignedWidth() public {
        npm.setPositionConfig(1, token0, token1, TICK_SPACING, -950, 1000, 1e18);
        gaugeMock.setStaked(safe, 1, true);

        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        mod.setCurrentTokenId(1);
    }

    function test_setCurrentTokenId_revertsOnUnalignedLowerTick() public {
        npm.setPositionConfig(1, token0, token1, TICK_SPACING, 50, 250, 1e18);
        gaugeMock.setStaked(safe, 1, true);

        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        mod.setCurrentTokenId(1);
    }

    function test_rebalance_revertsWhenCallerNotKeeper() public {
        vm.prank(address(0x1234));
        vm.expectRevert(AeroRebalancer.NotKeeper.selector);
        mod.rebalance(block.timestamp);
    }

    function test_rebalance_revertsWhenPaused() public {
        vm.prank(safe);
        mod.pause();

        vm.expectRevert(AeroRebalancer.IsPaused.selector);
        vm.prank(keeperEOA, keeperEOA);
        mod.rebalance(block.timestamp);
    }

    function test_rebalance_revertsWhenDeadlineExpired() public {
        vm.warp(100);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        vm.prank(keeperEOA, keeperEOA);
        mod.rebalance(block.timestamp - 1);
    }

    function test_rebalance_revertsWhenTokenIdUnset() public {
        vm.expectRevert(AeroRebalancer.TokenIdUnset.selector);
        vm.prank(keeperEOA, keeperEOA);
        mod.rebalance(block.timestamp);
    }

    function test_rebalance_revertsWhenInRange() public {
        _setValidPosition(1, -1000, 1000, 1e18);
        vm.startPrank(safe);
        mod.setCurrentTokenId(1);
        vm.stopPrank();

        pool.setSlot0(TickMath.getSqrtRatioAtTick(0), 0);
        vm.expectRevert(AeroRebalancer.InRange.selector);
        vm.prank(keeperEOA, keeperEOA);
        mod.rebalance(block.timestamp);
    }

    function test_rebalance_revertsOnTwapDeviation() public {
        _setValidPosition(1, -1000, 1000, 1e18);
        vm.startPrank(safe);
        mod.setCurrentTokenId(1);
        vm.stopPrank();

        pool.setSlot0(TickMath.getSqrtRatioAtTick(1500), 1500);
        pool.setTickCumulatives(0, 1487 * 600); // both outside the range, 13 ticks apart

        vm.expectRevert(AeroRebalancer.TwapDeviation.selector);
        vm.prank(keeperEOA, keeperEOA);
        mod.rebalance(block.timestamp);
    }

    function test_mintNewPosition_usesPostSwapSpotForAmountMins() public {
        MockERC20 token0Mock = new MockERC20();
        MockERC20 token1Mock = new MockERC20();
        MinimalSafe safeMock = new MinimalSafe();
        MockGauge gauge = new MockGauge();
        MockPool spotPool = new MockPool(address(token0Mock), address(token1Mock), TICK_SPACING, address(gauge));
        MintSpyNPM spyNpm = new MintSpyNPM(token0Mock, token1Mock, TICK_SPACING, -1000, 1000, 1e18);

        AeroRebalancerHarness harness =
            _deployHarness(address(safeMock), address(spotPool), address(gauge), address(spyNpm));
        safeMock.enableModule(address(harness));
        token0Mock.mint(address(safeMock), 10e18);
        token1Mock.mint(address(safeMock), 10e18);

        int24 lower = -500;
        int24 upper = 500;
        uint160 spotSqrt = TickMath.getSqrtRatioAtTick(200);
        uint160 twapSqrt = TickMath.getSqrtRatioAtTick(-200);
        spotPool.setSlot0(spotSqrt, 200);

        AeroRebalancer.RebalanceCtx memory ctx;
        ctx.newLower = lower;
        ctx.newUpper = upper;
        ctx.newSqrtA = TickMath.getSqrtRatioAtTick(lower);
        ctx.newSqrtB = TickMath.getSqrtRatioAtTick(upper);
        ctx.twapSqrtX96 = twapSqrt;
        ctx.amount0ToUse = 10e18;
        ctx.amount1ToUse = 10e18;

        harness.exposedMintNewPosition(ctx, block.timestamp + 1);

        uint128 spotL = LiquidityAmounts.getLiquidityForAmounts(
            spotSqrt, ctx.newSqrtA, ctx.newSqrtB, ctx.amount0ToUse, ctx.amount1ToUse
        );
        (uint256 spotA0, uint256 spotA1) =
            LiquidityAmounts.getAmountsForLiquidity(spotSqrt, ctx.newSqrtA, ctx.newSqrtB, spotL);
        uint256 expectedSpotMin0 = spotA0 * 9950 / 10_000;
        uint256 expectedSpotMin1 = spotA1 * 9950 / 10_000;

        uint128 twapL = LiquidityAmounts.getLiquidityForAmounts(
            twapSqrt, ctx.newSqrtA, ctx.newSqrtB, ctx.amount0ToUse, ctx.amount1ToUse
        );
        (uint256 twapA0, uint256 twapA1) =
            LiquidityAmounts.getAmountsForLiquidity(twapSqrt, ctx.newSqrtA, ctx.newSqrtB, twapL);

        assertEq(spyNpm.lastAmount0Min(), expectedSpotMin0, "amount0Min uses spot");
        assertEq(spyNpm.lastAmount1Min(), expectedSpotMin1, "amount1Min uses spot");
        assertNotEq(spyNpm.lastAmount0Min(), twapA0 * 9950 / 10_000, "amount0Min should not use twap");
        assertNotEq(spyNpm.lastAmount1Min(), twapA1 * 9950 / 10_000, "amount1Min should not use twap");
    }

    function test_rangeRatioSwap_handlesZeroLiquidityDustOnRequiredSide() public {
        AeroRebalancerHarness harness = _deployHarness(safe, address(pool), address(gaugeMock), address(npm));

        AeroRebalancer.RebalanceCtx memory ctx;
        ctx.sqrtPriceX96 = TickMath.getSqrtRatioAtTick(-265764);
        ctx.twapSqrtX96 = ctx.sqrtPriceX96;
        ctx.newSqrtA = TickMath.getSqrtRatioAtTick(-265780);
        ctx.newSqrtB = TickMath.getSqrtRatioAtTick(-265750);

        uint256 b0 = 27;
        uint256 b1 = 11_366_373;
        assertEq(
            LiquidityAmounts.getLiquidityForAmounts(ctx.sqrtPriceX96, ctx.newSqrtA, ctx.newSqrtB, b0, b1),
            0,
            "dust WETH should compute zero liquidity before swap"
        );

        (bool shouldSwap, bool zeroForOne, uint256 amountIn, uint256 expectedOut) =
            harness.exposedRangeRatioSwap(ctx, b0, b1);

        assertTrue(shouldSwap, "should swap surplus cbBTC");
        assertFalse(zeroForOne, "cbBTC -> WETH");
        assertGt(amountIn, 0, "swap input");
        assertGt(expectedOut, 0, "swap output");

        b1 -= amountIn;
        b0 += expectedOut;
        assertGt(
            LiquidityAmounts.getLiquidityForAmounts(ctx.sqrtPriceX96, ctx.newSqrtA, ctx.newSqrtB, b0, b1),
            0,
            "post-swap balances should mint positive liquidity"
        );
    }

    function test_rangeRatioSwap_handlesPositiveLiquidityDustOnRequiredSide() public {
        AeroRebalancerHarness harness = _deployHarness(safe, address(pool), address(gaugeMock), address(npm));

        AeroRebalancer.RebalanceCtx memory ctx;
        ctx.sqrtPriceX96 = TickMath.getSqrtRatioAtTick(-265764);
        ctx.twapSqrtX96 = ctx.sqrtPriceX96;
        ctx.newSqrtA = TickMath.getSqrtRatioAtTick(-265780);
        ctx.newSqrtB = TickMath.getSqrtRatioAtTick(-265750);

        uint256 b0 = 1_000;
        uint256 b1 = 11_366_373;
        uint128 preL = LiquidityAmounts.getLiquidityForAmounts(ctx.sqrtPriceX96, ctx.newSqrtA, ctx.newSqrtB, b0, b1);
        assertGt(preL, 0, "dust WETH should compute positive but tiny liquidity");

        (bool shouldSwap, bool zeroForOne, uint256 amountIn, uint256 expectedOut) =
            harness.exposedRangeRatioSwap(ctx, b0, b1);

        assertTrue(shouldSwap, "should swap surplus cbBTC");
        assertFalse(zeroForOne, "cbBTC -> WETH");
        assertGt(amountIn, 0, "swap input");
        assertGt(expectedOut, 0, "swap output");

        b1 -= amountIn;
        b0 += expectedOut;
        assertGt(
            LiquidityAmounts.getLiquidityForAmounts(ctx.sqrtPriceX96, ctx.newSqrtA, ctx.newSqrtB, b0, b1),
            preL,
            "post-swap liquidity should improve"
        );
    }

    function test_mintNewPosition_revertsBeforeNpmWhenExpectedLiquidityZero() public {
        MockERC20 token0Mock = new MockERC20();
        MockERC20 token1Mock = new MockERC20();
        MinimalSafe safeMock = new MinimalSafe();
        MockGauge gauge = new MockGauge();
        MockPool spotPool = new MockPool(address(token0Mock), address(token1Mock), TICK_SPACING, address(gauge));
        MintSpyNPM spyNpm = new MintSpyNPM(token0Mock, token1Mock, TICK_SPACING, -265850, -265820, 1e18);

        AeroRebalancerHarness harness =
            _deployHarness(address(safeMock), address(spotPool), address(gauge), address(spyNpm));
        spotPool.setSlot0(TickMath.getSqrtRatioAtTick(-265764), -265764);

        AeroRebalancer.RebalanceCtx memory ctx;
        ctx.newLower = -265780;
        ctx.newUpper = -265750;
        ctx.newSqrtA = TickMath.getSqrtRatioAtTick(ctx.newLower);
        ctx.newSqrtB = TickMath.getSqrtRatioAtTick(ctx.newUpper);
        ctx.amount0ToUse = 27;
        ctx.amount1ToUse = 11_366_373;

        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        harness.exposedMintNewPosition(ctx, block.timestamp + 1);
    }

    function _postInvariantFixture(uint256 safeToken1Balance)
        internal
        returns (AeroRebalancerHarness harness, AeroRebalancer.RebalanceCtx memory ctx)
    {
        MockERC20 token0Mock = new MockERC20();
        MockERC20 token1Mock = new MockERC20();
        MinimalSafe safeMock = new MinimalSafe();
        MockGauge gauge = new MockGauge();
        MockPool valuePool = new MockPool(address(token0Mock), address(token1Mock), TICK_SPACING, address(gauge));
        MintSpyNPM spyNpm = new MintSpyNPM(token0Mock, token1Mock, TICK_SPACING, -1000, 1000, 1);

        harness = _deployHarness(address(safeMock), address(valuePool), address(gauge), address(spyNpm));
        safeMock.enableModule(address(harness));

        int24 lower = -500;
        int24 upper = 500;
        valuePool.setSlot0(TickMath.getSqrtRatioAtTick(0), 0);
        token1Mock.mint(address(safeMock), safeToken1Balance);
        spyNpm.setPositionConfig(42, address(token0Mock), address(token1Mock), TICK_SPACING, lower, upper, 1);
        gauge.setStaked(address(safeMock), 42, true);

        ctx.newTokenId = 42;
        ctx.newLower = lower;
        ctx.newUpper = upper;
        ctx.newSqrtA = TickMath.getSqrtRatioAtTick(lower);
        ctx.newSqrtB = TickMath.getSqrtRatioAtTick(upper);
        ctx.twapSqrtX96 = TickMath.getSqrtRatioAtTick(0);
        ctx.valueBefore = 1_000;
    }

    function test_enforcePostInvariants_rejectsDustOnly() public {
        (AeroRebalancerHarness harness, AeroRebalancer.RebalanceCtx memory ctx) = _postInvariantFixture(1_000);
        vm.expectRevert(AeroRebalancer.Underinvested.selector);
        harness.exposedEnforcePostInvariants(ctx);
    }

    function test_enforcePostInvariants_doesNotCountIdleBalancesInValueAfter() public {
        (AeroRebalancerHarness harness, AeroRebalancer.RebalanceCtx memory ctx) = _postInvariantFixture(1_000);
        ctx.idle1 = 1_000; // all of it was already in the Safe before the rebalance
        vm.expectRevert(AeroRebalancer.ValueFloor.selector);
        harness.exposedEnforcePostInvariants(ctx);
    }

    function test_enforcePostInvariants_revertsWhenIdleBalanceSpent() public {
        (AeroRebalancerHarness harness, AeroRebalancer.RebalanceCtx memory ctx) = _postInvariantFixture(1_000);
        ctx.idle1 = 1_001;
        vm.expectRevert(AeroRebalancer.IdleBalanceSpent.selector);
        harness.exposedEnforcePostInvariants(ctx);
    }

    function test_lossIsMeteredInPpmRoundedUp() public {
        (AeroRebalancerHarness h,) = _postInvariantFixture(1000);
        h.charge(2000000, 1999999);
        assertEq(h.lossUsedPpm(), 1);
    }

    function test_budgetPersistsUntilSafeReset() public {
        (AeroRebalancerHarness h,) = _postInvariantFixture(1000);
        h.charge(10000, 9940);
        h.charge(10000, 10010);
        vm.expectRevert(AeroRebalancer.LossBudget.selector);
        h.charge(10000, 9959);
        h.charge(10000, 9960);
        assertEq(h.lossUsedPpm(), 10000);
        vm.expectRevert();
        h.resetLossBudget();
        address owner = h.SAFE();
        vm.prank(owner);
        h.resetLossBudget();
        assertEq(h.lossUsedPpm(), 0);
    }

    function test_waitForConfirmedExit() public {
        _setValidPosition(1, -1000, 1000, 1e18);
        vm.prank(safe);
        mod.setCurrentTokenId(1);
        pool.setSlot0(TickMath.getSqrtRatioAtTick(1001), 1001);
        pool.setTickCumulatives(0, int56(999) * 600);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.UnconfirmedExit.selector);
        vm.expectRevert(AeroRebalancer.UnconfirmedExit.selector);
        vm.prank(keeperEOA, keeperEOA);
        mod.rebalance(block.timestamp);
        assertEq(mod.nextRebalanceAt(), 0);
    }

    function test_rebalance_revertsInsideGaugePenaltyWindow() public {
        gaugeMock.setPenalty(150, 1_000_000);
        _setValidPosition(1, -1000, 1000, 1e18);
        vm.prank(safe);
        mod.setCurrentTokenId(1);
        pool.setSlot0(TickMath.getSqrtRatioAtTick(1500), 1500);
        pool.setTickCumulatives(0, int56(1500) * 600);

        vm.expectRevert(AeroRebalancer.PenaltyWindow.selector);
        vm.prank(keeperEOA, keeperEOA);
        mod.rebalance(block.timestamp);
        assertEq(mod.previewRebalance().reason, AeroRebalancer.PenaltyWindow.selector);

        vm.roll(block.number + 150);
        vm.mockCall(token0, abi.encodeWithSelector(IERC20Minimal.allowance.selector), abi.encode(uint256(0)));
        vm.mockCall(token1, abi.encodeWithSelector(IERC20Minimal.allowance.selector), abi.encode(uint256(0)));
        assertTrue(mod.previewRebalance().reason != AeroRebalancer.PenaltyWindow.selector, "window elapsed");
    }

    function test_rebalance_revertsWhenModuleDisabled() public {
        MinimalSafe fresh = new MinimalSafe();
        AeroRebalancerHarness h = _deployHarness(address(fresh), address(pool), address(gaugeMock), address(npm));
        vm.prank(address(fresh));
        h.setKeeper(keeperEOA, true);
        vm.expectRevert(AeroRebalancer.ModuleDisabled.selector);
        vm.prank(keeperEOA, keeperEOA);
        h.rebalance(block.timestamp);
    }

    function test_constructor_revertsOnNpmFactoryMismatch() public {
        AeroRebalancer.ConstructorParams memory p = _params(address(pool), address(gaugeMock), true);
        _wire(address(pool), address(gaugeMock), address(npm));
        vm.mockCall(address(npm), abi.encodeWithSignature("factory()"), abi.encode(address(0xBAD)));
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        new AeroRebalancer(p);
    }

    function test_constructor_revertsOnRouterFactoryMismatch() public {
        AeroRebalancer.ConstructorParams memory p = _params(address(pool), address(gaugeMock), true);
        _wire(address(pool), address(gaugeMock), address(npm));
        vm.mockCall(swapRouter, abi.encodeWithSignature("factory()"), abi.encode(address(0xBAD)));
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        new AeroRebalancer(p);
    }

    function test_constructor_revertsOnGaugeNftMismatch() public {
        AeroRebalancer.ConstructorParams memory p = _params(address(pool), address(gaugeMock), true);
        _wire(address(pool), address(gaugeMock), address(npm));
        gaugeMock.setWiring(address(pool), address(0xBAD));
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        new AeroRebalancer(p);
    }

    function test_constructor_feeMode_rejectsGaugeAndAcceptsZero() public {
        AeroRebalancer.ConstructorParams memory wp = _params(address(pool), address(gaugeMock), false);
        _wire(wp.pool, wp.gauge, wp.npm);
        vm.expectRevert(AeroRebalancer.ConfigMismatch.selector);
        new AeroRebalancer(wp);

        AeroRebalancer feeMod = _create(_params(address(pool), address(0), false));
        assertFalse(feeMod.STAKED());
        assertEq(feeMod.GAUGE(), address(0));
    }

    function test_constructor_revertsOnTwapWindowBelowMinimum() public {
        AeroRebalancer.ConstructorParams memory p = _params(address(pool), address(gaugeMock), true);
        p.twapWindow = 299;
        AeroRebalancer.ConstructorParams memory wp = p;
        _wire(wp.pool, wp.gauge, wp.npm);
        vm.expectRevert(AeroRebalancer.InvalidParam.selector);
        new AeroRebalancer(wp);
    }

    function test_feeMode_setCurrentTokenId_requiresSafeOwnership() public {
        AeroRebalancer feeMod = _create(_params(address(pool), address(0), false));
        npm.setPositionConfig(1, token0, token1, TICK_SPACING, -1000, 1000, 1e18);
        vm.mockCall(address(npm), abi.encodeWithSignature("ownerOf(uint256)", 1), abi.encode(address(0xBAD)));
        vm.prank(safe);
        vm.expectRevert(AeroRebalancer.NotOwned.selector);
        feeMod.setCurrentTokenId(1);

        vm.mockCall(address(npm), abi.encodeWithSignature("ownerOf(uint256)", 1), abi.encode(safe));
        vm.prank(safe);
        feeMod.setCurrentTokenId(1);
        assertEq(feeMod.currentTokenId(), 1);
    }

    function _params(address pool_, address gauge_, bool staked)
        internal
        view
        returns (AeroRebalancer.ConstructorParams memory)
    {
        return AeroRebalancer.ConstructorParams({
            safe: safe,
            pool: pool_,
            gauge: gauge_,
            npm: address(npm),
            swapRouter: swapRouter,
            stakeInGauge: staked,
            twapWindow: 600,
            maxTickDeviation: 24,
            maxSlippageBps: 50,
            maxRebalanceLossBps: 30,
            feed0: address(feed0),
            feed1: address(feed1),
            sequencerFeed: sequencer
        });
    }

    function _deployHarness(address safe_, address pool_, address gauge_, address npm_)
        internal
        returns (AeroRebalancerHarness)
    {
        AeroRebalancer.ConstructorParams memory p = AeroRebalancer.ConstructorParams({
            safe: safe_,
            pool: pool_,
            gauge: gauge_,
            npm: npm_,
            swapRouter: swapRouter,
            stakeInGauge: true,
            twapWindow: 600,
            maxTickDeviation: 24,
            maxSlippageBps: 50,
            maxRebalanceLossBps: 30,
            feed0: address(feed0),
            feed1: address(feed1),
            sequencerFeed: sequencer
        });
        _wire(pool_, gauge_, npm_);
        return new AeroRebalancerHarness(p);
    }
}

contract AeroRebalancerHarness is AeroRebalancer {
    function calm(int24 spot, int24 avg) external view returns (bool) {
        return _marketCalm(spot, avg);
    }

    function charge(uint256 a, uint256 b) external {
        _chargeLoss(a, b);
    }

    constructor(ConstructorParams memory p) AeroRebalancer(p) {}

    function exposedMintNewPosition(RebalanceCtx memory ctx, uint256 deadline) external returns (uint256) {
        return _mintNewPosition(ctx, deadline);
    }

    function exposedEnforcePostInvariants(RebalanceCtx memory ctx) external view returns (uint256) {
        _enforcePostInvariants(ctx);
        return ctx.valueAfter;
    }

    function exposedRangeRatioSwap(RebalanceCtx memory ctx, uint256 b0, uint256 b1)
        external
        view
        returns (bool shouldSwap, bool zeroForOne, uint256 amountIn, uint256 expectedOut)
    {
        return _rangeRatioSwap(ctx, b0, b1);
    }
}

contract MockERC20 is IERC20Minimal {
    uint8 public constant decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address account, uint256 amount) external {
        balanceOf[account] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract MintSpyNPM is INPM {
    struct Pos {
        address token0;
        address token1;
        int24 tickSpacing;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    MockERC20 public immutable token0Mock;
    MockERC20 public immutable token1Mock;
    int24 public immutable spacing;

    uint256 public lastAmount0Min;
    uint256 public lastAmount1Min;
    uint256 public nextTokenId = 42;
    mapping(uint256 => Pos) public posOf;

    constructor(
        MockERC20 _token0,
        MockERC20 _token1,
        int24 _spacing,
        int24 initialLower,
        int24 initialUpper,
        uint128 initialLiquidity
    ) {
        token0Mock = _token0;
        token1Mock = _token1;
        spacing = _spacing;
        setPositionConfig(1, address(_token0), address(_token1), _spacing, initialLower, initialUpper, initialLiquidity);
    }

    function setPositionConfig(
        uint256 tokenId,
        address token0,
        address token1,
        int24 tickSpacing,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity
    ) public {
        posOf[tokenId] = Pos({
            token0: token0,
            token1: token1,
            tickSpacing: tickSpacing,
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity
        });
    }

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        lastAmount0Min = params.amount0Min;
        lastAmount1Min = params.amount1Min;
        tokenId = nextTokenId++;
        liquidity = 1e18;
        amount0 = params.amount0Min;
        amount1 = params.amount1Min;
        setPositionConfig(
            tokenId, params.token0, params.token1, params.tickSpacing, params.tickLower, params.tickUpper, liquidity
        );
    }

    function decreaseLiquidity(DecreaseLiquidityParams calldata)
        external
        payable
        returns (uint256 amount0, uint256 amount1)
    {}

    function collect(CollectParams calldata) external payable returns (uint256 amount0, uint256 amount1) {}

    function burn(uint256) external payable {}

    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96 nonce,
            address operator,
            address token0,
            address token1,
            int24 tickSpacing,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        )
    {
        Pos memory p = posOf[tokenId];
        return (0, address(0), p.token0, p.token1, p.tickSpacing, p.tickLower, p.tickUpper, p.liquidity, 0, 0, 0, 0);
    }

    function approve(address, uint256) external pure {}

    function ownerOf(uint256) external pure returns (address) {
        return address(0);
    }

    function getApproved(uint256) external pure returns (address) {
        return address(0);
    }

    function factory() external pure returns (address) {
        return address(0);
    }
}
