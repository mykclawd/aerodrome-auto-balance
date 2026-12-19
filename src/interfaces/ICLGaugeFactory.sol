// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Minimal interface for the Aero CLGaugeFactory (early-unstake penalty configuration).
interface ICLGaugeFactory {
    struct PenaltyConfig {
        uint256 minStakeBlocks;
        uint256 penaltyRate; // in pips (1e6 == 100%)
    }

    function effectivePenaltyConfig(address gauge) external view returns (PenaltyConfig memory);
}
