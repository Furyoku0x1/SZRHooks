// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexHook, IIndexHookCalls } from "./interfaces/IIndexHook.sol";
import { IERC20Decimals, IIndexPool, IIndexPoolFactory } from "./interfaces/IIndexPool.sol";

/// @notice Multi-currency DAO treasury & dip-buyback hook for SZR `IndexPool`s.
/// @dev Holds each participating DAO's deposited revenue buffer across any of the pool's non-DAO
/// tokens (strictly isolated per pool). Optionally accepts staked `IndexPool` LP shares (POL) so
/// accrued LP swap fees (`growthIndex` growth) can be harvested—permissionlessly or automatically
/// inside `afterSwap`—to self-fund the multi-currency buyback buffers and retire the `daoToken`
/// fee slice without shrinking principal value. When organic sell pressure pushes `daoToken` down
/// inside `IndexPool`, `afterSwap` automatically buys `daoToken` back using `tokenOut` (or any
/// other held revenue currency of the same pool, exploiting the N-token shared invariant), capped
/// strictly at `min(preSwapPrice, ewmaPrice * maxPremiumBps)` so single-tx sandwiches cannot force
/// inflated buybacks. Never reverts `Blocked()`: all swap-time failures fail silently so user
/// swaps always execute.
contract DaoTreasuryHook is IIndexHook, IIndexHookCalls, ReentrancyGuardTransient {
    using FixedPointMathLib for uint256;

    enum Mode {
        BURN_OR_RETIRE,
        DONATE_TO_POOL,
        ACCUMULATE
    }

    struct ConfigParams {
        address manager;
        address daoToken;
        address recipient;
        Mode mode;
        uint16 absorptionBps;
        uint16 maxPremiumBps;
        uint16 donateSplitBps;
        uint32 twapWindow;
    }

    struct PoolConfig {
        address manager;
        Mode mode;
        bool paused;
        uint16 absorptionBps;
        uint16 maxPremiumBps;
        uint16 donateSplitBps;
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
    }

    struct StakeState {
        uint128 stakedShares;
        uint64 unlockTime;
        uint16 minHarvestBps;
        bool autoHarvest;
        uint256 lastGrowthIndex;
    }

    uint256 public constant WAD = 1e18;
    uint256 public constant BPS = 10_000;
    /// Sentinel `unlockTime` indicating permanently locked POL shares (irreversible).
    uint64 public constant PERMANENT_LOCK = type(uint64).max;
    /// Never spend more than 25% of a pool token's balance in one buyback (inside IndexPool's 30%).
    uint256 public constant MAX_SWAP_SHARE_BPS = 2500;
    /// Matches IndexPool.MIN_TRADE (18-decimal).
    uint256 public constant MIN_TRADE = 1e6;
    uint256 public constant MIN_TWAP_WINDOW = 5 minutes;
    uint256 public constant MAX_TWAP_WINDOW = 7 days;
    /// Maximum upward EWMA jump per update (5%): defeats 1-block pump after a quiet period.
    uint256 public constant MAX_UP_STEP_BPS = 500;
    /// Minimum growthIndex increase (0.01%) required for permissionless LP-fee harvesting.
    uint256 public constant MIN_HARVEST_BPS = 1;
    /// Minimum remaining gas inside `afterSwap` required to attempt an automatic LP-fee harvest.
    uint256 public constant AUTO_HARVEST_MIN_GAS = 350_000;
    /// Conservative 1 bps shave off powWad target so post-buyback price never overshoots pCap.
    uint256 internal constant POW_MARGIN = 1e14;

    IIndexPoolFactory public immutable factory;

    mapping(address pool => PoolConfig) internal configs;
    mapping(address pool => address[8]) internal poolTokens;
    mapping(address pool => mapping(address token => TokenInfo)) internal tokenInfos;
    mapping(address pool => StakeState) internal stakes;
    /// Fallback custody if `IndexPool.donate()` reverts in `DONATE_TO_POOL` mode (e.g. BalanceTooHigh).
    mapping(address pool => uint256) public strandedDao;

    // Transient intra-swap snapshot written by `beforeSwap`, consumed by `afterSwap`.
    address internal transient activePool;
    address internal transient activeOut;
    uint256 internal transient preBalanceDao;
    uint256 internal transient preBalanceOut;

    error ZeroAddress();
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
        uint16 donateSplitBps,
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
        uint256 donated
    );
    event SharesStaked(
        address indexed pool, address indexed sender, uint256 shares, uint256 totalStaked
    );
    event SharesUnstaked(
        address indexed pool, address indexed to, uint256 shares, uint256 totalStaked
    );
    event SharesLockedUntil(address indexed pool, uint64 unlockTime);
    event AutoHarvestSet(address indexed pool, bool enabled, uint16 minHarvestBps);
    event LpFeesHarvested(address indexed pool, uint256 sharesBurned, uint256 daoRetired);

    constructor(IIndexPoolFactory factory_) {
        if (address(factory_) == address(0)) revert ZeroAddress();
        factory = factory_;
    }

    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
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
            params.donateSplitBps,
            params.twapWindow
        );

        PoolConfig storage cfg = configs[pool];
        cfg.manager = params.manager;
        cfg.mode = params.mode;
        cfg.absorptionBps = params.absorptionBps;
        cfg.maxPremiumBps = params.maxPremiumBps;
        cfg.donateSplitBps = params.donateSplitBps;
        cfg.twapWindow = params.twapWindow;
        cfg.daoToken = params.daoToken;
        cfg.recipient = params.recipient;
        cfg.swapFee = uint64(target.swapFee());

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
        uint16 donateSplitBps,
        uint32 twapWindow
    ) external nonReentrant {
        PoolConfig storage cfg = _onlyManager(pool);
        if (
            mode == Mode.DONATE_TO_POOL
                && (stakes[pool].stakedShares != 0 || stakes[pool].autoHarvest)
        ) revert InvalidConfig();
        _validatePolicy(
            mode, recipient, absorptionBps, maxPremiumBps, donateSplitBps, twapWindow
        );
        cfg.mode = mode;
        cfg.recipient = recipient;
        cfg.absorptionBps = absorptionBps;
        cfg.maxPremiumBps = maxPremiumBps;
        cfg.donateSplitBps = donateSplitBps;
        cfg.twapWindow = twapWindow;
        emit ConfigUpdated(
            pool, mode, recipient, absorptionBps, maxPremiumBps, donateSplitBps, twapWindow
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

        uint256 before = SafeTransferLib.balanceOf(token, address(this));
        SafeTransferLib.safeTransferFrom(token, msg.sender, address(this), amount);
        if (SafeTransferLib.balanceOf(token, address(this)) != before + amount) {
            revert TransferMismatch();
        }
        info.held += uint128(amount);
        emit Funded(pool, token, msg.sender, amount);
    }

    /// @notice Withdraws unspent revenue `token` from `pool`'s buffer. Manager only.
    function withdraw(address pool, address token, address to, uint256 amount)
        external
        nonReentrant
    {
        _onlyManager(pool);
        if (to == address(0) || to == address(this)) revert InvalidRecipient();
        if (amount == 0) revert ZeroAmount();
        TokenInfo storage info = tokenInfos[pool][token];
        if (!info.active) revert UnknownToken();
        if (amount > info.held) revert InsufficientBalance();
        info.held -= uint128(amount);
        SafeTransferLib.safeTransfer(token, to, amount);
        emit Withdrawn(pool, token, to, amount);
    }

    /// @notice Withdraws any `daoToken` stranded by a reverted `donate()` call. Manager only.
    function withdrawStrandedDao(address pool, address to, uint256 amount)
        external
        nonReentrant
    {
        PoolConfig storage cfg = _onlyManager(pool);
        if (to == address(0) || to == address(this)) revert InvalidRecipient();
        if (amount == 0) revert ZeroAmount();
        uint256 avail = strandedDao[pool];
        if (amount > avail) revert InsufficientBalance();
        strandedDao[pool] = avail - amount;
        SafeTransferLib.safeTransfer(cfg.daoToken, to, amount);
        emit Withdrawn(pool, cfg.daoToken, to, amount);
    }

    /// @notice Explicitly donates `amount` of held revenue `token` into `pool`'s 3-day LP stream.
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
        SafeTransferLib.safeApprove(token, pool, amount);
        IIndexPool(pool).donate(token, amount);
        SafeTransferLib.safeApprove(token, pool, 0);
        emit DonatedFromBuffer(pool, token, amount);
    }

    /// @notice Permissionlessly seeds uninitialized EWMA anchors once `pool` has started.
    function seedAnchors(address pool) external nonReentrant {
        if (configs[pool].daoToken == address(0)) revert NotConfigured();
        if (!IIndexPool(pool).started()) revert NotStarted();
        _seedAnchors(pool);
    }

    // -------------------------------------------------------------------------
    // Optional Self-Funding POL (LP-Fee Harvest)
    // -------------------------------------------------------------------------

    /// @notice Stakes `pool` LP shares (IDX) owned by the DAO so accumulated LP swap fees
    /// (`growthIndex` growth) can be harvested to automatically refill multi-currency buyback
    /// buffers and retire the harvested `daoToken` slice without reducing principal value.
    /// @dev Manager only. Disallowed in `Mode.DONATE_TO_POOL` to prevent circular 30% cuts.
    function stakeShares(address pool, uint256 shares) external nonReentrant {
        PoolConfig memory cfg = _onlyManager(pool);
        if (cfg.mode == Mode.DONATE_TO_POOL) revert InvalidConfig();
        if (!IIndexPool(pool).started()) revert NotStarted();
        if (shares == 0) revert ZeroAmount();

        StakeState storage stake = stakes[pool];
        if (stake.stakedShares != 0) _harvestLpFees(pool, cfg, 0, false);
        if (shares > type(uint128).max - stake.stakedShares) revert InvalidConfig();

        uint256 before = SafeTransferLib.balanceOf(pool, address(this));
        SafeTransferLib.safeTransferFrom(pool, msg.sender, address(this), shares);
        if (SafeTransferLib.balanceOf(pool, address(this)) != before + shares) {
            revert TransferMismatch();
        }

        uint128 nextTotal = stake.stakedShares + uint128(shares);
        stake.stakedShares = nextTotal;
        stake.lastGrowthIndex = IIndexPool(pool).growthIndex();
        emit SharesStaked(pool, msg.sender, shares, nextTotal);
    }

    /// @notice Withdraws staked `pool` LP shares to `to` once unlocked. Never depends on `exit()`
    /// or `growthIndex()`, so unlocked principal POL can never be trapped. Manager only.
    function unstakeShares(address pool, address to, uint256 shares) external nonReentrant {
        _onlyManager(pool);
        if (to == address(0) || to == address(this)) revert InvalidRecipient();
        if (shares == 0) revert ZeroAmount();

        StakeState storage stake = stakes[pool];
        if (block.timestamp < stake.unlockTime) revert SharesLocked();
        if (shares > stake.stakedShares) revert InsufficientBalance();

        uint128 remaining = stake.stakedShares - uint128(shares);
        stake.stakedShares = remaining;
        if (remaining == 0) stake.lastGrowthIndex = 0;

        SafeTransferLib.safeTransfer(pool, to, shares);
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
        PoolConfig storage cfg = _onlyManager(pool);
        if (enabled) {
            if (cfg.mode == Mode.DONATE_TO_POOL) revert InvalidConfig();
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
    /// Non-DAO fee slices refill `pool`'s buyback buffers; the `daoToken` slice goes to `recipient`.
    function harvestLpFees(address pool) external nonReentrant returns (uint256 sharesBurned) {
        PoolConfig memory cfg = configs[pool];
        if (cfg.daoToken == address(0)) revert NotConfigured();
        if (cfg.mode == Mode.DONATE_TO_POOL) revert InvalidConfig();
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
        uint256 ewmaCap = payInfo.ewmaPriceWad.fullMulDiv(cfg.maxPremiumBps, BPS);
        uint256 pCap = preSpot < ewmaCap ? preSpot : ewmaCap;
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

    /// @notice Number of staked IDX shares currently harvestable via `harvestLpFees(pool)`.
    function harvestableShares(address pool) external view returns (uint256) {
        StakeState storage stake = stakes[pool];
        uint256 staked = stake.stakedShares;
        uint256 lastGrowth = stake.lastGrowthIndex;
        if (staked == 0 || lastGrowth == 0) return 0;
        uint256 nowGrowth = IIndexPool(pool).growthIndex();
        if (nowGrowth < lastGrowth.fullMulDivUp(BPS + MIN_HARVEST_BPS, BPS)) return 0;
        uint256 keep = staked.fullMulDivUp(lastGrowth, nowGrowth);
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
        uint256 prev = info.ewmaPriceWad;
        if (prev == 0) {
            info.ewmaPriceWad = spot;
            return;
        }
        uint256 next =
            prev.fullMulDiv(window - weight, window) + spot.fullMulDiv(weight, window);
        // Asymmetric upward clamp: a single pumped block after a quiet period can raise EWMA by
        // at most MAX_UP_STEP_BPS, while crashes lower EWMA smoothly without delay.
        uint256 maxUp = prev.fullMulDiv(BPS + MAX_UP_STEP_BPS, BPS);
        if (next > maxUp) next = maxUp;
        info.ewmaPriceWad = next;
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
            uint256 score = tokAvail.fullMulDiv(WAD, balTok);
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
    function _computeSpend(
        PoolConfig memory cfg,
        TokenInfo storage payInfo,
        uint256 balPayNow,
        uint256 spotNow,
        uint256 pCap,
        uint256 avail
    ) internal view returns (uint256 spend) {
        uint256 ratio = pCap.fullMulDiv(WAD, spotNow);
        if (ratio <= WAD) return 0;
        if (ratio > 4 * WAD) ratio = 4 * WAD;

        uint256 exp = uint256(cfg.daoWeight)
            .fullMulDiv(WAD, uint256(cfg.daoWeight) + uint256(payInfo.weight));
        uint256 target = uint256(FixedPointMathLib.powWad(int256(ratio), int256(exp)));
        if (target <= WAD + POW_MARGIN) return 0;
        target -= POW_MARGIN;

        uint256 maxNet = balPayNow.fullMulDiv(target - WAD, WAD);
        spend = maxNet.fullMulDiv(cfg.absorptionBps, BPS);

        uint256 poolCap = balPayNow.fullMulDiv(MAX_SWAP_SHARE_BPS, BPS);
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
        uint256 netWad = spend.fullMulDiv(WAD - cfg.swapFee, WAD) * payInfo.scale;
        return netWad.fullMulDiv(WAD, pCap) / cfg.daoScale;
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
        bool needsSelf = cfg.mode == Mode.DONATE_TO_POOL || cfg.donateSplitBps != 0;
        address swapTo = needsSelf ? address(this) : cfg.recipient;

        SafeTransferLib.safeApprove(payToken, pool, spend);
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

            uint256 donated = _routeBoughtDao(pool, cfg, daoBought, needsSelf);
            emit DipAbsorbed(pool, payToken, spend, daoBought, donated);
        } catch {
            SafeTransferLib.safeApprove(payToken, pool, 0);
        }
    }

    function _routeBoughtDao(
        address pool,
        PoolConfig memory cfg,
        uint256 daoBought,
        bool needsSelf
    ) internal returns (uint256 donated) {
        if (!needsSelf || daoBought == 0) return 0;

        uint256 toDonate = cfg.mode == Mode.DONATE_TO_POOL
            ? daoBought
            : daoBought.fullMulDiv(cfg.donateSplitBps, BPS);

        if (toDonate != 0) {
            SafeTransferLib.safeApprove(cfg.daoToken, pool, toDonate);
            try IIndexPool(pool).donate(cfg.daoToken, toDonate) {
                donated = toDonate;
            } catch {
                SafeTransferLib.safeApprove(cfg.daoToken, pool, 0);
            }
        }

        uint256 remaining = daoBought - donated;
        if (remaining != 0) {
            if (cfg.mode == Mode.DONATE_TO_POOL) {
                strandedDao[pool] += remaining;
            } else {
                SafeTransferLib.safeTransfer(cfg.daoToken, cfg.recipient, remaining);
            }
        }
    }

    function _maybeAutoHarvest(address pool, PoolConfig memory cfg) internal {
        StakeState storage stake = stakes[pool];
        if (!stake.autoHarvest || stake.stakedShares == 0) return;
        if (cfg.mode == Mode.DONATE_TO_POOL || gasleft() < AUTO_HARVEST_MIN_GAS) return;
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
        if (minBps != 0 && nowGrowth < lastGrowth.fullMulDivUp(BPS + minBps, BPS)) return 0;

        uint256 keep = staked.fullMulDivUp(lastGrowth, nowGrowth);
        if (keep >= staked) return 0;
        sharesBurned = staked - keep;

        uint256 count = cfg.tokenCount;
        uint256[] memory beforeBals = new uint256[](count);
        for (uint256 i; i < count; i++) {
            beforeBals[i] = SafeTransferLib.balanceOf(poolTokens[pool][i], address(this));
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
            uint256 got = SafeTransferLib.balanceOf(tok, address(this)) - beforeBals[i];
            if (got == 0) continue;
            if (tok == daoTok) {
                daoRetired = got;
                SafeTransferLib.safeTransfer(tok, cfg.recipient, got);
            } else {
                TokenInfo storage info = tokenInfos[pool][tok];
                uint256 room = type(uint128).max - info.held;
                if (got <= room) {
                    info.held += uint128(got);
                } else {
                    info.held = type(uint128).max;
                    SafeTransferLib.safeTransfer(tok, cfg.recipient, got - room);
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
        uint256 scaledNum = balOtherWad.fullMulDiv(daoWeight, otherWeight);
        return scaledNum.fullMulDiv(WAD, balDaoWad);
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
        uint16 donateSplitBps,
        uint32 twapWindow
    ) internal view {
        if (mode != Mode.DONATE_TO_POOL) {
            if (recipient == address(0) || recipient == address(this)) {
                revert InvalidRecipient();
            }
        }
        if (absorptionBps == 0 || absorptionBps > BPS) revert InvalidConfig();
        if (maxPremiumBps == 0 || maxPremiumBps > BPS) revert InvalidConfig();
        if (donateSplitBps > BPS) revert InvalidConfig();
        if (twapWindow < MIN_TWAP_WINDOW || twapWindow > MAX_TWAP_WINDOW) {
            revert InvalidConfig();
        }
    }
}
