// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexHook, IIndexHookCalls } from "./interfaces/IIndexHook.sol";
import { IERC20Decimals, IIndexPool, IIndexPoolFactory } from "./interfaces/IIndexPool.sol";

/// @notice Multi-currency DAO treasury, dip-buyback & LP staking-rewards hook for SZR `IndexPool`s.
/// @dev Holds each participating DAO's deposited revenue buffer across any of the pool's non-DAO
/// tokens (strictly isolated per pool). Optionally accepts staked `IndexPool` LP shares (POL) so
/// accrued LP swap fees (`growthIndex` growth) can be harvested—permissionlessly or automatically
/// inside `afterSwap`—to self-fund the multi-currency buyback buffers without shrinking principal
/// value. Also includes a zero-fee, anti-JIT linear-streaming LP staking gauge (`stakeLp`,
/// `unstakeLp`, `claimRewards`) so external LPs can stake `IDX` shares and earn bought-back
/// `daoToken` rewards without paying `IndexPool.donate()`'s 30% donation cut. When organic sell
/// pressure pushes `daoToken` down inside `IndexPool`, `afterSwap` automatically buys `daoToken`
/// back using `tokenOut` (or any other held revenue currency of the same pool, exploiting the
/// N-token shared invariant), capped strictly at
/// `min(preSwapPrice, ewmaPrice * maxPremiumBps, capSpot)`, where `capSpot` falls to pre-block
/// spot at once and rises only at the EWMA's pace, so a pump in the same or the previous block
/// cannot force inflated buybacks. A pump held for a large part of `twapWindow` still can;
/// `maxPerSwap` / `maxPerDay` bound that. Never reverts `Blocked()`: all swap-time
/// failures fail silently so user swaps always execute.
contract DaoTreasuryHook is IIndexHook, IIndexHookCalls {
    enum Mode {
        BURN_OR_RETIRE,
        STAKE_REWARDS,
        ACCUMULATE
    }

    struct ConfigParams {
        address manager;
        address daoToken;
        address recipient;
        Mode mode;
        uint16 absorptionBps;
        uint16 maxPremiumBps;
        uint16 rewardSplitBps;
        uint32 twapWindow;
    }

    struct PoolConfig {
        address manager;
        Mode mode;
        bool paused;
        uint16 absorptionBps;
        uint16 maxPremiumBps;
        uint16 rewardSplitBps;
        uint32 twapWindow;
        address daoToken;
        uint8 daoIndex;
        uint8 tokenCount;
        uint64 daoWeight;
        address recipient;
        uint64 daoScale;
        address pendingManager;
        uint64 swapFee;
        uint64 lastCheckpointTs;
        uint64 initializedAt;
    }

    struct TokenInfo {
        uint8 index;
        bool active;
        uint64 weight;
        uint64 scale;
        uint64 dayWindow;
        uint128 held;
        uint128 spentToday;
        uint128 maxPerSwap;
        uint128 maxPerDay;
        uint256 ewmaPriceWad;
        /// Buyback ceiling: drops to pre-block spot at once, climbs back only at the EWMA's
        /// pace, so a pump (same block or the block before) cannot raise it.
        uint256 capSpotWad;
    }

    struct StakeState {
        uint128 stakedShares;
        uint64 unlockTime;
        uint16 minHarvestBps;
        bool autoHarvest;
        uint256 lastGrowthIndex;
    }

    struct RewardState {
        uint128 totalStaked;
        uint64 rewardDuration;
        uint64 periodFinish;
        uint64 lastUpdateTime;
        uint256 rewardRateScaled;
        uint256 rewardPerShareStored;
        uint256 queuedRewards;
    }

    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant BPS = 10_000;
    /// Sentinel `unlockTime` indicating permanently locked POL shares (irreversible).
    uint64 public constant PERMANENT_LOCK = type(uint64).max;
    /// Default linear streaming window for LP staking rewards (defeats JIT staking).
    uint64 internal constant DEFAULT_REWARD_DURATION = 3 days;
    uint64 internal constant MIN_REWARD_DURATION = 1 hours;
    uint64 internal constant MAX_REWARD_DURATION = 30 days;
    /// Never spend more than 25% of a pool token's balance in one buyback (inside IndexPool's 30%).
    uint256 internal constant MAX_SWAP_SHARE_BPS = 2500;
    /// Matches IndexPool.MIN_TRADE (18-decimal).
    uint256 internal constant MIN_TRADE = 1e6;
    uint256 internal constant MIN_TWAP_WINDOW = 5 minutes;
    uint256 internal constant MAX_TWAP_WINDOW = 7 days;
    /// Maximum upward EWMA jump per update (5%): defeats 1-block pump after a quiet period.
    uint256 public constant MAX_UP_STEP_BPS = 500;
    /// Minimum growthIndex increase (0.01%) required for permissionless LP-fee harvesting.
    uint256 internal constant MIN_HARVEST_BPS = 1;
    /// Minimum remaining gas inside `afterSwap` required to attempt an automatic LP-fee harvest.
    uint256 internal constant AUTO_HARVEST_MIN_GAS = 350_000;

    IIndexPoolFactory public immutable factory;

    mapping(address pool => PoolConfig) internal configs;
    mapping(address pool => address[8]) internal poolTokens;
    mapping(address pool => mapping(address token => TokenInfo)) internal tokenInfos;
    mapping(address pool => StakeState) internal stakes;
    mapping(address pool => RewardState) internal rewardStates;
    mapping(address pool => mapping(address user => uint256)) internal lpStaked;
    mapping(address pool => mapping(address user => uint256)) internal userRewardPerSharePaid;
    mapping(address pool => mapping(address user => uint256)) internal userRewards;

    // Transient intra-swap snapshot written by `beforeSwap`, consumed by `afterSwap`.
    bool internal transient _locked;
    address internal transient activePool;
    address internal transient activeOut;
    uint256 internal transient preBalanceDao;
    uint256 internal transient preBalanceOut;

    error ZeroAddress();
    error Reentrancy();
    error UnknownPool();
    error WrongHook();
    error AlreadyConfigured();
    error NotConfigured();
    error NotCreator();
    error NotManager();
    error NotNominee();
    error NotStarted();
    error UnknownToken();
    error InvalidConfig();
    error InvalidRecipient();
    error ZeroAmount();
    error InsufficientBalance();
    error TransferMismatch();
    error SharesLocked();

    event PoolConfigured(
        address indexed pool,
        address indexed manager,
        address indexed daoToken,
        Mode mode,
        address recipient
    );
    event ConfigUpdated(
        address indexed pool,
        Mode mode,
        address recipient,
        uint16 absorptionBps,
        uint16 maxPremiumBps,
        uint16 rewardSplitBps,
        uint32 twapWindow
    );
    event PausedSet(address indexed pool, bool paused);
    event ManagerNominated(address indexed pool, address indexed nominee);
    event ManagerChanged(
        address indexed pool, address indexed previous, address indexed current
    );
    event TokenBudgetSet(
        address indexed pool, address indexed token, uint128 maxPerSwap, uint128 maxPerDay
    );
    event Funded(
        address indexed pool, address indexed token, address indexed sender, uint256 amount
    );
    event Withdrawn(
        address indexed pool, address indexed token, address indexed to, uint256 amount
    );
    event DonatedFromBuffer(address indexed pool, address indexed token, uint256 amount);
    event AnchorsSeeded(address indexed pool, uint64 timestamp);
    event DipAbsorbed(
        address indexed pool,
        address indexed payToken,
        uint256 spent,
        uint256 daoBought,
        uint256 rewardedToLps
    );
    event SharesStaked(
        address indexed pool, address indexed sender, uint256 shares, uint256 totalStaked
    );
    event SharesUnstaked(
        address indexed pool, address indexed to, uint256 shares, uint256 totalStaked
    );
    event SharesLockedUntil(address indexed pool, uint64 unlockTime);
    event AutoHarvestSet(address indexed pool, bool enabled, uint16 minHarvestBps);
    event LpFeesHarvested(address indexed pool, uint256 sharesBurned, uint256 daoOut);
    event LpStaked(address indexed pool, address indexed user, uint256 shares);
    event LpUnstaked(
        address indexed pool, address indexed user, address indexed to, uint256 shares
    );
    event RewardsNotified(address indexed pool, uint256 amount, uint256 periodFinish);
    event RewardsClaimed(
        address indexed pool, address indexed user, address indexed to, uint256 amount
    );
    event RewardDurationSet(address indexed pool, uint64 duration);

    constructor(IIndexPoolFactory factory_) {
        if (address(factory_) == address(0)) revert ZeroAddress();
        factory = factory_;
    }

    modifier nonReentrant() {
        _lock();
        _;
        _unlock();
    }

    function _lock() internal {
        if (_locked) revert Reentrancy();
        _locked = true;
    }

    function _unlock() internal {
        _locked = false;
    }

    // -------------------------------------------------------------------------
    // Configuration & Governance
    // -------------------------------------------------------------------------

    /// @notice Configures a pool's DAO treasury parameters. Callable once by the pool's creator.
    function configurePool(address pool, ConfigParams calldata params) external nonReentrant {
        if (!factory.isPool(pool)) revert UnknownPool();
        IIndexPool target = IIndexPool(pool);
        if (target.hook() != address(this)) revert WrongHook();
        if (target.creator() != msg.sender) revert NotCreator();
        if (configs[pool].daoToken != address(0)) revert AlreadyConfigured();
        if (params.manager == address(0)) revert ZeroAddress();
        _validatePolicy(
            params.mode,
            params.recipient,
            params.absorptionBps,
            params.maxPremiumBps,
            params.rewardSplitBps,
            params.twapWindow
        );

        PoolConfig storage cfg = configs[pool];
        cfg.manager = params.manager;
        cfg.mode = params.mode;
        cfg.absorptionBps = params.absorptionBps;
        cfg.maxPremiumBps = params.maxPremiumBps;
        cfg.rewardSplitBps = params.rewardSplitBps;
        cfg.twapWindow = params.twapWindow;
        cfg.daoToken = params.daoToken;
        cfg.recipient = params.recipient;
        cfg.swapFee = uint64(target.swapFee());
        rewardStates[pool].rewardDuration = DEFAULT_REWARD_DURATION;

        _initTokens(pool, cfg, target, params.daoToken);

        emit PoolConfigured(
            pool, params.manager, params.daoToken, params.mode, params.recipient
        );

        if (target.started()) _seedAnchors(pool);
    }

    function _initTokens(
        address pool,
        PoolConfig storage cfg,
        IIndexPool target,
        address daoToken
    ) internal {
        address[] memory list = target.tokens();
        uint256[] memory weightList = target.weights();
        uint256 count = list.length;
        cfg.tokenCount = uint8(count);
        bool foundDao;
        for (uint256 i; i < count; i++) {
            address tok = list[i];
            poolTokens[pool][i] = tok;
            uint64 scale = uint64(10 ** (18 - IERC20Decimals(tok).decimals()));
            uint64 weight = uint64(weightList[i]);
            if (tok == daoToken) {
                foundDao = true;
                cfg.daoIndex = uint8(i);
                cfg.daoWeight = weight;
                cfg.daoScale = scale;
            } else {
                TokenInfo storage info = tokenInfos[pool][tok];
                info.index = uint8(i);
                info.active = true;
                info.weight = weight;
                info.scale = scale;
            }
        }
        if (!foundDao) revert UnknownToken();
    }

    /// @notice Updates buyback policy parameters for a configured pool. Manager only.
    function updateConfig(
        address pool,
        Mode mode,
        address recipient,
        uint16 absorptionBps,
        uint16 maxPremiumBps,
        uint16 rewardSplitBps,
        uint32 twapWindow
    ) external nonReentrant {
        PoolConfig storage cfg = _onlyManager(pool);
        _validatePolicy(
            mode, recipient, absorptionBps, maxPremiumBps, rewardSplitBps, twapWindow
        );
        cfg.mode = mode;
        cfg.recipient = recipient;
        cfg.absorptionBps = absorptionBps;
        cfg.maxPremiumBps = maxPremiumBps;
        cfg.rewardSplitBps = rewardSplitBps;
        cfg.twapWindow = twapWindow;
        emit ConfigUpdated(
            pool, mode, recipient, absorptionBps, maxPremiumBps, rewardSplitBps, twapWindow
        );
    }

    /// @notice Sets per-swap and rolling-24h spend budgets for a non-DAO revenue token.
    function setTokenBudget(address pool, address token, uint128 maxPerSwap, uint128 maxPerDay)
        external
        nonReentrant
    {
        _onlyManager(pool);
        TokenInfo storage info = tokenInfos[pool][token];
        if (!info.active) revert UnknownToken();
        if (maxPerSwap > maxPerDay) revert InvalidConfig();
        info.maxPerSwap = maxPerSwap;
        info.maxPerDay = maxPerDay;
        emit TokenBudgetSet(pool, token, maxPerSwap, maxPerDay);
    }

    function setPaused(address pool, bool paused) external nonReentrant {
        PoolConfig storage cfg = _onlyManager(pool);
        cfg.paused = paused;
        emit PausedSet(pool, paused);
    }

    function nominateManager(address pool, address nominee) external nonReentrant {
        PoolConfig storage cfg = _onlyManager(pool);
        if (nominee == address(0)) revert ZeroAddress();
        cfg.pendingManager = nominee;
        emit ManagerNominated(pool, nominee);
    }

    function acceptManager(address pool) external nonReentrant {
        PoolConfig storage cfg = configs[pool];
        if (cfg.daoToken == address(0)) revert NotConfigured();
        if (msg.sender != cfg.pendingManager) revert NotNominee();
        address previous = cfg.manager;
        cfg.manager = msg.sender;
        cfg.pendingManager = address(0);
        emit ManagerChanged(pool, previous, msg.sender);
    }

    // -------------------------------------------------------------------------
    // Revenue Buffer Management & Anchor Seeding
    // -------------------------------------------------------------------------

    /// @notice Permissionlessly deposits `amount` of revenue `token` into `pool`'s buffer.
    function fund(address pool, address token, uint256 amount) external nonReentrant {
        if (configs[pool].daoToken == address(0)) revert NotConfigured();
        TokenInfo storage info = tokenInfos[pool][token];
        if (!info.active) revert UnknownToken();
        if (amount == 0) revert ZeroAmount();
        if (amount > type(uint128).max - info.held) revert InvalidConfig();

        _pullExact(token, msg.sender, amount);
        info.held += uint128(amount);
        emit Funded(pool, token, msg.sender, amount);
    }

    /// @notice Withdraws unspent revenue `token` from `pool`'s buffer. Manager only.
    function withdraw(address pool, address token, address to, uint256 amount)
        external
        nonReentrant
    {
        _onlyManager(pool);
        _checkRecipient(to);
        if (amount == 0) revert ZeroAmount();
        TokenInfo storage info = tokenInfos[pool][token];
        if (!info.active) revert UnknownToken();
        if (amount > info.held) revert InsufficientBalance();
        info.held -= uint128(amount);
        _transfer(token, to, amount);
        emit Withdrawn(pool, token, to, amount);
    }

    /// @notice Explicitly donates `amount` of held revenue `token` into `pool`'s 3-day LP stream.
    /// Manual manager-only escape hatch (`IndexPool.donate()` charges its protocol donation cut).
    function donateFromBuffer(address pool, address token, uint256 amount)
        external
        nonReentrant
    {
        _onlyManager(pool);
        if (amount == 0) revert ZeroAmount();
        TokenInfo storage info = tokenInfos[pool][token];
        if (!info.active) revert UnknownToken();
        if (amount > info.held) revert InsufficientBalance();
        info.held -= uint128(amount);
        _approve(token, pool, amount);
        IIndexPool(pool).donate(token, amount);
        _approve(token, pool, 0);
        emit DonatedFromBuffer(pool, token, amount);
    }

    /// @notice Permissionlessly seeds uninitialized EWMA anchors once `pool` has started.
    function seedAnchors(address pool) external nonReentrant {
        if (configs[pool].daoToken == address(0)) revert NotConfigured();
        if (!IIndexPool(pool).started()) revert NotStarted();
        _seedAnchors(pool);
    }

    // -------------------------------------------------------------------------
    // Zero-Fee LP Staking Rewards (`daoToken` Linear Stream)
    // -------------------------------------------------------------------------

    /// @notice Stakes external LP `IDX` shares for `pool` to earn streamed `daoToken` rewards
    /// (zero fee, separate from DAO POL so `harvestLpFees` never touches external LP shares).
    function stakeLp(address pool, uint256 shares) external nonReentrant {
        if (configs[pool].daoToken == address(0)) revert NotConfigured();
        if (!IIndexPool(pool).started()) revert NotStarted();
        if (shares == 0) revert ZeroAmount();

        RewardState storage st = rewardStates[pool];
        if (shares > type(uint128).max - st.totalStaked) revert InvalidConfig();

        _updateReward(pool, msg.sender);
        _pullExact(pool, msg.sender, shares);

        bool wasEmpty = st.totalStaked == 0;
        st.totalStaked += uint128(shares);
        lpStaked[pool][msg.sender] += shares;
        if (wasEmpty && st.queuedRewards != 0) {
            _startStream(pool, st, st.queuedRewards, 0, st.rewardDuration);
        }

        emit LpStaked(pool, msg.sender, shares);
    }

    /// @notice Unstakes `shares` of LP `IDX` tokens to `to` while preserving accrued rewards.
    /// If the last staker leaves mid-stream, unstreamed rewards pause in `queuedRewards`.
    function unstakeLp(address pool, uint256 shares, address to) external nonReentrant {
        if (configs[pool].daoToken == address(0)) revert NotConfigured();
        _checkRecipient(to);
        if (shares == 0) revert ZeroAmount();
        _unstakeLp(pool, msg.sender, shares, to);
    }

    /// @notice Claims all accrued `daoToken` staking rewards for `msg.sender` to `to`.
    function claimRewards(address pool, address to)
        external
        nonReentrant
        returns (uint256 reward)
    {
        address daoTok = configs[pool].daoToken;
        if (daoTok == address(0)) revert NotConfigured();
        _checkRecipient(to);

        _updateReward(pool, msg.sender);
        reward = userRewards[pool][msg.sender];
        if (reward == 0) revert ZeroAmount();
        userRewards[pool][msg.sender] = 0;

        _transfer(daoTok, to, reward);
        emit RewardsClaimed(pool, msg.sender, to, reward);
    }

    /// @notice Unstakes 100% of `msg.sender`'s LP shares and claims all pending `daoToken` rewards.
    function exitLp(address pool, address to)
        external
        nonReentrant
        returns (uint256 shares, uint256 reward)
    {
        address daoTok = configs[pool].daoToken;
        if (daoTok == address(0)) revert NotConfigured();
        _checkRecipient(to);

        shares = lpStaked[pool][msg.sender];
        if (shares == 0) revert InsufficientBalance();
        _unstakeLp(pool, msg.sender, shares, to);

        reward = userRewards[pool][msg.sender];
        if (reward != 0) {
            userRewards[pool][msg.sender] = 0;
            _transfer(daoTok, to, reward);
            emit RewardsClaimed(pool, msg.sender, to, reward);
        }
    }

    /// @notice Permissionlessly funds `pool`'s LP staking reward stream with `amount` of `daoToken`
    /// (zero fee). Streams linearly over `rewardDuration` (or queues if no LPs are staked yet).
    function fundRewards(address pool, uint256 amount) external nonReentrant {
        address daoTok = configs[pool].daoToken;
        if (daoTok == address(0)) revert NotConfigured();
        if (amount == 0) revert ZeroAmount();
        _pullExact(daoTok, msg.sender, amount);
        _notifyReward(pool, amount);
    }

    /// @notice Updates the linear streaming window for subsequent reward notifications. Manager only.
    function setRewardDuration(address pool, uint64 duration) external nonReentrant {
        _onlyManager(pool);
        if (duration < MIN_REWARD_DURATION || duration > MAX_REWARD_DURATION) {
            revert InvalidConfig();
        }
        rewardStates[pool].rewardDuration = duration;
        emit RewardDurationSet(pool, duration);
    }

    // -------------------------------------------------------------------------
    // Optional Self-Funding POL (LP-Fee Harvest)
    // -------------------------------------------------------------------------

    /// @notice Stakes `pool` LP shares (IDX) owned by the DAO so accumulated LP swap fees
    /// (`growthIndex` growth) can be harvested to automatically refill multi-currency buyback
    /// buffers and route the harvested `daoToken` slice to `recipient` (or LP staking rewards in
    /// `Mode.STAKE_REWARDS`) without reducing principal value.
    function stakeShares(address pool, uint256 shares) external nonReentrant {
        PoolConfig memory cfg = _onlyManager(pool);
        if (!IIndexPool(pool).started()) revert NotStarted();
        if (shares == 0) revert ZeroAmount();

        StakeState storage stake = stakes[pool];
        if (stake.stakedShares != 0) _harvestLpFees(pool, cfg, 0, false);
        if (shares > type(uint128).max - stake.stakedShares) revert InvalidConfig();

        _pullExact(pool, msg.sender, shares);

        uint128 nextTotal = stake.stakedShares + uint128(shares);
        stake.stakedShares = nextTotal;
        stake.lastGrowthIndex = IIndexPool(pool).growthIndex();
        emit SharesStaked(pool, msg.sender, shares, nextTotal);
    }

    /// @notice Withdraws staked `pool` LP shares to `to` once unlocked. Never depends on `exit()`
    /// or `growthIndex()`, so unlocked principal POL can never be trapped. Manager only.
    function unstakeShares(address pool, address to, uint256 shares) external nonReentrant {
        _onlyManager(pool);
        _checkRecipient(to);
        if (shares == 0) revert ZeroAmount();

        StakeState storage stake = stakes[pool];
        if (block.timestamp < stake.unlockTime) revert SharesLocked();
        if (shares > stake.stakedShares) revert InsufficientBalance();

        uint128 remaining = stake.stakedShares - uint128(shares);
        stake.stakedShares = remaining;
        if (remaining == 0) stake.lastGrowthIndex = 0;

        _transfer(pool, to, shares);
        emit SharesUnstaked(pool, to, shares, remaining);
    }

    /// @notice Time-locks `pool`'s staked LP shares until `unlockTime` (or `PERMANENT_LOCK`).
    /// Locks can only be extended forward, never shortened. LP fees remain harvestable while locked.
    function lockShares(address pool, uint64 unlockTime) external nonReentrant {
        _onlyManager(pool);
        StakeState storage stake = stakes[pool];
        if (unlockTime <= block.timestamp || unlockTime <= stake.unlockTime) {
            revert InvalidConfig();
        }
        stake.unlockTime = unlockTime;
        emit SharesLockedUntil(pool, unlockTime);
    }

    /// @notice Permanently and irreversibly locks `pool`'s staked LP shares in this hook.
    /// Principal POL can never be unstaked; accrued LP fees continue funding buybacks forever.
    function lockSharesPermanently(address pool) external nonReentrant {
        _onlyManager(pool);
        StakeState storage stake = stakes[pool];
        if (stake.unlockTime == PERMANENT_LOCK) revert InvalidConfig();
        stake.unlockTime = PERMANENT_LOCK;
        emit SharesLockedUntil(pool, PERMANENT_LOCK);
    }

    /// @notice Enables or disables throttled automatic LP-fee harvesting inside `afterSwap`.
    function setAutoHarvest(address pool, bool enabled, uint16 minHarvestBps)
        external
        nonReentrant
    {
        _onlyManager(pool);
        if (enabled) {
            if (minHarvestBps == 0 || minHarvestBps > BPS) revert InvalidConfig();
        } else if (minHarvestBps > BPS) {
            revert InvalidConfig();
        }
        StakeState storage stake = stakes[pool];
        stake.autoHarvest = enabled;
        stake.minHarvestBps = minHarvestBps;
        emit AutoHarvestSet(pool, enabled, minHarvestBps);
    }

    /// @notice Permissionlessly harvests accrued LP swap fees from `pool`'s staked IDX shares,
    /// preserving principal value (`remainingShares * growthIndex >= stakedShares * lastGrowth`).
    /// Non-DAO fee slices refill `pool`'s buyback buffers; the `daoToken` slice streams to LP
    /// stakers in `Mode.STAKE_REWARDS` or goes to `recipient` otherwise.
    function harvestLpFees(address pool) external nonReentrant returns (uint256 sharesBurned) {
        PoolConfig memory cfg = configs[pool];
        if (cfg.daoToken == address(0)) revert NotConfigured();
        return _harvestLpFees(pool, cfg, MIN_HARVEST_BPS, false);
    }

    // -------------------------------------------------------------------------
    // IIndexHook Callbacks
    // -------------------------------------------------------------------------

    /// @inheritdoc IIndexHookCalls
    /// @dev Requires both `beforeSwap` (pre-block EWMA checkpoint + pre-swap snapshot) and
    /// `afterSwap` (LP-fee auto-harvest + dip buyback).
    function indexHookCalls() external pure returns (uint256) {
        return 0;
    }

    /// @inheritdoc IIndexHook
    function beforeSwap(address, address tokenIn, address tokenOut) external {
        activePool = address(0);
        address pool = msg.sender;
        PoolConfig storage cfg = configs[pool];
        address daoTok = cfg.daoToken;
        if (daoTok == address(0)) return;

        bool isSell = tokenIn == daoTok;
        bool needsCheckpoint = block.timestamp > cfg.lastCheckpointTs;
        if (!needsCheckpoint && !isSell) return;

        uint256[] memory bals = IIndexPool(pool).balances();
        uint256 balDao = bals[cfg.daoIndex];
        if (balDao == 0) return;

        // Checkpoint ALL non-DAO token anchors together at most once per block from clean pre-block
        // balances so a same-block cross-currency pump (e.g. USDC->DAO then DAO->WETH) cannot
        // shift ANY token's EWMA anchor in the same block.
        if (needsCheckpoint) _checkpointAll(pool, cfg, bals, balDao);

        if (isSell && !cfg.paused) {
            TokenInfo storage outInfo = tokenInfos[pool][tokenOut];
            if (!outInfo.active) return;
            uint256 balOther = bals[outInfo.index];
            if (balOther == 0) return;
            activePool = pool;
            activeOut = tokenOut;
            preBalanceDao = balDao;
            preBalanceOut = balOther;
        }
    }

    /// @inheritdoc IIndexHook
    function afterSwap(address, address tokenIn, address tokenOut, uint256, uint256)
        external
        nonReentrant
    {
        address pool = msg.sender;
        if (activePool != pool) return;
        activePool = address(0);

        PoolConfig memory cfg = configs[pool];
        if (cfg.paused || tokenIn != cfg.daoToken) return;

        _maybeAutoHarvest(pool, cfg);

        uint256[] memory bals = IIndexPool(pool).balances();
        uint256 balDaoNow = bals[cfg.daoIndex];
        if (balDaoNow == 0) return;

        uint64 today = uint64(block.timestamp / 1 days);
        (address payToken, uint256 avail) = _selectPayToken(pool, cfg, tokenOut, bals, today);
        if (payToken == address(0)) return;

        (uint256 spend, uint256 minDaoOut) =
            _priceBuyback(pool, cfg, payToken, balDaoNow, bals, avail);
        if (spend == 0 || minDaoOut == 0) return;

        _executeBuyback(pool, cfg, payToken, spend, minDaoOut, today);
    }

    function _priceBuyback(
        address pool,
        PoolConfig memory cfg,
        address payToken,
        uint256 balDaoNow,
        uint256[] memory bals,
        uint256 avail
    ) internal view returns (uint256 spend, uint256 minDaoOut) {
        TokenInfo storage payInfo = tokenInfos[pool][payToken];
        uint256 balPayNow = bals[payInfo.index];
        if (balPayNow == 0) return (0, 0);

        uint256 preBalPay = payToken == activeOut ? preBalanceOut : balPayNow;
        uint256 preSpot = _spotPrice(
            preBalanceDao, cfg.daoWeight, cfg.daoScale, preBalPay, payInfo.weight, payInfo.scale
        );
        uint256 spotNow = _spotPrice(
            balDaoNow, cfg.daoWeight, cfg.daoScale, balPayNow, payInfo.weight, payInfo.scale
        );
        uint256 ewmaCap = _mulDiv(payInfo.ewmaPriceWad, cfg.maxPremiumBps, BPS);
        uint256 pCap = preSpot < ewmaCap ? preSpot : ewmaCap;
        // Never buy above the slow-rising ceiling, or a buy-then-sell-in-slices would have the
        // hook re-buy at the attacker's own pumped price.
        if (payInfo.capSpotWad < pCap) pCap = payInfo.capSpotWad;
        if (spotNow >= pCap) return (0, 0);

        spend = _computeSpend(cfg, payInfo, balPayNow, spotNow, pCap, avail);
        if (spend == 0) return (0, 0);
        minDaoOut = _minDaoOut(cfg, payInfo, spend, pCap);
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    function configOf(address pool) external view returns (PoolConfig memory) {
        return configs[pool];
    }

    function tokenInfoOf(address pool, address token) external view returns (TokenInfo memory) {
        return tokenInfos[pool][token];
    }

    function availableBudget(address pool, address token) external view returns (uint256) {
        return _available(tokenInfos[pool][token], uint64(block.timestamp / 1 days));
    }

    function stakeStateOf(address pool) external view returns (StakeState memory) {
        return stakes[pool];
    }

    function rewardStateOf(address pool) external view returns (RewardState memory) {
        return rewardStates[pool];
    }

    function lpStakedOf(address pool, address user) external view returns (uint256) {
        return lpStaked[pool][user];
    }

    /// @notice Total claimable `daoToken` staking rewards currently earned by `user` on `pool`.
    function earnedRewards(address pool, address user) external view returns (uint256) {
        uint256 rps = _rewardPerShare(rewardStates[pool]);
        return userRewards[pool][user]
            + _mulDiv(lpStaked[pool][user], rps - userRewardPerSharePaid[pool][user], RAY);
    }

    /// @notice Number of staked IDX shares currently harvestable via `harvestLpFees(pool)`.
    function harvestableShares(address pool) external view returns (uint256) {
        StakeState storage stake = stakes[pool];
        uint256 staked = stake.stakedShares;
        uint256 lastGrowth = stake.lastGrowthIndex;
        if (staked == 0 || lastGrowth == 0) return 0;
        uint256 nowGrowth = IIndexPool(pool).growthIndex();
        if (nowGrowth < _mulDivUp(lastGrowth, BPS + MIN_HARVEST_BPS, BPS)) return 0;
        uint256 keep = _mulDivUp(staked, lastGrowth, nowGrowth);
        return keep < staked ? staked - keep : 0;
    }

    // -------------------------------------------------------------------------
    // Internal Logic
    // -------------------------------------------------------------------------

    function _seedAnchors(address pool) internal {
        PoolConfig storage cfg = configs[pool];
        if (cfg.initializedAt != 0) return;
        uint256[] memory bals = IIndexPool(pool).balances();
        uint256 balDao = bals[cfg.daoIndex];
        if (balDao == 0) return;
        _checkpointAll(pool, cfg, bals, balDao);
        emit AnchorsSeeded(pool, uint64(block.timestamp));
    }

    function _checkpointAll(
        address pool,
        PoolConfig storage cfg,
        uint256[] memory bals,
        uint256 balDao
    ) internal {
        uint64 nowTs = uint64(block.timestamp);
        uint64 lastTs = cfg.lastCheckpointTs;
        uint256 window = cfg.twapWindow;
        uint256 weight;
        if (lastTs != 0) {
            uint256 elapsed = uint256(nowTs - lastTs);
            weight = elapsed < window ? elapsed : window;
        } else {
            cfg.initializedAt = nowTs;
        }
        cfg.lastCheckpointTs = nowTs;

        uint256 count = cfg.tokenCount;
        address daoTok = cfg.daoToken;
        for (uint256 i; i < count; i++) {
            address tok = poolTokens[pool][i];
            if (tok == daoTok) continue;
            uint256 balTok = bals[i];
            if (balTok == 0) continue;
            _checkpointToken(tokenInfos[pool][tok], cfg, balDao, balTok, window, weight);
        }
    }

    function _checkpointToken(
        TokenInfo storage info,
        PoolConfig storage cfg,
        uint256 balDao,
        uint256 balTok,
        uint256 window,
        uint256 weight
    ) internal {
        uint256 spot = _spotPrice(
            balDao, cfg.daoWeight, cfg.daoScale, balTok, info.weight, info.scale
        );
        uint256 cap = info.capSpotWad;
        if (cap != 0 && spot > cap) {
            // Same bounded observation and time-weighted step as the EWMA below.
            uint256 capMax = _mulDiv(cap, BPS + MAX_UP_STEP_BPS, BPS);
            info.capSpotWad =
                cap + _mulDiv((spot < capMax ? spot : capMax) - cap, weight, window);
        } else {
            info.capSpotWad = spot;
        }
        uint256 prev = info.ewmaPriceWad;
        if (prev == 0) {
            info.ewmaPriceWad = spot;
            return;
        }
        // Asymmetric upward clamp, applied to the observed price before it is time-weighted: the
        // EWMA can rise by at most MAX_UP_STEP_BPS per full window, so a pump of any size moves
        // it by only its share of one block. Crashes lower the EWMA smoothly without delay.
        uint256 maxUp = _mulDiv(prev, BPS + MAX_UP_STEP_BPS, BPS);
        info.ewmaPriceWad = _mulDiv(prev, window - weight, window)
            + _mulDiv(spot < maxUp ? spot : maxUp, weight, window);
    }

    /// @dev Prefers `tokenOut` (directly restoring the pair just sold); otherwise selects the
    /// eligible non-DAO revenue token with the largest spendable budget relative to pool balance.
    function _selectPayToken(
        address pool,
        PoolConfig memory cfg,
        address tokenOut,
        uint256[] memory bals,
        uint64 today
    ) internal view returns (address chosen, uint256 avail) {
        if (
            cfg.initializedAt == 0
                || block.timestamp < uint256(cfg.initializedAt) + cfg.twapWindow
        ) {
            return (address(0), 0);
        }

        TokenInfo storage direct = tokenInfos[pool][tokenOut];
        if (direct.active && direct.ewmaPriceWad != 0) {
            uint256 directAvail = _available(direct, today);
            if (directAvail != 0) return (tokenOut, directAvail);
        }

        uint256 bestScore;
        for (uint256 i; i < cfg.tokenCount; i++) {
            address tok = poolTokens[pool][i];
            if (tok == cfg.daoToken || tok == tokenOut) continue;
            TokenInfo storage info = tokenInfos[pool][tok];
            if (!info.active || info.ewmaPriceWad == 0) continue;
            uint256 tokAvail = _available(info, today);
            if (tokAvail == 0) continue;
            uint256 balTok = bals[i];
            if (balTok == 0) continue;
            // Dimensionless score: spendable share of this token's pool balance.
            uint256 score = _mulDiv(tokAvail, WAD, balTok);
            if (score > bestScore) {
                bestScore = score;
                chosen = tok;
                avail = tokAvail;
            }
        }
    }

    function _available(TokenInfo storage info, uint64 today) internal view returns (uint256) {
        uint256 held = info.held;
        if (held == 0) return 0;
        uint256 capSwap = info.maxPerSwap;
        uint256 capDay = info.maxPerDay;
        if (capSwap == 0 || capDay == 0) return 0;

        uint256 spent = info.dayWindow == today ? info.spentToday : 0;
        if (spent >= capDay) return 0;
        uint256 remDay = capDay - spent;

        uint256 avail = held < capSwap ? held : capSwap;
        if (remDay < avail) avail = remDay;
        return avail;
    }

    /// @dev Solves for conservative `payToken` spend moving spot price up by `absorptionBps` of the
    /// gap toward `pCap`, guaranteed never to overshoot `pCap` or 25% of pool balance.
    /// Uses the Bernoulli-derived lower bound `e*x / (1 + (1-e)*x) <= (1+x)^e - 1` for all
    /// `x > 0, 0 < e < 1`, avoiding `powWad` tables while guaranteeing post-swap spot <= `pCap`.
    function _computeSpend(
        PoolConfig memory cfg,
        TokenInfo storage payInfo,
        uint256 balPayNow,
        uint256 spotNow,
        uint256 pCap,
        uint256 avail
    ) internal view returns (uint256 spend) {
        if (pCap <= spotNow) return 0;
        uint256 xWad = _mulDiv(pCap - spotNow, WAD, spotNow);
        if (xWad > 3 * WAD) xWad = 3 * WAD;

        uint256 wSum = uint256(cfg.daoWeight) + uint256(payInfo.weight);
        uint256 eWad = _mulDiv(cfg.daoWeight, WAD, wSum);
        uint256 denom = WAD + _mulDiv(WAD - eWad, xWad, WAD);
        uint256 fracWad = _mulDiv(eWad, xWad, denom);

        uint256 maxNet = _mulDiv(balPayNow, fracWad, WAD);
        spend = _mulDiv(maxNet, cfg.absorptionBps, BPS);

        uint256 poolCap = _mulDiv(balPayNow, MAX_SWAP_SHARE_BPS, BPS);
        if (spend > poolCap) spend = poolCap;
        if (spend > avail) spend = avail;
        if (spend * payInfo.scale < MIN_TRADE) return 0;
    }

    /// @dev Minimum `daoToken` output enforcing average execution price <= `pCap` after `swapFee`.
    function _minDaoOut(
        PoolConfig memory cfg,
        TokenInfo storage payInfo,
        uint256 spend,
        uint256 pCap
    ) internal view returns (uint256) {
        uint256 netWad = _mulDiv(spend, WAD - cfg.swapFee, WAD) * payInfo.scale;
        return _mulDiv(netWad, WAD, pCap) / cfg.daoScale;
    }

    function _executeBuyback(
        address pool,
        PoolConfig memory cfg,
        address payToken,
        uint256 spend,
        uint256 minDaoOut,
        uint64 today
    ) internal {
        TokenInfo storage payInfo = tokenInfos[pool][payToken];
        bool needsSelf = cfg.mode == Mode.STAKE_REWARDS || cfg.rewardSplitBps != 0;
        address swapTo = needsSelf ? address(this) : cfg.recipient;

        _approve(payToken, pool, spend);
        try IIndexPool(pool)
            .swap(
                payToken, cfg.daoToken, spend, true, minDaoOut, swapTo, block.timestamp
            ) returns (
            uint256, uint256 daoBought
        ) {
            payInfo.held -= uint128(spend);
            if (payInfo.dayWindow == today) {
                payInfo.spentToday += uint128(spend);
            } else {
                payInfo.dayWindow = today;
                payInfo.spentToday = uint128(spend);
            }

            uint256 rewarded = _routeBoughtDao(pool, cfg, daoBought, needsSelf);
            emit DipAbsorbed(pool, payToken, spend, daoBought, rewarded);
        } catch {
            _approve(payToken, pool, 0);
        }
    }

    function _routeBoughtDao(
        address pool,
        PoolConfig memory cfg,
        uint256 daoBought,
        bool needsSelf
    ) internal returns (uint256 rewarded) {
        if (!needsSelf || daoBought == 0) return 0;

        rewarded = cfg.mode == Mode.STAKE_REWARDS
            ? daoBought
            : _mulDiv(daoBought, cfg.rewardSplitBps, BPS);
        if (rewarded != 0) _notifyReward(pool, rewarded);

        uint256 remaining = daoBought - rewarded;
        if (remaining != 0) {
            _transfer(cfg.daoToken, cfg.recipient, remaining);
        }
    }

    function _unstakeLp(address pool, address user, uint256 shares, address to) internal {
        uint256 bal = lpStaked[pool][user];
        if (shares > bal) revert InsufficientBalance();

        _updateReward(pool, user);

        RewardState storage st = rewardStates[pool];
        lpStaked[pool][user] = bal - shares;
        uint128 nextTotal = st.totalStaked - uint128(shares);
        st.totalStaked = nextTotal;
        if (nextTotal == 0) _pauseStreamIntoQueue(st);

        _transfer(pool, to, shares);
        emit LpUnstaked(pool, user, to, shares);
    }

    function _updateReward(address pool, address account) internal {
        RewardState storage st = rewardStates[pool];
        uint256 rps = _rewardPerShare(st);
        st.rewardPerShareStored = rps;
        st.lastUpdateTime = _lastTimeRewardApplicable(st);
        if (account != address(0)) {
            uint256 delta = rps - userRewardPerSharePaid[pool][account];
            userRewards[pool][account] += _mulDiv(lpStaked[pool][account], delta, RAY);
            userRewardPerSharePaid[pool][account] = rps;
        }
    }

    function _notifyReward(address pool, uint256 amount) internal {
        _updateReward(pool, address(0));
        RewardState storage st = rewardStates[pool];
        uint256 leftover;
        if (block.timestamp < st.periodFinish) {
            leftover =
                _mulDiv(uint256(st.periodFinish - block.timestamp), st.rewardRateScaled, RAY);
        }
        uint256 total = amount + leftover + st.queuedRewards;
        if (st.totalStaked == 0) {
            st.queuedRewards = total;
            st.rewardRateScaled = 0;
            st.periodFinish = 0;
            st.lastUpdateTime = uint64(block.timestamp);
            emit RewardsNotified(pool, amount, 0);
            return;
        }
        // What is still streaming keeps the time it had left and only the new amount gets a
        // full period (the weighted average of the two), so dust cannot stretch the stream.
        uint256 dur = st.rewardDuration;
        if (leftover != 0) {
            dur = (leftover * (st.periodFinish - block.timestamp) + (total - leftover) * dur)
                / total;
        }
        _startStream(pool, st, total, amount, dur);
    }

    function _startStream(
        address pool,
        RewardState storage st,
        uint256 total,
        uint256 notified,
        uint256 dur
    ) internal {
        st.queuedRewards = 0;
        st.rewardRateScaled = _mulDiv(total, RAY, dur);
        st.lastUpdateTime = uint64(block.timestamp);
        uint64 finish = uint64(block.timestamp) + uint64(dur);
        st.periodFinish = finish;
        emit RewardsNotified(pool, notified, finish);
    }

    function _pauseStreamIntoQueue(RewardState storage st) internal {
        if (block.timestamp < st.periodFinish) {
            uint256 leftover =
                _mulDiv(uint256(st.periodFinish - block.timestamp), st.rewardRateScaled, RAY);
            st.queuedRewards += leftover;
        }
        st.rewardRateScaled = 0;
        st.periodFinish = 0;
        st.lastUpdateTime = uint64(block.timestamp);
    }

    function _lastTimeRewardApplicable(RewardState storage st) internal view returns (uint64) {
        uint64 finish = st.periodFinish;
        return uint64(block.timestamp) < finish ? uint64(block.timestamp) : finish;
    }

    function _rewardPerShare(RewardState storage st) internal view returns (uint256) {
        uint256 total = st.totalStaked;
        if (total == 0) return st.rewardPerShareStored;
        uint64 lastApp = _lastTimeRewardApplicable(st);
        if (lastApp <= st.lastUpdateTime) return st.rewardPerShareStored;
        uint256 dt = uint256(lastApp - st.lastUpdateTime);
        return st.rewardPerShareStored + _mulDiv(dt, st.rewardRateScaled, total);
    }

    function _maybeAutoHarvest(address pool, PoolConfig memory cfg) internal {
        StakeState storage stake = stakes[pool];
        if (!stake.autoHarvest || stake.stakedShares == 0) return;
        if (gasleft() < AUTO_HARVEST_MIN_GAS) return;
        _harvestLpFees(pool, cfg, stake.minHarvestBps, true);
    }

    function _harvestLpFees(address pool, PoolConfig memory cfg, uint256 minBps, bool isAuto)
        internal
        returns (uint256 sharesBurned)
    {
        StakeState storage stake = stakes[pool];
        uint256 staked = stake.stakedShares;
        uint256 lastGrowth = stake.lastGrowthIndex;
        if (staked == 0 || lastGrowth == 0) return 0;

        uint256 nowGrowth = IIndexPool(pool).growthIndex();
        if (nowGrowth <= lastGrowth) return 0;
        if (minBps != 0 && nowGrowth < _mulDivUp(lastGrowth, BPS + minBps, BPS)) return 0;

        uint256 keep = _mulDivUp(staked, lastGrowth, nowGrowth);
        if (keep >= staked) return 0;
        sharesBurned = staked - keep;

        uint256 count = cfg.tokenCount;
        uint256[] memory beforeBals = new uint256[](count);
        for (uint256 i; i < count; i++) {
            beforeBals[i] = _balanceOf(poolTokens[pool][i]);
        }

        uint256[] memory zeros = new uint256[](count);
        address[] memory emptyDefer = new address[](0);
        if (isAuto) {
            try IIndexPool(pool).exit(sharesBurned, zeros, emptyDefer, block.timestamp) { }
            catch {
                return 0;
            }
        } else {
            IIndexPool(pool).exit(sharesBurned, zeros, emptyDefer, block.timestamp);
        }

        stake.stakedShares = uint128(keep);
        stake.lastGrowthIndex = nowGrowth;

        uint256 daoRetired = _creditHarvested(pool, cfg, beforeBals);
        emit LpFeesHarvested(pool, sharesBurned, daoRetired);
    }

    function _creditHarvested(address pool, PoolConfig memory cfg, uint256[] memory beforeBals)
        internal
        returns (uint256 daoRetired)
    {
        uint256 count = cfg.tokenCount;
        address daoTok = cfg.daoToken;
        for (uint256 i; i < count; i++) {
            address tok = poolTokens[pool][i];
            uint256 got = _balanceOf(tok) - beforeBals[i];
            if (got == 0) continue;
            if (tok == daoTok) {
                daoRetired = got;
                if (cfg.mode == Mode.STAKE_REWARDS) {
                    _notifyReward(pool, got);
                } else {
                    _transfer(tok, cfg.recipient, got);
                }
            } else {
                TokenInfo storage info = tokenInfos[pool][tok];
                uint256 room = type(uint128).max - info.held;
                if (got <= room) {
                    info.held += uint128(got);
                } else {
                    info.held = type(uint128).max;
                    address overflowTo =
                        cfg.recipient != address(0) ? cfg.recipient : cfg.manager;
                    _transfer(tok, overflowTo, got - room);
                }
            }
        }
    }

    /// @dev Normalized spot price of 1 whole `daoToken` priced in `other` (18-dec WAD).
    /// Overflow-free for all valid IndexPool balances (<= uint128.max, scale <= 1e18, w ratio <= 99).
    function _spotPrice(
        uint256 balDao,
        uint64 daoWeight,
        uint64 daoScale,
        uint256 balOther,
        uint64 otherWeight,
        uint64 otherScale
    ) internal pure returns (uint256) {
        uint256 balDaoWad = balDao * daoScale;
        uint256 balOtherWad = balOther * otherScale;
        uint256 scaledNum = _mulDiv(balOtherWad, daoWeight, otherWeight);
        return _mulDiv(scaledNum, WAD, balDaoWad);
    }

    function _onlyManager(address pool) internal view returns (PoolConfig storage cfg) {
        cfg = configs[pool];
        if (cfg.daoToken == address(0)) revert NotConfigured();
        if (msg.sender != cfg.manager) revert NotManager();
    }

    function _validatePolicy(
        Mode mode,
        address recipient,
        uint16 absorptionBps,
        uint16 maxPremiumBps,
        uint16 rewardSplitBps,
        uint32 twapWindow
    ) internal view {
        if (mode != Mode.STAKE_REWARDS) _checkRecipient(recipient);
        if (absorptionBps == 0 || absorptionBps > BPS) revert InvalidConfig();
        if (maxPremiumBps == 0 || maxPremiumBps > BPS) revert InvalidConfig();
        if (rewardSplitBps > BPS) revert InvalidConfig();
        if (twapWindow < MIN_TWAP_WINDOW || twapWindow > MAX_TWAP_WINDOW) {
            revert InvalidConfig();
        }
    }

    function _checkRecipient(address to) internal view {
        if (to == address(0) || to == address(this)) revert InvalidRecipient();
    }

    function _pullExact(address token, address from, uint256 amount) internal {
        uint256 before = _balanceOf(token);
        SafeTransferLib.safeTransferFrom(token, from, address(this), amount);
        if (_balanceOf(token) != before + amount) revert TransferMismatch();
    }

    function _transfer(address token, address to, uint256 amount) internal {
        SafeTransferLib.safeTransfer(token, to, amount);
    }

    function _approve(address token, address spender, uint256 amount) internal {
        SafeTransferLib.safeApprove(token, spender, amount);
    }

    function _balanceOf(address token) internal view returns (uint256) {
        return SafeTransferLib.balanceOf(token, address(this));
    }

    function _mulDiv(uint256 x, uint256 y, uint256 d) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(x, y, d);
    }

    function _mulDivUp(uint256 x, uint256 y, uint256 d) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDivUp(x, y, d);
    }
}
