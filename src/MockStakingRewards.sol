// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

contract MockStakingRewards {
    address public rewardsDistributorUSDC;
    uint256 public totalNotifiedUSDC;

    function setRewardsDistributorUSDC(address distributor) external {
        rewardsDistributorUSDC = distributor;
    }

    function notifyRewardAmountUSDC(uint256 amount) external {
        require(msg.sender == rewardsDistributorUSDC, "NOT_DIST_USDC");
        totalNotifiedUSDC += amount;
    }
}