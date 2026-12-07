// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/Test.sol";
import { V4FairLaunch } from "../src/V4FairLaunch.sol";
import { V4PoolKey } from "../src/interfaces/IV4PoolManager.sol";
import { DaoTreasuryHookTest } from "./DaoTreasuryHook.t.sol";
import { V4FairLaunchTest } from "./V4FairLaunch.t.sol";
import { DaoTreasuryHook } from "../src/DaoTreasuryHook.sol";

/// Audit regression H-1 (fixed by the slow-rising buyback ceiling): while spot < EWMA (the dip the hook exists for), one transaction can pump
/// spot up to the EWMA cap and sell back in slices; the hook re-buys after every slice at the
/// pumped price, so the attacker exits flat in DAO and up in WETH, paid by the buffer.
contract AuditPoCBuybackDrain is DaoTreasuryHookTest {
    /// Buffer is live and absorbing (80%) during the organic dip; attacker strikes next block.
    function testPumpAndSliceSellCannotProfitInDip() public {
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);
        _fundHook(address(pool), weth, 50e18);

        // Organic dip: holders dump DAO in three sells; the hook buys back after each one.
        dao.mint(trader, 60_000e18);
        vm.startPrank(trader);
        dao.approve(address(pool), type(uint256).max);
        for (uint256 i; i < 3; i++) {
            pool.swap(
                address(dao), address(usdc), 20_000e18, true, 0, trader, vm.getBlockTimestamp()
            );
        }
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 12);
        uint256 heldBefore = hook.tokenInfoOf(address(pool), address(weth)).held;
        uint256 spotBefore = _spotIn(address(weth));
        console2.log(
            "ewma / spot before  ",
            hook.tokenInfoOf(address(pool), address(weth)).ewmaPriceWad,
            spotBefore
        );

        weth.mint(attacker, 100e18);
        uint256 wethStart = weth.balanceOf(attacker);
        uint256 daoStart = dao.balanceOf(attacker);

        vm.startPrank(attacker);
        weth.approve(address(pool), type(uint256).max);
        dao.approve(address(pool), type(uint256).max);
        // Pump back up towards (not above) the lagging EWMA.
        (, uint256 daoBought) = pool.swap(
            address(weth), address(dao), 1.9e18, true, 0, attacker, vm.getBlockTimestamp()
        );
        // Sell it all back in slices; the hook restores the pumped price after each one.
        uint256 slices = 20;
        uint256 slice = daoBought / slices;
        for (uint256 i; i < slices; i++) {
            uint256 amt = i == slices - 1 ? daoBought - slice * (slices - 1) : slice;
            pool.swap(
                address(dao), address(weth), amt, true, 0, attacker, vm.getBlockTimestamp()
            );
        }
        vm.stopPrank();

        uint256 held = hook.tokenInfoOf(address(pool), address(weth)).held;
        console2.log(
            "attacker WETH pnl   ", int256(weth.balanceOf(attacker)) - int256(wethStart)
        );
        console2.log("buffer WETH spent   ", heldBefore - held);
        console2.log("spot after          ", _spotIn(address(weth)));

        assertEq(dao.balanceOf(attacker), daoStart, "flat in DAO");
        assertLe(weth.balanceOf(attacker), wethStart, "pump-and-slice must not profit");
    }

    /// Same attack when budget only becomes spendable after a deeper dip (top-up, fee harvest,
    /// or the daily cap resetting at 00:00 UTC while the EWMA still sits above spot).
    function testPumpAndSliceSellCannotProfitWhenBudgetArrivesAfterDip() public {
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);
        dao.mint(trader, 50_000e18);
        vm.startPrank(trader);
        dao.approve(address(pool), type(uint256).max);
        pool.swap(
            address(dao), address(weth), 50_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 12);
        _fundHook(address(pool), weth, 50e18);
        uint256 spotBefore = _spotIn(address(weth));

        weth.mint(attacker, 100e18);
        uint256 wethStart = weth.balanceOf(attacker);
        uint256 daoStart = dao.balanceOf(attacker);
        vm.startPrank(attacker);
        weth.approve(address(pool), type(uint256).max);
        dao.approve(address(pool), type(uint256).max);
        (, uint256 daoBought) = pool.swap(
            address(weth), address(dao), 10e18, true, 0, attacker, vm.getBlockTimestamp()
        );
        uint256 slice = daoBought / 20;
        for (uint256 i; i < 20; i++) {
            uint256 amt = i == 19 ? daoBought - slice * 19 : slice;
            pool.swap(
                address(dao), address(weth), amt, true, 0, attacker, vm.getBlockTimestamp()
            );
        }
        vm.stopPrank();

        uint256 held = hook.tokenInfoOf(address(pool), address(weth)).held;
        console2.log(
            "attacker WETH pnl   ", int256(weth.balanceOf(attacker)) - int256(wethStart)
        );
        console2.log("buffer WETH spent   ", 50e18 - held);
        console2.log("spot before / after ", spotBefore, _spotIn(address(weth)));
        assertEq(dao.balanceOf(attacker), daoStart, "flat in DAO");
        assertLe(weth.balanceOf(attacker), wethStart, "pump-and-slice must not profit");
    }

    /// Pump as the last trade of block N, slices in block N+1: the ceiling barely moves.
    function testTwoBlockPumpAndSliceCannotProfit() public {
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);
        dao.mint(trader, 50_000e18);
        vm.startPrank(trader);
        dao.approve(address(pool), type(uint256).max);
        pool.swap(
            address(dao), address(weth), 50_000e18, true, 0, trader, vm.getBlockTimestamp()
        );
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 12);
        _fundHook(address(pool), weth, 50e18);
        uint256 spotBefore = _spotIn(address(weth));

        weth.mint(attacker, 100e18);
        uint256 wethStart = weth.balanceOf(attacker);
        uint256 daoStart = dao.balanceOf(attacker);
        vm.startPrank(attacker);
        weth.approve(address(pool), type(uint256).max);
        dao.approve(address(pool), type(uint256).max);
        (, uint256 daoBought) = pool.swap(
            address(weth), address(dao), 10e18, true, 0, attacker, vm.getBlockTimestamp()
        );
        vm.warp(vm.getBlockTimestamp() + 1); // slices land in the next block
        uint256 slice = daoBought / 20;
        for (uint256 i; i < 20; i++) {
            uint256 amt = i == 19 ? daoBought - slice * 19 : slice;
            pool.swap(
                address(dao), address(weth), amt, true, 0, attacker, vm.getBlockTimestamp()
            );
        }
        vm.stopPrank();

        uint256 held = hook.tokenInfoOf(address(pool), address(weth)).held;
        console2.log(
            "attacker WETH pnl   ", int256(weth.balanceOf(attacker)) - int256(wethStart)
        );
        console2.log("buffer WETH spent   ", 50e18 - held);
        console2.log("spot before / after ", spotBefore, _spotIn(address(weth)));
        assertEq(dao.balanceOf(attacker), daoStart, "flat in DAO");
        assertLe(
            weth.balanceOf(attacker), wethStart, "two-block pump-and-slice must not profit"
        );
    }
}

