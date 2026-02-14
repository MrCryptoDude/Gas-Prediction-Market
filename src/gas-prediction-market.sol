// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IL1Block} from "./interfaces/i-l1-block.sol";
import {IStakingRewards} from "./interfaces/i-staking-rewards.sol";
import {SafeTransfer} from "./lib/safe-transfer.sol";
import {AutomationCompatibleInterface} from "./interfaces/i-automation.sol";

/// @title GasPredictionMarket - Phase-Based Design with Chainlink Automation
/// @notice Users bet Long (gas goes up) or Short (gas goes down)
/// @dev Two phases: Betting (20 blocks) → Waiting (Chainlink settles)
///      First bet starts a game, Chainlink Automation settles it
contract GasPredictionMarket is AutomationCompatibleInterface {
    // =========================
    // Types / Events
    // =========================

    enum Phase { Idle, Betting, Waiting }
    enum Outcome { Unset, LongWin, ShortWin, Push, Cancelled }

    struct Game {
        uint64 betStartL1;      // L1 block when betting started (also the game ID)
        uint64 strikeWei;       // Basefee when first bet placed
        uint64 settlementWei;   // Basefee when Chainlink settled (0 = not settled)
        uint128 longPool;       // Total LONG bets (net after fees)
        uint128 shortPool;      // Total SHORT bets (net after fees)
        Outcome outcome;        // Set when settled
    }

    event GameStarted(uint64 indexed gameId, uint64 strikeWei, uint64 betEndL1);
    event BetLong(address indexed user, uint64 indexed gameId, uint256 amountIn, uint256 fee, uint256 net);
    event BetShort(address indexed user, uint64 indexed gameId, uint256 amountIn, uint256 fee, uint256 net);
    event GameSettled(uint64 indexed gameId, uint64 strikeWei, uint64 settlementWei, Outcome outcome);
    event Claimed(address indexed user, uint64 indexed gameId, uint256 payout);
    event AutomationForwarderSet(address indexed forwarder);

    // =========================
    // Storage
    // =========================

    /// @notice Currently active game ID (0 = no active game, Idle phase)
    uint64 public activeGameId;

    /// @notice All games by their start block
    mapping(uint64 => Game) public games;

    /// @notice User bets per game
    mapping(uint64 => mapping(address => uint128)) public userLong;
    mapping(uint64 => mapping(address => uint128)) public userShort;

    /// @notice Claim tracking
    mapping(uint64 => mapping(address => bool)) public claimed;

    /// @notice Owner for admin functions
    address public owner;

    /// @notice Chainlink Automation forwarder address
    address public automationForwarder;

    // =========================
    // Constants / Config
    // =========================

    uint64 public constant BET_BLOCKS = 20;

    address public constant BASE_L1BLOCK_PREDEPLOY = 0x4200000000000000000000000000000000000015;
    uint256 public constant BASE_MAINNET_CHAINID = 8453;
    address public constant BASE_MAINNET_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    // =========================
    // Immutables
    // =========================

    IL1Block public immutable l1Block;
    address public immutable usdc;
    address public immutable stakingRewards;
    uint16 public immutable feeBps; // 30 = 0.30%

    // =========================
    // Reentrancy guard
    // =========================

    uint256 private _lock = 1;
    modifier nonReentrant() {
        require(_lock == 1, "REENTRANCY");
        _lock = 2;
        _;
        _lock = 1;
    }

    // =========================
    // Access Control
    // =========================

    modifier onlyOwner() {
        require(msg.sender == owner, "NOT_OWNER");
        _;
    }

    modifier onlyAutomationForwarder() {
        require(msg.sender == automationForwarder, "NOT_FORWARDER");
        _;
    }

    // =========================
    // Errors
    // =========================

    error InvalidL1BlockAddress(address provided);
    error InvalidUsdc(address provided);
    error MainnetRequiresCanonicalUsdc(address provided);
    error InvalidStakingRewards(address provided);
    error InvalidFeeBps(uint16 provided);

    error AmountZero();
    error FeeTooLarge();
    error AmountTooLarge(uint256 amount);
    error BettingClosed();
    error NoActiveGame();

    error GameNotSettled(uint64 gameId);
    error GameAlreadySettled(uint64 gameId);
    error AlreadyClaimed(uint64 gameId, address user);
    error NothingToClaim(uint64 gameId, address user);
    error WrongGameId(uint64 expected, uint64 provided);
    error NotInWaitingPhase();

    // =========================
    // Constructor
    // =========================

    constructor(
        address l1BlockAddr,
        address usdcAddr,
        address stakingRewardsAddr,
        uint16 feeBps_,
        address owner_
    ) {
        if (l1BlockAddr == address(0)) revert InvalidL1BlockAddress(l1BlockAddr);
        if (usdcAddr == address(0)) revert InvalidUsdc(usdcAddr);

        if (block.chainid == BASE_MAINNET_CHAINID && usdcAddr != BASE_MAINNET_USDC) {
            revert MainnetRequiresCanonicalUsdc(usdcAddr);
        }

        if (stakingRewardsAddr == address(0)) revert InvalidStakingRewards(stakingRewardsAddr);
        if (feeBps_ == 0 || feeBps_ > 100) revert InvalidFeeBps(feeBps_);

        usdc = usdcAddr;
        stakingRewards = stakingRewardsAddr;
        feeBps = feeBps_;
        l1Block = IL1Block(l1BlockAddr);
        owner = owner_;
    }

    // =========================
    // Admin Functions
    // =========================

    /// @notice Set the Chainlink Automation forwarder address
    function setAutomationForwarder(address forwarder) external onlyOwner {
        automationForwarder = forwarder;
        emit AutomationForwarderSet(forwarder);
    }

    /// @notice Transfer ownership
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "ZERO_ADDRESS");
        owner = newOwner;
    }

    // =========================
    // Views
    // =========================

    function currentL1Number() public view returns (uint64) {
        return l1Block.number();
    }

    function currentBasefee() public view returns (uint64) {
        uint256 bf = l1Block.basefee();
        return bf > type(uint64).max ? type(uint64).max : uint64(bf);
    }

    /// @notice Get current phase of the market
    function currentPhase() public view returns (Phase) {
        if (activeGameId == 0) return Phase.Idle;

        uint64 curL1 = currentL1Number();
        uint64 betEndL1 = activeGameId + BET_BLOCKS - 1;

        if (curL1 <= betEndL1) return Phase.Betting;
        return Phase.Waiting;
    }

    /// @notice Get active game info
    function activeGame() external view returns (
        uint64 gameId,
        Phase phase,
        uint64 betStartL1,
        uint64 betEndL1,
        uint64 strikeWei,
        uint64 currentBasefeeWei,
        uint128 longPool,
        uint128 shortPool,
        uint64 blocksLeft
    ) {
        gameId = activeGameId;
        phase = currentPhase();

        if (gameId == 0) {
            return (0, Phase.Idle, 0, 0, 0, currentBasefee(), 0, 0, 0);
        }

        Game storage g = games[gameId];
        betStartL1 = g.betStartL1;
        betEndL1 = betStartL1 + BET_BLOCKS - 1;
        strikeWei = g.strikeWei;
        currentBasefeeWei = currentBasefee();
        longPool = g.longPool;
        shortPool = g.shortPool;

        uint64 curL1 = currentL1Number();
        if (phase == Phase.Betting && curL1 <= betEndL1) {
            blocksLeft = betEndL1 - curL1 + 1;
        }
    }

    /// @notice Get game result (for settled games)
    function gameResult(uint64 gameId) external view returns (
        bool settled,
        Outcome outcome,
        uint64 strikeWei,
        uint64 settlementWei,
        uint128 longPool,
        uint128 shortPool
    ) {
        Game storage g = games[gameId];
        settled = g.outcome != Outcome.Unset;
        outcome = g.outcome;
        strikeWei = g.strikeWei;
        settlementWei = g.settlementWei;
        longPool = g.longPool;
        shortPool = g.shortPool;
    }

    /// @notice How much a user can claim for a game
    function claimable(uint64 gameId, address user) public view returns (uint256) {
        Game storage g = games[gameId];
        if (g.outcome == Outcome.Unset) return 0;
        if (claimed[gameId][user]) return 0;

        uint256 l = uint256(userLong[gameId][user]);
        uint256 s = uint256(userShort[gameId][user]);

        uint256 L = uint256(g.longPool);
        uint256 S = uint256(g.shortPool);

        if (g.outcome == Outcome.Push) return l + s;
        if (g.outcome == Outcome.Cancelled) return l + s;

        if (g.outcome == Outcome.LongWin) {
            if (l == 0 || L == 0) return 0;
            return l + ((l * S) / L);
        }

        if (g.outcome == Outcome.ShortWin) {
            if (s == 0 || S == 0) return 0;
            return s + ((s * L) / S);
        }

        return 0;
    }

    /// @notice Implied payout multipliers for current game
    function impliedMultipliers() external view returns (uint256 longMult, uint256 shortMult) {
        if (activeGameId == 0) return (1e18, 1e18);

        Game storage g = games[activeGameId];
        uint256 L = uint256(g.longPool);
        uint256 S = uint256(g.shortPool);

        if (L > 0) longMult = 1e18 + ((S * 1e18) / L);
        else longMult = 1e18;

        if (S > 0) shortMult = 1e18 + ((L * 1e18) / S);
        else shortMult = 1e18;
    }

    // =========================
    // Betting
    // =========================

    function betLong(uint256 amountIn) external nonReentrant {
        _bet(amountIn, true);
    }

    function betShort(uint256 amountIn) external nonReentrant {
        _bet(amountIn, false);
    }

    function _bet(uint256 amountIn, bool isLong) internal {
        if (amountIn == 0) revert AmountZero();

        Phase phase = currentPhase();
        uint64 gameId;

        // If Idle, start a new game
        if (phase == Phase.Idle) {
            uint64 curL1 = currentL1Number();
            gameId = curL1;
            activeGameId = curL1;

            Game storage newGame = games[curL1];
            newGame.betStartL1 = curL1;
            newGame.strikeWei = currentBasefee();

            emit GameStarted(curL1, newGame.strikeWei, curL1 + BET_BLOCKS - 1);
        } else if (phase == Phase.Betting) {
            gameId = activeGameId;
        } else {
            // Phase.Waiting - cannot bet
            revert BettingClosed();
        }

        // Calculate fee
        uint256 fee = (amountIn * uint256(feeBps)) / 10_000;
        if (fee >= amountIn) revert FeeTooLarge();
        uint256 net = amountIn - fee;
        if (net > type(uint128).max) revert AmountTooLarge(net);

        // Transfer USDC
        SafeTransfer.safeTransferFrom(usdc, msg.sender, address(this), amountIn);

        // Send fee to staking
        if (fee > 0) {
            SafeTransfer.safeTransfer(usdc, stakingRewards, fee);
            IStakingRewards(stakingRewards).notifyRewardAmountUSDC(fee);
        }

        // Update pools
        uint128 net128 = uint128(net);
        Game storage g = games[gameId];

        if (isLong) {
            g.longPool += net128;
            userLong[gameId][msg.sender] += net128;
            emit BetLong(msg.sender, gameId, amountIn, fee, net);
        } else {
            g.shortPool += net128;
            userShort[gameId][msg.sender] += net128;
            emit BetShort(msg.sender, gameId, amountIn, fee, net);
        }
    }

    // =========================
    // Chainlink Automation
    // =========================

    /// @notice Called by Chainlink Automation to check if settlement is needed
    function checkUpkeep(bytes calldata)
        external
        view
        override
        returns (bool upkeepNeeded, bytes memory performData)
    {
        if (activeGameId == 0) return (false, "");

        Phase phase = currentPhase();
        upkeepNeeded = (phase == Phase.Waiting);
        performData = abi.encode(activeGameId);
    }

    /// @notice Called by Chainlink Automation to settle the game
    /// @dev Only callable by the registered automation forwarder
    function performUpkeep(bytes calldata performData) external override onlyAutomationForwarder {
        uint64 gameId = abi.decode(performData, (uint64));

        if (gameId != activeGameId) revert WrongGameId(activeGameId, gameId);
        if (currentPhase() != Phase.Waiting) revert NotInWaitingPhase();

        _settleGame(gameId);
    }

    function _settleGame(uint64 gameId) internal {
        Game storage g = games[gameId];

        // Record settlement basefee NOW (100% accurate)
        g.settlementWei = currentBasefee();

        // Determine outcome
        if (g.longPool == 0 || g.shortPool == 0) {
            g.outcome = Outcome.Cancelled;
        } else if (g.settlementWei > g.strikeWei) {
            g.outcome = Outcome.LongWin;
        } else if (g.settlementWei < g.strikeWei) {
            g.outcome = Outcome.ShortWin;
        } else {
            g.outcome = Outcome.Push;
        }

        emit GameSettled(gameId, g.strikeWei, g.settlementWei, g.outcome);

        // Clear active game - new bets can start fresh
        activeGameId = 0;
    }

    // =========================
    // Claiming
    // =========================

    function claim(uint64 gameId) external nonReentrant {
        Game storage g = games[gameId];
        if (g.outcome == Outcome.Unset) revert GameNotSettled(gameId);
        if (claimed[gameId][msg.sender]) revert AlreadyClaimed(gameId, msg.sender);

        uint256 payout = claimable(gameId, msg.sender);
        if (payout == 0) revert NothingToClaim(gameId, msg.sender);

        claimed[gameId][msg.sender] = true;
        SafeTransfer.safeTransfer(usdc, msg.sender, payout);

        emit Claimed(msg.sender, gameId, payout);
    }

    /// @notice Check if user has claimed for a game
    function hasClaimed(uint64 gameId, address user) external view returns (bool) {
        return claimed[gameId][user];
    }
}
