// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import {GasPredictionMarket} from "../src/gas-prediction-market.sol";

/**
 * @title Deploy
 * @notice Deployment script for GasPredictionMarket (Phase-Based with Chainlink Automation)
 * 
 * Usage:
 *   # Dry run
 *   forge script script/Deploy.s.sol:Deploy --rpc-url $RPC_URL
 * 
 *   # Deploy to Base Sepolia
 *   forge script script/Deploy.s.sol:Deploy --rpc-url $RPC_URL --account brrr-deployer --sender <YOUR_ADDRESS> --broadcast
 * 
 * Required Environment Variables:
 *   USDC              - USDC token address
 *   STAKING_REWARDS   - StakingRewards contract address
 *   FEE_BPS           - Fee in basis points (e.g., 30 = 0.3%)
 * 
 * Example .env:
 *   USDC=0x4971192F0a5D300a1aC16a39630C865737024458
 *   STAKING_REWARDS=0x1FdF865a5Da7D05B965B1fBd792882d4Bc283f8D
 *   FEE_BPS=30
 */
contract Deploy is Script {
    // Base OP-Stack predeploy: L1Block
    address constant BASE_L1BLOCK_PREDEPLOY = 0x4200000000000000000000000000000000000015;

    function run() external returns (GasPredictionMarket market) {
        // Load environment variables
        address usdc = vm.envAddress("USDC");
        address staking = vm.envAddress("STAKING_REWARDS");
        uint16 feeBps = uint16(vm.envOr("FEE_BPS", uint256(30))); // default 0.3%

        console.log("=== GasPredictionMarket Deployment ===");
        console.log("Chain ID:", block.chainid);
        console.log("L1Block predeploy:", BASE_L1BLOCK_PREDEPLOY);
        console.log("USDC:", usdc);
        console.log("StakingRewards:", staking);
        console.log("Fee (bps):", feeBps);
        console.log("Owner:", msg.sender);
        console.log("");

        vm.startBroadcast();

        market = new GasPredictionMarket(
            BASE_L1BLOCK_PREDEPLOY,
            usdc,
            staking,
            feeBps,
            msg.sender  // Owner for admin functions
        );

        vm.stopBroadcast();

        console.log("=== DEPLOYMENT COMPLETE ===");
        console.log("GasPredictionMarket:", address(market));
        console.log("");
        console.log("=== NEXT STEPS ===");
        console.log("1. Add GasPredictionMarket as USDC distributor on StakingRewards:");
        console.log("   cast send <STAKING> \"setUSDCDistributor(address,bool)\" ", address(market), " true --account brrr-deployer");
        console.log("");
        console.log("2. Register Chainlink Automation Upkeep:");
        console.log("   - Go to: https://automation.chain.link/base-sepolia");
        console.log("   - Click 'Register new Upkeep'");
        console.log("   - Select 'Custom Logic'");
        console.log("   - Enter contract address:", address(market));
        console.log("   - Set gas limit to 300000");
        console.log("   - Fund with LINK tokens");
        console.log("");
        console.log("3. Set Automation Forwarder:");
        console.log("   cast send", address(market), "\"setAutomationForwarder(address)\" <FORWARDER> --account brrr-deployer");
        console.log("");
        console.log("=== FRONTEND .env.local ===");
        console.log("NEXT_PUBLIC_GAS_PREDICTION_MARKET=", address(market));
    }
}

/**
 * @title ConfigureStaking
 * @notice Script to add GasPredictionMarket as a USDC distributor on StakingRewards
 * 
 * Usage:
 *   forge script script/Deploy.s.sol:ConfigureStaking --rpc-url $RPC_URL --broadcast
 * 
 * Required Environment Variables:
 *   STAKING_REWARDS      - StakingRewards contract address
 *   GAS_PREDICTION_MARKET - GasPredictionMarket contract address
 */
contract ConfigureStaking is Script {
    function run() external {
        address staking = vm.envAddress("STAKING_REWARDS");
        address gasPrediction = vm.envAddress("GAS_PREDICTION_MARKET");

        console.log("=== Configure StakingRewards ===");
        console.log("StakingRewards:", staking);
        console.log("GasPredictionMarket:", gasPrediction);

        vm.startBroadcast();

        // Call setUSDCDistributor on StakingRewards
        (bool success,) = staking.call(
            abi.encodeWithSignature("setUSDCDistributor(address,bool)", gasPrediction, true)
        );
        require(success, "Failed to set USDC distributor");

        vm.stopBroadcast();

        console.log("=== DONE ===");
        console.log("GasPredictionMarket is now a USDC distributor on StakingRewards");
    }
}
