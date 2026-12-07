// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { DaoTreasuryHook } from "./DaoTreasuryHook.sol";
import { IERC20Decimals, IIndexPool, IIndexPoolFactory } from "./interfaces/IIndexPool.sol";
import { IPostLaunchInitializer } from "./interfaces/IPostLaunchInitializer.sol";

/// @notice Single-sided multi-currency fair-launch bootstrapper & atomic post-launch hook
/// activator for SZR `IndexPool`s.
/// @dev Recreates a Uniswap v4 single-sided launch position across 2–8 basket assets with $0
/// upfront quote capital:
///   1. `createLaunch` deploys an unstarted `IndexPool` wired to the final immutable `postHook`
///      (e.g. `DaoTreasuryHook`), escrows 100% `newToken` (`saleAllocation + lpReserve`), and
///      opens a fixed-price sale: every buy pays `quote target / saleAllocation`, and a buyer
///      may `sell` back at that same price (minus the buy fee already paid) until `deadline`.
///      Capital splits, imbalance-fee weight steering and anti-snipe fee decay are configurable.
///   2. Upon reaching 100% hard-cap (or meeting `minGraduationBps` soft-cap at `deadline`),
///      graduation atomically calls `IndexPool.start()` at the sale price (zero
///      price jump), splits raised quote tokens per `(lpQuoteBps, bufferQuoteBps,
///      treasuryQuoteBps)`, activates `postHook` (including configuring `DaoTreasuryHook`,
///      funding day-0 buyback buffers, and locking minted `IDX` POL), and unlocks buyer `claim()`.
///   3. If the launch misses its liquidity target by `deadline`, `expire()` opens exact 1:1
///      `refund()` in every buyer's original quote currency(ies), and the creator takes the
///      escrowed `newToken` back with `reclaim()`.
contract IndexFairLaunch {
    using FixedPointMathLib for uint256;

    enum LaunchState {
        ACTIVE,
        GRADUATED,
        EXPIRED
    }

    enum PostHookMode {
        NONE,
        DAO_TREASURY,
        CUSTOM_CALLBACK
    }

    struct LaunchParams {
        string poolName;
        string poolSymbol;
        address[] tokens;
        uint256[] weights;
        uint128[] quoteTargets;
        uint256 poolSwapFee;
        address newToken;
        address postHook;
        uint32 hookGas;
        PostHookMode postHookMode;
        uint64 deadline;
        uint64 lpUnlockTime;
        address lpRecipient;
        address treasuryRecipient;
        address launchpadRecipient;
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
        uint16 maxImbalanceFeeBps;
        uint16 launchpadFeeBps;
        uint32 walletCapDuration;
        uint128 maxBuyPerWallet;
        uint128 saleAllocation;
        uint256 initialShares;
        bytes customInitData;
    }

    struct DaoPostConfig {
        address daoManager;
        address recipient;
        DaoTreasuryHook.Mode mode;
        uint16 absorptionBps;
        uint16 maxPremiumBps;
        uint16 rewardSplitBps;
        uint32 twapWindow;
        bool stakeLpInHook;
        bool autoHarvest;
        uint16 minHarvestBps;
        uint128[] maxPerSwap;
        uint128[] maxPerDay;
    }

    struct LaunchConfig {
        address indexPool;
        address creator;
        address newToken;
        address postHook;
        PostHookMode postHookMode;
        LaunchState state;
        uint8 tokenCount;
        uint8 newIndex;
        uint64 newWeight;
        uint64 startTime;
        uint64 deadline;
        uint64 lpUnlockTime;
        address lpRecipient;
        address treasuryRecipient;
        address launchpadRecipient;
        uint16 launchpadFeeBps;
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
        uint16 maxImbalanceFeeBps;
        uint32 walletCapDuration;
        uint128 maxBuyPerWallet;
        uint128 saleAllocation;
        uint128 lpReserve;
        /// Unsold `newToken` while `ACTIVE`. Once `GRADUATED`: what claims set aside against
        /// refunded quote, waiting for `reclaim`.
        uint128 remainingSale;
        /// Weighted fill of the raise while `ACTIVE`. Once `GRADUATED`: the fill ratio the pool
        /// was started at, which `claim` uses to work out each buyer's unmatched quote.
        uint256 progressU;
        uint256 initialShares;
    }

    struct QuoteAsset {
        address token;
        uint8 poolIndex;
        uint64 quoteWeightWad;
        uint128 target;
        uint128 raised;
        uint128 accruedFees;
        uint128 launchpadFees;
    }

    struct DaoStoredConfig {
        address daoManager;
        address recipient;
        DaoTreasuryHook.Mode mode;
        uint16 absorptionBps;
        uint16 maxPremiumBps;
        uint16 rewardSplitBps;
        uint32 twapWindow;
        bool stakeLpInHook;
        bool autoHarvest;
        uint16 minHarvestBps;
    }

    uint256 public constant WAD = 1e18;
    uint256 public constant BPS = 10_000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint64 public constant PERMANENT_LOCK = type(uint64).max;

    uint256 public constant MIN_LP_QUOTE_BPS = 5000;
    uint256 public constant MAX_START_FEE_BPS = 5000;
    uint256 public constant MAX_BASE_FEE_BPS = 500;
    uint256 public constant MAX_IMBALANCE_FEE_BPS = 500;
    uint256 public constant MAX_LAUNCHPAD_FEE_BPS = 500;
    /// Protocol cut on launch buy fees, matching `IndexPool.PROTOCOL_CUT_BPS`.
    uint256 public constant PROTOCOL_FEE_BPS = 1500;
    uint256 public constant MIN_START_SHARES = 1e12;
    uint256 internal constant MIN_BALANCE_WAD = 1e6;
    /// After `deadline + EXPIRE_GRACE` a launch still `ACTIVE` may always be expired, so a
    /// graduation that cannot succeed never traps buyers' funds.
    uint256 public constant EXPIRE_GRACE = 3 days;

    IIndexPoolFactory public immutable factory;
    address public immutable protocol;

    uint256 public launchCount;
    mapping(uint256 id => LaunchConfig) internal _launches;
    mapping(uint256 id => QuoteAsset[]) internal _quotes;
    mapping(uint256 id => mapping(address token => uint8)) internal _quoteSlot;
    mapping(uint256 id => DaoStoredConfig) internal _daoConfigs;
    mapping(uint256 id => mapping(address token => uint128)) internal _daoMaxSwap;
    mapping(uint256 id => mapping(address token => uint128)) internal _daoMaxDay;
    mapping(uint256 id => bytes) internal _customInitData;

    /// Escrowed `newToken` purchased by each buyer (claimable after `GRADUATED`).
    mapping(uint256 id => mapping(address buyer => uint256)) public purchasedNew;
    /// Exact net principal contributed per buyer per quote token (1:1 refundable on `EXPIRED`).
    mapping(uint256 id => mapping(address buyer => mapping(address quoteToken => uint256)))
        public contributed;
    /// Locked `IDX` LP shares held by this contract when not staked into `DaoTreasuryHook`.
    mapping(uint256 id => uint256) public lockedLp;
    /// True once any launch selling `newToken` here has graduated. `TeamTokenLocker` reads it so
    /// a lock linked to another launch of the same token cannot be reclaimed after graduation.
    mapping(address newToken => bool) public tokenGraduated;
    bool internal transient _locked;

    error ZeroAddress();
    error Reentrancy();
    error UnknownLaunch();
    error InvalidConfig();
    error InvalidState();
    error UnknownToken();
    error Expired();
    error NotExpired();
    error SoftCapNotMet();
    error SoftCapMet();
    error QuoteCapReached();
    error WalletCapExceeded();
    error ZeroAmount();
    error Slippage();
    error TransferMismatch();
    error NothingToClaim();
    error NotRecipient();
    error NotLaunchpad();
    error LpLocked();
    error InsufficientBalance();

    event LaunchCreated(
        uint256 indexed launchId,
        address indexed indexPool,
        address indexed newToken,
        address creator,
        address postHook,
        uint128 saleAllocation,
        uint128 lpReserve
    );
    event Bought(
        uint256 indexed launchId,
        address indexed beneficiary,
        address indexed quoteToken,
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
        address indexed quoteToken,
        uint256 quoteOut,
        uint256 fee,
        uint256 newIn
    );
    event Graduated(
        uint256 indexed launchId,
        address indexed indexPool,
        uint256 fillRatioWad,
        uint256 lpNewUsed,
        uint256 lpSharesMinted
    );
    event Claimed(uint256 indexed launchId, address indexed buyer, uint256 newAmount);
    event LaunchExpired(uint256 indexed launchId, uint256 newReturnedToCreator);
    event Refunded(uint256 indexed launchId, address indexed buyer);
    event LpWithdrawn(uint256 indexed launchId, address indexed to, uint256 shares);
    event LaunchpadFeesClaimed(
        uint256 indexed launchId, address indexed to, address indexed quoteToken, uint256 amount
    );

    constructor(IIndexPoolFactory factory_) {
        if (address(factory_) == address(0)) revert ZeroAddress();
        factory = factory_;
        protocol = factory_.protocol();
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

    // -------------------------------------------------------------------------
    // Launch Creation
    // -------------------------------------------------------------------------

    /// @notice Creates a 1-sided multi-currency fair launch and deploys its unstarted `IndexPool`
    /// already wired to `params.postHook`. Pulls `saleAllocation + lpReserve` of `newToken` only.
    function createLaunch(LaunchParams calldata params, DaoPostConfig calldata daoCfg)
        external
        nonReentrant
        returns (uint256 launchId)
    {
        _validateLaunchParams(params, daoCfg);

        address pool = factory.create(
            params.poolName,
            params.poolSymbol,
            params.tokens,
            params.weights,
            params.poolSwapFee,
            params.postHook,
            params.hookGas
        );

        launchId = launchCount++;
        LaunchConfig storage cfg = _launches[launchId];
        cfg.indexPool = pool;
        cfg.creator = msg.sender;
        cfg.newToken = params.newToken;
        cfg.postHook = params.postHook;
        cfg.postHookMode = params.postHookMode;
        cfg.state = LaunchState.ACTIVE;
        cfg.tokenCount = uint8(params.tokens.length);
        cfg.startTime = uint64(block.timestamp);
        cfg.deadline = params.deadline;
        cfg.lpUnlockTime = params.lpUnlockTime;
        cfg.lpRecipient = params.lpRecipient;
        cfg.treasuryRecipient = params.treasuryRecipient;
        cfg.launchpadRecipient = params.launchpadRecipient;
        cfg.launchpadFeeBps = params.launchpadFeeBps;
        cfg.lpQuoteBps = params.lpQuoteBps;
        cfg.bufferQuoteBps = params.bufferQuoteBps;
        cfg.treasuryQuoteBps = params.treasuryQuoteBps;
        cfg.minGraduationBps = params.minGraduationBps;
        cfg.burnUnsold = params.burnUnsold;
        cfg.feeDecayDuration = params.feeDecayDuration;
        cfg.startFeeBps = params.startFeeBps;
        cfg.baseFeeBps = params.baseFeeBps;
        cfg.sellFeeBps = params.sellFeeBps;
        cfg.maxImbalanceFeeBps = params.maxImbalanceFeeBps;
        cfg.walletCapDuration = params.walletCapDuration;
        cfg.maxBuyPerWallet = params.maxBuyPerWallet;
        cfg.initialShares = params.initialShares;

        _initQuotesAndCurve(launchId, cfg, params);
        if (params.postHookMode == PostHookMode.DAO_TREASURY) {
            _storeDaoConfig(launchId, params.tokens, daoCfg);
        } else if (
            params.postHookMode == PostHookMode.CUSTOM_CALLBACK
                && params.customInitData.length != 0
        ) {
            _customInitData[launchId] = params.customInitData;
        }

        uint256 totalNew = uint256(cfg.saleAllocation) + uint256(cfg.lpReserve);
        _pullExact(cfg.newToken, msg.sender, totalNew);

        emit LaunchCreated(
            launchId,
            pool,
            cfg.newToken,
            msg.sender,
            cfg.postHook,
            cfg.saleAllocation,
            cfg.lpReserve
        );
    }

    // -------------------------------------------------------------------------
    // Phase 1: Fixed-Price Sale (buy, and sell back)
    // -------------------------------------------------------------------------

    /// @notice Buys `newToken` at the fixed sale price using any basket `quoteToken`.
    /// Clamps automatically to remaining cap on the final fill and auto-graduates at 100%.
    function buy(
        uint256 launchId,
        address quoteToken,
        uint256 maxQuoteIn,
        uint256 minNewOut,
        address beneficiary,
        uint256 deadline
    ) external nonReentrant returns (uint256 grossIn, uint256 newOut) {
        if (block.timestamp > deadline) revert Expired();
        if (maxQuoteIn == 0) revert ZeroAmount();
        if (beneficiary == address(0) || beneficiary == address(this)) revert ZeroAddress();

        LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.ACTIVE) revert InvalidState();
        if (block.timestamp > cfg.deadline) revert Expired();

        uint8 slot = _quoteSlot[launchId][quoteToken];
        if (slot == 0) revert UnknownToken();

        (uint256 netIn, uint256 fee, uint256 lpFee) =
            _fillQuoteBuy(launchId, cfg, slot - 1, quoteToken, maxQuoteIn, beneficiary);
        grossIn = netIn + fee + lpFee;

        bool allFilled;
        (newOut, allFilled) = _recordBuy(launchId, cfg, slot - 1, beneficiary, netIn, minNewOut);
        emit Bought(
            launchId, beneficiary, quoteToken, grossIn, netIn, fee, lpFee, newOut, cfg.progressU
        );

        if (allFilled) _graduate(launchId, cfg, WAD);
    }

    function _fillQuoteBuy(
        uint256 launchId,
        LaunchConfig storage cfg,
        uint8 idx,
        address quoteToken,
        uint256 maxQuoteIn,
        address beneficiary
    ) internal returns (uint256 netIn, uint256 fee, uint256 lpFee) {
        QuoteAsset storage qa = _quotes[launchId][idx];
        uint256 room = uint256(qa.target) - uint256(qa.raised);
        if (room == 0) revert QuoteCapReached();

        uint256 grossIn;
        (grossIn, netIn, fee, lpFee) =
            _sizeBuy(maxQuoteIn, room, _currentLaunchFeeBps(cfg, qa), cfg.launchpadFeeBps);
        if (netIn == 0) revert ZeroAmount();

        _pullExact(quoteToken, msg.sender, grossIn);
        qa.raised += uint128(netIn);
        qa.accruedFees += uint128(fee);
        qa.launchpadFees += uint128(lpFee);
        contributed[launchId][beneficiary][quoteToken] += netIn;
    }

    function _recordBuy(
        uint256 launchId,
        LaunchConfig storage cfg,
        uint8 idx,
        address beneficiary,
        uint256 netIn,
        uint256 minNewOut
    ) internal returns (uint256 newOut, bool allFilled) {
        (cfg.progressU, allFilled) = _recomputeProgress(launchId);
        // Fixed price: each buy is priced on its own amount, rounded down, so no wallet ever
        // holds more than it paid for. Rounding dust stays unsold and leaves with the unused
        // tokens at graduation. Only a buy that fills its quote token may round to nothing.
        QuoteAsset storage qa = _quotes[launchId][idx];
        newOut = _newFor(cfg, qa, netIn, false);
        if (newOut == 0 && qa.raised != qa.target) revert ZeroAmount();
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
    /// `quoteAmount` of the caller's own net contribution in `quoteToken` back out and returns
    /// the `newToken` it bought to the sale. Buy fees are not refunded,
    /// and `sellFeeBps` of the amount is kept as a fee.
    function sell(uint256 launchId, address quoteToken, uint256 quoteAmount)
        external
        nonReentrant
        returns (uint256 newIn)
    {
        LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.ACTIVE) revert InvalidState();
        if (block.timestamp > cfg.deadline) revert Expired();
        uint8 slot = _quoteSlot[launchId][quoteToken];
        if (slot == 0) revert UnknownToken();

        // Checked subtraction: a seller can only take out what they put in, in the same token.
        contributed[launchId][msg.sender][quoteToken] -= quoteAmount;
        QuoteAsset storage qa = _quotes[launchId][slot - 1];
        qa.raised -= uint128(quoteAmount);
        (cfg.progressU,) = _recomputeProgress(launchId);

        // Priced on this sell's own amount and rounded up, against the seller; capped at
        // what the seller holds, which buys rounded down.
        newIn = _newFor(cfg, qa, quoteAmount, true);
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
        qa.accruedFees += uint128(fee - lpFee);
        qa.launchpadFees += uint128(lpFee);
        _transfer(quoteToken, msg.sender, quoteAmount - fee);
        emit Sold(launchId, msg.sender, quoteToken, quoteAmount - fee, fee, newIn);
    }

    // -------------------------------------------------------------------------
    // Phase 2: Graduation, Claims, Expiry & 1:1 Refunds
    // -------------------------------------------------------------------------

    /// @notice Permissionlessly graduates a launch once 100% hard-cap is met, or once `deadline`
    /// has passed and every quote asset met `minGraduationBps` soft-cap.
    function graduate(uint256 launchId) external nonReentrant {
        LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.ACTIVE) revert InvalidState();

        (uint256 fMinWad, bool allFilled) = _minFillRatio(launchId);
        if (allFilled) {
            _graduate(launchId, cfg, WAD);
            return;
        }
        if (block.timestamp <= cfg.deadline) revert SoftCapNotMet();
        if (
            cfg.minGraduationBps == 0
                || fMinWad < uint256(cfg.minGraduationBps).fullMulDiv(WAD, BPS)
        ) revert SoftCapNotMet();

        _graduate(launchId, cfg, fMinWad);
    }

    /// @notice Claims a buyer's escrowed `newToken` after graduation. After a soft-cap graduation
    /// it also pays back, in the tokens they paid with, the part of their contribution that was
    /// not matched into the pool, and they keep only the `newToken` the matched part bought.
    function claim(uint256 launchId) external nonReentrant returns (uint256 amount) {
        LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.GRADUATED) revert InvalidState();
        // After a soft-cap graduation the quote that was not matched into the pool goes back to
        // the buyers who paid it, and the `newToken` it bought is set aside for `reclaim`.
        (uint256 back, bool any) = _payBack(launchId, cfg, false);
        amount = purchasedNew[launchId][msg.sender];
        if (amount == 0 && !any) revert NothingToClaim();
        if (back > amount) back = amount;
        purchasedNew[launchId][msg.sender] = 0;
        cfg.remainingSale += uint128(back);
        amount -= back;
        if (amount != 0) _transfer(cfg.newToken, msg.sender, amount);
        emit Claimed(launchId, msg.sender, amount);
    }

    /// @notice Permissionlessly expires a launch after `deadline` if liquidity targets were not met.
    /// Settles buy fees and opens 1:1 refunds; the creator then takes the escrowed `newToken`
    /// back with `reclaim`.
    function expire(uint256 launchId) external nonReentrant {
        LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.ACTIVE) revert InvalidState();
        if (block.timestamp <= cfg.deadline) revert NotExpired();

        if (block.timestamp <= uint256(cfg.deadline) + EXPIRE_GRACE) {
            (uint256 fMinWad, bool allFilled) = _minFillRatio(launchId);
            if (allFilled) revert SoftCapMet();
            if (
                cfg.minGraduationBps != 0
                    && fMinWad >= uint256(cfg.minGraduationBps).fullMulDiv(WAD, BPS)
            ) revert SoftCapMet();
        }

        cfg.state = LaunchState.EXPIRED;

        // Settle buy fees to protocol + treasuryRecipient; 100% of `raised` stays for 1:1 refunds.
        QuoteAsset[] storage qs = _quotes[launchId];
        for (uint256 i; i < qs.length; i++) {
            uint256 fees = qs[i].accruedFees;
            if (fees == 0) continue;
            qs[i].accruedFees = 0;
            // A fee recipient that cannot receive must never block refunds, so a failed fee
            // payout is skipped (that fee stays here, forfeited) instead of reverting.
            uint256 protoCut = fees.fullMulDiv(PROTOCOL_FEE_BPS, BPS);
            _tryTransfer(qs[i].token, protocol, protoCut);
            _tryTransfer(qs[i].token, cfg.treasuryRecipient, fees - protoCut);
        }

        emit LaunchExpired(launchId, uint256(cfg.saleAllocation) + cfg.lpReserve);
    }

    /// @notice After expiry, sends the creator's escrowed `newToken` to `to`; after a soft-cap
    /// graduation, the `newToken` that claims set aside. Pulled here and never pushed, so a
    /// token or creator that cannot receive never blocks buyers.
    function reclaim(uint256 launchId, address to) external nonReentrant {
        LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state == LaunchState.ACTIVE) revert InvalidState();
        if (msg.sender != cfg.creator) revert NotRecipient();
        uint256 amount;
        if (cfg.state == LaunchState.EXPIRED) {
            amount = uint256(cfg.saleAllocation) + cfg.lpReserve;
            cfg.saleAllocation = 0;
            cfg.lpReserve = 0;
        } else {
            // Graduated: what claims set aside against refunded quote, disposed like unsold.
            amount = cfg.remainingSale;
            cfg.remainingSale = 0;
            if (cfg.burnUnsold) to = DEAD;
        }
        if (amount == 0) revert NothingToClaim();
        _transfer(cfg.newToken, to, amount);
    }

    /// @notice Refunds 100% of a buyer's net contributed quote token(s) after launch expiration.
    function refund(uint256 launchId) external nonReentrant {
        LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.EXPIRED) revert InvalidState();

        (, bool any) = _payBack(launchId, cfg, true);
        if (!any) revert NothingToClaim();
        purchasedNew[launchId][msg.sender] = 0;
        emit Refunded(launchId, msg.sender);
    }

    /// Pays the caller back out of their own contributions, token by token: all of it after
    /// expiry (`all`), otherwise the share that graduation did not match into the pool, which
    /// is the same for everyone because `raised` no longer moves. Returns the `newToken` that
    /// paid-back share bought, rounded up.
    function _payBack(uint256 launchId, LaunchConfig storage cfg, bool all)
        internal
        returns (uint256 newBack, bool any)
    {
        QuoteAsset[] storage qs = _quotes[launchId];
        for (uint256 i; i < qs.length; i++) {
            QuoteAsset storage qa = qs[i];
            address tok = qa.token;
            uint256 amt = contributed[launchId][msg.sender][tok];
            if (amt == 0) continue;
            contributed[launchId][msg.sender][tok] = 0;
            if (all) {
                qa.raised -= uint128(amt);
            } else {
                amt = amt.fullMulDiv(qa.raised - _matched(cfg, qa), qa.raised);
                if (amt == 0) continue;
                newBack += _newFor(cfg, qa, amt, true);
            }
            any = true;
            _transfer(tok, msg.sender, amt);
        }
    }

    /// The part of a quote token's raise that graduation uses: its target at the graduating
    /// fill (`progressU` holds it once graduated), never more than was raised.
    function _matched(LaunchConfig storage cfg, QuoteAsset storage qa)
        internal
        view
        returns (uint256 m)
    {
        m = uint256(qa.target).fullMulDiv(cfg.progressU, WAD);
        if (m > qa.raised) m = qa.raised;
    }

    /// @notice Withdraws unlocked `IDX` LP shares held by this contract (`NONE`/`CUSTOM_CALLBACK`,
    /// or `DAO_TREASURY` with `stakeLpInHook == false`). Reverts forever if permanently locked.
    function withdrawUnlockedLp(uint256 launchId, address to, uint256 shares)
        external
        nonReentrant
    {
        LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.state != LaunchState.GRADUATED) revert InvalidState();
        if (msg.sender != cfg.lpRecipient) revert NotRecipient();
        if (to == address(0) || to == address(this)) revert ZeroAddress();
        if (shares == 0) revert ZeroAmount();
        if (block.timestamp < cfg.lpUnlockTime) revert LpLocked();
        uint256 avail = lockedLp[launchId];
        if (shares > avail) revert InsufficientBalance();
        lockedLp[launchId] = avail - shares;
        _transfer(cfg.indexPool, to, shares);
        emit LpWithdrawn(launchId, to, shares);
    }

    /// @notice Claims all accrued launchpad buy fees across all quote tokens for `launchId`.
    /// Callable anytime (active, graduated, or expired) exclusively by `cfg.launchpadRecipient`.
    function claimLaunchpadFees(uint256 launchId, address to) external nonReentrant {
        LaunchConfig storage cfg = _loadLaunch(launchId);
        if (cfg.launchpadRecipient == address(0) || msg.sender != cfg.launchpadRecipient) {
            revert NotLaunchpad();
        }
        if (to == address(0) || to == address(this)) revert ZeroAddress();

        QuoteAsset[] storage qs = _quotes[launchId];
        bool any;
        for (uint256 i; i < qs.length; i++) {
            uint256 amt = qs[i].launchpadFees;
            if (amt == 0) continue;
            any = true;
            qs[i].launchpadFees = 0;
            _transfer(qs[i].token, to, amt);
            emit LaunchpadFeesClaimed(launchId, to, qs[i].token, amt);
        }
        if (!any) revert NothingToClaim();
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    function launchOf(uint256 launchId) external view returns (LaunchConfig memory) {
        return _launches[launchId];
    }

    function quotesOf(uint256 launchId) external view returns (QuoteAsset[] memory) {
        return _quotes[launchId];
    }

    function currentBuyFeeBps(uint256 launchId, address quoteToken)
        external
        view
        returns (uint256)
    {
        LaunchConfig storage cfg = _loadLaunch(launchId);
        uint8 slot = _quoteSlot[launchId][quoteToken];
        if (slot == 0) revert UnknownToken();
        return _currentLaunchFeeBps(cfg, _quotes[launchId][slot - 1]) + cfg.launchpadFeeBps;
    }

    /// @notice The fixed sale price: normalized quote progress (WAD = the whole raise) per raw
    /// `newToken`, scaled by `WAD`. In quote token `i` one raw `newToken` costs
    /// `target_i / (quoteWeightWad_i / WAD) / saleAllocation`.
    function salePriceWad(uint256 launchId) external view returns (uint256) {
        return WAD.fullMulDiv(WAD, _loadLaunch(launchId).saleAllocation);
    }

    // -------------------------------------------------------------------------
    // Internal Initialization
    // -------------------------------------------------------------------------

    function _validateLaunchParams(LaunchParams calldata p, DaoPostConfig calldata daoCfg)
        internal
        view
    {
        uint256 n = p.tokens.length;
        if (n < 2 || n > 8 || p.weights.length != n || p.quoteTargets.length != n) {
            revert InvalidConfig();
        }
        if (p.deadline <= block.timestamp) revert InvalidConfig();
        if (p.lpRecipient == address(0) || p.lpRecipient == address(this)) {
            revert ZeroAddress();
        }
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
        if (
            p.lpQuoteBps < MIN_LP_QUOTE_BPS
                || uint256(p.lpQuoteBps) + p.bufferQuoteBps + p.treasuryQuoteBps != BPS
        ) revert InvalidConfig();
        if (p.bufferQuoteBps != 0 && p.postHookMode != PostHookMode.DAO_TREASURY) {
            revert InvalidConfig();
        }
        if (p.minGraduationBps >= BPS) revert InvalidConfig();
        if (
            p.baseFeeBps > MAX_BASE_FEE_BPS || p.sellFeeBps > MAX_BASE_FEE_BPS
                || p.startFeeBps > MAX_START_FEE_BPS
        ) {
            revert InvalidConfig();
        }
        if (p.startFeeBps < p.baseFeeBps || p.maxImbalanceFeeBps > MAX_IMBALANCE_FEE_BPS) {
            revert InvalidConfig();
        }
        if (p.saleAllocation == 0 || p.saleAllocation > type(uint112).max) {
            revert InvalidConfig();
        }
        if (
            p.initialShares != 0
                && (p.initialShares < MIN_START_SHARES || p.initialShares > type(uint128).max)
        ) revert InvalidConfig();

        if (p.postHookMode == PostHookMode.DAO_TREASURY) {
            if (p.postHook == address(0) || daoCfg.daoManager == address(0)) {
                revert ZeroAddress();
            }
            if (daoCfg.maxPerSwap.length != n || daoCfg.maxPerDay.length != n) {
                revert InvalidConfig();
            }
        } else if (p.postHookMode == PostHookMode.CUSTOM_CALLBACK) {
            if (p.postHook == address(0)) revert ZeroAddress();
        }
    }

    function _initQuotesAndCurve(
        uint256 launchId,
        LaunchConfig storage cfg,
        LaunchParams calldata p
    ) internal {
        uint256 newWeight = _initQuotes(launchId, cfg, p);
        _initCurve(cfg, p, newWeight);
    }

    function _initQuotes(uint256 launchId, LaunchConfig storage cfg, LaunchParams calldata p)
        internal
        returns (uint256 newWeight)
    {
        uint256 n = p.tokens.length;
        bool foundNew;
        for (uint256 i; i < n; i++) {
            if (p.tokens[i] == p.newToken) {
                foundNew = true;
                cfg.newIndex = uint8(i);
                newWeight = p.weights[i];
                cfg.newWeight = uint64(newWeight);
                if (p.quoteTargets[i] != 0) revert InvalidConfig();
            } else if (p.quoteTargets[i] == 0 || p.quoteTargets[i] > type(uint112).max) {
                revert InvalidConfig();
            }
        }
        if (!foundNew) revert UnknownToken();

        uint256 quoteWeightTotal = WAD - newWeight;
        uint256 minLpScale = p.minGraduationBps == 0 ? BPS : p.minGraduationBps;
        for (uint256 i; i < n; i++) {
            if (i == cfg.newIndex) continue;
            address tok = p.tokens[i];
            uint128 target = p.quoteTargets[i];
            // Pre-verify minimum `IndexPool.start()` balance even at soft-cap + lpQuoteBps.
            uint256 minStartAmt =
                uint256(target).fullMulDiv(minLpScale, BPS).fullMulDiv(p.lpQuoteBps, BPS);
            if (minStartAmt < _minPoolStartRaw(tok)) revert InvalidConfig();

            _quotes[launchId].push(
                QuoteAsset({
                    token: tok,
                    poolIndex: uint8(i),
                    quoteWeightWad: uint64(p.weights[i].fullMulDiv(WAD, quoteWeightTotal)),
                    target: target,
                    raised: 0,
                    accruedFees: 0,
                    launchpadFees: 0
                })
            );
            _quoteSlot[launchId][tok] = uint8(_quotes[launchId].length);
        }
    }

    /// Every buy pays the same price, `target / saleAllocation`, and the pool opens at it: the
    /// LP reserve is the `newToken` that prices `lpQuoteBps` of the raise at that same price.
    function _initCurve(LaunchConfig storage cfg, LaunchParams calldata p, uint256 newWeight)
        internal
    {
        uint256 lpRes = uint256(p.saleAllocation)
            .fullMulDiv(p.lpQuoteBps, BPS)
            .fullMulDiv(newWeight, WAD - newWeight);
        // Checked at the soft cap too, where only that share of the reserve starts the pool.
        uint256 minLpScale = p.minGraduationBps == 0 ? BPS : p.minGraduationBps;
        if (
            lpRes.fullMulDiv(minLpScale, BPS) < _minPoolStartRaw(p.newToken)
                || lpRes > type(uint128).max
        ) revert InvalidConfig();

        cfg.saleAllocation = p.saleAllocation;
        cfg.remainingSale = p.saleAllocation;
        cfg.lpReserve = uint128(lpRes);
    }

    function _storeDaoConfig(
        uint256 launchId,
        address[] calldata tokens,
        DaoPostConfig calldata d
    ) internal {
        _daoConfigs[launchId] = DaoStoredConfig({
            daoManager: d.daoManager,
            recipient: d.recipient,
            mode: d.mode,
            absorptionBps: d.absorptionBps,
            maxPremiumBps: d.maxPremiumBps,
            rewardSplitBps: d.rewardSplitBps,
            twapWindow: d.twapWindow,
            stakeLpInHook: d.stakeLpInHook,
            autoHarvest: d.autoHarvest,
            minHarvestBps: d.minHarvestBps
        });
        for (uint256 i; i < tokens.length; i++) {
            if (d.maxPerSwap[i] > d.maxPerDay[i]) revert InvalidConfig();
            if (d.maxPerDay[i] != 0) {
                _daoMaxSwap[launchId][tokens[i]] = d.maxPerSwap[i];
                _daoMaxDay[launchId][tokens[i]] = d.maxPerDay[i];
            }
        }
    }

    // -------------------------------------------------------------------------
    // Internal Curve & Fee Math
    // -------------------------------------------------------------------------

    function _currentLaunchFeeBps(LaunchConfig storage cfg, QuoteAsset storage qa)
        internal
        view
        returns (uint256)
    {
        uint256 base = cfg.baseFeeBps;
        uint256 start = cfg.startFeeBps;
        uint256 dur = cfg.feeDecayDuration;
        uint256 feeBps = base;
        if (start > base && dur != 0) {
            uint256 elapsed = block.timestamp - cfg.startTime;
            if (elapsed < dur) {
                feeBps = base + (start - base) * (dur - elapsed) / dur;
            }
        }

        if (cfg.maxImbalanceFeeBps != 0) {
            uint256 fillRatio = uint256(qa.raised).fullMulDiv(WAD, qa.target);
            uint256 u = cfg.progressU;
            if (fillRatio > u) {
                feeBps += uint256(cfg.maxImbalanceFeeBps).fullMulDiv(fillRatio - u, WAD);
            }
        }
        return feeBps;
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

    function _recomputeProgress(uint256 launchId)
        internal
        view
        returns (uint256 totalU, bool allFilled)
    {
        QuoteAsset[] storage qs = _quotes[launchId];
        allFilled = true;
        for (uint256 i; i < qs.length; i++) {
            uint256 r = qs[i].raised;
            uint256 t = qs[i].target;
            if (r < t) allFilled = false;
            totalU += uint256(qs[i].quoteWeightWad).fullMulDiv(r, t);
        }
        if (allFilled || totalU > WAD) totalU = WAD;
    }

    function _minFillRatio(uint256 launchId)
        internal
        view
        returns (uint256 fMinWad, bool allFilled)
    {
        QuoteAsset[] storage qs = _quotes[launchId];
        fMinWad = WAD;
        allFilled = true;
        for (uint256 i; i < qs.length; i++) {
            uint256 r = qs[i].raised;
            uint256 t = qs[i].target;
            if (r < t) allFilled = false;
            uint256 f = r.fullMulDiv(WAD, t);
            if (f < fMinWad) fMinWad = f;
        }
    }

    /// `newToken` for `amount` of a quote token at the sale price: that token's weighted share
    /// of the allocation, pro rata to its target.
    function _newFor(LaunchConfig storage cfg, QuoteAsset storage qa, uint256 amount, bool up)
        internal
        view
        returns (uint256)
    {
        uint256 num = uint256(cfg.saleAllocation) * qa.quoteWeightWad;
        uint256 den = uint256(qa.target) * WAD;
        return up ? num.fullMulDivUp(amount, den) : num.fullMulDiv(amount, den);
    }

    // -------------------------------------------------------------------------
    // Internal Graduation & Post-Hook Activation
    // -------------------------------------------------------------------------

    function _graduate(uint256 launchId, LaunchConfig storage cfg, uint256 fGrad) internal {
        cfg.state = LaunchState.GRADUATED;
        tokenGraduated[cfg.newToken] = true;
        cfg.progressU = fGrad;

        (uint256[] memory amounts, uint256 lpNew, uint256 minScaledBal) =
            _prepareStartAmounts(launchId, cfg);

        // Start IndexPool at exact target weights and the sale price.
        uint256 shares =
            cfg.initialShares != 0 ? cfg.initialShares : _defaultShares(minScaledBal);
        address pool = cfg.indexPool;
        address[] memory poolToks = IIndexPool(pool).tokens();
        for (uint256 i; i < poolToks.length; i++) {
            _approve(poolToks[i], pool, amounts[i]);
        }
        IIndexPool(pool).start(amounts, shares, block.timestamp);
        uint256 idxBal = SafeTransferLib.balanceOf(pool, address(this));

        // Handle any unused NEW tokens on soft-cap graduation (burn to DEAD or return to creator).
        uint256 unusedNew = (uint256(cfg.lpReserve) + cfg.remainingSale) - lpNew;
        cfg.remainingSale = 0;
        if (unusedNew != 0) {
            _transfer(cfg.newToken, cfg.burnUnsold ? DEAD : cfg.creator, unusedNew);
        }

        // Activate post-launch hook & route remaining raised quote split + buy fees.
        _activatePostHookAndRouteExtras(launchId, cfg, amounts, idxBal);

        emit Graduated(launchId, pool, fGrad, lpNew, idxBal);
    }

    function _prepareStartAmounts(uint256 launchId, LaunchConfig storage cfg)
        internal
        view
        returns (uint256[] memory amounts, uint256 lpNew, uint256 minScaledBal)
    {
        amounts = new uint256[](cfg.tokenCount);
        minScaledBal = type(uint256).max;

        QuoteAsset[] storage qs = _quotes[launchId];
        for (uint256 i; i < qs.length; i++) {
            uint256 lpQuote = _matched(cfg, qs[i]).fullMulDiv(cfg.lpQuoteBps, BPS);
            amounts[qs[i].poolIndex] = lpQuote;
            uint256 scaled = lpQuote * (10 ** (18 - IERC20Decimals(qs[i].token).decimals()));
            if (scaled < minScaledBal) minScaledBal = scaled;
        }

        // Same price at any fill: the reserve scales with the matched share of the raise.
        lpNew = uint256(cfg.lpReserve).fullMulDiv(cfg.progressU, WAD);
        amounts[cfg.newIndex] = lpNew;
        uint256 scaledNew = lpNew * (10 ** (18 - IERC20Decimals(cfg.newToken).decimals()));
        if (scaledNew < minScaledBal) minScaledBal = scaledNew;
    }

    function _activatePostHookAndRouteExtras(
        uint256 launchId,
        LaunchConfig storage cfg,
        uint256[] memory startAmounts,
        uint256 idxBal
    ) internal {
        if (cfg.postHookMode == PostHookMode.DAO_TREASURY) {
            _activateDaoTreasuryHook(launchId, cfg, startAmounts, idxBal);
            return;
        }

        _routeNonDaoExtras(launchId, cfg, startAmounts);

        if (cfg.postHookMode == PostHookMode.CUSTOM_CALLBACK) {
            if (cfg.lpUnlockTime == 0) _transfer(cfg.indexPool, cfg.lpRecipient, idxBal);
            else lockedLp[launchId] = idxBal;
            IPostLaunchInitializer(cfg.postHook)
                .onLaunchGraduated(cfg.indexPool, idxBal, _customInitData[launchId]);
            return;
        }

        // PostHookMode.NONE
        if (cfg.lpUnlockTime == 0) _transfer(cfg.indexPool, cfg.lpRecipient, idxBal);
        else lockedLp[launchId] = idxBal;
    }

    function _activateDaoTreasuryHook(
        uint256 launchId,
        LaunchConfig storage cfg,
        uint256[] memory startAmounts,
        uint256 idxBal
    ) internal {
        DaoTreasuryHook daoHook = DaoTreasuryHook(cfg.postHook);
        DaoStoredConfig storage d = _daoConfigs[launchId];
        address pool = cfg.indexPool;

        daoHook.configurePool(
            pool,
            DaoTreasuryHook.ConfigParams({
                manager: address(this),
                daoToken: cfg.newToken,
                recipient: d.recipient,
                mode: d.mode,
                absorptionBps: d.absorptionBps,
                maxPremiumBps: d.maxPremiumBps,
                rewardSplitBps: d.rewardSplitBps,
                twapWindow: d.twapWindow
            })
        );

        _fundDaoHookExtras(launchId, cfg, daoHook, startAmounts);

        if (d.stakeLpInHook) {
            _approve(pool, address(daoHook), idxBal);
            daoHook.stakeShares(pool, idxBal);
            if (cfg.lpUnlockTime == PERMANENT_LOCK) {
                daoHook.lockSharesPermanently(pool);
            } else if (cfg.lpUnlockTime > block.timestamp) {
                daoHook.lockShares(pool, cfg.lpUnlockTime);
            }
            if (d.autoHarvest) daoHook.setAutoHarvest(pool, true, d.minHarvestBps);
        } else if (cfg.lpUnlockTime == 0) {
            _transfer(pool, cfg.lpRecipient, idxBal);
        } else {
            lockedLp[launchId] = idxBal;
        }

        daoHook.nominateManager(pool, d.daoManager);
    }

    function _fundDaoHookExtras(
        uint256 launchId,
        LaunchConfig storage cfg,
        DaoTreasuryHook daoHook,
        uint256[] memory startAmounts
    ) internal {
        QuoteAsset[] storage qs = _quotes[launchId];
        address pool = cfg.indexPool;
        uint256 nonLpBps = uint256(cfg.bufferQuoteBps) + cfg.treasuryQuoteBps;

        for (uint256 i; i < qs.length; i++) {
            address tok = qs[i].token;
            uint128 maxDay = _daoMaxDay[launchId][tok];
            if (maxDay != 0) {
                daoHook.setTokenBudget(pool, tok, _daoMaxSwap[launchId][tok], maxDay);
            }

            // Split non-LP raised quote tokens between DaoTreasuryHook buffer and treasuryRecipient.
            uint256 rest = _matched(cfg, qs[i]) - startAmounts[qs[i].poolIndex];
            uint256 toBuf;
            uint256 toTreas;
            if (rest != 0) {
                toBuf = nonLpBps == 0 ? rest : rest.fullMulDiv(cfg.bufferQuoteBps, nonLpBps);
                toTreas = rest - toBuf;
            }

            // Settle buy fees: protocol cut -> protocol, remainder -> DaoTreasuryHook buffer!
            uint256 fees = qs[i].accruedFees;
            if (fees != 0) {
                qs[i].accruedFees = 0;
                uint256 protoCut = fees.fullMulDiv(PROTOCOL_FEE_BPS, BPS);
                if (protoCut != 0) _transfer(tok, protocol, protoCut);
                toBuf += fees - protoCut;
            }

            if (toBuf != 0) {
                _approve(tok, address(daoHook), toBuf);
                daoHook.fund(pool, tok, toBuf);
            }
            if (toTreas != 0) _transfer(tok, cfg.treasuryRecipient, toTreas);
        }
    }

    function _routeNonDaoExtras(
        uint256 launchId,
        LaunchConfig storage cfg,
        uint256[] memory startAmounts
    ) internal {
        QuoteAsset[] storage qs = _quotes[launchId];
        for (uint256 i; i < qs.length; i++) {
            address tok = qs[i].token;
            uint256 toTreas = _matched(cfg, qs[i]) - startAmounts[qs[i].poolIndex];
            uint256 fees = qs[i].accruedFees;
            if (fees != 0) {
                qs[i].accruedFees = 0;
                uint256 protoCut = fees.fullMulDiv(PROTOCOL_FEE_BPS, BPS);
                if (protoCut != 0) _transfer(tok, protocol, protoCut);
                toTreas += fees - protoCut;
            }
            if (toTreas != 0) _transfer(tok, cfg.treasuryRecipient, toTreas);
        }
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    function _loadLaunch(uint256 launchId) internal view returns (LaunchConfig storage cfg) {
        if (launchId >= launchCount) revert UnknownLaunch();
        cfg = _launches[launchId];
    }

    function _pullExact(address token, address from, uint256 amount) internal {
        uint256 before = SafeTransferLib.balanceOf(token, address(this));
        SafeTransferLib.safeTransferFrom(token, from, address(this), amount);
        if (SafeTransferLib.balanceOf(token, address(this)) != before + amount) {
            revert TransferMismatch();
        }
    }

    function _transfer(address token, address to, uint256 amount) internal {
        SafeTransferLib.safeTransfer(token, to, amount);
    }

    function _approve(address token, address spender, uint256 amount) internal {
        SafeTransferLib.safeApprove(token, spender, amount);
    }

    /// ERC-20 transfer whose failure is ignored instead of bubbled.
    function _tryTransfer(address token, address to, uint256 amount) internal {
        (bool ok,) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        ok;
    }

    function _minPoolStartRaw(address token) internal view returns (uint256) {
        uint256 scale = 10 ** (18 - IERC20Decimals(token).decimals());
        uint256 minRaw = MIN_BALANCE_WAD / scale;
        if (minRaw == 0) minRaw = 1;
        return 1000 * minRaw;
    }

    function _defaultShares(uint256 minScaledBal) internal pure returns (uint256) {
        if (minScaledBal < MIN_START_SHARES) return MIN_START_SHARES;
        if (minScaledBal > type(uint128).max) return type(uint128).max;
        return minScaledBal;
    }
}
