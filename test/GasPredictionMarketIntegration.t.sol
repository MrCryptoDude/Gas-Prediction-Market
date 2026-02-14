// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {GasPredictionMarket} from "../src/gas-prediction-market.sol";
import {IL1Block} from "../src/interfaces/i-l1-block.sol";
import {MockStakingRewards} from "../src/MockStakingRewards.sol";

/**
 * @title GasPredictionMarket Integration Test Suite
 * @notice Tests for the phase-based gas prediction market with Chainlink Automation
 */

contract MockUSDC {
    string public name = "MockUSDC";
    string public symbol = "USDC";
    uint8 public decimals = 6;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "BAL");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "BAL");
        uint256 a = allowance[from][msg.sender];
        require(a >= amount, "ALLOW");

        if (a != type(uint256).max) {
            allowance[from][msg.sender] = a - amount;
        }

        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract MockL1Block is IL1Block {
    uint64 private _number;
    uint256 private _basefee;

    function set(uint64 n, uint256 bf) external {
        _number = n;
        _basefee = bf;
    }

    function number() external view returns (uint64) {
        return _number;
    }

    function basefee() external view returns (uint256) {
        return _basefee;
    }
}

contract GasPredictionMarketIntegrationTest is Test {
    // Contracts
    GasPredictionMarket public market;
    MockL1Block public mockL1;
    MockStakingRewards public staking;
    MockUSDC public usdc;

    // Actors
    address public owner = address(0x1111);
    address public alice = address(0x2222);
    address public bob = address(0x3333);
    address public charlie = address(0x4444);
    address public chainlinkAutomation = address(0x5555);

    // Constants
    uint64 constant INITIAL_L1_BLOCK = 1_000_000;
    uint256 constant INITIAL_BASEFEE = 50 gwei;
    uint16 constant FEE_BPS = 30; // 0.3%
    uint256 constant USDC_AMOUNT = 100_000 * 1e6;

    function setUp() public {
        usdc = new MockUSDC();
        staking = new MockStakingRewards();
        mockL1 = new MockL1Block();
        mockL1.set(INITIAL_L1_BLOCK, INITIAL_BASEFEE);

        market = new GasPredictionMarket(
            address(mockL1),
            address(usdc),
            address(staking),
            FEE_BPS,
            owner
        );

        // Set automation forwarder
        vm.prank(owner);
        market.setAutomationForwarder(chainlinkAutomation);

        staking.setRewardsDistributorUSDC(address(market));

        usdc.mint(alice, USDC_AMOUNT);
        usdc.mint(bob, USDC_AMOUNT);
        usdc.mint(charlie, USDC_AMOUNT);

        vm.prank(alice);
        usdc.approve(address(market), type(uint256).max);

        vm.prank(bob);
        usdc.approve(address(market), type(uint256).max);

        vm.prank(charlie);
        usdc.approve(address(market), type(uint256).max);
    }

    // ========================================
    // PHASE TESTS
    // ========================================

    function testPhase_StartsIdle() public view {
        GasPredictionMarket.Phase phase = market.currentPhase();
        assertEq(uint8(phase), uint8(GasPredictionMarket.Phase.Idle), "Should start Idle");
        assertEq(market.activeGameId(), 0, "No active game");
    }

    function testPhase_FirstBetStartsGame() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        assertEq(market.activeGameId(), INITIAL_L1_BLOCK, "Game started at current L1 block");
        assertEq(uint8(market.currentPhase()), uint8(GasPredictionMarket.Phase.Betting), "Now in Betting phase");
    }

    function testPhase_BettingLasts20Blocks() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        // Still in Betting at block 19 (start + 19 = last betting block)
        mockL1.set(INITIAL_L1_BLOCK + 19, 50 gwei);
        assertEq(uint8(market.currentPhase()), uint8(GasPredictionMarket.Phase.Betting), "Still Betting at block 19");

        // Switches to Waiting at block 20
        mockL1.set(INITIAL_L1_BLOCK + 20, 50 gwei);
        assertEq(uint8(market.currentPhase()), uint8(GasPredictionMarket.Phase.Waiting), "Waiting at block 20");
    }

    function testPhase_CannotBetDuringWaiting() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        // Move to Waiting phase
        mockL1.set(INITIAL_L1_BLOCK + 20, 50 gwei);

        vm.prank(bob);
        vm.expectRevert(GasPredictionMarket.BettingClosed.selector);
        market.betLong(1000 * 1e6);
    }

    // ========================================
    // BETTING TESTS
    // ========================================

    function testBetting_CapturesStrikeOnFirstBet() public {
        mockL1.set(INITIAL_L1_BLOCK, 75 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        (,, uint64 betStartL1,, uint64 strikeWei,,,,) = market.activeGame();
        assertEq(betStartL1, INITIAL_L1_BLOCK, "Game started at correct block");
        assertEq(strikeWei, 75 gwei, "Strike captured from first bet's block");
    }

    function testBetting_MultipleBetsAccumulate() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betLong(2000 * 1e6);

        vm.prank(charlie);
        market.betShort(1500 * 1e6);

        (,,,,,, uint128 longPool, uint128 shortPool,) = market.activeGame();

        uint256 expectedLongNet = ((1000 + 2000) * 1e6 * 9970) / 10_000;
        uint256 expectedShortNet = (1500 * 1e6 * 9970) / 10_000;

        assertEq(longPool, expectedLongNet, "Long pool correct");
        assertEq(shortPool, expectedShortNet, "Short pool correct");
    }

    function testBetting_FeesGoToStaking() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        uint256 betAmount = 10_000 * 1e6;

        vm.prank(alice);
        market.betLong(betAmount);

        uint256 expectedFee = (betAmount * FEE_BPS) / 10_000;
        assertEq(usdc.balanceOf(address(staking)), expectedFee, "Staking received fees");
        assertEq(staking.totalNotifiedUSDC(), expectedFee, "Staking notified");
    }

    function testBetting_ZeroAmountReverts() public {
        vm.prank(alice);
        vm.expectRevert(GasPredictionMarket.AmountZero.selector);
        market.betLong(0);
    }

    // ========================================
    // CHAINLINK AUTOMATION TESTS
    // ========================================

    function testAutomation_CheckUpkeepFalseWhenIdle() public view {
        (bool upkeepNeeded,) = market.checkUpkeep("");
        assertFalse(upkeepNeeded, "No upkeep when Idle");
    }

    function testAutomation_CheckUpkeepFalseWhenBetting() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        (bool upkeepNeeded,) = market.checkUpkeep("");
        assertFalse(upkeepNeeded, "No upkeep during Betting");
    }

    function testAutomation_CheckUpkeepTrueWhenWaiting() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        // Move to Waiting
        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);

        (bool upkeepNeeded, bytes memory performData) = market.checkUpkeep("");
        assertTrue(upkeepNeeded, "Upkeep needed in Waiting phase");

        uint64 gameId = abi.decode(performData, (uint64));
        assertEq(gameId, INITIAL_L1_BLOCK, "Correct game ID in performData");
    }

    function testAutomation_PerformUpkeepSettlesGame() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        // Move to Waiting with higher basefee
        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);

        // Chainlink calls performUpkeep
        bytes memory performData = abi.encode(INITIAL_L1_BLOCK);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(performData);

        // Check game settled
        (bool settled, GasPredictionMarket.Outcome outcome, uint64 strikeWei, uint64 settlementWei,,) = market.gameResult(INITIAL_L1_BLOCK);

        assertTrue(settled, "Game settled");
        assertEq(uint8(outcome), uint8(GasPredictionMarket.Outcome.LongWin), "Long wins");
        assertEq(strikeWei, 50 gwei, "Strike correct");
        assertEq(settlementWei, 60 gwei, "Settlement is TX basefee");

        // Active game cleared
        assertEq(market.activeGameId(), 0, "No active game");
        assertEq(uint8(market.currentPhase()), uint8(GasPredictionMarket.Phase.Idle), "Back to Idle");
    }

    function testAutomation_OnlyForwarderCanSettle() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);

        // Random user cannot call performUpkeep
        bytes memory performData = abi.encode(INITIAL_L1_BLOCK);
        vm.prank(alice);
        vm.expectRevert("NOT_FORWARDER");
        market.performUpkeep(performData);

        // Only chainlink forwarder can settle
        vm.prank(chainlinkAutomation);
        market.performUpkeep(performData);

        (bool settled,,,,, ) = market.gameResult(INITIAL_L1_BLOCK);
        assertTrue(settled, "Game settled by forwarder");
    }

    function testAutomation_SettlementUsesTxBasefee() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        // Move past betting, set specific basefee for settlement
        mockL1.set(INITIAL_L1_BLOCK + 25, 123 gwei);

        // Settle
        bytes memory performData = abi.encode(INITIAL_L1_BLOCK);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(performData);

        (,,, uint64 settlementWei,,) = market.gameResult(INITIAL_L1_BLOCK);
        assertEq(settlementWei, 123 gwei, "Settlement = basefee at TX time");
    }

    // ========================================
    // OUTCOME TESTS
    // ========================================

    function testOutcome_LongWins() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        // Settlement > Strike
        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        (, GasPredictionMarket.Outcome outcome,,,,) = market.gameResult(INITIAL_L1_BLOCK);
        assertEq(uint8(outcome), uint8(GasPredictionMarket.Outcome.LongWin), "Long wins");
    }

    function testOutcome_ShortWins() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        // Settlement < Strike
        mockL1.set(INITIAL_L1_BLOCK + 20, 40 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        (, GasPredictionMarket.Outcome outcome,,,,) = market.gameResult(INITIAL_L1_BLOCK);
        assertEq(uint8(outcome), uint8(GasPredictionMarket.Outcome.ShortWin), "Short wins");
    }

    function testOutcome_Push() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        // Settlement == Strike
        mockL1.set(INITIAL_L1_BLOCK + 20, 50 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        (, GasPredictionMarket.Outcome outcome,,,,) = market.gameResult(INITIAL_L1_BLOCK);
        assertEq(uint8(outcome), uint8(GasPredictionMarket.Outcome.Push), "Push");
    }

    function testOutcome_CancelledOneSided() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);
        // No short bets

        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        (, GasPredictionMarket.Outcome outcome,,,,) = market.gameResult(INITIAL_L1_BLOCK);
        assertEq(uint8(outcome), uint8(GasPredictionMarket.Outcome.Cancelled), "Cancelled - one sided");
    }

    // ========================================
    // CLAIMING TESTS
    // ========================================

    function testClaim_WinnerGetsFullPot() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        // Long wins
        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        // Alice claims
        uint256 aliceBalanceBefore = usdc.balanceOf(alice);

        vm.prank(alice);
        market.claim(INITIAL_L1_BLOCK);

        uint256 aliceBalanceAfter = usdc.balanceOf(alice);
        uint256 netPerBet = (1000 * 1e6 * 9970) / 10_000;

        assertEq(aliceBalanceAfter - aliceBalanceBefore, netPerBet * 2, "Alice gets full pot");
    }

    function testClaim_LoserGetsNothing() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        // Long wins
        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        // Bob tries to claim
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(GasPredictionMarket.NothingToClaim.selector, INITIAL_L1_BLOCK, bob));
        market.claim(INITIAL_L1_BLOCK);
    }

    function testClaim_PushRefundsEveryone() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(2000 * 1e6);

        // Push
        mockL1.set(INITIAL_L1_BLOCK + 20, 50 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        // Both get their bets back
        uint256 aliceNet = (1000 * 1e6 * 9970) / 10_000;
        uint256 bobNet = (2000 * 1e6 * 9970) / 10_000;

        assertEq(market.claimable(INITIAL_L1_BLOCK, alice), aliceNet, "Alice gets refund");
        assertEq(market.claimable(INITIAL_L1_BLOCK, bob), bobNet, "Bob gets refund");
    }

    function testClaim_CancelledRefundsEveryone() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);
        // One sided - no short

        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        uint256 aliceNet = (1000 * 1e6 * 9970) / 10_000;
        assertEq(market.claimable(INITIAL_L1_BLOCK, alice), aliceNet, "Alice gets refund on cancel");
    }

    function testClaim_CannotClaimTwice() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        vm.prank(alice);
        market.claim(INITIAL_L1_BLOCK);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(GasPredictionMarket.AlreadyClaimed.selector, INITIAL_L1_BLOCK, alice));
        market.claim(INITIAL_L1_BLOCK);
    }

    function testClaim_CannotClaimBeforeSettled() public {
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(GasPredictionMarket.GameNotSettled.selector, INITIAL_L1_BLOCK));
        market.claim(INITIAL_L1_BLOCK);
    }

    // ========================================
    // NEW GAME AFTER SETTLEMENT
    // ========================================

    function testNewGame_StartsAfterSettlement() public {
        // Game 1
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        assertEq(market.activeGameId(), 0, "No active game after settle");

        // Game 2 starts with new bet
        uint64 game2Start = INITIAL_L1_BLOCK + 100;
        mockL1.set(game2Start, 80 gwei);

        vm.prank(charlie);
        market.betShort(500 * 1e6);

        assertEq(market.activeGameId(), game2Start, "New game started");

        (,, uint64 betStartL1,, uint64 strikeWei,,,,) = market.activeGame();
        assertEq(betStartL1, game2Start, "Game 2 start block");
        assertEq(strikeWei, 80 gwei, "Game 2 strike from first bet");
    }

    function testNewGame_OldGameClaimableWhileNewGameRuns() public {
        // Game 1
        mockL1.set(INITIAL_L1_BLOCK, 50 gwei);

        vm.prank(alice);
        market.betLong(1000 * 1e6);

        vm.prank(bob);
        market.betShort(1000 * 1e6);

        mockL1.set(INITIAL_L1_BLOCK + 20, 60 gwei);
        vm.prank(chainlinkAutomation);
        market.performUpkeep(abi.encode(INITIAL_L1_BLOCK));

        // Start Game 2
        uint64 game2Start = INITIAL_L1_BLOCK + 100;
        mockL1.set(game2Start, 80 gwei);

        vm.prank(charlie);
        market.betLong(500 * 1e6);

        // Alice can still claim from Game 1 while Game 2 is active
        uint256 aliceBalanceBefore = usdc.balanceOf(alice);

        vm.prank(alice);
        market.claim(INITIAL_L1_BLOCK);

        assertGt(usdc.balanceOf(alice), aliceBalanceBefore, "Alice claimed from old game");
    }

    // ========================================
    // ADMIN TESTS
    // ========================================

    function testAdmin_OnlyOwnerCanSetForwarder() public {
        vm.prank(alice);
        vm.expectRevert("NOT_OWNER");
        market.setAutomationForwarder(alice);

        vm.prank(owner);
        market.setAutomationForwarder(alice);
        assertEq(market.automationForwarder(), alice, "Forwarder updated");
    }

    function testAdmin_OnlyOwnerCanTransferOwnership() public {
        vm.prank(alice);
        vm.expectRevert("NOT_OWNER");
        market.transferOwnership(alice);

        vm.prank(owner);
        market.transferOwnership(alice);
        assertEq(market.owner(), alice, "Ownership transferred");
    }

    function testAdmin_CannotTransferToZero() public {
        vm.prank(owner);
        vm.expectRevert("ZERO_ADDRESS");
        market.transferOwnership(address(0));
    }
}
