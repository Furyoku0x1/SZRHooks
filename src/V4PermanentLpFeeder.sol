// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { DaoTreasuryHook } from "./DaoTreasuryHook.sol";
import {
    IV4PoolManager,
    IV4UnlockCallback,
    IWETH,
    V4ModifyLiquidityParams,
    V4PoolKey
} from "./interfaces/IV4PoolManager.sol";

/// @notice Companion contract that holds time-locked or permanent Uniswap v4 LP positions and
/// pipes 100% of their accrued v4 swap fees directly into `DaoTreasuryHook.fund()` to self-fund
/// multi-currency dip buybacks without touching LP principal.
/// @dev Position governance follows `DaoTreasuryHook.configOf(indexPool).manager` automatically.
/// Anyone may call `collectAndFund(id, hookData)` permissionlessly. Native ETH (`address(0)`)
/// fees are automatically wrapped into `weth` before routing into `DaoTreasuryHook`.
contract V4PermanentLpFeeder is IV4UnlockCallback, ReentrancyGuardTransient {
    uint64 public constant PERMANENT_LOCK = type(uint64).max;
    int24 internal constant MIN_TICK = -887_272;
    int24 internal constant MAX_TICK = 887_272;
    uint160 internal constant AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG = 1 << 1;
    uint160 internal constant AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG = 1 << 0;

    uint8 internal constant ACTION_ADD = 1;
    uint8 internal constant ACTION_REMOVE = 2;
    uint8 internal constant ACTION_COLLECT = 3;

    struct Position {
        address indexPool;
        address fallbackRecipient;
        uint64 unlockTime;
        uint128 liquidity;
        V4PoolKey key;
        int24 tickLower;
        int24 tickUpper;
    }

    struct CallbackArgs {
        uint8 action;
        uint256 id;
        address payer;
        uint128 liquidityDelta;
        uint256 bound0;
        uint256 bound1;
        uint256 ethSent;
        bytes hookData;
    }

    IV4PoolManager public immutable poolManager;
    DaoTreasuryHook public immutable hook;
    IWETH public immutable weth;

    uint256 public positionCount;
    mapping(uint256 id => Position) internal _positions;

    bytes32 internal transient expectedCallback;

    error ZeroAddress();
    error NotManager();
    error NotPoolManager();
    error UnexpectedCallback();
    error UnexpectedEther();
    error UnknownPosition();
    error InvalidPool();
    error InvalidRange();
    error InvalidLock();
    error InvalidRecipient();
    error InvalidDelta();
    error ZeroAmount();
    error InsufficientLiquidity();
    error PositionLocked();
    error DeadlinePassed();
    error AboveMaximum();
    error BelowMinimum();
    error InsufficientEth();
    error TransferMismatch();

    event PositionCreated(
        uint256 indexed id,
        address indexed indexPool,
        address currency0,
        address currency1,
        int24 tickLower,
        int24 tickUpper,
        uint64 unlockTime
    );
    event PositionLockedUntil(uint256 indexed id, uint64 unlockTime);
    event FallbackRecipientSet(uint256 indexed id, address indexed recipient);
    event LiquidityAdded(
        uint256 indexed id, uint128 liquidityDelta, uint256 amount0, uint256 amount1
    );
    event LiquidityRemoved(
        uint256 indexed id, uint128 liquidityDelta, uint256 amount0, uint256 amount1
    );
    event FeesCollectedAndFunded(uint256 indexed id, uint256 fees0, uint256 fees1);

    /// @param poolManager_ Uniswap v4 PoolManager address on this chain.
    /// @param hook_ Target `DaoTreasuryHook` contract.
    /// @param weth_ Optional wrapped native token for wrapping native ETH v4 fees (may be 0 if
    /// native ETH pools are not used).
    constructor(IV4PoolManager poolManager_, DaoTreasuryHook hook_, IWETH weth_) {
        if (address(poolManager_) == address(0) || address(hook_) == address(0)) {
            revert ZeroAddress();
        }
        poolManager = poolManager_;
        hook = hook_;
        weth = weth_;
    }

    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }

    /// @dev Accepts native ETH only from `poolManager` (during `take`).
    receive() external payable {
        if (msg.sender != address(poolManager)) revert UnexpectedEther();
    }

    // -------------------------------------------------------------------------
    // Position Creation & Locking
    // -------------------------------------------------------------------------

    /// @notice Registers a Uniswap v4 LP position linked to `indexPool` on `DaoTreasuryHook`.
    /// @param unlockTime `0` = unlocked, future timestamp = time-locked, `PERMANENT_LOCK` = locked
    /// forever (principal can never be removed; fees always flow to `DaoTreasuryHook`).
    function createPosition(
        address indexPool,
        V4PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        uint64 unlockTime,
        address fallbackRecipient
    ) external nonReentrant returns (uint256 id) {
        _onlyPoolManagerRole(indexPool);
        if (fallbackRecipient == address(0) || fallbackRecipient == address(this)) {
            revert InvalidRecipient();
        }
        _validatePoolAndRange(indexPool, key, tickLower, tickUpper);
        if (unlockTime != 0 && unlockTime != PERMANENT_LOCK && unlockTime <= block.timestamp) {
            revert InvalidLock();
        }

        id = positionCount++;
        _positions[id] = Position({
            indexPool: indexPool,
            fallbackRecipient: fallbackRecipient,
            unlockTime: unlockTime,
            liquidity: 0,
            key: key,
            tickLower: tickLower,
            tickUpper: tickUpper
        });

        emit PositionCreated(
            id, indexPool, key.currency0, key.currency1, tickLower, tickUpper, unlockTime
        );
    }

    /// @notice Time-locks a position until `unlockTime` (or `PERMANENT_LOCK`). Can only extend.
    function lockPosition(uint256 id, uint64 unlockTime) external nonReentrant {
        Position storage pos = _loadPosition(id);
        _onlyPoolManagerRole(pos.indexPool);
        if (unlockTime <= block.timestamp || unlockTime <= pos.unlockTime) {
            revert InvalidLock();
        }
        pos.unlockTime = unlockTime;
        emit PositionLockedUntil(id, unlockTime);
    }

    /// @notice Permanently and irreversibly locks a v4 LP position. Principal can never be removed.
    function lockPositionPermanently(uint256 id) external nonReentrant {
        Position storage pos = _loadPosition(id);
        _onlyPoolManagerRole(pos.indexPool);
        if (pos.unlockTime == PERMANENT_LOCK) revert InvalidLock();
        pos.unlockTime = PERMANENT_LOCK;
        emit PositionLockedUntil(id, PERMANENT_LOCK);
    }

    /// @notice Updates the fallback recipient for fee tokens not belonging to `indexPool`.
    function setFallbackRecipient(uint256 id, address fallbackRecipient) external nonReentrant {
        Position storage pos = _loadPosition(id);
        _onlyPoolManagerRole(pos.indexPool);
        if (fallbackRecipient == address(0) || fallbackRecipient == address(this)) {
            revert InvalidRecipient();
        }
        pos.fallbackRecipient = fallbackRecipient;
        emit FallbackRecipientSet(id, fallbackRecipient);
    }

    // -------------------------------------------------------------------------
    // Liquidity & Permissionless Fee Collection
    // -------------------------------------------------------------------------

    /// @notice Adds principal liquidity to position `id`. Any fees already accrued on the position
    /// are simultaneously collected and routed to `DaoTreasuryHook`. Manager only.
    function addLiquidity(
        uint256 id,
        uint128 liquidityDelta,
        uint256 max0,
        uint256 max1,
        uint256 deadline,
        bytes calldata hookData
    ) external payable nonReentrant returns (uint256 amount0, uint256 amount1) {
        if (block.timestamp > deadline) revert DeadlinePassed();
        if (liquidityDelta == 0) revert ZeroAmount();

        Position storage pos = _loadPosition(id);
        _onlyPoolManagerRole(pos.indexPool);
        if (pos.key.currency0 != address(0) && msg.value != 0) revert UnexpectedEther();

        bytes memory res = _unlock(
            CallbackArgs({
                action: ACTION_ADD,
                id: id,
                payer: msg.sender,
                liquidityDelta: liquidityDelta,
                bound0: max0,
                bound1: max1,
                ethSent: msg.value,
                hookData: hookData
            })
        );

        uint256 fees0;
        uint256 fees1;
        (amount0, amount1, fees0, fees1) = abi.decode(res, (uint256, uint256, uint256, uint256));

        if (pos.key.currency0 == address(0) && msg.value > amount0) {
            SafeTransferLib.safeTransferETH(msg.sender, msg.value - amount0);
        }

        _routeFees(pos, fees0, fees1);
        emit LiquidityAdded(id, liquidityDelta, amount0, amount1);
        if (fees0 != 0 || fees1 != 0) emit FeesCollectedAndFunded(id, fees0, fees1);
    }

    /// @notice Removes unlocked principal liquidity to `to` and routes any accrued fees to
    /// `DaoTreasuryHook`. Reverts `PositionLocked()` while `block.timestamp < unlockTime`.
    function removeLiquidity(
        uint256 id,
        uint128 liquidityDelta,
        uint256 min0,
        uint256 min1,
        address to,
        uint256 deadline,
        bytes calldata hookData
    ) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        if (block.timestamp > deadline) revert DeadlinePassed();
        if (liquidityDelta == 0) revert ZeroAmount();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();

        Position storage pos = _loadPosition(id);
        _onlyPoolManagerRole(pos.indexPool);
        if (block.timestamp < pos.unlockTime) revert PositionLocked();
        if (liquidityDelta > pos.liquidity) revert InsufficientLiquidity();

        bytes memory res = _unlock(
            CallbackArgs({
                action: ACTION_REMOVE,
                id: id,
                payer: address(0),
                liquidityDelta: liquidityDelta,
                bound0: min0,
                bound1: min1,
                ethSent: 0,
                hookData: hookData
            })
        );

        uint256 fees0;
        uint256 fees1;
        (amount0, amount1, fees0, fees1) = abi.decode(res, (uint256, uint256, uint256, uint256));

        if (amount0 != 0) _sendAsset(pos.key.currency0, to, amount0);
        if (amount1 != 0) _sendAsset(pos.key.currency1, to, amount1);

        _routeFees(pos, fees0, fees1);
        emit LiquidityRemoved(id, liquidityDelta, amount0, amount1);
        if (fees0 != 0 || fees1 != 0) emit FeesCollectedAndFunded(id, fees0, fees1);
    }

    /// @notice Permissionlessly collects accrued Uniswap v4 swap fees from position `id` (leaving
    /// 100% of principal untouched) and pipes them directly into `DaoTreasuryHook`.
    function collectAndFund(uint256 id, bytes calldata hookData)
        external
        nonReentrant
        returns (uint256 fees0, uint256 fees1)
    {
        Position storage pos = _loadPosition(id);
        if (pos.liquidity == 0) revert InsufficientLiquidity();

        bytes memory res = _unlock(
            CallbackArgs({
                action: ACTION_COLLECT,
                id: id,
                payer: address(0),
                liquidityDelta: 0,
                bound0: 0,
                bound1: 0,
                ethSent: 0,
                hookData: hookData
            })
        );

        (fees0, fees1) = abi.decode(res, (uint256, uint256));
        _routeFees(pos, fees0, fees1);
        if (fees0 != 0 || fees1 != 0) emit FeesCollectedAndFunded(id, fees0, fees1);
    }

    function positionOf(uint256 id) external view returns (Position memory) {
        return _positions[id];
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
        if (args.action == ACTION_ADD) return _onAdd(args);
        if (args.action == ACTION_REMOVE) return _onRemove(args);
        if (args.action == ACTION_COLLECT) return _onCollect(args);
        revert UnexpectedCallback();
    }

    function _onAdd(CallbackArgs memory args) internal returns (bytes memory) {
        Position storage pos = _positions[args.id];
        (int256 delta, int256 fees) = poolManager.modifyLiquidity(
            pos.key,
            V4ModifyLiquidityParams({
                tickLower: pos.tickLower,
                tickUpper: pos.tickUpper,
                liquidityDelta: int256(uint256(args.liquidityDelta)),
                salt: bytes32(args.id + 1)
            }),
            args.hookData
        );

        (uint256 paid0, uint256 paid1) =
            _checkAddPrincipal(delta, fees, args.bound0, args.bound1);
        (int128 d0, int128 d1) = _unpack(delta);
        _settleAddSide(pos.key.currency0, args.payer, paid0, d0, args.ethSent);
        _settleAddSide(pos.key.currency1, args.payer, paid1, d1, 0);

        pos.liquidity += args.liquidityDelta;
        (int128 f0, int128 f1) = _unpack(fees);
        return abi.encode(paid0, paid1, uint256(uint128(f0)), uint256(uint128(f1)));
    }

    function _checkAddPrincipal(int256 delta, int256 fees, uint256 max0, uint256 max1)
        internal
        pure
        returns (uint256 paid0, uint256 paid1)
    {
        (int128 d0, int128 d1) = _unpack(delta);
        (int128 f0, int128 f1) = _unpack(fees);
        if (f0 < 0 || f1 < 0) revert InvalidDelta();
        int256 p0 = int256(d0) - int256(f0);
        int256 p1 = int256(d1) - int256(f1);
        if (p0 > 0 || p1 > 0) revert InvalidDelta();
        paid0 = uint256(-p0);
        paid1 = uint256(-p1);
        if (paid0 > max0 || paid1 > max1) revert AboveMaximum();
    }

    function _onRemove(CallbackArgs memory args) internal returns (bytes memory) {
        Position storage pos = _positions[args.id];
        (int256 delta, int256 fees) = poolManager.modifyLiquidity(
            pos.key,
            V4ModifyLiquidityParams({
                tickLower: pos.tickLower,
                tickUpper: pos.tickUpper,
                liquidityDelta: -int256(uint256(args.liquidityDelta)),
                salt: bytes32(args.id + 1)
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

        if (d0 > 0) _take(pos.key.currency0, uint128(d0));
        if (d1 > 0) _take(pos.key.currency1, uint128(d1));

        pos.liquidity -= args.liquidityDelta;
        return abi.encode(got0, got1, uint256(uint128(f0)), uint256(uint128(f1)));
    }

    function _onCollect(CallbackArgs memory args) internal returns (bytes memory) {
        Position storage pos = _positions[args.id];
        (int256 delta, int256 fees) = poolManager.modifyLiquidity(
            pos.key,
            V4ModifyLiquidityParams({
                tickLower: pos.tickLower,
                tickUpper: pos.tickUpper,
                liquidityDelta: 0,
                salt: bytes32(args.id + 1)
            }),
            args.hookData
        );

        (int128 d0, int128 d1) = _unpack(delta);
        (int128 f0, int128 f1) = _unpack(fees);
        if (f0 < 0 || f1 < 0) revert InvalidDelta();
        if (d0 != f0 || d1 != f1) revert InvalidDelta();

        if (d0 > 0) _take(pos.key.currency0, uint128(d0));
        if (d1 > 0) _take(pos.key.currency1, uint128(d1));

        return abi.encode(uint256(uint128(f0)), uint256(uint128(f1)));
    }

    // -------------------------------------------------------------------------
    // Internal Settlement & Fee Routing
    // -------------------------------------------------------------------------

    function _unlock(CallbackArgs memory args) internal returns (bytes memory) {
        bytes memory payload = abi.encode(args);
        expectedCallback = keccak256(payload);
        bytes memory res = poolManager.unlock(payload);
        if (expectedCallback != bytes32(0)) revert UnexpectedCallback();
        return res;
    }

    function _settleAddSide(
        address currency,
        address payer,
        uint256 paid,
        int128 delta,
        uint256 ethSent
    ) internal {
        if (currency == address(0)) {
            if (ethSent < paid) revert InsufficientEth();
        } else if (paid != 0) {
            uint256 before = SafeTransferLib.balanceOf(currency, address(this));
            SafeTransferLib.safeTransferFrom(currency, payer, address(this), paid);
            if (SafeTransferLib.balanceOf(currency, address(this)) != before + paid) {
                revert TransferMismatch();
            }
        }

        if (delta < 0) _pay(currency, uint256(-int256(delta)));
        else if (delta > 0) _take(currency, uint128(delta));
    }

    function _pay(address currency, uint256 amount) internal {
        if (currency == address(0)) {
            if (poolManager.settle{ value: amount }() != amount) revert TransferMismatch();
            return;
        }
        poolManager.sync(currency);
        SafeTransferLib.safeTransfer(currency, address(poolManager), amount);
        if (poolManager.settle() != amount) revert TransferMismatch();
    }

    function _take(address currency, uint256 amount) internal {
        uint256 before = _balance(currency);
        poolManager.take(currency, address(this), amount);
        if (_balance(currency) != before + amount) revert TransferMismatch();
    }

    function _routeFees(Position storage pos, uint256 fees0, uint256 fees1) internal {
        if (fees0 != 0) _routeSingleFee(pos, pos.key.currency0, fees0);
        if (fees1 != 0) _routeSingleFee(pos, pos.key.currency1, fees1);
    }

    function _routeSingleFee(Position storage pos, address currency, uint256 amount) internal {
        if (currency == address(0)) {
            weth.deposit{ value: amount }();
            currency = address(weth);
        }

        address indexPool = pos.indexPool;
        if (hook.tokenInfoOf(indexPool, currency).active) {
            SafeTransferLib.safeApprove(currency, address(hook), amount);
            try hook.fund(indexPool, currency, amount) {
                return;
            } catch {
                SafeTransferLib.safeApprove(currency, address(hook), 0);
            }
        }

        DaoTreasuryHook.PoolConfig memory cfg = hook.configOf(indexPool);
        if (currency == cfg.daoToken) {
            if (cfg.mode == DaoTreasuryHook.Mode.STAKE_REWARDS) {
                SafeTransferLib.safeApprove(currency, address(hook), amount);
                try hook.fundRewards(indexPool, amount) {
                    return;
                } catch {
                    SafeTransferLib.safeApprove(currency, address(hook), 0);
                }
            } else {
                SafeTransferLib.safeTransfer(currency, cfg.recipient, amount);
                return;
            }
        }

        SafeTransferLib.safeTransfer(currency, pos.fallbackRecipient, amount);
    }

    function _sendAsset(address currency, address to, uint256 amount) internal {
        if (currency == address(0)) SafeTransferLib.safeTransferETH(to, amount);
        else SafeTransferLib.safeTransfer(currency, to, amount);
    }

    function _validatePoolAndRange(
        address indexPool,
        V4PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper
    ) internal view {
        if (key.currency0 >= key.currency1 || key.tickSpacing <= 0) {
            revert InvalidPool();
        }
        if (key.currency0 == address(0) && address(weth) == address(0)) revert InvalidPool();

        uint160 hookFlags = uint160(key.hooks);
        if (
            hookFlags & AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG != 0
                || hookFlags & AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG != 0
        ) revert InvalidPool();

        if (tickLower >= tickUpper) revert InvalidRange();
        if (tickLower % key.tickSpacing != 0 || tickUpper % key.tickSpacing != 0) {
            revert InvalidRange();
        }
        int24 minUsable = (MIN_TICK / key.tickSpacing) * key.tickSpacing;
        int24 maxUsable = (MAX_TICK / key.tickSpacing) * key.tickSpacing;
        if (tickLower < minUsable || tickUpper > maxUsable) revert InvalidRange();

        // At least one currency (after mapping native ETH -> WETH) must belong to `indexPool`.
        address tok0 = key.currency0 == address(0) ? address(weth) : key.currency0;
        address tok1 = key.currency1;
        address daoTok = hook.configOf(indexPool).daoToken;
        bool match0 = tok0 == daoTok || hook.tokenInfoOf(indexPool, tok0).active;
        bool match1 = tok1 == daoTok || hook.tokenInfoOf(indexPool, tok1).active;
        if (!match0 && !match1) revert InvalidPool();
    }

    function _onlyPoolManagerRole(address indexPool) internal view {
        DaoTreasuryHook.PoolConfig memory cfg = hook.configOf(indexPool);
        if (cfg.daoToken == address(0)) revert InvalidPool();
        if (msg.sender != cfg.manager) revert NotManager();
    }

    function _loadPosition(uint256 id) internal view returns (Position storage pos) {
        if (id >= positionCount) revert UnknownPosition();
        pos = _positions[id];
    }

    function _balance(address currency) internal view returns (uint256) {
        if (currency == address(0)) return address(this).balance;
        return SafeTransferLib.balanceOf(currency, address(this));
    }

    /// @dev Unpacks Uniswap v4 `BalanceDelta` (`amount0` in upper 128 bits, `amount1` in lower).
    function _unpack(int256 delta) internal pure returns (int128 a0, int128 a1) {
        assembly ("memory-safe") {
            a0 := sar(128, delta)
            a1 := signextend(15, delta)
        }
    }
}
