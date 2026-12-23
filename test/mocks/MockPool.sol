// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

contract MockPool {
    address public factory;
    address public token0;
    address public token1;
    int24 public tickSpacing;
    address public gauge;

    uint160 public sqrtPriceX96;
    int24 public tick;
    uint16 public observationCardinality;

    int56 public tickCumulativeAtWindowStart;
    int56 public tickCumulativeNow;

    constructor(address _token0, address _token1, int24 _tickSpacing, address _gauge) {
        factory = address(this);
        token0 = _token0;
        token1 = _token1;
        tickSpacing = _tickSpacing;
        gauge = _gauge;
        observationCardinality = 2000;
    }

    function setSlot0(uint160 _sqrt, int24 _tick) external {
        sqrtPriceX96 = _sqrt;
        tick = _tick;
    }

    function setTickCumulatives(int56 atStart, int56 atNow) external {
        tickCumulativeAtWindowStart = atStart;
        tickCumulativeNow = atNow;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, bool) {
        return (sqrtPriceX96, tick, 0, observationCardinality, observationCardinality, true);
    }

    bool internal recentSet;
    int24 internal recentTick;

    /// @dev Close of the seconds from 30 to 6 seconds ago. Unset, they agree with the TWAP.
    function setRecentTick(int24 t) external {
        recentSet = true;
        recentTick = t;
    }

    bool internal lastSet;
    int24 internal lastTick;

    /// @dev Close of each of the last five seconds.
    function setLastTick(int24 t) external {
        lastSet = true;
        lastTick = t;
    }

    function observe(uint32[] calldata ago)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory slpcX128)
    {
        tickCumulatives = new int56[](ago.length);
        slpcX128 = new uint160[](ago.length);
        if (ago.length == 2) {
            // cumulatives in tests describe the whole TWAP window
            tickCumulatives[0] = tickCumulativeAtWindowStart;
            tickCumulatives[1] = tickCumulativeNow;
            return (tickCumulatives, slpcX128);
        }
        // one point per second: the last five closed at `lastTick` (spot unless set), earlier ones at `recentTick`
        int56 mean = (tickCumulativeNow - tickCumulativeAtWindowStart) / 600;
        for (uint256 i = 1; i < ago.length; ++i) {
            int56 t = ago[i] < 5 ? int56(lastSet ? lastTick : tick) : (recentSet ? int56(recentTick) : mean);
            tickCumulatives[i] = tickCumulatives[i - 1] + t;
        }
    }

    /// @dev The mock pool doubles as its own factory.
    function getPool(address, address, int24) external view returns (address) {
        return address(this);
    }

    function increaseObservationCardinalityNext(uint16 next) external {
        observationCardinality = next;
    }
}
