// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexFairLaunch } from "../src/IndexFairLaunch.sol";
import { V4FairLaunch } from "../src/V4FairLaunch.sol";
import { IPermit2, IV4PositionManager, V4PoolKey } from "../src/interfaces/IV4PoolManager.sol";
import { IndexPool } from "./szr/IndexPool.sol";
import { IndexFairLaunchTest } from "./IndexFairLaunch.t.sol";
import { V4FairLaunchTest } from "./V4FairLaunch.t.sol";
import { MockV4PoolManager } from "./V4PermanentLpFeeder.t.sol";

/// Permit2 stand-in: same `approve` / `transferFrom` shape and the same expiry rule.
contract MockPermit2 is IPermit2 {
    struct Allowance {
        uint160 amount;
        uint48 expiration;
    }

    mapping(
        address owner => mapping(address token => mapping(address spender => Allowance))
    ) public allowance;

    function approve(address token, address spender, uint160 amount, uint48 expiration)
        external
    {
        allowance[msg.sender][token][spender] = Allowance(amount, expiration);
    }

    function transferFrom(address from, address to, uint160 amount, address token) external {
        Allowance storage a = allowance[from][token][msg.sender];
        require(block.timestamp <= a.expiration, "AllowanceExpired");
        a.amount -= amount;
        SafeTransferLib.safeTransferFrom(token, from, to, amount);
    }
}

/// PositionManager stand-in. Decodes `modifyLiquidities` exactly as v4-periphery does
/// (`abi.encode(bytes actions, bytes[] params)`; MINT_POSITION 0x02, SETTLE_PAIR 0x0d,
/// SWEEP 0x14), prices the mint with full-range maths at the pool's initialized price, pulls
/// ERC-20s through Permit2 and keeps native ETH from `msg.value`.
contract MockPositionManager is IV4PositionManager {
    MockV4PoolManager internal immutable pm;
    MockPermit2 internal immutable permit2;

    uint256 public nextTokenId = 1;
    mapping(uint256 tokenId => address) public ownerOf;
    mapping(uint256 tokenId => uint256) public liquidityOf;
    mapping(uint256 tokenId => bytes32) public poolOf;

    constructor(MockV4PoolManager pm_, MockPermit2 permit2_) {
        pm = pm_;
        permit2 = permit2_;
    }

    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable {
        require(block.timestamp <= deadline, "DeadlinePassed");
        (bytes memory actions, bytes[] memory params) = abi.decode(unlockData, (bytes, bytes[]));
        require(actions.length == params.length, "InputLengthMismatch");
        uint256 owed0;
        uint256 owed1;
        for (uint256 i; i < actions.length; i++) {
            uint8 action = uint8(actions[i]);
            if (action == 0x02) {
                (owed0, owed1) = _mint(params[i]);
            } else if (action == 0x0d) {
                (address c0, address c1) = abi.decode(params[i], (address, address));
                _settle(c0, owed0);
                _settle(c1, owed1);
            } else if (action == 0x14) {
                (address c, address to) = abi.decode(params[i], (address, address));
                require(c == address(0), "mock sweeps ETH only");
                if (address(this).balance != 0) {
                    SafeTransferLib.safeTransferETH(to, address(this).balance);
                }
            } else {
                revert("UnsupportedAction");
            }
        }
    }

    function _mint(bytes memory p) internal returns (uint256 a0, uint256 a1) {
        (
            V4PoolKey memory key,,,
            uint256 liquidity,
            uint128 max0,
            uint128 max1,
            address owner,
        ) = abi.decode(p, (V4PoolKey, int24, int24, uint256, uint128, uint128, address, bytes));
        bytes32 pid = keccak256(abi.encode(key));
        uint256 sp = pm.sqrtPriceX96Of(pid);
        require(sp != 0, "PoolNotInitialized");
        a0 = liquidity * (1 << 96) / sp;
        a1 = liquidity * sp / (1 << 96);
        require(a0 <= max0 && a1 <= max1, "MaximumAmountExceeded");
        uint256 id = nextTokenId++;
        ownerOf[id] = owner;
        liquidityOf[id] = liquidity;
        poolOf[id] = pid;
    }

    function _settle(address currency, uint256 amount) internal {
        if (amount == 0) return;
        if (currency == address(0)) {
            SafeTransferLib.safeTransferETH(address(pm), amount);
        } else {
            permit2.transferFrom(msg.sender, address(pm), uint160(amount), currency);
        }
    }
}