/// Audit regression H-2 (fixed by EXPIRE_GRACE): anyone can initialize the launch's v4 pool first. Graduation then always
/// reverts, and once the soft cap is met `expire` refuses too: every asset is stuck.
contract AuditPoCV4PreInit is V4FairLaunchTest {
    function testPreInitializedPoolCanStillExpireAndRefund() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.minGraduationBps = 5000;
        newTok.mint(creator, 360_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 360_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        // Attacker: one cheap permissionless call with the public pool key.
        V4PoolKey memory key = v4Launcher.launchOf(id).key;
        v4pm.initialize(key, 1 << 96);

        vm.prank(alice);
        v4Launcher.buy{ value: 60 ether }(id, 60 ether, 1, alice, vm.getBlockTimestamp());

        // The filling buy can never land.
        vm.prank(bob);
        vm.expectRevert();
        v4Launcher.buy{ value: 60 ether }(id, 60 ether, 1, bob, vm.getBlockTimestamp());

        vm.warp(vm.getBlockTimestamp() + 8 days);
        vm.expectRevert();
        v4Launcher.graduate(id);
        vm.expectRevert(V4FairLaunch.SoftCapMet.selector);
        v4Launcher.expire(id);
        vm.prank(alice);
        vm.expectRevert(V4FairLaunch.InvalidState.selector);
        v4Launcher.refund(id);
        vm.prank(alice);
        vm.expectRevert(V4FairLaunch.InvalidState.selector);
        v4Launcher.claim(id);

        // Exit path: past deadline + EXPIRE_GRACE anyone may expire, and refunds open.
        vm.warp(vm.getBlockTimestamp() + v4Launcher.EXPIRE_GRACE());
        v4Launcher.expire(id);
        uint256 before = alice.balance;
        vm.prank(alice);
        v4Launcher.refund(id);
        assertGt(alice.balance - before, 59 ether, "buyer refunded");
        assertEq(newTok.balanceOf(creator), 360_000e18, "creator tokens returned");
    }
}

