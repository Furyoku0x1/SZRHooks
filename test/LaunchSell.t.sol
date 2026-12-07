// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexFairLaunch } from "../src/IndexFairLaunch.sol";
import { V4FairLaunch } from "../src/V4FairLaunch.sol";
import { IndexFairLaunchTest } from "./IndexFairLaunch.t.sol";
import { V4FairLaunchTest } from "./V4FairLaunch.t.sol";

/// Selling back at the flat price. The fuzz tests interleave buys and sells across wallets and
/// then check both ledgers close exactly: every claim is covered, every refund is covered.
contract V4SellTest is V4FairLaunchTest {
    function _create() internal returns (uint256 id) {
        return _create(0, 0);
    }

    function _create(uint16 softCapBps, uint16 sellFeeBps) internal returns (uint256 id) {
        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.minGraduationBps = softCapBps;
        p.sellFeeBps = sellFeeBps;
        if (sellFeeBps != 0) {
            p.launchpadRecipient = makeAddr("launchpad");
            p.launchpadFeeBps = 100;
        }
        newTok.mint(creator, 400_000e18);
        vm.startPrank(creator);
        newTok.approve(address(v4Launcher), 400_000e18);
        id = v4Launcher.createLaunch(p);
        vm.stopPrank();
    }

    function testSellReturnsPrincipalAtSalePrice() public {
        uint256 id = _create();
        vm.deal(alice, 20 ether);
        vm.prank(alice);
        (, uint256 bought) = v4Launcher.buy{ value: 10.1 ether }(
            id, 10.1 ether, 1, alice, vm.getBlockTimestamp()
        );
        uint256 net = v4Launcher.contributed(id, alice);

        vm.prank(bob);
        vm.expectRevert(); // bob contributed nothing
        v4Launcher.sell(id, 1 ether);

        uint256 before = alice.balance;
        vm.prank(alice);
        uint256 half = v4Launcher.sell(id, net / 2);
        assertApproxEqAbs(half, bought / 2, 1, "half the principal returns half the tokens");
        vm.prank(alice);
        v4Launcher.sell(id, net - net / 2);
        assertEq(alice.balance - before, net, "net principal back; the buy fee is not");
        assertEq(v4Launcher.purchasedNew(id, alice), 0);
        assertEq(v4Launcher.launchOf(id).remainingSale, 200_000e18, "tokens back on sale");
        assertEq(v4Launcher.launchOf(id).raised, 0);

        vm.prank(alice);
        v4Launcher.buy{ value: 1 ether }(id, 1 ether, 1, alice, vm.getBlockTimestamp());
        vm.warp(v4Launcher.launchOf(id).deadline + 1);
        vm.prank(alice);
        vm.expectRevert(V4FairLaunch.Expired.selector);
        v4Launcher.sell(id, 0.5 ether);
    }

    function testSellFeeIsKeptFromSellerAndAccrued() public {
        uint256 id = _create(0, 300); // 3% sell fee
        vm.deal(alice, 20 ether);
        vm.prank(alice);
        v4Launcher.buy{ value: 10.1 ether }(id, 10.1 ether, 1, alice, vm.getBlockTimestamp());
        uint256 net = v4Launcher.contributed(id, alice);
        uint256 feesBefore = v4Launcher.launchOf(id).accruedFees;
        uint256 lpFeesBefore = v4Launcher.launchOf(id).launchpadFees;

        uint256 before = alice.balance;
        vm.prank(alice);
        v4Launcher.sell(id, net);
        assertEq(alice.balance - before, net - net * 300 / 10_000, "seller pays 3%");
        // 3% sell fee: 1% to the launchpad (its usual rate), 2% with the buy fees.
        assertEq(v4Launcher.launchOf(id).accruedFees - feesBefore, net * 200 / 10_000);
        assertEq(v4Launcher.launchOf(id).launchpadFees - lpFeesBefore, net * 100 / 10_000);
        assertEq(v4Launcher.contributed(id, alice), 0, "nothing left to refund");

        V4FairLaunch.V4LaunchParams memory p = _baseNativeEthParams();
        p.sellFeeBps = 501; // above the 5% cap
        vm.prank(creator);
        vm.expectRevert(V4FairLaunch.InvalidConfig.selector);
        v4Launcher.createLaunch(p);
    }

    function testFuzz_BuySellLedgerCloses(uint256 seed, uint8 ending) public {
        ending = ending % 3; // 0 fill, 1 expire, 2 soft-cap graduation
        uint256 id = _create(ending == 2 ? 100 : 0, 300);
        address[2] memory who = [alice, bob];
        vm.deal(alice, 1000 ether);
        vm.deal(bob, 1000 ether);

        for (uint256 i; i < 12; i++) {
            if (v4Launcher.launchOf(id).state != V4FairLaunch.LaunchState.ACTIVE) break;
            seed = uint256(keccak256(abi.encode(seed)));
            address w = who[seed % 2];
            uint256 mine = v4Launcher.contributed(id, w);
            vm.prank(w);
            if ((seed >> 8) % 3 == 0 && mine != 0) {
                v4Launcher.sell(id, mine / (1 + (seed >> 16) % 4));
            } else {
                uint256 amt = 0.001 ether + (seed >> 16) % 30 ether;
                v4Launcher.buy{ value: amt }(id, amt, 0, w, vm.getBlockTimestamp());
            }
            V4FairLaunch.V4LaunchConfig memory lc = v4Launcher.launchOf(id);
            if (lc.state == V4FairLaunch.LaunchState.ACTIVE) {
                assertEq(
                    v4Launcher.purchasedNew(id, alice) + v4Launcher.purchasedNew(id, bob),
                    lc.saleAllocation - lc.remainingSale,
                    "sold == owed to buyers"
                );
                assertEq(
                    v4Launcher.contributed(id, alice) + v4Launcher.contributed(id, bob),
                    lc.raised,
                    "raised == owed on refund"
                );
                for (uint256 j; j < 2; j++) {
                    assertLe(
                        v4Launcher.purchasedNew(id, who[j]) * lc.quoteTarget,
                        v4Launcher.contributed(id, who[j]) * lc.saleAllocation,
                        "no wallet holds more than it paid for"
                    );
                }
            }
        }

        if (ending != 1) {
            if (v4Launcher.launchOf(id).state == V4FairLaunch.LaunchState.ACTIVE) {
                // Fill the cap, or just clear the 1% soft cap and graduate at the deadline.
                uint256 amt = ending == 0 ? 200 ether : 5 ether;
                vm.prank(bob);
                v4Launcher.buy{ value: amt }(id, amt, 0, bob, vm.getBlockTimestamp());
            }
            if (v4Launcher.launchOf(id).state == V4FairLaunch.LaunchState.ACTIVE) {
                vm.warp(v4Launcher.launchOf(id).deadline + 1);
                v4Launcher.graduate(id);
            }
            for (uint256 i; i < 2; i++) {
                if (v4Launcher.purchasedNew(id, who[i]) == 0) continue;
                vm.prank(who[i]);
                v4Launcher.claim(id);
            }
            assertEq(newTok.balanceOf(address(v4Launcher)), 0, "every claim covered, none left");
            assertEq(
                address(v4Launcher).balance,
                v4Launcher.launchOf(id).launchpadFees,
                "raise and every fee, sell fees included, routed out"
            );
        } else {
            vm.assume(v4Launcher.launchOf(id).state == V4FairLaunch.LaunchState.ACTIVE);
            vm.warp(v4Launcher.launchOf(id).deadline + 1);
            v4Launcher.expire(id);
            for (uint256 i; i < 2; i++) {
                if (v4Launcher.contributed(id, who[i]) == 0) continue;
                vm.prank(who[i]);
                v4Launcher.refund(id);
            }
            assertEq(
                address(v4Launcher).balance,
                v4Launcher.launchOf(id).launchpadFees,
                "every refund covered; only the launchpad's unclaimed fees remain"
            );
        }
    }
}