/// V4: the launch's LP goes to the integrator's locker as a PositionManager NFT.
contract V4LockerTest is V4FairLaunchTest {
    MockPermit2 internal permit2;
    MockPositionManager internal posm;
    address internal locker = makeAddr("integratorLocker");

    function _useLockerLauncher() internal {
        permit2 = new MockPermit2();
        posm = new MockPositionManager(v4pm, permit2);
        v4Launcher = new V4FairLaunch(v4pm, weth, protocol, posm, permit2);
        vm.prank(alice);
        usdc.approve(address(v4Launcher), type(uint256).max);
    }

    function _create(V4FairLaunch.V4LaunchParams memory p) internal returns (uint256 id) {
        newTok.mint(creator, 400_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 400_000e18);
        id = v4Launcher.createLaunch(p);
        vm.stopPrank();
    }

    function testNativeEthLaunchMintsLpNftToLocker() public {
        _useLockerLauncher();
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.lpLocker = locker;
        uint256 id = _create(p);

        // Every buyer pays the same price: 100 ETH buys 200,000 NEW => 2,000 NEW per ETH.
        vm.prank(alice);
        (, uint256 aliceNew) = v4Launcher.buy{ value: 10.1 ether }(
            id, 10.1 ether, 1, alice, vm.getBlockTimestamp()
        );
        vm.prank(bob);
        (, uint256 bobNew) =
            v4Launcher.buy{ value: 10.1 ether }(id, 10.1 ether, 1, bob, vm.getBlockTimestamp());
        assertEq(aliceNew, bobNew, "same price for the first and a later buyer");
        assertApproxEqRel(aliceNew, 20_000e18 * 0.99e18 / 1e18 * 1.01e18 / 1e18, 0.001e18);

        uint256 pmEthBefore = address(v4pm).balance;
        vm.prank(bob);
        v4Launcher.buy{ value: 100 ether }(id, 100 ether, 1, bob, vm.getBlockTimestamp());

        V4FairLaunch.V4LaunchConfig memory lc = v4Launcher.launchOf(id);
        assertEq(uint256(lc.state), uint256(V4FairLaunch.LaunchState.GRADUATED));

        // The locker owns the position; the launcher holds none of it.
        assertEq(posm.ownerOf(1), locker, "LP NFT minted to the integrator's locker");
        assertGt(posm.liquidityOf(1), 0);
        assertEq(posm.poolOf(1), keccak256(abi.encode(lc.key)));
        assertEq(lc.liquidity, 0, "launcher holds no liquidity");
        assertApproxEqRel(address(v4pm).balance - pmEthBefore, 80 ether, 0.0001e18, "80% to LP");

        // So the launcher's own LP functions have nothing to act on.
        vm.expectRevert(V4FairLaunch.InsufficientLiquidity.selector);
        v4Launcher.collectFees(id, "");
        vm.prank(daoManager);
        vm.expectRevert(V4FairLaunch.LpLocked.selector);
        v4Launcher.removeUnlockedLiquidity(id, 1, 0, 0, daoManager, vm.getBlockTimestamp(), "");

        // Buyers are whole and nothing is stranded.
        vm.prank(alice);
        v4Launcher.claim(id);
        vm.prank(bob);
        v4Launcher.claim(id);
        assertEq(newTok.balanceOf(address(v4Launcher)), 0, "no NEW stranded");
        assertEq(address(v4Launcher).balance, 0, "no ETH stranded");
        assertEq(address(posm).balance, 0, "unused ETH swept back");
    }

    /// The PositionManager sweeps its whole ETH balance and anyone can park ETH on it, so the
    /// launcher must not let that upset what it thinks it paid.
    function testStrayEthOnPositionManagerCannotBlockGraduation() public {
        _useLockerLauncher();
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.lpLocker = locker;
        uint256 id = _create(p);

        vm.deal(address(posm), 500 ether); // more than the mint will use
        uint256 pmEthBefore = address(v4pm).balance;
        vm.prank(bob);
        v4Launcher.buy{ value: 200 ether }(id, 200 ether, 1, bob, vm.getBlockTimestamp());

        assertEq(
            uint256(v4Launcher.launchOf(id).state), uint256(V4FairLaunch.LaunchState.GRADUATED)
        );
        assertApproxEqRel(address(v4pm).balance - pmEthBefore, 80 ether, 0.0001e18, "80% to LP");
        assertEq(posm.ownerOf(1), locker);
    }

    function testErc20LaunchMintsLpNftToLockerThroughPermit2() public {
        _useLockerLauncher();
        vm.deal(address(posm), 1 ether); // an ERC-20 launch must not sweep ETH at all
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.quoteToken = address(usdc);
        p.v4Hooks = address(0);
        p.callHookInit = false;
        p.linkedDaoHook = address(0);
        p.linkedIndexPool = address(0);
        p.lpQuoteBps = 10_000;
        p.bufferQuoteBps = 0;
        p.treasuryQuoteBps = 0;
        p.startFeeBps = 0;
        p.baseFeeBps = 0;
        p.quoteTarget = 200_000e6;
        p.saleAllocation = 200_000e18;
        p.lpLocker = locker;
        uint256 id = _create(p);

        vm.prank(alice);
        v4Launcher.buy(id, 200_000e6, 1, alice, vm.getBlockTimestamp());

        assertEq(posm.ownerOf(1), locker);
        assertEq(address(posm).balance, 1 ether, "stray ETH left alone");
        assertEq(address(v4Launcher).balance, 0);
        assertApproxEqRel(usdc.balanceOf(address(v4pm)), 200_000e6, 0.0001e18, "USDC in pool");
        assertApproxEqRel(newTok.balanceOf(address(v4pm)), 200_000e18, 0.0001e18, "NEW in pool");
        vm.prank(alice);
        assertEq(v4Launcher.claim(id), 200_000e18);
        assertEq(newTok.balanceOf(address(v4Launcher)), 0);
        // The Permit2 allowance was for this block only.
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(address(posm));
        vm.expectRevert("AllowanceExpired");
        permit2.transferFrom(address(v4Launcher), address(posm), 1, address(usdc));
    }

    function testLockerRequiresPositionManager() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.lpLocker = locker; // default launcher was deployed without a PositionManager
        newTok.mint(creator, 400_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 400_000e18);
        vm.expectRevert(V4FairLaunch.InvalidConfig.selector);
        v4Launcher.createLaunch(p);
        vm.stopPrank();
    }
}

