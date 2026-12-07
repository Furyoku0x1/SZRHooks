// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { DaoTreasuryHook } from "../src/DaoTreasuryHook.sol";
import { V4PermanentLpFeeder } from "../src/V4PermanentLpFeeder.sol";
import { IIndexPoolFactory } from "../src/interfaces/IIndexPool.sol";
import {
    IV4PoolManager,
    IV4UnlockCallback,
    IWETH,
    V4ModifyLiquidityParams,
    V4PoolKey
} from "../src/interfaces/IV4PoolManager.sol";
import { IndexPool } from "./szr/IndexPool.sol";
import { IndexPoolFactory } from "./szr/IndexPoolFactory.sol";
import { MockLiquidity, MockToken } from "./DaoTreasuryHook.t.sol";

contract MockWETH is ERC20, IWETH {
    function name() public pure override returns (string memory) {
        return "Wrapped Ether";
    }

    function symbol() public pure override returns (string memory) {
        return "WETH";
    }

    function decimals() public pure override returns (uint8) {
        return 18;
    }

    function deposit() external payable override {
        _mint(msg.sender, msg.value);
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Faithful minimal Uniswap v4 PoolManager harness implementing exact `unlock`,
/// `modifyLiquidity`, `sync`, `settle`, `take`, strict currency-delta settlement, and exact
/// `BalanceDelta` bit-packing (`amount0` upper 128 bits, `amount1` lower 128 bits).
contract MockV4PoolManager is IV4PoolManager {
    struct PosState {
        uint128 liquidity;
        uint128 fees0;
        uint128 fees1;
    }

    // Tracks open deltas during an active unlock session.
    bool internal unlocked;
    address internal syncedCurrency;
    uint256 internal syncedBalance;
    address[] internal touched;
    mapping(address currency => int256) internal deltas;
    mapping(bytes32 posId => PosState) public posStates;

    // Configurable principal ratio per unit of liquidity (1:1 by default), OR real sqrtPriceX96.
    mapping(bytes32 poolId => uint256) public rate0;
    mapping(bytes32 poolId => uint256) public rate1;
    mapping(bytes32 poolId => uint160) public sqrtPriceX96Of;
    mapping(bytes32 poolId => bool) public initialized;

    error AlreadyUnlocked();
    error NotUnlocked();
    error CurrencyNotSettled();
    error AlreadyInitialized();

    receive() external payable { }

    function initialize(V4PoolKey memory key, uint160 sqrtPriceX96)
        external
        override
        returns (int24)
    {
        bytes32 pid = keccak256(abi.encode(key));
        if (initialized[pid]) revert AlreadyInitialized();
        initialized[pid] = true;
        sqrtPriceX96Of[pid] = sqrtPriceX96;
        return 0;
    }

    function setRates(V4PoolKey calldata key, uint256 r0, uint256 r1) external {
        bytes32 pid = keccak256(abi.encode(key));
        rate0[pid] = r0;
        rate1[pid] = r1;
    }

    function accrueFees(
        address owner,
        V4PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        bytes32 salt,
        uint128 f0,
        uint128 f1
    ) external payable {
        bytes32 posId = _posId(owner, key, tickLower, tickUpper, salt);
        posStates[posId].fees0 += f0;
        posStates[posId].fees1 += f1;
        // Fund pool manager with the accrued fees so `take` can pay them out.
        if (f0 != 0) {
            if (key.currency0 == address(0)) {
                require(msg.value == f0, "eth fee mismatch");
            } else {
                SafeTransferLib.safeTransferFrom(key.currency0, msg.sender, address(this), f0);
            }
        }
        if (f1 != 0) {
            SafeTransferLib.safeTransferFrom(key.currency1, msg.sender, address(this), f1);
        }
    }

    function unlock(bytes calldata data) external override returns (bytes memory res) {
        if (unlocked) revert AlreadyUnlocked();
        unlocked = true;
        res = IV4UnlockCallback(msg.sender).unlockCallback(data);
        for (uint256 i; i < touched.length; i++) {
            address c = touched[i];
            if (deltas[c] != 0) revert CurrencyNotSettled();
        }
        delete touched;
        syncedCurrency = address(0);
        unlocked = false;
    }

    function modifyLiquidity(
        V4PoolKey memory key,
        V4ModifyLiquidityParams memory params,
        bytes calldata
    ) external override returns (int256 callerDelta, int256 feesAccrued) {
        if (!unlocked) revert NotUnlocked();
        PosState storage st =
            posStates[_posId(msg.sender, key, params.tickLower, params.tickUpper, params.salt)];

        (int128 p0, int128 p1) = _applyLiquidity(st, key, params.liquidityDelta);
        int128 f0 = int128(st.fees0);
        int128 f1 = int128(st.fees1);
        st.fees0 = 0;
        st.fees1 = 0;

        _accountDelta(key.currency0, p0 + f0);
        _accountDelta(key.currency1, p1 + f1);

        callerDelta = _pack(p0 + f0, p1 + f1);
        feesAccrued = _pack(f0, f1);
    }

    function _applyLiquidity(PosState storage st, V4PoolKey memory key, int256 liquidityDelta)
        internal
        returns (int128 p0, int128 p1)
    {
        bytes32 pid = keccak256(abi.encode(key));
        uint256 a0;
        uint256 a1;
        uint256 absL = liquidityDelta >= 0 ? uint256(liquidityDelta) : uint256(-liquidityDelta);
        if (initialized[pid]) {
            uint256 sp = sqrtPriceX96Of[pid];
            uint256 q96 = 1 << 96;
            // Exact full-range Uniswap v4 token amounts: amount0 = L * Q96 / sqrtP, amount1 = L * sqrtP / Q96
            a0 = (absL * q96) / sp;
            a1 = (absL * sp) / q96;
        } else {
            uint256 r0 = rate0[pid] == 0 ? 1 : rate0[pid];
            uint256 r1 = rate1[pid] == 0 ? 1 : rate1[pid];
            a0 = absL * r0;
            a1 = absL * r1;
        }

        if (liquidityDelta > 0) {
            st.liquidity += uint128(absL);
            p0 = -int128(uint128(a0));
            p1 = -int128(uint128(a1));
        } else if (liquidityDelta < 0) {
            st.liquidity -= uint128(absL);
            p0 = int128(uint128(a0));
            p1 = int128(uint128(a1));
        }
    }

    function sync(address currency) external override {
        if (!unlocked) revert NotUnlocked();
        syncedCurrency = currency;
        syncedBalance = currency == address(0)
            ? address(this).balance
            : SafeTransferLib.balanceOf(currency, address(this));
    }

    function settle() external payable override returns (uint256 paid) {
        if (!unlocked) revert NotUnlocked();
        if (msg.value != 0) {
            paid = msg.value;
            _accountDelta(address(0), int256(paid));
            return paid;
        }
        address c = syncedCurrency;
        uint256 bal = SafeTransferLib.balanceOf(c, address(this));
        paid = bal - syncedBalance;
        syncedCurrency = address(0);
        _accountDelta(c, int256(paid));
    }

    function take(address currency, address to, uint256 amount) external override {
        if (!unlocked) revert NotUnlocked();
        _accountDelta(currency, -int256(amount));
        if (currency == address(0)) SafeTransferLib.safeTransferETH(to, amount);
        else SafeTransferLib.safeTransfer(currency, to, amount);
    }

    function _accountDelta(address currency, int256 delta) internal {
        if (delta == 0) return;
        if (deltas[currency] == 0) touched.push(currency);
        deltas[currency] += delta;
    }

    function _posId(
        address owner,
        V4PoolKey memory key,
        int24 tickLower,
        int24 tickUpper,
        bytes32 salt
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(owner, key, tickLower, tickUpper, salt));
    }

    function _pack(int128 a0, int128 a1) internal pure returns (int256 packed) {
        assembly ("memory-safe") {
            packed := or(shl(128, a0), and(sub(shl(128, 1), 1), a1))
        }
    }
}

contract V4PermanentLpFeederTest is Test {
    uint256 internal constant SWAP_FEE = 3e15;
    uint32 internal constant HOOK_GAS = 600_000;
    uint32 internal constant TWAP_WINDOW = 1 hours;
    address internal constant BURN = 0x000000000000000000000000000000000000dEaD;

    MockLiquidity internal liquidity;
    IndexPoolFactory internal factory;
    DaoTreasuryHook internal hook;
    MockV4PoolManager internal v4pm;
    V4PermanentLpFeeder internal feeder;

    MockToken internal dao;
    MockToken internal usdc;
    MockToken internal wbtc;
    MockToken internal extToken;
    MockWETH internal weth;
    IndexPool internal indexPool;

    address internal protocol = makeAddr("protocol");
    address internal creator = makeAddr("creator");
    address internal daoManager = makeAddr("daoManager");
    address internal daoTreasury = makeAddr("daoTreasury");
    address internal keeper = makeAddr("keeper");
    address internal trader = makeAddr("trader");

    function setUp() public {
        vm.warp(1_700_000_000);
        liquidity = new MockLiquidity(address(this));
        factory = new IndexPoolFactory(liquidity, protocol);
        hook = new DaoTreasuryHook(IIndexPoolFactory(address(factory)));
        factory.setHookApproved(address(hook), HOOK_GAS);

        dao = new MockToken("DAO Token", "DAO", 18);
        usdc = new MockToken("USD Coin", "USDC", 6);
        wbtc = new MockToken("Wrapped BTC", "WBTC", 8);
        extToken = new MockToken("External Token", "EXT", 18);
        weth = new MockWETH();

        v4pm = new MockV4PoolManager();
        feeder = new V4PermanentLpFeeder(v4pm, hook, weth);

        // Create and start real 4-token SZR IndexPool: DAO (40%), USDC (20%), WBTC (20%), WETH (20%).
        (address[] memory tokens, uint256[] memory weights, uint256[] memory startAmounts) =
            _sortedIndexSetup();
        vm.startPrank(creator);
        indexPool = IndexPool(
            factory.create("DAO Index", "DAOIDX", tokens, weights, SWAP_FEE, address(hook), 0)
        );
        for (uint256 i; i < tokens.length; i++) {
            if (tokens[i] == address(weth)) weth.mint(creator, startAmounts[i]);
            else MockToken(tokens[i]).mint(creator, startAmounts[i]);
            ERC20(tokens[i]).approve(address(indexPool), startAmounts[i]);
        }
        indexPool.start(startAmounts, 1_000_000e18, vm.getBlockTimestamp());
        hook.configurePool(
            address(indexPool),
            DaoTreasuryHook.ConfigParams({
                manager: daoManager,
                daoToken: address(dao),
                recipient: BURN,
                mode: DaoTreasuryHook.Mode.BURN_OR_RETIRE,
                absorptionBps: 8000,
                maxPremiumBps: 10_000,
                rewardSplitBps: 0,
                twapWindow: TWAP_WINDOW
            })
        );
        vm.stopPrank();

        vm.startPrank(daoManager);
        hook.setTokenBudget(address(indexPool), address(weth), 50e18, 200e18);
        hook.setTokenBudget(address(indexPool), address(usdc), 100_000e6, 400_000e6);
        hook.setTokenBudget(address(indexPool), address(wbtc), 2e8, 8e8);
        vm.stopPrank();

        // Fund manager & trader.
        dao.mint(daoManager, 500_000e18);
        weth.mint(daoManager, 500e18);
        usdc.mint(daoManager, 500_000e6);
        extToken.mint(daoManager, 500_000e18);
        vm.deal(daoManager, 500 ether);
        vm.startPrank(daoManager);
        dao.approve(address(feeder), type(uint256).max);
        weth.approve(address(feeder), type(uint256).max);
        usdc.approve(address(feeder), type(uint256).max);
        extToken.approve(address(feeder), type(uint256).max);
        vm.stopPrank();

        dao.mint(trader, 500_000e18);
        vm.prank(trader);
        dao.approve(address(indexPool), type(uint256).max);
    }

    function _sortedIndexSetup()
        internal
        view
        returns (address[] memory tokens, uint256[] memory weights, uint256[] memory amounts)
    {
        address[4] memory rawT = [address(dao), address(usdc), address(wbtc), address(weth)];
        uint256[4] memory rawW = [uint256(40e16), 20e16, 20e16, 20e16];
        uint256[4] memory rawA = [uint256(400_000e18), 200_000e6, 4e8, 100e18];
        for (uint256 i = 1; i < 4; i++) {
            address kt = rawT[i];
            uint256 kw = rawW[i];
            uint256 ka = rawA[i];
            uint256 j = i;
            while (j > 0 && rawT[j - 1] > kt) {
                rawT[j] = rawT[j - 1];
                rawW[j] = rawW[j - 1];
                rawA[j] = rawA[j - 1];
                j--;
            }
            rawT[j] = kt;
            rawW[j] = kw;
            rawA[j] = ka;
        }
        tokens = new address[](4);
        weights = new uint256[](4);
        amounts = new uint256[](4);
        for (uint256 i; i < 4; i++) {
            tokens[i] = rawT[i];
            weights[i] = rawW[i];
            amounts[i] = rawA[i];
        }
    }

    function _pairKey(address a, address b) internal pure returns (V4PoolKey memory) {
        (address c0, address c1) = a < b ? (a, b) : (b, a);
        return V4PoolKey({
            currency0: c0, currency1: c1, fee: 3000, tickSpacing: 60, hooks: address(0)
        });
    }

    function _accrueErc20Fees(
        uint256 id,
        V4PoolKey memory key,
        int24 tl,
        int24 tu,
        uint128 f0,
        uint128 f1
    ) internal {
        if (f0 != 0) {
            if (key.currency0 == address(weth)) weth.mint(address(this), f0);
            else MockToken(key.currency0).mint(address(this), f0);
            ERC20(key.currency0).approve(address(v4pm), f0);
        }
        if (f1 != 0) {
            if (key.currency1 == address(weth)) weth.mint(address(this), f1);
            else MockToken(key.currency1).mint(address(this), f1);
            ERC20(key.currency1).approve(address(v4pm), f1);
        }
        v4pm.accrueFees(address(feeder), key, tl, tu, bytes32(id + 1), f0, f1);
    }

    // -------------------------------------------------------------------------
    // Tests
    // -------------------------------------------------------------------------

    function testPermanentV4PositionFeesFundDaoTreasuryHookDipBuyback() public {
        V4PoolKey memory key = _pairKey(address(dao), address(weth));
        v4pm.setRates(key, 1, 1);

        // Create PERMANENT Uniswap v4 position (full range, PERMANENT_LOCK).
        vm.startPrank(daoManager);
        uint256 id = feeder.createPosition(
            address(indexPool), key, -887_220, 887_220, feeder.PERMANENT_LOCK(), daoTreasury
        );
        feeder.addLiquidity(id, 50e18, 50e18, 50e18, vm.getBlockTimestamp(), "");
        vm.stopPrank();

        assertEq(feeder.positionOf(id).liquidity, 50e18);
        assertEq(feeder.positionOf(id).unlockTime, feeder.PERMANENT_LOCK());

        // Principal can NEVER be removed — even 100 years later!
        vm.warp(vm.getBlockTimestamp() + 100 * 365 days);
        vm.prank(daoManager);
        vm.expectRevert(V4PermanentLpFeeder.PositionLocked.selector);
        feeder.removeLiquidity(id, 1, 0, 0, daoTreasury, vm.getBlockTimestamp(), "");

        // Simulate v4 swap fees accrued: 5 WETH + 10,000 DAO.
        (uint128 f0, uint128 f1) = key.currency0 == address(weth)
            ? (uint128(5e18), uint128(10_000e18))
            : (uint128(10_000e18), uint128(5e18));
        _accrueErc20Fees(id, key, -887_220, 887_220, f0, f1);

        // Unprivileged keeper calls `collectAndFund`!
        vm.prank(keeper);
        feeder.collectAndFund(id, "");

        // WETH fees landed directly in DaoTreasuryHook's buyback buffer; DAO fees burned!
        assertEq(hook.tokenInfoOf(address(indexPool), address(weth)).held, 5e18);
        assertEq(dao.balanceOf(BURN), 10_000e18);
        assertEq(weth.balanceOf(address(feeder)), 0, "zero WETH left in feeder");
        assertEq(dao.balanceOf(address(feeder)), 0, "zero DAO left in feeder");
        assertEq(feeder.positionOf(id).liquidity, 50e18, "principal liquidity untouched");

        // Now a trader dumps DAO -> WETH on the real IndexPool: hook buys back DAO using the
        // v4-fed WETH buffer!
        vm.prank(trader);
        indexPool.swap(
            address(dao), address(weth), 40_000e18, true, 0, trader, vm.getBlockTimestamp()
        );

        assertLt(
            hook.tokenInfoOf(address(indexPool), address(weth)).held,
            5e18,
            "v4-fed WETH funded IndexPool dip buyback"
        );
        assertGt(dao.balanceOf(BURN), 10_000e18, "additional DAO bought back and burned");
    }

    function testPermanentNativeEthV4PositionAutoWrapsFeesToWeth() public {
        V4PoolKey memory key = V4PoolKey({
            currency0: address(0),
            currency1: address(usdc),
            fee: 500,
            tickSpacing: 10,
            hooks: address(0)
        });
        v4pm.setRates(key, 1e12, 1); // 1e6 liquidity -> 1e18 ETH + 1e6 USDC

        vm.startPrank(daoManager);
        uint256 id = feeder.createPosition(
            address(indexPool), key, -887_270, 887_270, feeder.PERMANENT_LOCK(), daoTreasury
        );
        uint256 ethBefore = daoManager.balance;
        // Send 15 ETH (excess 5 ETH must be refunded cleanly).
        feeder.addLiquidity{ value: 15 ether }(
            id, 10e6, 10 ether, 10e6, vm.getBlockTimestamp(), ""
        );
        vm.stopPrank();

        assertEq(ethBefore - daoManager.balance, 10 ether, "exact ETH spent, excess refunded");
        assertEq(address(feeder).balance, 0);

        // Accrue 2 ETH + 4,000 USDC v4 fees.
        usdc.mint(address(this), 4_000e6);
        usdc.approve(address(v4pm), 4_000e6);
        vm.deal(address(this), 2 ether);
        v4pm.accrueFees{ value: 2 ether }(
            address(feeder), key, -887_270, 887_270, bytes32(id + 1), 2 ether, 4_000e6
        );

        vm.prank(keeper);
        (uint256 fees0, uint256 fees1) = feeder.collectAndFund(id, "");

        assertEq(fees0, 2 ether);
        assertEq(fees1, 4_000e6);
        assertEq(
            hook.tokenInfoOf(address(indexPool), address(weth)).held,
            2e18,
            "native ETH fees auto-wrapped to WETH and funded hook"
        );
        assertEq(
            hook.tokenInfoOf(address(indexPool), address(usdc)).held,
            4_000e6,
            "USDC fees funded hook"
        );
        assertEq(address(feeder).balance, 0);
        assertEq(weth.balanceOf(address(feeder)), 0);
    }

    function testTimeLockedPositionExtendUnlockAndRemoveWithAccruedFees() public {
        V4PoolKey memory key = _pairKey(address(weth), address(usdc));
        v4pm.setRates(key, 1, 1);

        uint64 lock1 = uint64(vm.getBlockTimestamp() + 30 days);
        vm.startPrank(daoManager);
        uint256 id =
            feeder.createPosition(address(indexPool), key, -600, 600, lock1, daoTreasury);
        feeder.addLiquidity(id, 10_000, 10_000, 10_000, vm.getBlockTimestamp(), "");

        // Cannot remove while locked, cannot shorten lock.
        vm.expectRevert(V4PermanentLpFeeder.PositionLocked.selector);
        feeder.removeLiquidity(id, 5_000, 0, 0, daoTreasury, vm.getBlockTimestamp(), "");

        vm.expectRevert(V4PermanentLpFeeder.InvalidLock.selector);
        feeder.lockPosition(id, lock1 - 1);

        // Extend lock to 60 days.
        uint64 lock2 = uint64(vm.getBlockTimestamp() + 60 days);
        feeder.lockPosition(id, lock2);
        vm.stopPrank();

        // Accrue fees while locked, then unlock at lock2 and remove half principal.
        _accrueErc20Fees(id, key, -600, 600, 1_500, 2_500);

        vm.warp(lock2);
        vm.prank(daoManager);
        (uint256 got0, uint256 got1) = feeder.removeLiquidity(
            id, 5_000, 5_000, 5_000, daoTreasury, vm.getBlockTimestamp(), ""
        );

        assertEq(got0, 5_000);
        assertEq(got1, 5_000);
        assertEq(feeder.positionOf(id).liquidity, 5_000);
        // Principal went to daoTreasury; accrued fees still went straight to DaoTreasuryHook!
        assertEq(ERC20(key.currency0).balanceOf(daoTreasury), 5_000);
        assertEq(ERC20(key.currency1).balanceOf(daoTreasury), 5_000);
        assertEq(hook.tokenInfoOf(address(indexPool), key.currency0).held, 1_500);
        assertEq(hook.tokenInfoOf(address(indexPool), key.currency1).held, 2_500);
    }

    function testAddLiquidityNetsAccruedFeesBothDirectionsAndExternalFallback() public {
        // External pair: EXT (not in IndexPool) + USDC (in IndexPool).
        V4PoolKey memory key = _pairKey(address(extToken), address(usdc));
        v4pm.setRates(key, 1, 1);

        vm.startPrank(daoManager);
        uint256 id = feeder.createPosition(
            address(indexPool), key, -600, 600, feeder.PERMANENT_LOCK(), daoTreasury
        );
        feeder.addLiquidity(id, 10_000, 10_000, 10_000, vm.getBlockTimestamp(), "");
        vm.stopPrank();

        // Accrue fees where currency0 fee < new principal (500 < 2000) and currency1 fee > new
        // principal (5000 > 2000) to test BOTH negative and positive net callerDelta!
        _accrueErc20Fees(id, key, -600, 600, 500, 5_000);

        vm.prank(daoManager);
        feeder.addLiquidity(id, 2_000, 2_000, 2_000, vm.getBlockTimestamp(), "");

        // Zero dust left in feeder!
        assertEq(extToken.balanceOf(address(feeder)), 0);
        assertEq(usdc.balanceOf(address(feeder)), 0);

        // USDC fee went to DaoTreasuryHook; EXT fee went to fallbackRecipient (daoTreasury)!
        uint256 usdcFee = key.currency0 == address(usdc) ? 500 : 5_000;
        uint256 extFee = key.currency0 == address(extToken) ? 500 : 5_000;
        assertEq(hook.tokenInfoOf(address(indexPool), address(usdc)).held, usdcFee);
        assertEq(extToken.balanceOf(daoTreasury), extFee);
    }

    function testSecurityGuardsAndManagerRotation() public {
        // Rejects v4 hook with AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG (bit 1) or
        // AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG (bit 0).
        V4PoolKey memory badHookKey = _pairKey(address(weth), address(usdc));
        badHookKey.hooks = address(uint160(0x10002)); // bit 1 set
        vm.prank(daoManager);
        vm.expectRevert(V4PermanentLpFeeder.InvalidPool.selector);
        feeder.createPosition(address(indexPool), badHookKey, -600, 600, 0, daoTreasury);

        badHookKey.hooks = address(uint160(0x10001)); // bit 0 set
        vm.prank(daoManager);
        vm.expectRevert(V4PermanentLpFeeder.InvalidPool.selector);
        feeder.createPosition(address(indexPool), badHookKey, -600, 600, 0, daoTreasury);

        // Rejects direct spoofed unlockCallback.
        vm.expectRevert(V4PermanentLpFeeder.NotPoolManager.selector);
        feeder.unlockCallback("");

        // Follows DaoTreasuryHook two-step manager rotation automatically.
        V4PoolKey memory key = _pairKey(address(weth), address(usdc));
        vm.prank(daoManager);
        uint256 id = feeder.createPosition(address(indexPool), key, -600, 600, 0, daoTreasury);

        address nextManager = makeAddr("nextManager");
        vm.prank(daoManager);
        hook.nominateManager(address(indexPool), nextManager);
        vm.prank(nextManager);
        hook.acceptManager(address(indexPool));

        // Old manager loses access; new manager gains access automatically.
        vm.prank(daoManager);
        vm.expectRevert(V4PermanentLpFeeder.NotManager.selector);
        feeder.lockPositionPermanently(id);

        vm.prank(nextManager);
        feeder.lockPositionPermanently(id);
        assertEq(feeder.positionOf(id).unlockTime, feeder.PERMANENT_LOCK());
    }

    function testFuzzCollectAndFundLeavesZeroResidualBalance(uint128 f0, uint128 f1) public {
        f0 = uint128(bound(f0, 0, 100e18));
        f1 = uint128(bound(f1, 0, 100_000e6));

        V4PoolKey memory key = V4PoolKey({
            currency0: address(0),
            currency1: address(usdc),
            fee: 500,
            tickSpacing: 10,
            hooks: address(0)
        });
        v4pm.setRates(key, 1, 1);

        vm.startPrank(daoManager);
        uint256 id = feeder.createPosition(
            address(indexPool), key, -887_270, 887_270, feeder.PERMANENT_LOCK(), daoTreasury
        );
        feeder.addLiquidity{ value: 1000 }(id, 1000, 1000, 1000, vm.getBlockTimestamp(), "");
        vm.stopPrank();

        usdc.mint(address(this), f1);
        usdc.approve(address(v4pm), f1);
        vm.deal(address(this), f0);
        v4pm.accrueFees{ value: f0 }(
            address(feeder), key, -887_270, 887_270, bytes32(id + 1), f0, f1
        );

        vm.prank(keeper);
        feeder.collectAndFund(id, "");

        assertEq(hook.tokenInfoOf(address(indexPool), address(weth)).held, f0);
        assertEq(hook.tokenInfoOf(address(indexPool), address(usdc)).held, f1);
        assertEq(address(feeder).balance, 0);
        assertEq(weth.balanceOf(address(feeder)), 0);
        assertEq(usdc.balanceOf(address(feeder)), 0);
        assertEq(feeder.positionOf(id).liquidity, 1000);
    }

    function testV4DaoFeesRouteToLpStakingRewardsInStakeRewardsMode() public {
        vm.prank(daoManager);
        hook.updateConfig(
            address(indexPool),
            DaoTreasuryHook.Mode.STAKE_REWARDS,
            address(0),
            8000,
            10_000,
            0,
            TWAP_WINDOW
        );

        V4PoolKey memory key = _pairKey(address(dao), address(weth));
        v4pm.setRates(key, 1, 1);

        vm.startPrank(daoManager);
        uint256 id = feeder.createPosition(
            address(indexPool), key, -600, 600, feeder.PERMANENT_LOCK(), daoTreasury
        );
        feeder.addLiquidity(id, 1000, 1000, 1000, vm.getBlockTimestamp(), "");
        vm.stopPrank();

        // Accrue 500 DAO + 2 WETH v4 swap fees on the DAO/WETH v4 pool.
        uint128 f0 = key.currency0 == address(dao) ? uint128(500e18) : uint128(2e18);
        uint128 f1 = key.currency0 == address(dao) ? uint128(2e18) : uint128(500e18);
        dao.mint(address(this), 500e18);
        weth.mint(address(this), 2e18);
        dao.approve(address(v4pm), 500e18);
        weth.approve(address(v4pm), 2e18);
        v4pm.accrueFees(address(feeder), key, -600, 600, bytes32(id + 1), f0, f1);

        vm.prank(keeper);
        feeder.collectAndFund(id, "");

        // WETH funds buyback buffer, DAO streams directly into LP staking rewards (queued until LP stakes)!
        assertEq(hook.tokenInfoOf(address(indexPool), address(weth)).held, 2e18);
        assertEq(hook.rewardStateOf(address(indexPool)).queuedRewards, 500e18);
        assertEq(dao.balanceOf(address(hook)), 500e18);
    }
}