contract IndexSellTest is IndexFairLaunchTest {
    function testFuzz_BuySellLedgerCloses(uint256 seed, uint8 ending) public {
        ending = ending % 3; // 0 fill, 1 expire, 2 soft-cap graduation
        (address[] memory tokens, uint256[] memory weights, uint128[] memory targets) =
            _sortedBasket(100e18, 200_000e6, 4e8);
        IndexFairLaunch.LaunchParams memory params = _baseLaunchParams(tokens, weights, targets);
        params.minGraduationBps = ending == 2 ? 100 : 0;
        params.sellFeeBps = 300;
        params.launchpadRecipient = makeAddr("launchpad");
        params.launchpadFeeBps = 100;
        newTok.mint(creator, 1_000_000e18);
        vm.startPrank(creator);
        newTok.approve(address(launcher), 1_000_000e18);
        uint256 id = launcher.createLaunch(params, _defaultDaoPost(tokens));
        vm.stopPrank();

        address[3] memory who = [alice, bob, charlie];
        IndexFairLaunch.QuoteAsset[] memory qs = launcher.quotesOf(id);
        for (uint256 i; i < 3; i++) {
            for (uint256 j; j < qs.length; j++) {
                deal(qs[j].token, who[i], uint256(qs[j].target) * 10);
                vm.prank(who[i]);
                (bool ok,) = qs[j].token
                    .call(
                        abi.encodeWithSignature(
                            "approve(address,uint256)", address(launcher), type(uint256).max
                        )
                    );
                assertTrue(ok);
            }
        }

        for (uint256 i; i < 16; i++) {
            if (launcher.launchOf(id).state != IndexFairLaunch.LaunchState.ACTIVE) break;
            seed = uint256(keccak256(abi.encode(seed)));
            address w = who[seed % 3];
            IndexFairLaunch.QuoteAsset memory qa =
                launcher.quotesOf(id)[(seed >> 4) % qs.length];
            uint256 mine = launcher.contributed(id, w, qa.token);
            vm.prank(w);
            if ((seed >> 8) % 3 == 0 && mine != 0) {
                launcher.sell(id, qa.token, mine / (1 + (seed >> 16) % 4));
            } else if (qa.raised < qa.target) {
                uint256 amt =
                    uint256(qa.target) / 1000 + (seed >> 16) % (uint256(qa.target) / 3);
                launcher.buy(id, qa.token, amt, 0, w, vm.getBlockTimestamp());
            }
            IndexFairLaunch.LaunchConfig memory lc = launcher.launchOf(id);
            if (lc.state == IndexFairLaunch.LaunchState.ACTIVE) {
                assertEq(
                    launcher.purchasedNew(id, alice) + launcher.purchasedNew(id, bob)
                        + launcher.purchasedNew(id, charlie),
                    lc.saleAllocation - lc.remainingSale,
                    "sold == owed to buyers"
                );
                IndexFairLaunch.QuoteAsset[] memory now_ = launcher.quotesOf(id);
                for (uint256 k; k < 3; k++) {
                    uint256 paidFor;
                    for (uint256 j; j < now_.length; j++) {
                        paidFor += (uint256(lc.saleAllocation) * now_[j].quoteWeightWad)
                            * launcher.contributed(id, who[k], now_[j].token)
                            / (uint256(now_[j].target) * 1e18);
                    }
                    assertLe(
                        launcher.purchasedNew(id, who[k]),
                        paidFor + now_.length,
                        "no wallet holds more than it paid for"
                    );
                }
            }
        }

        if (ending != 1) {
            for (uint256 j; j < qs.length; j++) {
                if (launcher.launchOf(id).state != IndexFairLaunch.LaunchState.ACTIVE) break;
                IndexFairLaunch.QuoteAsset memory qa = launcher.quotesOf(id)[j];
                if (qa.raised == qa.target) continue;
                // Fill the cap, or just clear the 1% soft cap and graduate at the deadline.
                uint256 amt = ending == 0 ? uint256(qa.target) * 2 : uint256(qa.target) / 20;
                vm.prank(alice);
                launcher.buy(id, qa.token, amt, 0, alice, vm.getBlockTimestamp());
            }
            if (launcher.launchOf(id).state == IndexFairLaunch.LaunchState.ACTIVE) {
                vm.warp(launcher.launchOf(id).deadline + 1);
                launcher.graduate(id);
            }
            // Every wallet claims; after a soft-cap graduation that also pays back the quote
            // that was not matched into the pool, and sets its tokens aside for the creator.
            for (uint256 i; i < 3; i++) {
                vm.prank(who[i]);
                try launcher.claim(id) { } catch { }
            }
            vm.prank(creator);
            try launcher.reclaim(id, creator) { } catch { }
            assertEq(newTok.balanceOf(address(launcher)), 0, "every claim covered, none left");
            qs = launcher.quotesOf(id);
            for (uint256 j; j < qs.length; j++) {
                (, bytes memory bal) = qs[j].token
                    .staticcall(
                        abi.encodeWithSignature("balanceOf(address)", address(launcher))
                    );
                // Each claimer's payback rounds down, so up to 1 wei per wallet may stay.
                assertApproxEqAbs(
                    abi.decode(bal, (uint256)),
                    qs[j].launchpadFees,
                    3,
                    "raise, fees and unmatched quote all paid out"
                );
                assertGe(
                    abi.decode(bal, (uint256)), qs[j].launchpadFees, "launchpad fees covered"
                );
            }
        } else {
            vm.assume(launcher.launchOf(id).state == IndexFairLaunch.LaunchState.ACTIVE);
            vm.warp(launcher.launchOf(id).deadline + 1);
            launcher.expire(id);
            for (uint256 i; i < 3; i++) {
                vm.prank(who[i]);
                try launcher.refund(id) { } catch { }
            }
            for (uint256 j; j < qs.length; j++) {
                (, bytes memory bal) = qs[j].token
                    .staticcall(
                        abi.encodeWithSignature("balanceOf(address)", address(launcher))
                    );
                assertEq(
                    abi.decode(bal, (uint256)),
                    launcher.quotesOf(id)[j].launchpadFees,
                    "every refund covered; only the launchpad's unclaimed fees remain"
                );
            }
        }
    }
}
