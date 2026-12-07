// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { DaoTreasuryHook } from "./DaoTreasuryHook.sol";
import { IV4PostLaunchInitializer } from "./interfaces/IPostLaunchInitializer.sol";
import {
    IPermit2,
    IV4PoolManager,
    IV4PositionManager,
    IV4UnlockCallback,
    IWETH,
    V4ModifyLiquidityParams,
    V4PoolKey
} from "./interfaces/IV4PoolManager.sol";

/// @notice Single-sided fair launch & atomic Uniswap v4 Pool + Hook activator.
/// @dev Sells `saleAllocation` at one fixed price, `quoteTarget / saleAllocation`, with $0
/// upfront quote capital (ERC-20 quotes like WETH/USDC or native ETH `address(0)`). A buyer may
/// `sell` back at that same price (minus the buy fee already paid) until `deadline`. At
/// graduation it atomically:
///   1. Initializes a real Uniswap v4 pool (`poolManager.initialize`) at the exact zero-price-jump
///      `sqrtPriceX96` with ANY Uniswap v4 Hook (`key.hooks`).
///   2. Seeds the v4 LP position: held here time-locked or permanently locked, or, when
///      `lpLocker` is set, minted through the PositionManager as an NFT owned by that locker.
///   3. Optionally activates the Uniswap v4 Hook via `IV4PostLaunchInitializer.onV4LaunchGraduated`.
///   4. Routes launch fees + optional `bufferQuoteBps` and ongoing permissionless `collectFees()`
///      directly into a linked `DaoTreasuryHook` (wrapping native ETH to WETH automatically) or a
///      configured treasury/fee recipient.
///   5. If the launch misses its liquidity target by `deadline`, opens exact 1:1 `refund()` in
///      the original quote asset (ERC-20 or native ETH); the creator takes the escrowed
///      `newToken` back with `reclaim()`.
contract V4FairLaunch is IV4UnlockCallback {
    using FixedPointMathLib for uint256;

    enum LaunchState {
        ACTIVE,
        GRADUATED,
        EXPIRED
    }

    struct V4LaunchParams {
        address newToken;
        /// Quote currency (`address(0)` for native ETH, or any plain ERC-20).
        address quoteToken;
        uint24 v4Fee;
        int24 v4TickSpacing;
        /// Any Uniswap v4 Hook address (`address(0)` for hookless v4 pool).
        address v4Hooks;
        /// Must both be 0: the position is always full range.
        int24 tickLower;
        int24 tickUpper;
        bool callHookInit;
        bytes hookInitData;
        bytes graduationHookData;
        uint64 deadline;
        /// `0` = immediately removable by `lpOwner`, timestamp = time-locked, `PERMANENT_LOCK` = locked forever.
        uint64 lpUnlockTime;
        address lpOwner;
        /// Optional integrator locker. When set, the LP is minted through Uniswap's
        /// `PositionManager` as an NFT owned by this address, which then alone controls the
        /// liquidity and its fees; `lpOwner`, `lpUnlockTime` and `collectFees` do not apply.
        address lpLocker;
        address treasuryRecipient;
        address launchpadRecipient;
        /// Optional `DaoTreasuryHook` + `IndexPool` to pipe launch buffer & ongoing v4 swap fees into.
        address linkedDaoHook;
        address linkedIndexPool;
        uint16 lpQuoteBps;
        uint16 bufferQuoteBps;
        uint16 treasuryQuoteBps;
        uint16 minGraduationBps;
        bool burnUnsold;
        uint32 feeDecayDuration;
        uint16 startFeeBps;
        uint16 baseFeeBps;
        /// Fee on `sell`, taken from the quote paid back and routed like buy fees.
        uint16 sellFeeBps;
        uint16 launchpadFeeBps;
        uint32 walletCapDuration;
        uint128 maxBuyPerWallet;
        uint128 quoteTarget;
        uint128 saleAllocation;
    }

    struct V4LaunchConfig {
        address creator;
        address newToken;
        address quoteToken;
        V4PoolKey key;
        int24 tickLower;
        int24 tickUpper;
        bool callHookInit;
        LaunchState state;
        uint64 startTime;
        uint64 deadline;
        uint64 lpUnlockTime;
        address lpOwner;
        address lpLocker;
        address treasuryRecipient;
        address launchpadRecipient;
        uint16 launchpadFeeBps;
        address linkedDaoHook;
        address linkedIndexPool;
        uint16 lpQuoteBps;
        uint16 bufferQuoteBps;
        uint16 treasuryQuoteBps;
        uint16 minGraduationBps;
        bool burnUnsold;
        uint32 feeDecayDuration;
        uint16 startFeeBps;
        uint16 baseFeeBps;
        /// Fee on `sell`, taken from the quote paid back and routed like buy fees.
        uint16 sellFeeBps;
        uint32 walletCapDuration;
        uint128 maxBuyPerWallet;
        uint128 quoteTarget;
        uint128 raised;
        uint128 accruedFees;
        uint128 launchpadFees;
        uint128 saleAllocation;
        uint128 lpReserve;
        uint128 remainingSale;
        uint128 liquidity;
        uint160 gradSqrtPriceX96;
    }

    struct CallbackArgs {
        uint8 action;
        uint256 launchId;
        uint128 liquidityDelta;
        uint256 bound0;
        uint256 bound1;
        bytes hookData;
    }

    uint256 public constant WAD = 1e18;
    uint256 public constant BPS = 10_000;
    uint256 internal constant Q96 = 1 << 96;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint64 public constant PERMANENT_LOCK = type(uint64).max;

    int24 internal constant MIN_TICK = -887_272;
    int24 internal constant MAX_TICK = 887_272;
    uint160 internal constant MIN_SQRT_PRICE = 4_295_128_739;
    uint160 internal constant MAX_SQRT_PRICE =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_342;
    uint160 internal constant AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG = 1 << 1;
    uint160 internal constant AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG = 1 << 0;

    uint256 public constant MIN_LP_QUOTE_BPS = 5000;
    uint256 public constant MAX_START_FEE_BPS = 5000;
    uint256 public constant MAX_BASE_FEE_BPS = 500;
    uint256 public constant MAX_LAUNCHPAD_FEE_BPS = 500;
    uint256 public constant PROTOCOL_FEE_BPS = 1500;
    /// After `deadline + EXPIRE_GRACE` a launch still `ACTIVE` may always be expired, so a
    /// graduation that cannot succeed (e.g. the v4 pool was initialized by someone else)
    /// never traps buyers' funds.
    uint256 public constant EXPIRE_GRACE = 3 days;

    uint8 internal constant ACTION_GRADUATE_ADD = 1;
    uint8 internal constant ACTION_COLLECT = 2;
    uint8 internal constant ACTION_REMOVE = 3;

    IV4PoolManager public immutable poolManager;
    IWETH public immutable weth;
    address public immutable protocol;
    /// Uniswap v4 `PositionManager` and Permit2; both zero disables `lpLocker` launches.
    IV4PositionManager public immutable positionManager;
    IPermit2 public immutable permit2;

    uint256 public launchCount;
    mapping(uint256 id => V4LaunchConfig) internal _launches;
    mapping(uint256 id => bytes) internal _hookInitData;
    mapping(uint256 id => bytes) internal _gradHookData;

    /// Escrowed `newToken` purchased per buyer (claimable after `GRADUATED`).
    mapping(uint256 id => mapping(address buyer => uint256)) public purchasedNew;
    /// Exact net quote principal contributed per buyer (1:1 refundable on `EXPIRED`).
    mapping(uint256 id => mapping(address buyer => uint256)) public contributed;
    /// True once any launch selling `newToken` here has graduated. `TeamTokenLocker` reads it so
    /// a lock linked to another launch of the same token cannot be reclaimed after graduation.
    mapping(address newToken => bool) public tokenGraduated;

    bytes32 internal transient expectedCallback;
    bool internal transient _locked;

    error ZeroAddress();
    error Reentrancy();
    error UnknownLaunch();
    error InvalidConfig();
    error InvalidState();
    error InvalidRange();
    error InvalidDelta();
    error NotPoolManager();
    error NotLpOwner();
    error NotLaunchpad();
    error UnexpectedCallback();
    error UnexpectedEther();
    error InsufficientEth();
    error Expired();
    error NotExpired();
    error SoftCapNotMet();
    error SoftCapMet();
    error CapReached();
    error WalletCapExceeded();
    error ZeroAmount();
    error Slippage();
    error BelowMinimum();
    error AboveMaximum();
    error TransferMismatch();
    error NothingToClaim();
    error LpLocked();
    error InsufficientLiquidity();

    event V4LaunchCreated(
        uint256 indexed launchId,
        address indexed newToken,
        address indexed quoteToken,
        address v4Hooks,
        uint128 quoteTarget,
        uint128 saleAllocation,
        uint128 lpReserve
    );
    event Bought(
        uint256 indexed launchId,
        address indexed beneficiary,
        uint256 grossIn,
        uint256 netIn,
        uint256 fee,
        uint256 launchpadFee,
        uint256 newOut,
        uint256 progressU
    );
    event Sold(
        uint256 indexed launchId,
        address indexed seller,
        uint256 quoteOut,
        uint256 fee,
        uint256 newIn
    );
    event V4Graduated(
        uint256 indexed launchId,
        address indexed v4Hooks,
        uint160 sqrtPriceX96,
        uint128 liquidity,
        uint256 lpNewUsed,
        uint256 lpQuoteUsed
    );
    event Claimed(uint256 indexed launchId, address indexed buyer, uint256 newAmount);
    event LaunchExpired(uint256 indexed launchId, uint256 newReturnedToCreator);
    event Refunded(uint256 indexed launchId, address indexed buyer, uint256 quoteAmount);
    event V4FeesCollected(uint256 indexed launchId, uint256 fees0, uint256 fees1);
    event V4LiquidityRemoved(
        uint256 indexed launchId, uint128 liquidityDelta, uint256 amount0, uint256 amount1
    );
    event LpLockedUntil(uint256 indexed launchId, uint64 unlockTime);
    event LaunchpadFeesClaimed(uint256 indexed launchId, address indexed to, uint256 amount);

    constructor(
        IV4PoolManager poolManager_,
        IWETH weth_,
        address protocol_,
        IV4PositionManager positionManager_,
        IPermit2 permit2_
    ) {
        if (
            address(poolManager_) == address(0) || protocol_ == address(0)
                || (address(positionManager_) == address(0))
                    != (address(permit2_) == address(0))
        ) revert ZeroAddress();
        poolManager = poolManager_;
        weth = weth_;
        protocol = protocol_;
        positionManager = positionManager_;
        permit2 = permit2_;
    }

    modifier nonReentrant() {
        _lock();
        _;
        _locked = false;
    }

    function _lock() internal {
        if (_locked) revert Reentrancy();
        _locked = true;
    }

    receive() external payable {
        if (msg.sender != address(poolManager) && msg.sender != address(positionManager)) {
            revert UnexpectedEther();
        }
    }

    // -------------------------------------------------------------------------
    // Launch Creation
    // -------------------------------------------------------------------------

    /// @notice Creates a 1-sided Uniswap v4 fair launch (ERC-20 or native ETH quote) wired to any
    /// Uniswap v4 Hook (`params.v4Hooks`). Pulls `saleAllocation + lpReserve` of `newToken` only.
    function createLaunch(V4LaunchParams calldata p)
        external
        nonReentrant
        returns (uint256 launchId)
    {
        _validateParams(p);

        (int24 tl, int24 tu) = _resolveTicks(p.v4TickSpacing, p.tickLower, p.tickUpper);
        (address c0, address c1) =
            p.newToken < p.quoteToken ? (p.newToken, p.quoteToken) : (p.quoteToken, p.newToken);

        launchId = launchCount++;
        V4LaunchConfig storage cfg = _launches[launchId];
        cfg.creator = msg.sender;
        cfg.newToken = p.newToken;
        cfg.quoteToken = p.quoteToken;
        cfg.key = V4PoolKey({
            currency0: c0,
            currency1: c1,
            fee: p.v4Fee,
            tickSpacing: p.v4TickSpacing,
            hooks: p.v4Hooks
        });
        cfg.tickLower = tl;
        cfg.tickUpper = tu;
        cfg.callHookInit = p.callHookInit;
        cfg.state = LaunchState.ACTIVE;
        cfg.startTime = uint64(block.timestamp);
        cfg.deadline = p.deadline;
        cfg.lpUnlockTime = p.lpUnlockTime;
        cfg.lpOwner = p.lpOwner;
        cfg.lpLocker = p.lpLocker;
        cfg.treasuryRecipient = p.treasuryRecipient;
        cfg.launchpadRecipient = p.launchpadRecipient;
        cfg.launchpadFeeBps = p.launchpadFeeBps;
        cfg.linkedDaoHook = p.linkedDaoHook;
        cfg.linkedIndexPool = p.linkedIndexPool;
        cfg.lpQuoteBps = p.lpQuoteBps;
        cfg.bufferQuoteBps = p.bufferQuoteBps;
        cfg.treasuryQuoteBps = p.treasuryQuoteBps;
        cfg.minGraduationBps = p.minGraduationBps;
        cfg.burnUnsold = p.burnUnsold;
        cfg.feeDecayDuration = p.feeDecayDuration;
        cfg.startFeeBps = p.startFeeBps;
        cfg.baseFeeBps = p.baseFeeBps;
        cfg.sellFeeBps = p.sellFeeBps;
        cfg.walletCapDuration = p.walletCapDuration;
        cfg.maxBuyPerWallet = p.maxBuyPerWallet;
        cfg.quoteTarget = p.quoteTarget;

        _initCurve(cfg, p.saleAllocation, p.lpQuoteBps);
        if (p.hookInitData.length != 0) _hookInitData[launchId] = p.hookInitData;
        if (p.graduationHookData.length != 0) _gradHookData[launchId] = p.graduationHookData;

        _pullExactErc20(p.newToken, msg.sender, uint256(cfg.saleAllocation) + cfg.lpReserve);

        emit V4LaunchCreated(
            launchId,
            p.newToken,
            p.quoteToken,
            p.v4Hooks,
            p.quoteTarget,
            cfg.saleAllocation,
            cfg.lpReserve
        );
    }

    // -------------------------------------------------------------------------
    // Phase 1: Fixed-Price Sale (ERC-20 or Native ETH)
    // -------------------------------------------------------------------------

    /// @notice Buys `newToken` at the fixed sale price. For native ETH launches
    /// (`quoteToken == address(0)`), pass ETH via `msg.value` (excess is refunded).
    function buy(
        uint256 launchId,
        uint256 maxQuoteIn,
        uint256 minNewOut,
        address beneficiary,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 grossIn, uint256 newOut) {
        if (block.timestamp > deadline) revert Expired();
        if (maxQuoteIn == 0) revert ZeroAmount();
        if (beneficiary == address(0) || beneficiary == address(this)) revert ZeroAddress();

        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.ACTIVE) revert InvalidState();
        if (block.timestamp > cfg.deadline) revert Expired();

        (uint256 netIn, uint256 fee, uint256 lpFee) =
            _fillQuoteBuy(launchId, cfg, maxQuoteIn, beneficiary);
        grossIn = netIn + fee + lpFee;

        bool filled;
        (newOut, filled) = _recordBuy(launchId, cfg, beneficiary, netIn, minNewOut);
        emit Bought(
            launchId,
            beneficiary,
            grossIn,
            netIn,
            fee,
            lpFee,
            newOut,
            uint256(cfg.raised).fullMulDiv(WAD, cfg.quoteTarget)
        );

        if (filled) _graduate(launchId, cfg);
    }

    function _fillQuoteBuy(
        uint256 launchId,
        V4LaunchConfig storage cfg,
        uint256 maxQuoteIn,
        address beneficiary
    ) internal returns (uint256 netIn, uint256 fee, uint256 lpFee) {
        uint256 room = uint256(cfg.quoteTarget) - uint256(cfg.raised);
        if (room == 0) revert CapReached();

        uint256 grossIn;
        (grossIn, netIn, fee, lpFee) =
            _sizeBuy(maxQuoteIn, room, _currentLaunchFeeBps(cfg), cfg.launchpadFeeBps);
        if (netIn == 0) revert ZeroAmount();

        _collectQuotePayment(cfg.quoteToken, grossIn);

        cfg.raised += uint128(netIn);
        cfg.accruedFees += uint128(fee);
        cfg.launchpadFees += uint128(lpFee);
        contributed[launchId][beneficiary] += netIn;
    }

    function _recordBuy(
        uint256 launchId,
        V4LaunchConfig storage cfg,
        address beneficiary,
        uint256 netIn,
        uint256 minNewOut
    ) internal returns (uint256 newOut, bool filled) {
        filled = cfg.raised == cfg.quoteTarget;
        // Fixed price: each buy is priced on its own amount, rounded down, so no wallet ever
        // holds more than it paid for. Rounding dust stays unsold and leaves with the unused
        // tokens at graduation. Only the buy that fills the cap may round to nothing.
        newOut = netIn.fullMulDiv(cfg.saleAllocation, cfg.quoteTarget);
        if (newOut == 0 && !filled) revert ZeroAmount();
        cfg.remainingSale -= uint128(newOut);
        if (newOut < minNewOut) revert Slippage();

        uint256 nextPurchased = purchasedNew[launchId][beneficiary] + newOut;
        if (
            cfg.maxBuyPerWallet != 0
                && block.timestamp < uint256(cfg.startTime) + cfg.walletCapDuration
                && nextPurchased > cfg.maxBuyPerWallet
        ) revert WalletCapExceeded();
        purchasedNew[launchId][beneficiary] = nextPurchased;
    }

    /// @notice Sells escrowed `newToken` back at the sale price while the sale is open: takes
    /// `quoteAmount` of the caller's own net contribution back out and returns the `newToken`
    /// it bought to the sale. Buy fees are not refunded,
    /// and `sellFeeBps` of the amount is kept as a fee.
    function sell(uint256 launchId, uint256 quoteAmount)
        external
        nonReentrant
        returns (uint256 newIn)
    {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.ACTIVE) revert InvalidState();
        if (block.timestamp > cfg.deadline) revert Expired();

        // Checked subtraction: a seller can only take out what they put in.
        contributed[launchId][msg.sender] -= quoteAmount;
        cfg.raised -= uint128(quoteAmount);

        // Priced on this sell's own amount and rounded up, against the seller; capped at
        // what the seller holds, which buys rounded down.
        newIn = quoteAmount.fullMulDivUp(cfg.saleAllocation, cfg.quoteTarget);
        uint256 held = purchasedNew[launchId][msg.sender];
        if (newIn > held) newIn = held;
        if (newIn == 0) revert ZeroAmount();
        // What leaves the seller is exactly what returns to the sale.
        purchasedNew[launchId][msg.sender] = held - newIn;
        cfg.remainingSale += uint128(newIn);

        // The sell fee joins the buy fees, after the launchpad takes its usual rate out of it;
        // the seller gets the rest of their principal.
        uint256 fee = quoteAmount * cfg.sellFeeBps / BPS;
        uint256 lpFee = quoteAmount * cfg.launchpadFeeBps / BPS;
        if (lpFee > fee) lpFee = fee;
        cfg.accruedFees += uint128(fee - lpFee);
        cfg.launchpadFees += uint128(lpFee);
        _sendAsset(cfg.quoteToken, msg.sender, quoteAmount - fee);
        emit Sold(launchId, msg.sender, quoteAmount - fee, fee, newIn);
    }

    // -------------------------------------------------------------------------
    // Phase 2: Graduation, Claims, Expiry, 1:1 Refunds & V4 LP Management
    // -------------------------------------------------------------------------

    /// @notice Permissionlessly graduates a launch at 100% hard-cap or at `deadline` if
    /// `minGraduationBps` soft-cap was met.
    function graduate(uint256 launchId) external nonReentrant {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.ACTIVE) revert InvalidState();

        if (cfg.raised == cfg.quoteTarget) {
            _graduate(launchId, cfg);
            return;
        }
        if (block.timestamp <= cfg.deadline) revert SoftCapNotMet();
        uint256 fillWad = uint256(cfg.raised).fullMulDiv(WAD, cfg.quoteTarget);
        if (
            cfg.minGraduationBps == 0
                || fillWad < uint256(cfg.minGraduationBps).fullMulDiv(WAD, BPS)
        ) revert SoftCapNotMet();

        _graduate(launchId, cfg);
    }

    /// @notice Claims a buyer's escrowed `newToken` allocation after graduation.
    function claim(uint256 launchId) external nonReentrant returns (uint256 amount) {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.GRADUATED) revert InvalidState();
        amount = purchasedNew[launchId][msg.sender];
        if (amount == 0) revert NothingToClaim();
        purchasedNew[launchId][msg.sender] = 0;
        _transfer(cfg.newToken, msg.sender, amount);
        emit Claimed(launchId, msg.sender, amount);
    }

    /// @notice Permissionlessly expires a launch after `deadline` if liquidity targets were missed.
    function expire(uint256 launchId) external nonReentrant {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.ACTIVE) revert InvalidState();
        if (block.timestamp <= cfg.deadline) revert NotExpired();
        if (block.timestamp <= uint256(cfg.deadline) + EXPIRE_GRACE) {
            if (cfg.raised == cfg.quoteTarget) revert SoftCapMet();
            uint256 fillWad = uint256(cfg.raised).fullMulDiv(WAD, cfg.quoteTarget);
            if (
                cfg.minGraduationBps != 0
                    && fillWad >= uint256(cfg.minGraduationBps).fullMulDiv(WAD, BPS)
            ) revert SoftCapMet();
        }

        cfg.state = LaunchState.EXPIRED;

        uint256 fees = cfg.accruedFees;
        if (fees != 0) {
            cfg.accruedFees = 0;
            // A fee recipient that cannot receive must never block refunds, so a failed fee
            // payout is skipped (that fee stays here, forfeited) instead of reverting.
            uint256 protoCut = fees.fullMulDiv(PROTOCOL_FEE_BPS, BPS);
            _trySend(cfg.quoteToken, protocol, protoCut);
            _trySend(cfg.quoteToken, cfg.treasuryRecipient, fees - protoCut);
        }

        emit LaunchExpired(launchId, uint256(cfg.saleAllocation) + cfg.lpReserve);
    }

    /// @notice After expiry, sends the creator's escrowed `newToken` to `to`. Pulled here and
    /// not pushed in `expire`, so a token that cannot move never blocks buyers' refunds.
    function reclaim(uint256 launchId, address to) external nonReentrant {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.EXPIRED) revert InvalidState();
        if (msg.sender != cfg.creator) revert NotLpOwner();
        uint256 amount = uint256(cfg.saleAllocation) + cfg.lpReserve;
        if (amount == 0) revert NothingToClaim();
        cfg.saleAllocation = 0;
        cfg.lpReserve = 0;
        _transfer(cfg.newToken, to, amount);
    }

    /// @notice Refunds 100% of a buyer's exact contributed quote principal (ERC-20 or native ETH).
    function refund(uint256 launchId) external nonReentrant returns (uint256 amount) {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.EXPIRED) revert InvalidState();
        amount = contributed[launchId][msg.sender];
        if (amount == 0) revert NothingToClaim();
        contributed[launchId][msg.sender] = 0;
        purchasedNew[launchId][msg.sender] = 0;
        cfg.raised -= uint128(amount);
        _sendAsset(cfg.quoteToken, msg.sender, amount);
        emit Refunded(launchId, msg.sender, amount);
    }

    /// @notice Permissionlessly collects accrued Uniswap v4 swap fees from a graduated position
    /// (leaving 100% of principal untouched) and pipes them to `linkedDaoHook` or `treasuryRecipient`.
    function collectFees(uint256 launchId, bytes calldata hookData)
        external
        nonReentrant
        returns (uint256 fees0, uint256 fees1)
    {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.GRADUATED) revert InvalidState();
        if (cfg.liquidity == 0) revert InsufficientLiquidity();

        bytes memory res = _unlock(
            CallbackArgs({
                action: ACTION_COLLECT,
                launchId: launchId,
                liquidityDelta: 0,
                bound0: 0,
                bound1: 0,
                hookData: hookData
            })
        );
        (fees0, fees1) = abi.decode(res, (uint256, uint256));
        _routeV4Fees(cfg, fees0, fees1);
        if (fees0 != 0 || fees1 != 0) emit V4FeesCollected(launchId, fees0, fees1);
    }

    /// @notice Extends the LP lock on a graduated (or active) launch. Can only extend forward.
    function lockLp(uint256 launchId, uint64 unlockTime) external nonReentrant {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (msg.sender != cfg.lpOwner) revert NotLpOwner();
        if (unlockTime <= block.timestamp || unlockTime <= cfg.lpUnlockTime) {
            revert InvalidConfig();
        }
        cfg.lpUnlockTime = unlockTime;
        emit LpLockedUntil(launchId, unlockTime);
    }

    /// @notice Removes unlocked v4 LP principal to `to` and routes accrued fees cleanly. Reverts
    /// forever if `lpUnlockTime == PERMANENT_LOCK`.
    function removeUnlockedLiquidity(
        uint256 launchId,
        uint128 liquidityDelta,
        uint256 min0,
        uint256 min1,
        address to,
        uint256 deadline,
        bytes calldata hookData
    ) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        if (block.timestamp > deadline) revert Expired();
        if (liquidityDelta == 0) revert ZeroAmount();
        if (to == address(0) || to == address(this)) revert ZeroAddress();

        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.GRADUATED) revert InvalidState();
        if (msg.sender != cfg.lpOwner) revert NotLpOwner();
        if (block.timestamp < cfg.lpUnlockTime) revert LpLocked();
        if (liquidityDelta > cfg.liquidity) revert InsufficientLiquidity();

        bytes memory res = _unlock(
            CallbackArgs({
                action: ACTION_REMOVE,
                launchId: launchId,
                liquidityDelta: liquidityDelta,
                bound0: min0,
                bound1: min1,
                hookData: hookData
            })
        );
        uint256 fees0;
        uint256 fees1;
        (amount0, amount1, fees0, fees1) = abi.decode(res, (uint256, uint256, uint256, uint256));

        if (amount0 != 0) _sendAsset(cfg.key.currency0, to, amount0);
        if (amount1 != 0) _sendAsset(cfg.key.currency1, to, amount1);
        _routeV4Fees(cfg, fees0, fees1);

        emit V4LiquidityRemoved(launchId, liquidityDelta, amount0, amount1);
        if (fees0 != 0 || fees1 != 0) emit V4FeesCollected(launchId, fees0, fees1);
    }

    /// @notice Claims all accrued launchpad buy fees for `launchId` (ERC-20 or native ETH).
    /// Callable anytime (active, graduated, or expired) exclusively by `cfg.launchpadRecipient`.
    function claimLaunchpadFees(uint256 launchId, address to)
        external
        nonReentrant
        returns (uint256 amount)
    {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.launchpadRecipient == address(0) || msg.sender != cfg.launchpadRecipient) {
            revert NotLaunchpad();
        }
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        amount = cfg.launchpadFees;
        if (amount == 0) revert NothingToClaim();
        cfg.launchpadFees = 0;
        _sendAsset(cfg.quoteToken, to, amount);
        emit LaunchpadFeesClaimed(launchId, to, amount);
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    function launchOf(uint256 launchId) external view returns (V4LaunchConfig memory) {
        return _launches[launchId];
    }

    function currentFeeBps(uint256 launchId) external view returns (uint256) {
        V4LaunchConfig storage cfg = _loadLaunch(launchId);
        return _currentLaunchFeeBps(cfg) + cfg.launchpadFeeBps;
    }

    // -------------------------------------------------------------------------
    // Uniswap v4 Unlock Callback
    // -------------------------------------------------------------------------

    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        if (expectedCallback == bytes32(0) || keccak256(data) != expectedCallback) {
            revert UnexpectedCallback();
        }
        expectedCallback = bytes32(0);

        CallbackArgs memory args = abi.decode(data, (CallbackArgs));
        if (args.action == ACTION_GRADUATE_ADD) return _onGraduateAdd(args);
        if (args.action == ACTION_COLLECT) return _onCollect(args);
        if (args.action == ACTION_REMOVE) return _onRemove(args);
        revert UnexpectedCallback();
    }

    function _onGraduateAdd(CallbackArgs memory args) internal returns (bytes memory) {
        V4LaunchConfig storage cfg = _launches[args.launchId];
        (int256 delta, int256 fees) = poolManager.modifyLiquidity(
            cfg.key,
            V4ModifyLiquidityParams({
                tickLower: cfg.tickLower,
                tickUpper: cfg.tickUpper,
                liquidityDelta: int256(uint256(args.liquidityDelta)),
                salt: bytes32(args.launchId + 1)
            }),
            args.hookData
        );

        (int128 d0, int128 d1) = _unpack(delta);
        (int128 f0, int128 f1) = _unpack(fees);
        if (f0 != 0 || f1 != 0 || d0 > 0 || d1 > 0) revert InvalidDelta();

        uint256 paid0 = uint256(-int256(d0));
        uint256 paid1 = uint256(-int256(d1));
        if (paid0 > args.bound0 || paid1 > args.bound1) revert AboveMaximum();

        if (paid0 != 0) _pay(cfg.key.currency0, paid0);
        if (paid1 != 0) _pay(cfg.key.currency1, paid1);

        cfg.liquidity = args.liquidityDelta;
        return abi.encode(paid0, paid1);
    }

    function _onCollect(CallbackArgs memory args) internal returns (bytes memory) {
        V4LaunchConfig storage cfg = _launches[args.launchId];
        (int256 delta, int256 fees) = poolManager.modifyLiquidity(
            cfg.key,
            V4ModifyLiquidityParams({
                tickLower: cfg.tickLower,
                tickUpper: cfg.tickUpper,
                liquidityDelta: 0,
                salt: bytes32(args.launchId + 1)
            }),
            args.hookData
        );

        (int128 d0, int128 d1) = _unpack(delta);
        (int128 f0, int128 f1) = _unpack(fees);
        if (f0 < 0 || f1 < 0 || d0 != f0 || d1 != f1) revert InvalidDelta();

        if (d0 > 0) _take(cfg.key.currency0, uint128(d0));
        if (d1 > 0) _take(cfg.key.currency1, uint128(d1));

        return abi.encode(uint256(uint128(f0)), uint256(uint128(f1)));
    }

    function _onRemove(CallbackArgs memory args) internal returns (bytes memory) {
        V4LaunchConfig storage cfg = _launches[args.launchId];
        (int256 delta, int256 fees) = poolManager.modifyLiquidity(
            cfg.key,
            V4ModifyLiquidityParams({
                tickLower: cfg.tickLower,
                tickUpper: cfg.tickUpper,
                liquidityDelta: -int256(uint256(args.liquidityDelta)),
                salt: bytes32(args.launchId + 1)
            }),
            args.hookData
        );

        (int128 d0, int128 d1) = _unpack(delta);
        (int128 f0, int128 f1) = _unpack(fees);
        if (f0 < 0 || f1 < 0) revert InvalidDelta();

        int256 p0 = int256(d0) - int256(f0);
        int256 p1 = int256(d1) - int256(f1);
        if (p0 < 0 || p1 < 0) revert InvalidDelta();

        uint256 got0 = uint256(p0);
        uint256 got1 = uint256(p1);
        if (got0 < args.bound0 || got1 < args.bound1) revert BelowMinimum();

        if (d0 > 0) _take(cfg.key.currency0, uint128(d0));
        if (d1 > 0) _take(cfg.key.currency1, uint128(d1));

        cfg.liquidity -= args.liquidityDelta;
        return abi.encode(got0, got1, uint256(uint128(f0)), uint256(uint128(f1)));
    }

    // -------------------------------------------------------------------------
    // Internal Graduation, Curve & Routing Logic
    // -------------------------------------------------------------------------

    function _graduate(uint256 launchId, V4LaunchConfig storage cfg) internal {
        cfg.state = LaunchState.GRADUATED;
        tokenGraduated[cfg.newToken] = true;

        uint256 availNew = uint256(cfg.lpReserve) + cfg.remainingSale;
        (uint256 actualNew, uint256 actualQuote, uint128 liquidity) =
            _seedV4Pool(launchId, cfg, availNew);

        // Dispose any unused NEW (soft-cap unsold + 1-2 wei LP rounding dust).
        uint256 unusedNew = availNew - actualNew;
        cfg.remainingSale = 0;
        if (unusedNew != 0) {
            _transfer(cfg.newToken, cfg.burnUnsold ? DEAD : cfg.creator, unusedNew);
        }

        // Route remaining raised quote split + buy fees (protocol cut + buffer / treasury).
        _routeGraduationQuoteExtras(cfg, actualQuote);

        // Optional post-launch callback into our Uniswap v4 Hook.
        if (cfg.callHookInit && cfg.key.hooks != address(0)) {
            IV4PostLaunchInitializer(cfg.key.hooks)
                .onV4LaunchGraduated(
                    cfg.key,
                    launchId,
                    cfg.newToken,
                    liquidity,
                    cfg.gradSqrtPriceX96,
                    _hookInitData[launchId]
                );
        }

        emit V4Graduated(
            launchId, cfg.key.hooks, cfg.gradSqrtPriceX96, liquidity, actualNew, actualQuote
        );
    }

    function _seedV4Pool(uint256 launchId, V4LaunchConfig storage cfg, uint256 availNew)
        internal
        returns (uint256 actualNew, uint256 actualQuote, uint128 liquidity)
    {
        (uint256 amt0, uint256 amt1) = _targetSeedAmounts(cfg, availNew);
        uint160 sqrtPriceX96 = _encodeSqrtPriceX96(amt0, amt1);
        cfg.gradSqrtPriceX96 = sqrtPriceX96;

        poolManager.initialize(cfg.key, sqrtPriceX96);
        liquidity = _fullRangeLiquidity(amt0, amt1, sqrtPriceX96);

        // From here `amt0` / `amt1` hold what was actually paid.
        if (cfg.lpLocker != address(0)) {
            (amt0, amt1) = _mintToLocker(launchId, cfg, liquidity, amt0, amt1);
        } else {
            bytes memory res = _unlock(
                CallbackArgs({
                    action: ACTION_GRADUATE_ADD,
                    launchId: launchId,
                    liquidityDelta: liquidity,
                    bound0: amt0,
                    bound1: amt1,
                    hookData: _gradHookData[launchId]
                })
            );
            (amt0, amt1) = abi.decode(res, (uint256, uint256));
        }
        bool newIs0 = cfg.key.currency0 == cfg.newToken;
        actualNew = newIs0 ? amt0 : amt1;
        actualQuote = newIs0 ? amt1 : amt0;
    }

    /// Mints the LP through Uniswap's `PositionManager` as an NFT owned by `lpLocker`:
    /// MINT_POSITION (0x02), SETTLE_PAIR (0x0d), then SWEEP (0x14) of any unused native ETH
    /// back here. What was actually paid is read from this contract's own balances.
    function _mintToLocker(
        uint256 launchId,
        V4LaunchConfig storage cfg,
        uint128 liquidity,
        uint256 amt0,
        uint256 amt1
    ) internal returns (uint256 paid0, uint256 paid1) {
        address c0 = cfg.key.currency0;
        address c1 = cfg.key.currency1;
        paid0 = _balance(c0);
        paid1 = _balance(c1);

        // SWEEP returns the PositionManager's whole ETH balance, which anyone can pad, so it is
        // only used for native ETH and whatever was parked there first is counted back out.
        bool native = c0 == address(0);
        uint256 value;
        if (native) {
            value = amt0;
            paid0 += address(positionManager).balance;
        } else {
            _permit(c0, amt0);
        }
        _permit(c1, amt1);

        bytes[] memory params = new bytes[](native ? 3 : 2);
        params[0] = _mintParams(launchId, cfg, liquidity, amt0, amt1);
        params[1] = abi.encode(c0, c1);
        if (native) params[2] = abi.encode(address(0), address(this));
        positionManager.modifyLiquidities{ value: value }(
            abi.encode(native ? bytes(hex"020d14") : bytes(hex"020d"), params), block.timestamp
        );

        paid0 -= _balance(c0);
        paid1 -= _balance(c1);
    }

    function _mintParams(
        uint256 launchId,
        V4LaunchConfig storage cfg,
        uint128 liquidity,
        uint256 amt0,
        uint256 amt1
    ) internal view returns (bytes memory) {
        return abi.encode(
            cfg.key,
            cfg.tickLower,
            cfg.tickUpper,
            uint256(liquidity),
            uint128(amt0),
            uint128(amt1),
            cfg.lpLocker,
            _gradHookData[launchId]
        );
    }

    /// Lets `PositionManager` pull `amount` of `token` through Permit2, for this block only.
    function _permit(address token, uint256 amount) internal {
        SafeTransferLib.safeApproveWithRetry(token, address(permit2), amount);
        permit2.approve(
            token, address(positionManager), uint160(amount), uint48(block.timestamp)
        );
    }

    /// The pool opens at the sale price: `lpQuoteBps` of what was raised, paired with the
    /// `newToken` that amount buys at `quoteTarget / saleAllocation`.
    function _targetSeedAmounts(V4LaunchConfig storage cfg, uint256 availNew)
        internal
        view
        returns (uint256 amt0, uint256 amt1)
    {
        uint256 lpQuote = uint256(cfg.raised).fullMulDiv(cfg.lpQuoteBps, BPS);
        uint256 lpNew = lpQuote.fullMulDiv(cfg.saleAllocation, cfg.quoteTarget);
        if (lpNew > availNew) lpNew = availNew;
        bool newIs0 = cfg.key.currency0 == cfg.newToken;
        amt0 = newIs0 ? lpNew : lpQuote;
        amt1 = newIs0 ? lpQuote : lpNew;
    }

    function _routeGraduationQuoteExtras(V4LaunchConfig storage cfg, uint256 actualQuote)
        internal
    {
        uint256 rest = uint256(cfg.raised) - actualQuote;
        uint256 nonLpBps = uint256(cfg.bufferQuoteBps) + cfg.treasuryQuoteBps;
        uint256 toBuf;
        uint256 toTreas;
        if (rest != 0) {
            if (cfg.linkedDaoHook != address(0)) {
                toBuf = nonLpBps == 0 ? rest : rest.fullMulDiv(cfg.bufferQuoteBps, nonLpBps);
                toTreas = rest - toBuf;
            } else {
                toTreas = rest;
            }
        }

        uint256 fees = cfg.accruedFees;
        if (fees != 0) {
            cfg.accruedFees = 0;
            uint256 protoCut = fees.fullMulDiv(PROTOCOL_FEE_BPS, BPS);
            if (protoCut != 0) _sendAsset(cfg.quoteToken, protocol, protoCut);
            uint256 netFees = fees - protoCut;
            if (cfg.linkedDaoHook != address(0)) toBuf += netFees;
            else toTreas += netFees;
        }

        if (toBuf != 0) _pipeToDaoHookOrFallback(cfg, cfg.quoteToken, toBuf);
        if (toTreas != 0) _sendAsset(cfg.quoteToken, cfg.treasuryRecipient, toTreas);
    }

    function _routeV4Fees(V4LaunchConfig storage cfg, uint256 fees0, uint256 fees1) internal {
        if (fees0 != 0) _pipeToDaoHookOrFallback(cfg, cfg.key.currency0, fees0);
        if (fees1 != 0) _pipeToDaoHookOrFallback(cfg, cfg.key.currency1, fees1);
    }

    function _pipeToDaoHookOrFallback(
        V4LaunchConfig storage cfg,
        address currency,
        uint256 amount
    ) internal {
        if (cfg.linkedDaoHook == address(0)) {
            _sendAsset(currency, cfg.treasuryRecipient, amount);
            return;
        }

        if (currency == address(0)) {
            if (address(weth) == address(0)) {
                _sendAsset(address(0), cfg.treasuryRecipient, amount);
                return;
            }
            weth.deposit{ value: amount }();
            currency = address(weth);
        }

        DaoTreasuryHook daoHook = DaoTreasuryHook(cfg.linkedDaoHook);
        address indexPool = cfg.linkedIndexPool;
        if (daoHook.tokenInfoOf(indexPool, currency).active) {
            _approve(currency, address(daoHook), amount);
            try daoHook.fund(indexPool, currency, amount) {
                return;
            } catch {
                _approve(currency, address(daoHook), 0);
            }
        }

        DaoTreasuryHook.PoolConfig memory pcfg = daoHook.configOf(indexPool);
        if (currency == pcfg.daoToken) {
            if (pcfg.mode == DaoTreasuryHook.Mode.STAKE_REWARDS) {
                _approve(currency, address(daoHook), amount);
                try daoHook.fundRewards(indexPool, amount) {
                    return;
                } catch {
                    _approve(currency, address(daoHook), 0);
                }
            } else {
                _transfer(currency, pcfg.recipient, amount);
                return;
            }
        }

        _transfer(currency, cfg.treasuryRecipient, amount);
    }

    function _validateParams(V4LaunchParams calldata p) internal view {
        if (p.newToken == address(0) || p.newToken == p.quoteToken) revert InvalidConfig();
        if (p.v4TickSpacing <= 0) revert InvalidConfig();
        if (p.deadline <= block.timestamp) revert InvalidConfig();
        if (p.lpOwner == address(0) || p.lpOwner == address(this)) revert ZeroAddress();
        if (
            p.lpLocker == address(this)
                || (p.lpLocker != address(0) && address(positionManager) == address(0))
        ) revert InvalidConfig();
        if (p.treasuryRecipient == address(0) || p.treasuryRecipient == address(this)) {
            revert ZeroAddress();
        }
        if (p.launchpadFeeBps > MAX_LAUNCHPAD_FEE_BPS) revert InvalidConfig();
        if (
            p.launchpadRecipient == address(this)
                || (p.launchpadFeeBps != 0 && p.launchpadRecipient == address(0))
        ) revert ZeroAddress();
        if (
            p.lpUnlockTime != 0 && p.lpUnlockTime != PERMANENT_LOCK
                && p.lpUnlockTime <= block.timestamp
        ) revert InvalidConfig();

        uint160 hookFlags = uint160(p.v4Hooks);
        if (
            hookFlags & AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG != 0
                || hookFlags & AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG != 0
        ) revert InvalidConfig();

        if (
            p.lpQuoteBps < MIN_LP_QUOTE_BPS
                || uint256(p.lpQuoteBps) + p.bufferQuoteBps + p.treasuryQuoteBps != BPS
        ) revert InvalidConfig();
        if (p.bufferQuoteBps != 0 && p.linkedDaoHook == address(0)) revert InvalidConfig();
        if ((p.linkedDaoHook == address(0)) != (p.linkedIndexPool == address(0))) {
            revert InvalidConfig();
        }
        if (p.minGraduationBps >= BPS) revert InvalidConfig();
        if (
            p.baseFeeBps > MAX_BASE_FEE_BPS || p.sellFeeBps > MAX_BASE_FEE_BPS
                || p.startFeeBps > MAX_START_FEE_BPS
        ) {
            revert InvalidConfig();
        }
        if (p.startFeeBps < p.baseFeeBps) revert InvalidConfig();
        if (p.quoteTarget == 0 || p.quoteTarget > type(uint112).max) revert InvalidConfig();
        if (p.saleAllocation == 0 || p.saleAllocation > type(uint112).max) {
            revert InvalidConfig();
        }
    }

    function _resolveTicks(int24 spacing, int24 lower, int24 upper)
        internal
        pure
        returns (int24 tl, int24 tu)
    {
        // Full range only (both ticks zero): the seed maths assumes it, and a narrower range
        // would leave most of the LP's share of the raise outside the pool.
        tl = (MIN_TICK / spacing) * spacing;
        tu = (MAX_TICK / spacing) * spacing;
        if (lower != 0 || upper != 0 || tl >= tu) revert InvalidRange();
    }

    function _initCurve(V4LaunchConfig storage cfg, uint128 saleAllocation, uint16 lpQuoteBps)
        internal
    {
        uint256 lpRes = uint256(saleAllocation).fullMulDiv(lpQuoteBps, BPS);
        cfg.saleAllocation = saleAllocation;
        cfg.remainingSale = saleAllocation;
        cfg.lpReserve = uint128(lpRes);
    }

    function _currentLaunchFeeBps(V4LaunchConfig storage cfg) internal view returns (uint256) {
        uint256 base = cfg.baseFeeBps;
        uint256 start = cfg.startFeeBps;
        uint256 dur = cfg.feeDecayDuration;
        if (start <= base || dur == 0) return base;
        uint256 elapsed = block.timestamp - cfg.startTime;
        if (elapsed >= dur) return base;
        return base + (start - base) * (dur - elapsed) / dur;
    }

    function _sizeBuy(
        uint256 maxQuoteIn,
        uint256 room,
        uint256 launchFeeBps,
        uint256 launchpadFeeBps
    ) internal pure returns (uint256 grossIn, uint256 netIn, uint256 fee, uint256 lpFee) {
        uint256 totalFeeBps = launchFeeBps + launchpadFeeBps;
        uint256 maxNet = maxQuoteIn.fullMulDiv(BPS - totalFeeBps, BPS);
        uint256 totalFee;
        if (maxNet >= room) {
            netIn = room;
            grossIn = room.fullMulDivUp(BPS, BPS - totalFeeBps);
            if (grossIn > maxQuoteIn) grossIn = maxQuoteIn;
            totalFee = grossIn - netIn;
        } else {
            grossIn = maxQuoteIn;
            netIn = maxNet;
            totalFee = grossIn - netIn;
        }
        if (totalFee == 0 || launchpadFeeBps == 0) {
            fee = totalFee;
        } else if (launchFeeBps == 0) {
            lpFee = totalFee;
        } else {
            lpFee = totalFee.fullMulDiv(launchpadFeeBps, totalFeeBps);
            fee = totalFee - lpFee;
        }
    }

    function _collectQuotePayment(address quoteToken, uint256 grossIn) internal {
        if (quoteToken == address(0)) {
            if (msg.value < grossIn) revert InsufficientEth();
            if (msg.value > grossIn) {
                SafeTransferLib.safeTransferETH(msg.sender, msg.value - grossIn);
            }
        } else {
            if (msg.value != 0) revert UnexpectedEther();
            _pullExactErc20(quoteToken, msg.sender, grossIn);
        }
    }

    function _unlock(CallbackArgs memory args) internal returns (bytes memory) {
        bytes memory payload = abi.encode(args);
        expectedCallback = keccak256(payload);
        bytes memory res = poolManager.unlock(payload);
        if (expectedCallback != bytes32(0)) revert UnexpectedCallback();
        return res;
    }

    function _pay(address currency, uint256 amount) internal {
        if (currency == address(0)) {
            if (poolManager.settle{ value: amount }() != amount) revert TransferMismatch();
            return;
        }
        poolManager.sync(currency);
        _transfer(currency, address(poolManager), amount);
        if (poolManager.settle() != amount) revert TransferMismatch();
    }

    function _take(address currency, uint256 amount) internal {
        uint256 before = _balance(currency);
        poolManager.take(currency, address(this), amount);
        if (_balance(currency) != before + amount) revert TransferMismatch();
    }

    function _pullExactErc20(address token, address from, uint256 amount) internal {
        uint256 before = SafeTransferLib.balanceOf(token, address(this));
        SafeTransferLib.safeTransferFrom(token, from, address(this), amount);
        if (SafeTransferLib.balanceOf(token, address(this)) != before + amount) {
            revert TransferMismatch();
        }
    }

    function _sendAsset(address currency, address to, uint256 amount) internal {
        if (currency == address(0)) SafeTransferLib.safeTransferETH(to, amount);
        else _transfer(currency, to, amount);
    }

    /// Payout whose failure is ignored instead of bubbled. The ETH call's gas is capped so
    /// a recipient cannot burn the caller's whole gas limit.
    function _trySend(address currency, address to, uint256 amount) internal {
        bool ok;
        if (currency == address(0)) (ok,) = to.call{ value: amount, gas: 100_000 }("");
        else (ok,) = currency.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        ok;
    }

    function _transfer(address token, address to, uint256 amount) internal {
        SafeTransferLib.safeTransfer(token, to, amount);
    }

    function _approve(address token, address spender, uint256 amount) internal {
        SafeTransferLib.safeApprove(token, spender, amount);
    }

    function _balance(address currency) internal view returns (uint256) {
        if (currency == address(0)) return address(this).balance;
        return SafeTransferLib.balanceOf(currency, address(this));
    }

    function _loadLaunch(uint256 launchId) internal view returns (V4LaunchConfig storage cfg) {
        if (launchId >= launchCount) revert UnknownLaunch();
        cfg = _launches[launchId];
    }

    function _encodeSqrtPriceX96(uint256 amount0, uint256 amount1)
        internal
        pure
        returns (uint160 sqrtPriceX96)
    {
        uint256 ratio;
        if (amount1 / amount0 < (1 << 64)) {
            ratio = amount1.fullMulDiv(1 << 192, amount0);
            sqrtPriceX96 = uint160(FixedPointMathLib.sqrt(ratio));
        } else {
            ratio = amount1.fullMulDiv(1 << 128, amount0);
            sqrtPriceX96 = uint160(FixedPointMathLib.sqrt(ratio) << 32);
        }
        if (sqrtPriceX96 < MIN_SQRT_PRICE || sqrtPriceX96 > MAX_SQRT_PRICE) {
            revert InvalidConfig();
        }
    }

    function _fullRangeLiquidity(uint256 amount0, uint256 amount1, uint160 sqrtPriceX96)
        internal
        pure
        returns (uint128)
    {
        uint256 l0 = amount0.fullMulDiv(sqrtPriceX96, Q96);
        uint256 l1 = amount1.fullMulDiv(Q96, sqrtPriceX96);
        uint256 liq = l0 < l1 ? l0 : l1;
        if (liq > 1) liq -= 1;
        if (liq == 0 || liq > type(uint128).max) revert InvalidConfig();
        return uint128(liq);
    }

    function _unpack(int256 delta) internal pure returns (int128 a0, int128 a1) {
        assembly ("memory-safe") {
            a0 := sar(128, delta)
            a1 := signextend(15, delta)
        }
    }
}
