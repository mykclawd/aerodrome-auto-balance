// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {AeroRebalancer} from "../src/AeroRebalancer.sol";

/// @notice Deploys the AeroRebalancer module against the Base mainnet Aero (aero.xyz) WETH/cbBTC Slipstream
///         tick-spacing-1 pool. Addresses come from dromos-labs/metadex-slipstream-public
///         `deployment-addresses/cl-base.json`; the constructor re-verifies all of them on-chain.
///
///         Env:
///           SAFE_ADDRESS      (required) Safe that owns the position and enables this module
///           REWARD_MODE       (optional) "aero" (default; stake in gauge, earn AERO) or "fees" (unstaked, earn swap fees)
///           KEEPER_ADDRESSES  (optional) comma-separated keeper allowlist
///         Pass the deployer key on the CLI (`--private-key`, `--keystore`, `--ledger`); never in `.env`.
///         After deploy, Safe owners must call `Safe.enableModule(<module>)` and `module.setCurrentTokenId(<nft>)`.
contract DeployAeroRebalancer is Script {
    address internal constant POOL = 0xeC3c3755b9DED4a2960ef50C9b48C1694CE274C2;
    address internal constant GAUGE = 0xAbb3fb6659e05847631896cB87A6D1b8bc0c6D8C;
    address internal constant NPM = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address internal constant SWAP_ROUTER = 0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418;

    // Chainlink on Base
    address internal constant ETH_USD = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
    address internal constant BTC_USD = 0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F;
    address internal constant SEQUENCER_UPTIME = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;

    function run() external returns (AeroRebalancer module) {
        address[] memory defaultKeepers = new address[](0);
        return _run(vm.envOr("KEEPER_ADDRESSES", ",", defaultKeepers));
    }

    function run(address[] memory initialKeepers) external returns (AeroRebalancer module) {
        return _run(initialKeepers);
    }

    function _run(address[] memory initialKeepers) internal returns (AeroRebalancer module) {
        address safe = vm.envAddress("SAFE_ADDRESS");
        require(block.chainid == 8453 && safe.code.length > 0, "Base Safe required");
        string memory mode = vm.envOr("REWARD_MODE", string("aero"));
        bool staked;
        if (keccak256(bytes(mode)) == keccak256("aero")) staked = true;
        else if (keccak256(bytes(mode)) == keccak256("fees")) staked = false;
        else revert("REWARD_MODE must be 'aero' or 'fees'");

        AeroRebalancer.ConstructorParams memory p = AeroRebalancer.ConstructorParams({
            safe: safe,
            pool: POOL,
            gauge: staked ? GAUGE : address(0),
            npm: NPM,
            swapRouter: SWAP_ROUTER,
            stakeInGauge: staked,
            initialKeepers: initialKeepers,
            twapWindow: 600, // 10 min
            maxTickDeviation: 20, // ~0.2% spot vs TWAP
            maxSlippageBps: 50, // 0.5% on swap / mint / withdraw mins
            maxRebalanceLossBps: 30, // 0.30% maximum loss
            feed0: ETH_USD,
            feed1: BTC_USD,
            sequencerFeed: SEQUENCER_UPTIME
        });

        vm.startBroadcast();
        module = new AeroRebalancer(p);
        vm.stopBroadcast();

        console2.log("AeroRebalancer deployed at:", address(module));
        console2.log("Safe:", safe);
        console2.log("Reward mode:", mode);
        for (uint256 i = 0; i < initialKeepers.length; ++i) {
            console2.log("Initial keeper:", initialKeepers[i]);
        }
        console2.log("Next steps for Safe owners:");
        console2.log("  1. Safe.enableModule(<this address>)");
        console2.log("  2. module.setCurrentTokenId(<position NFT id>)");
    }
}
