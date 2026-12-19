// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ICLGaugeFactory} from "../../src/interfaces/ICLGaugeFactory.sol";

/// @notice Minimal Aero CLGauge stand-in. Also acts as its own gauge factory for the penalty config.
contract MockGauge {
    mapping(address => mapping(uint256 => bool)) public staked;
    mapping(uint256 => uint256) public depositBlock;
    address public pool;
    address public nft;
    uint256 public minStakeBlocks;
    uint256 public penaltyRate;

    function setWiring(address pool_, address nft_) external {
        pool = pool_;
        nft = nft_;
    }

    function setPenalty(uint256 minStakeBlocks_, uint256 penaltyRate_) external {
        minStakeBlocks = minStakeBlocks_;
        penaltyRate = penaltyRate_;
    }

    function setStaked(address account, uint256 tokenId, bool isStaked) external {
        staked[account][tokenId] = isStaked;
        if (isStaked) depositBlock[tokenId] = block.number;
    }

    function deposit(uint256 tokenId) external {
        staked[msg.sender][tokenId] = true;
        depositBlock[tokenId] = block.number;
    }

    function withdraw(uint256 tokenId) external {
        staked[msg.sender][tokenId] = false;
    }

    function stakedContains(address account, uint256 tokenId) external view returns (bool) {
        return staked[account][tokenId];
    }

    function gaugeFactory() external view returns (address) {
        return address(this);
    }

    function effectivePenaltyConfig(address) external view returns (ICLGaugeFactory.PenaltyConfig memory) {
        return ICLGaugeFactory.PenaltyConfig({minStakeBlocks: minStakeBlocks, penaltyRate: penaltyRate});
    }
}
