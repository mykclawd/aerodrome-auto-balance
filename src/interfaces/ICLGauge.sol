// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Minimal interface for the Aero (Dromos metadex-slipstream) CLGauge on Base.
/// @dev Source: https://github.com/dromos-labs/metadex-slipstream-public (contracts/gauge/CLGauge.sol).
///      `withdraw` claims (or defers) accrued AERO to the caller, collects pool fees to the caller, and
///      returns the NFT to the caller. Withdrawing within `minStakeBlocks` of `depositBlock` forfeits
///      `penaltyRate` of the position's accrued emissions.
interface ICLGauge {
    function deposit(uint256 tokenId) external;
    function withdraw(uint256 tokenId) external;
    function stakedContains(address account, uint256 tokenId) external view returns (bool);
    function depositBlock(uint256 tokenId) external view returns (uint256);
    function pool() external view returns (address);
    function nft() external view returns (address);
    function gaugeFactory() external view returns (address);
}
