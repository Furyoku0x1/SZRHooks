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
        vm.prank(creator);
        v4Launcher.reclaim(id, creator);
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

/// Second-audit regression (sell rounding): tokens used to be handed out from one global
/// rounded total, so a 1-wei buy that crossed a rounding boundary received a whole unit, and a
/// partner wallet could set that boundary up and then sell out in full, round after round.
contract AuditPoCSellRounding is V4FairLaunchTest {
    function testOneWeiBuyerCannotCollectUnitsAPartnerSetUp() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.startFeeBps = 0;
        p.baseFeeBps = 0;
        p.quoteTarget = 1000 ether;
        p.saleAllocation = 1000; // 1 raw unit of NEW per ETH
        newTok.mint(creator, 2000);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 2000);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        vm.deal(alice, 10_000 ether);
        vm.deal(bob, 1 ether);
        for (uint256 k = 1; k <= 5; k++) {
            uint256 amt = (k + 1) * 1 ether - k;
            vm.prank(alice);
            v4Launcher.buy{ value: amt }(id, amt, 0, alice, vm.getBlockTimestamp());
            vm.prank(bob);
            try v4Launcher.buy{ value: 1 }(id, 1, 0, bob, vm.getBlockTimestamp()) { } catch { }
            uint256 mine = v4Launcher.contributed(id, alice);
            vm.prank(alice);
            v4Launcher.sell(id, mine);
        }

        // Nobody holds more than they paid for at the sale price (1 unit per ETH).
        assertLe(
            v4Launcher.purchasedNew(id, bob) * 1 ether,
            v4Launcher.contributed(id, bob),
            "bob holds units he did not pay for"
        );
        assertEq(v4Launcher.launchOf(id).remainingSale, 1000, "nothing drained from the sale");
    }
}

/// Second-audit regression (buyback ceiling step): the ceiling and the EWMA weighted the raw
/// pumped price by elapsed time before clamping, so one block of a large enough pump lifted both
/// by the full 5% step, and the next block's sells were bought back at that inflated price.
contract AuditPoCBuybackCeilingStep is DaoTreasuryHookTest {
    function testOneBlockOfLargePumpCannotLiftCeiling() public {
        vm.prank(daoManager);
        hook.updateConfig(
            address(pool),
            DaoTreasuryHook.Mode.BURN_OR_RETIRE,
            BURN,
            10_000,
            10_000,
            0,
            5 minutes
        );
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);
        _fundHook(address(pool), weth, 200e18);
        // One ordinary trade so the hook has a checkpoint at the clean price.
        vm.prank(trader);
        pool.swap(address(usdc), address(wbtc), 100e6, true, 0, trader, vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 12);

        uint256 capBefore = hook.tokenInfoOf(address(pool), address(weth)).capSpotWad;
        uint256 wethStart = weth.balanceOf(attacker);
        uint256 daoStart = dao.balanceOf(attacker);

        // Block N: pump DAO close to the pool's daily outflow floor (about 2.8x in WETH).
        vm.startPrank(attacker);
        uint256 daoBought;
        uint256[3] memory pump = [uint256(26e18), 32e18, 40e18];
        for (uint256 i; i < 3; i++) {
            (, uint256 out) = pool.swap(
                address(weth), address(dao), pump[i], true, 0, attacker, vm.getBlockTimestamp()
            );
            daoBought += out;
        }
        // Block N+1: sell it all back in slices.
        vm.warp(vm.getBlockTimestamp() + 12);
        uint256 slice = daoBought / 60;
        for (uint256 i; i < 60; i++) {
            uint256 amt = i == 59 ? daoBought - slice * 59 : slice;
            pool.swap(
                address(dao), address(weth), amt, true, 0, attacker, vm.getBlockTimestamp()
            );
        }
        vm.stopPrank();

        uint256 capAfter = hook.tokenInfoOf(address(pool), address(weth)).capSpotWad;
        console2.log("ceiling before/after", capBefore, capAfter);
        console2.log(
            "attacker WETH pnl   ", int256(weth.balanceOf(attacker)) - int256(wethStart)
        );
        console2.log(
            "buffer WETH spent   ", 200e18 - hook.tokenInfoOf(address(pool), address(weth)).held
        );
        assertEq(dao.balanceOf(attacker), daoStart, "flat in DAO");
        assertLe(weth.balanceOf(attacker), wethStart, "one-block pump must not profit");
        assertLe(
            capAfter, capBefore * 10_020 / 10_000, "ceiling moved more than 0.2% in a block"
        );
    }

    /// The cost of that fix: the ceiling follows a real, sustained rally at no more than
    /// MAX_UP_STEP_BPS (5%) per full window.
    function testCeilingFollowsSustainedRallyAtFivePercentPerWindow() public {
        vm.warp(vm.getBlockTimestamp() + TWAP_WINDOW);
        vm.prank(trader);
        pool.swap(address(usdc), address(wbtc), 100e6, true, 0, trader, vm.getBlockTimestamp());
        uint256 capBefore = hook.tokenInfoOf(address(pool), address(weth)).capSpotWad;

        // A real rally: DAO roughly doubles in WETH and stays there.
        vm.startPrank(trader);
        pool.swap(address(weth), address(dao), 26e18, true, 0, trader, vm.getBlockTimestamp());
        pool.swap(address(weth), address(dao), 32e18, true, 0, trader, vm.getBlockTimestamp());
        // One full window of ordinary trading, a checkpoint every five minutes.
        for (uint256 i; i < 12; i++) {
            vm.warp(vm.getBlockTimestamp() + 5 minutes);
            pool.swap(
                address(usdc), address(wbtc), 100e6, true, 0, trader, vm.getBlockTimestamp()
            );
        }
        vm.stopPrank();

        uint256 capAfter = hook.tokenInfoOf(address(pool), address(weth)).capSpotWad;
        console2.log("spot now            ", _spotIn(address(weth)));
        console2.log("ceiling before/after", capBefore, capAfter);
        assertGt(capAfter, capBefore * 10_450 / 10_000, "ceiling should still follow a rally");
        assertLe(capAfter, capBefore * 10_520 / 10_000, "but at about 5% per window");
    }
}