/// IndexPool: the LP is the pool's ERC-20 share, sent straight to the integrator's locker.
contract IndexLockerTest is IndexFairLaunchTest {
    address internal locker = makeAddr("integratorLocker");

    function testIndexLaunchSendsLpSharesToLockerAtOnePrice() public {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        params.postHookMode = IndexFairLaunch.PostHookMode.NONE;
        params.lpRecipient = locker;
        params.lpUnlockTime = 0; // hand the shares over at graduation
        params.startFeeBps = 0;
        params.baseFeeBps = 0;

        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, _defaultDaoPost(tokens));
        vm.stopPrank();

        // $600k raise for 600,000 NEW: $1.00 each, first buyer or last, in any quote token.
        vm.prank(alice);
        (, uint256 first) =
            launcher.buy(id, address(usdc), 10_000e6, 1, alice, vm.getBlockTimestamp());
        vm.prank(bob);
        launcher.buy(id, address(weth), 100e18, 1, bob, vm.getBlockTimestamp());
        vm.prank(charlie);
        launcher.buy(id, address(wbtc), 4e8, 1, charlie, vm.getBlockTimestamp());
        vm.prank(alice);
        (, uint256 late) =
            launcher.buy(id, address(usdc), 10_000e6, 1, alice, vm.getBlockTimestamp());
        assertApproxEqRel(first, 10_000e18, 1e6, "10,000 USDC buys 10,000 NEW");
        assertEq(late, first, "same price late in the sale");

        vm.prank(alice);
        launcher.buy(id, address(usdc), 180_000e6, 1, alice, vm.getBlockTimestamp());

        IndexPool pool = IndexPool(launcher.launchOf(id).indexPool);
        assertTrue(pool.started());
        assertEq(pool.balanceOf(locker), 1_000_000e18 - 1e6, "all LP shares in the locker");
        assertEq(pool.balanceOf(address(launcher)), 0);
        assertEq(launcher.lockedLp(id), 0);
        // $600k of quote at 60% weight against 400,000 NEW at 40% weight: opens at $1.00.
        assertEq(newTok.balanceOf(address(pool)), 400_000e18, "opens at the sale price");
    }
}
