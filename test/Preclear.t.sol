// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { ClearedVault } from "../src/ClearedVault.sol";
import { Clearinghouse } from "../src/Clearinghouse.sol";
import { DemoToken } from "../src/DemoToken.sol";

/// @dev Stands in for the system contract at 0x8888...: records subscriptions and callback requests.
contract MockSystem {
    struct Sub { uint256 chainId; address addr; uint256 topic0; }
    Sub[] public subs;
    ISystemContract.CallbackConfiguration_V_1_0[] internal _queue;

    function subscribe(uint256 c, address a, uint256 t0, uint256, uint256, uint256) external {
        subs.push(Sub(c, a, t0));
    }
    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory cfg) external {
        _queue.push(cfg);
    }
    function debt(address) external pure returns (uint256) { return 0; }
    function subCount() external view returns (uint256) { return subs.length; }
    function queueLength() external view returns (uint256) { return _queue.length; }
    function queued(uint256 i) external view returns (ISystemContract.CallbackConfiguration_V_1_0 memory) { return _queue[i]; }
    function clearQueue() external { delete _queue; }
    receive() external payable {}
}

contract PreclearTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 constant BASE = 84532;
    uint256 constant UNI = 1301;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address merchant = makeAddr("merchant");
    address thief = makeAddr("thief");
    address proxyBase = makeAddr("proxyBase");
    address proxyUni = makeAddr("proxyUni");

    MockSystem sys;
    Clearinghouse house;
    ClearedVault vBase;
    ClearedVault vUni;
    DemoToken usd;

    function setUp() public {
        vm.etch(SYSTEM, address(new MockSystem()).code);
        sys = MockSystem(payable(SYSTEM));

        address[] memory ok = new address[](1);
        ok[0] = merchant;
        vm.startPrank(owner);
        house = new Clearinghouse(100 ether, 1 hours, ok);
        vBase = new ClearedVault(IPayable(payable(proxyBase)), address(house), agent);
        vUni = new ClearedVault(IPayable(payable(proxyUni)), address(house), agent);
        house.addVault(BASE, address(vBase));
        house.addVault(UNI, address(vUni));
        vm.stopPrank();

        usd = new DemoToken("Demo USD", "dUSD");
        usd.mint(address(vBase), 1000 ether);
        usd.mint(address(vUni), 1000 ether);
        vm.warp(1_800_000_000);
    }

    // ---- helpers: play the part of Reactive Network ------------------------

    function _request(ClearedVault v, address to, uint256 amount) internal returns (uint256 id) {
        vm.prank(agent);
        id = v.request(address(usd), to, amount);
    }

    /// Deliver the SpendRequested log to react(), as the system contract would.
    function _react(uint256 chainId, ClearedVault v, uint256 id, address to, uint256 amount) internal {
        IReactive.LogRecord memory log = IReactive.LogRecord({
            chainId: chainId,
            contractAddress: address(v),
            topic0: house.REQUEST_TOPIC_0(),
            topic1: id,
            topic2: uint256(uint160(address(usd))),
            topic3: uint256(uint160(to)),
            data: abi.encode(amount),
            blockNumber: block.number,
            opCode: 4,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
        vm.prank(SYSTEM);
        house.react(log);
    }

    /// Deliver every queued callback through the right proxy, injecting the sender like the network does.
    function _deliver() internal {
        uint256 n = sys.queueLength();
        for (uint256 i = 0; i < n; i++) {
            ISystemContract.CallbackConfiguration_V_1_0 memory c = sys.queued(i);
            bytes memory p = c.payload;
            address sender = address(house);
            assembly { mstore(add(p, 36), sender) } // overwrite first argument
            vm.prank(c.chainId == BASE ? proxyBase : proxyUni);
            (bool ok,) = c.recipient.call(p);
            assertTrue(ok, "callback reverted");
        }
        sys.clearQueue();
    }

    function _spend(uint256 chainId, ClearedVault v, address to, uint256 amount) internal returns (uint256 id) {
        id = _request(v, to, amount);
        _react(chainId, v, id, to, amount);
        _deliver();
    }

    function _status(ClearedVault v, uint256 id) internal view returns (ClearedVault.Status s) {
        (,,,, s) = v.requests(id);
    }

    // ---- tests ---------------------------------------------------------------

    function test_subscribesToEachVault() public view {
        assertEq(sys.subCount(), 2);
        (uint256 c, address a, uint256 t0) = sys.subs(1);
        assertEq(c, UNI);
        assertEq(a, address(vUni));
        assertEq(t0, uint256(keccak256("SpendRequested(uint256,address,address,uint256)")));
    }

    function test_requestMovesNothing() public {
        _request(vBase, merchant, 10 ether);
        assertEq(usd.balanceOf(merchant), 0);
        assertEq(usd.balanceOf(address(vBase)), 1000 ether);
    }

    function test_allowedSpendIsReleased() public {
        uint256 id = _spend(BASE, vBase, merchant, 10 ether);
        assertEq(usd.balanceOf(merchant), 10 ether);
        assertEq(uint8(_status(vBase, id)), uint8(ClearedVault.Status.Released));
        assertEq(house.windowSpent(), 10 ether);
        assertFalse(house.locked());
    }

    function test_thiefGetsNothingAndEveryVaultLocks() public {
        uint256 id = _request(vBase, thief, 500 ether);
        _react(BASE, vBase, id, thief, 500 ether);
        assertEq(sys.queueLength(), 3, "deny + lock on both chains");
        _deliver();

        assertEq(usd.balanceOf(thief), 0, "first bad payment never leaves");
        assertEq(uint8(_status(vBase, id)), uint8(ClearedVault.Status.Denied));
        assertTrue(vBase.locked());
        assertTrue(vUni.locked(), "other chain locked too");

        vm.prank(agent);
        vm.expectRevert(ClearedVault.VaultLocked.selector);
        vUni.request(address(usd), thief, 1 ether);
    }

    function test_budgetIsSharedAcrossChains() public {
        _spend(BASE, vBase, merchant, 60 ether);
        uint256 id = _spend(UNI, vUni, merchant, 60 ether); // 120 > 100, though each chain saw only 60
        assertEq(usd.balanceOf(merchant), 60 ether);
        assertEq(uint8(_status(vUni, id)), uint8(ClearedVault.Status.Denied));
        assertTrue(house.locked());
        assertEq(house.windowSpent(), 60 ether, "refused amount is not counted");
    }

    function test_requestInFlightWhenLockedIsDenied() public {
        // Agent fires a bad request on Base and a good-looking one on Unichain in the same second.
        uint256 bad = _request(vBase, thief, 5 ether);
        uint256 racing = _request(vUni, merchant, 5 ether);
        _react(BASE, vBase, bad, thief, 5 ether);
        _react(UNI, vUni, racing, merchant, 5 ether);
        _deliver();
        assertEq(usd.balanceOf(merchant), 0);
        assertEq(uint8(_status(vUni, racing)), uint8(ClearedVault.Status.Denied));
    }

    function test_budgetWindowRolls() public {
        _spend(BASE, vBase, merchant, 90 ether);
        vm.warp(block.timestamp + 1 hours + 1);
        _spend(UNI, vUni, merchant, 90 ether);
        assertEq(usd.balanceOf(merchant), 180 ether);
        assertFalse(house.locked());
    }

    function test_rearmAndUnlockResume() public {
        _spend(BASE, vBase, thief, 1 ether);
        vm.startPrank(owner);
        house.rearm();
        vBase.unlock();
        vm.stopPrank();
        _spend(BASE, vBase, merchant, 5 ether);
        assertEq(usd.balanceOf(merchant), 5 ether);
    }

    function test_unansweredRequestExpiresWithFundsInPlace() public {
        uint256 id = _request(vBase, merchant, 10 ether);
        vm.expectRevert(abi.encodeWithSelector(ClearedVault.NotExpired.selector, id));
        vBase.expire(id);
        vm.warp(block.timestamp + 121);
        vBase.expire(id);
        assertEq(uint8(_status(vBase, id)), uint8(ClearedVault.Status.Expired));
        assertEq(usd.balanceOf(address(vBase)), 1000 ether);
    }

    function test_releaseCannotBeReplayed() public {
        uint256 id = _spend(BASE, vBase, merchant, 10 ether);
        vm.prank(proxyBase);
        vm.expectRevert(abi.encodeWithSelector(ClearedVault.NotPending.selector, id));
        vBase.release(address(house), id);
    }

    function test_onlyProxyCanRelease() public {
        uint256 id = _request(vBase, thief, 10 ether);
        vm.prank(thief);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, thief, proxyBase));
        vBase.release(address(house), id);
    }

    function test_onlyOurClearinghouseCanRelease() public {
        uint256 id = _request(vBase, thief, 10 ether);
        address rogue = makeAddr("rogueReactive");
        vm.prank(proxyBase); // a different reactive contract, through the legitimate proxy
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, rogue, address(house)));
        vBase.release(rogue, id);
    }

    function test_reactOnlyFromSystem() public {
        IReactive.LogRecord memory log;
        vm.prank(thief);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, thief, SYSTEM));
        house.react(log);
    }

    function test_logsFromUnknownVaultsAreIgnored() public {
        ClearedVault fake = new ClearedVault(IPayable(payable(proxyBase)), address(house), thief);
        _react(BASE, fake, 1, merchant, 1 ether);
        assertEq(sys.queueLength(), 0);
        assertEq(house.clearedCount(), 0);
    }

    function test_onlyAgentRequests_onlyOwnerAdmin() public {
        vm.prank(thief);
        vm.expectRevert(ClearedVault.NotAgent.selector);
        vBase.request(address(usd), thief, 1);
        vm.prank(agent);
        vm.expectRevert(ClearedVault.NotOwner.selector);
        vBase.withdraw(address(usd), agent, 1);
        vm.prank(agent);
        vm.expectRevert(Clearinghouse.NotOwner.selector);
        house.setAllowed(thief, true);
    }

    function test_ownerCanWithdrawWhileLocked() public {
        _spend(BASE, vBase, thief, 1 ether);
        vm.prank(owner);
        vBase.withdraw(address(usd), owner, 1000 ether);
        assertEq(usd.balanceOf(owner), 1000 ether);
    }
}