/// Second-audit regression (expire blocked by the launched token): `expire` used to push the
/// escrowed tokens back to the creator, so a paused or blocklisting token made it revert and no
/// buyer could ever refund. The creator now pulls them with `reclaim`.
contract AuditPoCExpireBlockedByToken is V4FairLaunchTest {
    function testTokenThatCannotMoveDoesNotBlockRefunds() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        newTok.mint(creator, 360_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 360_000e18);
        uint256 id = v4Launcher.createLaunch(p);
        vm.stopPrank();

        vm.deal(alice, 20 ether);
        vm.prank(alice);
        v4Launcher.buy{ value: 10 ether }(id, 10 ether, 1, alice, vm.getBlockTimestamp());
        uint256 net = v4Launcher.contributed(id, alice);

        // The token is paused: every transfer reverts.
        vm.mockCallRevert(
            address(newTok), abi.encodeWithSignature("transfer(address,uint256)"), "paused"
        );
        vm.warp(v4Launcher.launchOf(id).deadline + 1);
        v4Launcher.expire(id);
        uint256 before = alice.balance;
        vm.prank(alice);
        v4Launcher.refund(id);
        assertEq(alice.balance - before, net, "buyer refunded while the token is frozen");

        // Unpaused later: only the creator can pull, once, to any address.
        vm.clearMockedCalls();
        vm.prank(alice);
        vm.expectRevert(V4FairLaunch.NotLpOwner.selector);
        v4Launcher.reclaim(id, alice);
        address vault = makeAddr("creatorVault");
        vm.prank(creator);
        v4Launcher.reclaim(id, vault);
        assertEq(newTok.balanceOf(vault), 360_000e18);
        vm.prank(creator);
        vm.expectRevert(V4FairLaunch.NothingToClaim.selector);
        v4Launcher.reclaim(id, vault);
    }

    /// Second-audit regression (custom tick range): only the full range is accepted, so the
    /// LP's share of the raise cannot be parked outside the pool.
    function testCustomTickRangeIsRejected() public {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.tickLower = -887_220;
        p.tickUpper = -887_160;
        newTok.mint(creator, 360_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 360_000e18);
        vm.expectRevert(V4FairLaunch.InvalidRange.selector);
        v4Launcher.createLaunch(p);
        vm.stopPrank();
    }
}

/// Second-audit regression (reward stream stretching): any 1-wei `fundRewards` used to restart
/// the whole remaining stream over a full new period.
contract AuditPoCRewardStretch is DaoTreasuryHookTest {
    function testDustFundingCannotStretchRewardStream() public {
        vm.prank(creator);
        pool.approve(address(hook), type(uint256).max);
        vm.prank(creator);
        hook.stakeLp(address(pool), 100_000e18);
        dao.mint(address(this), 1_000e18 + 1);
        dao.approve(address(hook), type(uint256).max);
        hook.fundRewards(address(pool), 1_000e18);
        uint64 finish = hook.rewardStateOf(address(pool)).periodFinish;

        vm.warp(vm.getBlockTimestamp() + 1 days);
        hook.fundRewards(address(pool), 1);
        assertEq(hook.rewardStateOf(address(pool)).periodFinish, finish, "stream not stretched");
    }
}

