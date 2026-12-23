// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "../../src/libraries/FullMath.sol";
import {TickMath} from "../../src/libraries/TickMath.sol";
import {MockPool} from "./MockPool.sol";

/// @notice Reference price that follows the mock pool's TWAP until a test overrides it. With no pool it answers 1e18.
contract MockFeed {
    MockPool internal immutable pool;
    int256 public fixedAnswer;
    uint256 public updated;
    bool public stale;

    constructor(MockPool pool_) {
        pool = pool_;
    }

    function set(int256 answer, bool stale_) external {
        fixedAnswer = answer;
        stale = stale_;
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 at = stale ? 0 : block.timestamp;
        if (fixedAnswer != 0) return (1, fixedAnswer, at, at, 1);
        if (address(pool) == address(0)) return (1, 1e18, at, at, 1);
        int56 mean = (pool.tickCumulativeNow() - pool.tickCumulativeAtWindowStart()) / 600;
        uint256 q = TickMath.getSqrtRatioAtTick(int24(mean));
        return (1, int256(FullMath.mulDiv(FullMath.mulDiv(q, 1e18, 1 << 96), q, 1 << 96)), at, at, 1);
    }
}