import { IndexFairLaunch } from "../src/IndexFairLaunch.sol";
import { IndexFairLaunchTest } from "./IndexFairLaunch.t.sol";

/// Audit regression M-1 (fixed by EXPIRE_GRACE): the DAO hook policy is stored unchecked at `createLaunch` and only validated
/// by `configurePool` during graduation. A bad value (here a 1-minute TWAP window) makes
/// graduation revert for ever; with the soft cap met, `expire` refuses as well.
contract AuditPoCIndexLaunchLock is IndexFairLaunchTest {
    function testBrokenGraduationCanStillExpireAndRefund() public {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        params.minGraduationBps = 5000;
        IndexFairLaunch.DaoPostConfig memory daoCfg = _defaultDaoPost(tokens);
        daoCfg.twapWindow = 1 minutes; // below DaoTreasuryHook.MIN_TWAP_WINDOW

        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, daoCfg); // accepted
        vm.stopPrank();

        vm.prank(alice);
        launcher.buy(id, address(weth), 70e18, 1, alice, vm.getBlockTimestamp());
        vm.prank(bob);
        launcher.buy(id, address(usdc), 130_000e6, 1, bob, vm.getBlockTimestamp());
        vm.prank(charlie);
        launcher.buy(id, address(wbtc), 2.4e8, 1, charlie, vm.getBlockTimestamp());

        vm.warp(launcher.launchOf(id).deadline + 1);
        vm.expectRevert(DaoTreasuryHook.InvalidConfig.selector);
        launcher.graduate(id);
        vm.expectRevert(IndexFairLaunch.SoftCapMet.selector);
        launcher.expire(id);
        vm.prank(alice);
        vm.expectRevert(IndexFairLaunch.InvalidState.selector);
        launcher.refund(id);

        // Exit path: past deadline + EXPIRE_GRACE anyone may expire, and refunds open.
        vm.warp(vm.getBlockTimestamp() + launcher.EXPIRE_GRACE());
        launcher.expire(id);
        uint256 before = weth.balanceOf(alice);
        vm.prank(alice);
        launcher.refund(id);
        assertGt(weth.balanceOf(alice), before, "buyer refunded");
    }
}

/// Audit regression L-1 (fixed by best-effort fee payout): `expire` pushes fees to `treasuryRecipient`; one that rejects ETH blocks it,
/// and with it every refund (contrast: launchpad fees are pull-based for exactly this reason).
contract AuditPoCExpireBlocked is V4FairLaunchTest {
    function testRevertingTreasuryCannotBlockExpire() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.treasuryRecipient = address(new RevertingTreasury());
        newTok.mint(creator, 360_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 360_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        vm.prank(alice);
        v4Launcher.buy{ value: 10 ether }(id, 10 ether, 1, alice, vm.getBlockTimestamp());

        vm.warp(vm.getBlockTimestamp() + 8 days);
        v4Launcher.expire(id);
        uint256 before = alice.balance;
        vm.prank(alice);
        v4Launcher.refund(id);
        assertGt(alice.balance, before, "buyer refunded despite reverting treasury");
    }
}

contract RevertingTreasury {
    receive() external payable {
        revert("no eth");
    }
}

/// Audit regression L-1 (ERC-20 path): a treasury that cannot receive the quote token.
contract AuditPoCExpireBlockedErc20 is IndexFairLaunchTest {
    function testUnpayableTreasuryCannotBlockExpire() public {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, _defaultDaoPost(tokens));
        vm.stopPrank();

        vm.prank(alice);
        launcher.buy(id, address(weth), 10e18, 1, alice, vm.getBlockTimestamp());
        assertGt(
            launcher.quotesOf(id)[0].accruedFees + launcher.quotesOf(id)[1].accruedFees
                + launcher.quotesOf(id)[2].accruedFees,
            0,
            "fees accrued"
        );

        vm.mockCallRevert(
            address(weth), abi.encodeWithSelector(0xa9059cbb, treasury), "blacklisted"
        );
        vm.warp(launcher.launchOf(id).deadline + 1);
        launcher.expire(id);
        vm.clearMockedCalls();

        uint256 before = weth.balanceOf(alice);
        vm.prank(alice);
        launcher.refund(id);
        assertGt(weth.balanceOf(alice), before, "buyer refunded");
    }
}