/// Second-audit regression (soft-cap excess): at a soft-cap graduation only the least-filled
/// ratio of every quote token is matched into the pool. The rest used to go to the treasury or
/// buyback buffer, even on a launch set to 100% liquidity; it now goes back to the buyers who
/// paid it when they claim, and the tokens it bought are set aside for `reclaim`.
contract AuditPoCSoftCapExcess is IndexFairLaunchTest {
    function testUnmatchedQuoteGoesBackToBuyers() public {
        _run(IndexFairLaunch.PostHookMode.NONE, 10_000);
    }

    function testUnmatchedQuoteGoesBackToBuyersInDaoMode() public {
        _run(IndexFairLaunch.PostHookMode.DAO_TREASURY, 10_000);
    }

    /// With an 80/20 pool/treasury split, the treasury gets 20% of the matched part only.
    function testTreasurySplitAppliesToMatchedPartOnly() public {
        _run(IndexFairLaunch.PostHookMode.NONE, 8000);
    }

    function _run(IndexFairLaunch.PostHookMode mode, uint16 lpQuoteBps) internal {
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        params.postHookMode = mode;
        params.minGraduationBps = 100; // 1% soft cap
        params.lpQuoteBps = lpQuoteBps;
        params.treasuryQuoteBps = 10_000 - lpQuoteBps;
        params.startFeeBps = 0;
        params.baseFeeBps = 0;
        params.burnUnsold = false;
        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, _defaultDaoPost(tokens));
        vm.stopPrank();

        // WETH fills 100%; USDC and WBTC only reach the 1% soft cap.
        deal(address(weth), alice, 100e18);
        deal(address(usdc), bob, 2000e6);
        deal(address(wbtc), bob, 0.04e8);
        vm.prank(alice);
        weth.approve(address(launcher), type(uint256).max);
        vm.startPrank(bob);
        usdc.approve(address(launcher), type(uint256).max);
        wbtc.approve(address(launcher), type(uint256).max);
        vm.stopPrank();
        vm.prank(alice);
        (, uint256 aliceNew) =
            launcher.buy(id, address(weth), 100e18, 1, alice, vm.getBlockTimestamp());
        vm.startPrank(bob);
        (, uint256 bobNew) =
            launcher.buy(id, address(usdc), 2000e6, 1, bob, vm.getBlockTimestamp());
        (, uint256 bobNew2) =
            launcher.buy(id, address(wbtc), 0.04e8, 1, bob, vm.getBlockTimestamp());
        vm.stopPrank();

        vm.warp(launcher.launchOf(id).deadline + 1);
        launcher.graduate(id);
        address pool = launcher.launchOf(id).indexPool;

        // Only the matched 1 WETH is in the pool; none of the other 99 was routed anywhere.
        assertEq(
            weth.balanceOf(pool), 1e18 * uint256(lpQuoteBps) / 10_000, "matched WETH in pool"
        );
        assertEq(
            weth.balanceOf(treasury),
            1e18 * uint256(10_000 - lpQuoteBps) / 10_000,
            "treasury gets its split of the matched part and none of the unmatched"
        );
        assertEq(daoHook.tokenInfoOf(pool, address(weth)).held, 0, "nor to the buyback buffer");
        assertEq(weth.balanceOf(address(launcher)), 99e18, "held for the buyers who paid it");

        // Alice gets her 99 WETH back and keeps the tokens 1 WETH bought, at the same price.
        vm.prank(alice);
        uint256 aliceKept = launcher.claim(id);
        assertEq(weth.balanceOf(alice), 99e18, "unmatched WETH paid back");
        assertApproxEqAbs(aliceKept, aliceNew / 100, 1e6, "keeps the matched 1%");
        // Bob's tokens were fully matched: nothing changes for him.
        vm.prank(bob);
        assertEq(launcher.claim(id), bobNew + bobNew2);
        assertEq(usdc.balanceOf(bob), 0);

        // The tokens Alice's refunded WETH had bought go to the creator, and nothing is left.
        uint256 creatorBefore = newTok.balanceOf(creator);
        vm.prank(creator);
        launcher.reclaim(id, creator);
        assertEq(newTok.balanceOf(creator) - creatorBefore, aliceNew - aliceKept);
        assertEq(newTok.balanceOf(address(launcher)), 0, "no NEW left");
        assertEq(weth.balanceOf(address(launcher)), 0, "no WETH left");
    }
}
