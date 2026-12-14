// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {MockUSDG, MockIdentity, MockPanel} from "test/net/Mocks.sol";

/// @notice Shared setup: testnet settings, a mock token, a mock identity registry and
///         two bound slashers.
abstract contract RegistryBase is Test {
    uint96 constant MIN = 100e6;
    uint96 constant LOCK = 20e6;
    uint64 constant SENIORITY = 1 days;
    uint64 constant UNBOND = 14 days;
    uint8 constant LIMIT = 3;
    uint64 constant WINDOW = 30 days;
    uint64 constant COOL = 7 days;
    uint256 constant T0 = 1_000_000;

    MockUSDG usdg;
    MockIdentity idReg;
    SeerAgentRegistry reg;
    MockPanel panel;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address opX = makeAddr("opX");
    address opY = makeAddr("opY");
    address sA = makeAddr("slasherA");
    address sB = makeAddr("slasherB");
    address stranger = makeAddr("stranger");

    function setUp() public virtual {
        vm.warp(T0);
        usdg = new MockUSDG();
        idReg = new MockIdentity();
        reg = _deploy(address(idReg));
        address[] memory s = new address[](2);
        s[0] = sA;
        s[1] = sB;
        panel = new MockPanel(address(reg));
        reg.bindSlashers(s, address(panel));
        for (uint256 i; i < 2; ++i) {
            address who = s[i];
            usdg.mint(who, 1_000e6);
            vm.prank(who);
            usdg.approve(address(reg), type(uint256).max);
        }
    }

    function _deploy(address identity) internal returns (SeerAgentRegistry) {
        return new SeerAgentRegistry(
            IERC20(address(usdg)),
            identity,
            MIN,
            LOCK,
            SENIORITY,
            UNBOND,
            LIMIT,
            WINDOW,
            COOL,
            0
        );
    }

    function _fund(address who, uint256 amount) internal {
        usdg.mint(who, amount);
        vm.prank(who);
        usdg.approve(address(reg), type(uint256).max);
    }

    function _join(address who, uint96 amount) internal {
        _fund(who, amount);
        vm.prank(who);
        reg.join(amount, 0, "");
    }

    function _stake(address who) internal view returns (uint96 s) {
        (s,,,,,,,,) = reg.agents(who);
    }

    function _locked(address who) internal view returns (uint96 l) {
        (, l,,,,,,,) = reg.agents(who);
    }

    function _coolUntil(address who) internal view returns (uint64 c) {
        (,,,, c,,,,) = reg.agents(who);
    }

    function _op(address who) internal view returns (address op, address pending) {
        (,,,,,, op, pending,) = reg.agents(who);
    }
}

contract SeerAgentRegistryTest is RegistryBase {
    // ------------------------------------------------------------ constructor

    function test_constructor_badConfig() public {
        vm.expectRevert(ISeerAgentRegistry.BadConfig.selector);
        new SeerAgentRegistry(IERC20(address(usdg)), address(0), MIN, 0, 1, 1, 3, 1, 1, 0);
        vm.expectRevert(ISeerAgentRegistry.BadConfig.selector);
        new SeerAgentRegistry(
            IERC20(address(usdg)), address(0), MIN, MIN + 1, 1, 1, 3, 1, 1, 0
        );
        vm.expectRevert(ISeerAgentRegistry.BadConfig.selector);
        new SeerAgentRegistry(IERC20(address(usdg)), address(0), MIN, LOCK, 1, 1, 0, 1, 1, 0);
        vm.expectRevert(ISeerAgentRegistry.BadConfig.selector);
        new SeerAgentRegistry(IERC20(address(usdg)), address(0), MIN, LOCK, 1, 1, 9, 1, 1, 0);
        vm.expectRevert(ISeerAgentRegistry.ZeroAddress.selector);
        new SeerAgentRegistry(IERC20(address(0)), address(0), MIN, LOCK, 1, 1, 3, 1, 1, 0);
        // A weight cap below MIN_STAKE.
        vm.expectRevert(ISeerAgentRegistry.BadConfig.selector);
        new SeerAgentRegistry(
            IERC20(address(usdg)), address(0), MIN, LOCK, 1, 1, 3, 1, 1, MIN - 1
        );
        // LOCK == MIN_STAKE, STRIKE_LIMIT 8 and a cap of MIN_STAKE are allowed.
        new SeerAgentRegistry(IERC20(address(usdg)), address(0), MIN, MIN, 1, 1, 8, 1, 1, 0);
        new SeerAgentRegistry(IERC20(address(usdg)), address(0), MIN, MIN, 1, 1, 8, 1, 1, MIN);
    }

    // ------------------------------------------------------------ join / topUp

    function test_join_pullsTokensAndSetsState() public {
        _fund(alice, 150e6);
        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.Joined(alice, 150e6, 0, "ipfs://card");
        vm.prank(alice);
        reg.join(150e6, 0, "ipfs://card");
        (uint96 stake, uint96 locked, uint64 joinedAt, uint64 exitAt,,,,,) =
            reg.agents(alice);
        assertEq(stake, 150e6);
        assertEq(locked, 0);
        assertEq(joinedAt, T0);
        assertEq(exitAt, 0);
        assertEq(reg.totalStake(), 150e6);
        assertEq(usdg.balanceOf(address(reg)), 150e6);
        assertEq(usdg.balanceOf(alice), 0);
    }

    function test_join_belowMin_reverts() public {
        _fund(alice, MIN);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.StakeTooLow.selector);
        reg.join(MIN - 1, 0, "");
    }

    function test_join_twice_reverts() public {
        _join(alice, MIN);
        _fund(alice, MIN);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.AlreadyJoined.selector);
        reg.join(MIN, 0, "");
    }

    function test_topUp() public {
        _join(alice, MIN);
        _fund(alice, 5e6);
        vm.prank(alice);
        reg.topUp(5e6);
        assertEq(_stake(alice), MIN + 5e6);
        assertEq(reg.totalStake(), MIN + 5e6);
    }

    function test_topUp_notJoined_reverts() public {
        _fund(alice, 5e6);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.topUp(5e6);
    }

    function test_topUp_zero_reverts() public {
        _join(alice, MIN);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.ZeroAmount.selector);
        reg.topUp(0);
    }

    function test_topUp_afterExitRequest() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.requestExit();
        _fund(alice, 5e6);
        vm.prank(alice);
        reg.topUp(5e6);
        assertEq(_stake(alice), MIN + 5e6);
    }

    // ------------------------------------------------------------ withdrawFree

    function test_withdrawFree_aboveMinAndLocked() public {
        _join(alice, 150e6);
        vm.prank(sA);
        reg.lock(alice, LOCK);
        // Free room above MIN + locked = 150 - 120 = 30.
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.StakeTooLow.selector);
        reg.withdrawFree(30e6 + 1);
        vm.prank(alice);
        reg.withdrawFree(30e6);
        assertEq(_stake(alice), 120e6);
        assertEq(usdg.balanceOf(alice), 30e6);
        assertEq(reg.totalStake(), 120e6);
    }

    function test_withdrawFree_moreThanStake_reverts() public {
        _join(alice, MIN);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.StakeTooLow.selector);
        reg.withdrawFree(MIN + 1);
    }

    function test_withdrawFree_afterExit_reverts() public {
        _join(alice, 150e6);
        vm.prank(alice);
        reg.requestExit();
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.NotActive.selector);
        reg.withdrawFree(1e6);
    }

    function test_withdrawFree_operatorCannot() public {
        _join(alice, 150e6);
        _bindOp(alice, opX);
        vm.prank(opX);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.withdrawFree(1e6);
    }

    // ------------------------------------------------------------ exit / withdraw

    function test_requestExit_twice_reverts() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.requestExit();
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.NotActive.selector);
        reg.requestExit();
    }

    function test_withdraw_withoutExit_reverts() public {
        _join(alice, MIN);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.NotExiting.selector);
        reg.withdraw();
    }

    function test_withdraw_timing() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.requestExit();
        vm.warp(T0 + UNBOND - 1);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.Unbonding.selector);
        reg.withdraw();
        vm.warp(T0 + UNBOND);
        vm.prank(alice);
        reg.withdraw();
        assertEq(usdg.balanceOf(alice), MIN);
        assertEq(reg.totalStake(), 0);
        (,, uint64 joinedAt,,,,,,) = reg.agents(alice);
        assertEq(joinedAt, 0);
        // Withdraw again: the agent is gone.
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.withdraw();
    }

    function test_withdraw_needsLockedZero() public {
        _join(alice, MIN);
        vm.prank(sA);
        reg.lock(alice, LOCK);
        vm.prank(alice);
        reg.requestExit();
        vm.warp(T0 + UNBOND + 100 days);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.StakeLocked.selector);
        reg.withdraw();
        vm.prank(sA);
        reg.unlock(alice, LOCK);
        vm.prank(alice);
        reg.withdraw();
        assertEq(usdg.balanceOf(alice), MIN);
    }

    function test_withdraw_clearsOperatorAndAllowsRejoin() public {
        _join(alice, MIN);
        _bindOp(alice, opX);
        vm.prank(sA);
        reg.strike(alice);
        vm.prank(alice);
        reg.requestExit();
        vm.warp(T0 + UNBOND);
        vm.prank(alice);
        reg.withdraw();
        assertEq(reg.ownerOfOp(opX), address(0));
        vm.expectRevert(ISeerAgentRegistry.NotAgent.selector);
        reg.resolve(opX);
        // The strike stays with the owner address (no reset by exit and rejoin).
        assertEq(reg.strikesInWindow(alice), 1);
        // Alice can join again; the old op can now join as an owner.
        _join(alice, MIN);
        _join(opX, MIN);
        assertEq(reg.totalStake(), 2 * MIN);
    }

    // ------------------------------------------------------------ seniority / eligible

    function test_eligible_seniorityEdge() public {
        _join(alice, MIN);
        assertTrue(reg.eligible(alice, uint64(T0 + SENIORITY)));
        assertFalse(reg.eligible(alice, uint64(T0 + SENIORITY - 1)));
    }

    function test_eligible_falseCases() public {
        uint64 d = uint64(T0 + 10 days);
        assertFalse(reg.eligible(alice, d)); // not joined
        _join(alice, MIN);
        assertTrue(reg.eligible(alice, d));
        // Free stake below LOCK after 5 locks.
        for (uint256 i; i < 5; ++i) {
            vm.prank(sA);
            reg.lock(alice, LOCK);
        }
        assertFalse(reg.eligible(alice, d));
        vm.prank(sA);
        reg.unlock(alice, LOCK);
        assertTrue(reg.eligible(alice, d));
        // Stake below MIN after a slash.
        vm.prank(sA);
        reg.slash(alice, 1);
        assertFalse(reg.eligible(alice, d));
    }

    function test_eligible_falseWhileExiting() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.requestExit();
        assertFalse(reg.eligible(alice, uint64(T0 + 10 days)));
    }

    // ------------------------------------------------------------ operator

    function _bindOp(address owner, address op) internal {
        vm.prank(owner);
        reg.setOperator(op);
        vm.prank(op);
        reg.acceptOperator(owner);
    }

    function test_operator_proposeAcceptResolve() public {
        _join(alice, MIN);
        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.OperatorProposed(alice, opX);
        vm.prank(alice);
        reg.setOperator(opX);
        // Not active until accepted.
        vm.expectRevert(ISeerAgentRegistry.NotAgent.selector);
        reg.resolve(opX);
        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.OperatorSet(alice, opX);
        vm.prank(opX);
        reg.acceptOperator(alice);
        assertEq(reg.resolve(opX), alice);
        assertEq(reg.resolve(alice), alice);
        (address op, address pending) = _op(alice);
        assertEq(op, opX);
        assertEq(pending, address(0));
        vm.expectRevert(ISeerAgentRegistry.NotAgent.selector);
        reg.resolve(stranger);
    }

    function test_operator_badChoices_revert() public {
        _join(alice, MIN);
        _join(bob, MIN);
        vm.startPrank(alice);
        vm.expectRevert(ISeerAgentRegistry.BadOperator.selector);
        reg.setOperator(address(0));
        vm.expectRevert(ISeerAgentRegistry.BadOperator.selector);
        reg.setOperator(alice); // op != owner
        vm.expectRevert(ISeerAgentRegistry.BadOperator.selector);
        reg.setOperator(bob); // an owner cannot become an op
        vm.stopPrank();
        _bindOp(bob, opX);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.BadOperator.selector);
        reg.setOperator(opX); // one owner per op
        vm.prank(stranger);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.setOperator(opY);
    }

    function test_operator_onlyPendingCanAccept() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.setOperator(opX);
        vm.prank(opY);
        vm.expectRevert(ISeerAgentRegistry.NotPendingOperator.selector);
        reg.acceptOperator(alice);
        vm.prank(address(0));
        vm.expectRevert(ISeerAgentRegistry.NotPendingOperator.selector);
        reg.acceptOperator(bob); // no proposal: pendingOp is 0
    }

    function test_operator_doubleProposeRace_reverts() public {
        _join(alice, MIN);
        _join(bob, MIN);
        vm.prank(alice);
        reg.setOperator(opX);
        vm.prank(bob);
        reg.setOperator(opX);
        vm.prank(opX);
        reg.acceptOperator(alice);
        vm.prank(opX);
        vm.expectRevert(ISeerAgentRegistry.BadOperator.selector);
        reg.acceptOperator(bob);
        assertEq(reg.ownerOfOp(opX), alice);
        assertEq(reg.resolve(opX), alice);
    }

    function test_operator_pendingThatJoined_cannotAccept() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.setOperator(opX);
        _join(opX, MIN);
        vm.prank(opX);
        vm.expectRevert(ISeerAgentRegistry.BadOperator.selector);
        reg.acceptOperator(alice);
    }

    function test_operator_cannotJoin() public {
        _join(alice, MIN);
        _bindOp(alice, opX);
        _fund(opX, MIN);
        vm.prank(opX);
        vm.expectRevert(ISeerAgentRegistry.IsOperator.selector);
        reg.join(MIN, 0, "");
    }

    function test_operator_rotateOldLosesPowerAtOnce_withOpenLock() public {
        _join(alice, MIN);
        _bindOp(alice, opX);
        vm.prank(sA);
        reg.lock(alice, LOCK);
        vm.prank(alice);
        reg.setOperator(opY);
        // opX still acts until opY accepts.
        assertEq(reg.resolve(opX), alice);
        vm.prank(opY);
        reg.acceptOperator(alice);
        vm.expectRevert(ISeerAgentRegistry.NotAgent.selector);
        reg.resolve(opX);
        assertEq(reg.resolve(opY), alice);
        assertEq(reg.ownerOfOp(opX), address(0));
        assertEq(_locked(alice), LOCK);
        // opX is free again and can serve another owner.
        _join(bob, MIN);
        _bindOp(bob, opX);
        assertEq(reg.resolve(opX), bob);
    }

    function test_operator_remove() public {
        _join(alice, MIN);
        _bindOp(alice, opX);
        vm.prank(alice);
        reg.setOperator(opY);
        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.OperatorRemoved(alice, opX);
        vm.prank(alice);
        reg.removeOperator();
        vm.expectRevert(ISeerAgentRegistry.NotAgent.selector);
        reg.resolve(opX);
        // The pending op is cleared too.
        vm.prank(opY);
        vm.expectRevert(ISeerAgentRegistry.NotPendingOperator.selector);
        reg.acceptOperator(alice);
        // The owner can still act.
        assertEq(reg.resolve(alice), alice);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.NoOperator.selector);
        reg.removeOperator();
    }

    // ------------------------------------------------------------ ERC-8004

    function test_identity_rightOwnerPasses() public {
        idReg.set(7, alice);
        _fund(alice, MIN);
        vm.prank(alice);
        reg.join(MIN, 7, "x");
        (,,,,,,,, uint256 id) = reg.agents(alice);
        assertEq(id, 7);
    }

    function test_identity_wrongOwnerReverts() public {
        idReg.set(7, bob);
        _fund(alice, MIN);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.NotIdentityOwner.selector);
        reg.join(MIN, 7, "x");
        // Unknown id: the identity registry reverts.
        vm.prank(alice);
        vm.expectRevert(MockIdentity.NoToken.selector);
        reg.join(MIN, 8, "x");
    }

    function test_identity_setAgentId() public {
        _join(alice, MIN);
        idReg.set(7, bob);
        idReg.set(9, alice);
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.NotIdentityOwner.selector);
        reg.setAgentId(7);
        vm.prank(alice);
        reg.setAgentId(9);
        (,,,,,,,, uint256 id) = reg.agents(alice);
        assertEq(id, 9);
        vm.prank(alice);
        reg.setAgentId(0);
        (,,,,,,,, id) = reg.agents(alice);
        assertEq(id, 0);
    }

    function test_identity_zeroSkipsCheck() public {
        reg = _deploy(address(0));
        _fund(alice, MIN);
        vm.prank(alice);
        reg.join(MIN, 12345, "x"); // no registry to ask
        (,,,,,,,, uint256 id) = reg.agents(alice);
        assertEq(id, 12345);
    }

    // ------------------------------------------------------------ bindSlashers

    function test_bindSlashers_onceAndOnlyDeployer() public {
        SeerAgentRegistry r = _deploy(address(0));
        address[] memory s = new address[](1);
        s[0] = sA;
        address p = address(new MockPanel(address(r)));
        vm.prank(stranger);
        vm.expectRevert(ISeerAgentRegistry.NotDeployer.selector);
        r.bindSlashers(s, p);
        vm.expectRevert(ISeerAgentRegistry.BadConfig.selector);
        r.bindSlashers(new address[](0), p);
        vm.expectRevert(ISeerAgentRegistry.ZeroAddress.selector);
        r.bindSlashers(new address[](1), p);
        // the panel must be a contract that names this registry
        vm.expectRevert(ISeerAgentRegistry.BadPanel.selector);
        r.bindSlashers(s, stranger);
        vm.expectRevert(ISeerAgentRegistry.BadPanel.selector);
        r.bindSlashers(s, address(panel));
        vm.expectEmit(address(r));
        emit ISeerAgentRegistry.SlashersBound(s, p);
        r.bindSlashers(s, p);
        assertTrue(r.bound());
        assertTrue(r.slasher(sA));
        assertEq(r.panel(), p);
        s[0] = sB;
        vm.expectRevert(ISeerAgentRegistry.AlreadyBound.selector);
        r.bindSlashers(s, p);
        assertFalse(r.slasher(sB));
    }

    // ------------------------------------------------------------ panel hooks

    /// The stored weight is the stake of a joined, not exiting, not cooling agent
    /// at or above MIN_STAKE, else 0. Each change goes to the panel.
    function test_hook_weightFollowsStake() public {
        _join(alice, MIN);
        // Not in the tree until SENIORITY old, then sync puts it in.
        assertEq(reg.weightOf(alice), 0);
        reg.sync(alice);
        assertEq(reg.weightOf(alice), 0);
        vm.warp(block.timestamp + SENIORITY - 1);
        reg.sync(alice);
        assertEq(reg.weightOf(alice), 0);
        vm.warp(block.timestamp + 1);
        reg.sync(alice);
        assertEq(reg.weightOf(alice), MIN);
        assertEq(panel.stakeOf(alice), MIN);
        _fund(alice, 50e6);
        vm.prank(alice);
        reg.topUp(50e6);
        assertEq(panel.stakeOf(alice), MIN + 50e6);
        vm.prank(alice);
        reg.withdrawFree(30e6);
        assertEq(panel.stakeOf(alice), MIN + 20e6);
        // a lock keeps the weight (locked stake still counts)
        vm.prank(sA);
        reg.lock(alice, LOCK);
        assertEq(panel.stakeOf(alice), MIN + 20e6);
        // a slash below MIN_STAKE takes the agent out of the tree
        vm.prank(sA);
        reg.slash(alice, LOCK);
        assertEq(_stake(alice), MIN);
        assertEq(panel.stakeOf(alice), MIN);
        vm.prank(sA);
        reg.lock(alice, 1);
        vm.prank(sA);
        reg.slash(alice, 1);
        assertEq(panel.stakeOf(alice), 0);
        assertEq(reg.weightOf(alice), 0);
        assertEq(panel.total(), 0);
        // credit brings it back
        vm.prank(sA);
        reg.credit(alice, 1);
        assertEq(panel.stakeOf(alice), MIN);
        // exit takes it out
        vm.prank(alice);
        reg.requestExit();
        assertEq(panel.stakeOf(alice), 0);
    }

    /// A cool-off takes the agent out; after it ends, anyone may sync it back.
    function test_hook_coolOffAndSync() public {
        _join(alice, MIN);
        _join(bob, MIN);
        vm.warp(block.timestamp + SENIORITY);
        reg.sync(alice);
        reg.sync(bob);
        for (uint256 i; i < LIMIT; ++i) {
            vm.prank(sA);
            reg.strike(alice);
        }
        assertEq(panel.stakeOf(alice), 0);
        assertEq(panel.total(), MIN);
        vm.warp(block.timestamp + COOL);
        assertEq(panel.stakeOf(alice), 0); // nothing changes by itself
        vm.prank(stranger);
        reg.sync(alice);
        assertEq(panel.stakeOf(alice), MIN);
        assertEq(panel.total(), 2 * MIN);
        reg.sync(alice); // no change: no call
        assertEq(panel.total(), 2 * MIN);
    }

    /// Before the bind, no weight is stored; sync after the bind puts the agent in.
    function test_hook_noPanelBeforeBind() public {
        SeerAgentRegistry r = _deploy(address(0));
        _fund(alice, MIN);
        vm.prank(alice);
        usdg.approve(address(r), type(uint256).max);
        vm.prank(alice);
        r.join(MIN, 0, "");
        assertEq(r.weightOf(alice), 0);
        MockPanel p = new MockPanel(address(r));
        address[] memory s = new address[](1);
        s[0] = sA;
        r.bindSlashers(s, address(p));
        vm.warp(block.timestamp + SENIORITY);
        r.sync(alice);
        assertEq(r.weightOf(alice), MIN);
        assertEq(p.stakeOf(alice), MIN);
    }

    function test_lock_zeroAmount() public {
        _join(alice, MIN);
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.ZeroAmount.selector);
        reg.lock(alice, 0);
    }

    /// While the panel is frozen (a draw is due in this slot), every call that can
    /// change a weight reverts. lock stays open: the draw itself locks seats.
    function test_freeze_blocksWeightChanges() public {
        _join(alice, MIN + 50e6);
        vm.prank(sA);
        reg.lock(alice, LOCK);
        _fund(bob, MIN);
        panel.setFrozen(true);
        vm.startPrank(bob);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.join(MIN, 0, "");
        vm.stopPrank();
        vm.startPrank(alice);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.topUp(1);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.withdrawFree(1);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.requestExit();
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.withdraw();
        vm.stopPrank();
        vm.startPrank(sA);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.unlock(alice, 1);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.slash(alice, 1);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.credit(alice, 1);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.strike(alice);
        reg.lock(alice, LOCK); // open
        vm.stopPrank();
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.sync(alice);
        panel.setFrozen(false);
        _fund(alice, 1);
        vm.prank(alice);
        reg.topUp(1);
        assertEq(reg.lockedBy(sA, alice), 2 * LOCK);
    }

    function test_nonSlasher_reverts() public {
        _join(alice, MIN);
        vm.startPrank(stranger);
        vm.expectRevert(ISeerAgentRegistry.NotSlasher.selector);
        reg.lock(alice, LOCK);
        vm.expectRevert(ISeerAgentRegistry.NotSlasher.selector);
        reg.unlock(alice, 0);
        vm.expectRevert(ISeerAgentRegistry.NotSlasher.selector);
        reg.slash(alice, 0);
        vm.expectRevert(ISeerAgentRegistry.NotSlasher.selector);
        reg.credit(alice, 0);
        vm.expectRevert(ISeerAgentRegistry.NotSlasher.selector);
        reg.strike(alice);
        vm.stopPrank();
        // The deployer is not a slasher either.
        vm.expectRevert(ISeerAgentRegistry.NotSlasher.selector);
        reg.lock(alice, LOCK);
    }

    // ------------------------------------------------------------ lock

    function test_lock_exactlyLockAndOnlyWithFreeRoom() public {
        _join(alice, MIN);
        for (uint256 i; i < 5; ++i) {
            vm.prank(i % 2 == 0 ? sA : sB);
            reg.lock(alice, LOCK);
        }
        assertEq(_locked(alice), 5 * LOCK);
        assertEq(reg.lockedBy(sA, alice), 3 * LOCK);
        assertEq(reg.lockedBy(sB, alice), 2 * LOCK);
        assertEq(reg.freeStake(alice), 0);
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.NoFreeStake.selector);
        reg.lock(alice, LOCK);
    }

    function test_lock_notJoined_reverts() public {
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.lock(alice, LOCK);
    }

    function test_lock_whileExiting_reverts() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.requestExit();
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.NotActive.selector);
        reg.lock(alice, LOCK);
    }

    function test_lock_whileCooling_reverts_thenCoolOffEnds() public {
        _join(alice, MIN);
        _strikeN(alice, 3);
        uint64 until = _coolUntil(alice);
        assertEq(until, T0 + COOL);
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.CoolingOff.selector);
        reg.lock(alice, LOCK);
        assertFalse(reg.eligible(alice, uint64(T0 + 30 days)));
        vm.warp(until - 1);
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.CoolingOff.selector);
        reg.lock(alice, LOCK);
        vm.warp(until);
        assertTrue(reg.eligible(alice, uint64(until)));
        vm.prank(sA);
        reg.lock(alice, LOCK);
        assertEq(_locked(alice), LOCK);
    }

    // ------------------------------------------------------------ unlock / slash

    function test_crossSlasher_cannotTouchOtherLock() public {
        _join(alice, MIN);
        vm.prank(sA);
        reg.lock(alice, LOCK);
        vm.startPrank(sB);
        vm.expectRevert(ISeerAgentRegistry.OverLock.selector);
        reg.unlock(alice, 1);
        vm.expectRevert(ISeerAgentRegistry.OverLock.selector);
        reg.slash(alice, 1);
        vm.stopPrank();
        assertEq(reg.lockedBy(sA, alice), LOCK);
    }

    function test_unlock_cappedByOwnLock() public {
        _join(alice, MIN);
        vm.prank(sA);
        reg.lock(alice, LOCK);
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.OverLock.selector);
        reg.unlock(alice, LOCK + 1);
        vm.prank(sA);
        reg.unlock(alice, 15e6);
        assertEq(_locked(alice), 5e6);
        assertEq(reg.lockedBy(sA, alice), 5e6);
    }

    function test_slash_cappedByOwnLockAndPaysSlasher() public {
        _join(alice, MIN);
        vm.prank(sA);
        reg.lock(alice, LOCK);
        vm.prank(sB);
        reg.lock(alice, LOCK);
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.OverLock.selector);
        reg.slash(alice, LOCK + 1);
        uint256 before = usdg.balanceOf(sA);
        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.Slashed(alice, sA, 5e6);
        vm.prank(sA);
        reg.slash(alice, 5e6);
        assertEq(usdg.balanceOf(sA) - before, 5e6);
        assertEq(_stake(alice), MIN - 5e6);
        assertEq(_locked(alice), 2 * LOCK - 5e6);
        assertEq(reg.lockedBy(sA, alice), LOCK - 5e6);
        assertEq(reg.lockedBy(sB, alice), LOCK);
        assertEq(reg.totalStake(), MIN - 5e6);
        assertEq(usdg.balanceOf(address(reg)), MIN - 5e6);
    }

    // ------------------------------------------------------------ credit

    function test_credit_adds() public {
        _join(alice, MIN);
        vm.prank(sA);
        reg.credit(alice, 7e6);
        vm.prank(sB);
        reg.credit(alice, 3e6);
        assertEq(_stake(alice), MIN + 10e6);
        assertEq(reg.totalStake(), MIN + 10e6);
        assertEq(usdg.balanceOf(address(reg)), MIN + 10e6);
    }

    function test_credit_onWithdrawnAgent_reverts() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.requestExit();
        vm.warp(T0 + UNBOND);
        vm.prank(alice);
        reg.withdraw();
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.credit(alice, 1e6);
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.strike(alice);
    }

    // ------------------------------------------------------------ strikes

    function _strikeN(address who, uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            vm.prank(sA);
            reg.strike(who);
        }
    }

    function test_strike_threeInWindowStartsCoolOff() public {
        _join(alice, MIN);
        _strikeN(alice, 1);
        vm.warp(T0 + 10 days);
        _strikeN(alice, 1);
        assertEq(reg.strikesInWindow(alice), 2);
        assertEq(_coolUntil(alice), 0);
        vm.warp(T0 + 30 days); // exactly WINDOW after the first strike: still inside
        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.Struck(alice, 3, uint64(T0 + 30 days + COOL));
        _strikeN(alice, 1);
        assertEq(_coolUntil(alice), T0 + 30 days + COOL);
        assertEq(reg.strikesInWindow(alice), 0); // cleared
    }

    function test_strike_slidingAcrossFixedWindowEdge() public {
        // Two on day 29 and two on day 31: a fixed 30-day window would miss it.
        _join(alice, MIN);
        vm.warp(T0 + 29 days);
        _strikeN(alice, 2);
        assertEq(_coolUntil(alice), 0);
        vm.warp(T0 + 31 days);
        _strikeN(alice, 1);
        assertEq(_coolUntil(alice), T0 + 31 days + COOL);
    }

    function test_strike_oldStrikesExpire() public {
        _join(alice, MIN);
        _strikeN(alice, 1);
        vm.warp(T0 + 20 days);
        _strikeN(alice, 1);
        vm.warp(T0 + 30 days + 1); // the first strike is now out of the window
        assertEq(reg.strikesInWindow(alice), 1);
        _strikeN(alice, 1);
        assertEq(reg.strikesInWindow(alice), 2);
        assertEq(_coolUntil(alice), 0);
        vm.warp(T0 + 100 days);
        assertEq(reg.strikesInWindow(alice), 0);
    }

    function test_strike_ringKeepsNewest() public {
        // Many spread-out strikes never cool off; then a fast burst does.
        _join(alice, MIN);
        for (uint256 i; i < 10; ++i) {
            vm.warp(T0 + i * 16 days);
            _strikeN(alice, 1);
            assertEq(_coolUntil(alice), 0);
        }
        vm.warp(T0 + 9 * 16 days + 1 days);
        _strikeN(alice, 1);
        assertEq(_coolUntil(alice), T0 + 9 * 16 days + 1 days + COOL);
    }

    // ------------------------------------------------------------ exit does not dodge slashes

    function test_afterExit_everySlashPathWorks() public {
        _join(alice, MIN);
        vm.prank(sA);
        reg.lock(alice, LOCK);
        vm.prank(sB);
        reg.lock(alice, LOCK);
        vm.prank(alice);
        reg.requestExit();
        // After exit: slash, unlock, credit and strike all work.
        vm.prank(sA);
        reg.slash(alice, 5e6);
        vm.prank(sA);
        reg.unlock(alice, LOCK - 5e6);
        vm.prank(sB);
        reg.credit(alice, 2e6);
        vm.prank(sB);
        reg.strike(alice);
        assertEq(reg.strikesInWindow(alice), 1);
        vm.warp(T0 + UNBOND);
        // sB still holds its lock: withdraw waits.
        vm.prank(alice);
        vm.expectRevert(ISeerAgentRegistry.StakeLocked.selector);
        reg.withdraw();
        vm.prank(sB);
        reg.slash(alice, LOCK);
        vm.prank(alice);
        reg.withdraw();
        assertEq(usdg.balanceOf(alice), MIN - 5e6 + 2e6 - LOCK);
        assertEq(reg.totalStake(), 0);
        assertEq(usdg.balanceOf(address(reg)), 0);
    }

    // ------------------------------------------------------------ fuzz

    function testFuzz_joinWithdrawFree(uint96 amount, uint96 out, uint8 locks) public {
        amount = uint96(bound(amount, MIN, 1e15));
        locks = uint8(bound(locks, 0, amount / LOCK));
        _join(alice, amount);
        for (uint256 i; i < locks; ++i) {
            vm.prank(sA);
            reg.lock(alice, LOCK);
        }
        uint256 keep = uint256(MIN) + uint256(locks) * LOCK;
        uint256 room = amount > keep ? amount - keep : 0;
        out = uint96(bound(out, 1, amount));
        vm.prank(alice);
        if (out > room) {
            vm.expectRevert(ISeerAgentRegistry.StakeTooLow.selector);
            reg.withdrawFree(out);
        } else {
            reg.withdrawFree(out);
            assertEq(_stake(alice), amount - out);
            assertGe(_stake(alice), uint256(MIN) + _locked(alice));
        }
        assertLe(_locked(alice), _stake(alice));
        assertEq(reg.totalStake(), _stake(alice));
    }

    function testFuzz_slashNeverOverOwnLock(uint96 amt, bool other) public {
        _join(alice, MIN);
        vm.prank(sA);
        reg.lock(alice, LOCK);
        address s = other ? sB : sA;
        uint96 cap = other ? 0 : LOCK;
        vm.prank(s);
        if (amt > cap) {
            vm.expectRevert(ISeerAgentRegistry.OverLock.selector);
            reg.slash(alice, amt);
        } else {
            reg.slash(alice, amt);
            assertEq(_stake(alice), MIN - amt);
            assertEq(usdg.balanceOf(s), 1_000e6 + uint256(amt));
        }
        assertLe(_locked(alice), _stake(alice));
    }

    // ------------------------------------------------------------ review regressions

    /// @dev A stake near type(uint96).max must not block a credit. The tokens go to
    ///      the owner's wallet.
    function test_credit_overflowPaysWallet() public {
        _join(alice, MIN);
        uint96 big = type(uint96).max - MIN;
        _fund(alice, big);
        vm.prank(alice);
        reg.topUp(big);
        uint256 total = reg.totalStake();
        uint256 walletBefore = usdg.balanceOf(alice);
        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.CreditedToWallet(alice, sA, 1);
        vm.prank(sA);
        reg.credit(alice, 1);
        assertEq(_stake(alice), type(uint96).max);
        assertEq(reg.totalStake(), total);
        assertEq(usdg.balanceOf(alice), walletBefore + 1);
        assertEq(usdg.balanceOf(sA), 1_000e6 - 1);
        // A credit that fits still adds to the stake.
        _join(bob, MIN);
        vm.prank(sA);
        reg.credit(bob, 1);
        assertEq(_stake(bob), MIN + 1);
    }

    /// @dev Strike times and the cool-off stay after withdraw and rejoin.
    function test_rejoin_keepsStrikes() public {
        _join(alice, MIN);
        _strikeN(alice, 2);
        vm.prank(alice);
        reg.requestExit();
        vm.warp(T0 + UNBOND);
        vm.prank(alice);
        reg.withdraw();
        _join(alice, MIN);
        assertEq(reg.strikesInWindow(alice), 2);
        vm.warp(T0 + 15 days);
        _strikeN(alice, 1);
        assertEq(_coolUntil(alice), T0 + 15 days + COOL);
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.CoolingOff.selector);
        reg.lock(alice, LOCK);
    }

    /// @dev A cool-off that runs past withdraw stays for a rejoin.
    function test_rejoin_keepsCoolOff() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.requestExit();
        vm.warp(T0 + UNBOND - 1 days);
        _strikeN(alice, LIMIT);
        uint64 until = _coolUntil(alice);
        assertEq(until, T0 + UNBOND - 1 days + COOL);
        vm.warp(T0 + UNBOND);
        vm.prank(alice);
        reg.withdraw();
        assertEq(_stake(alice), 0);
        assertEq(_coolUntil(alice), until);
        _join(alice, MIN);
        assertEq(_coolUntil(alice), until);
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.CoolingOff.selector);
        reg.lock(alice, LOCK);
        vm.warp(until);
        vm.prank(sA);
        reg.lock(alice, LOCK);
    }

    /// @dev removeOperator names the pending op it clears.
    function test_removeOperator_pendingOnlyEvent() public {
        _join(alice, MIN);
        vm.prank(alice);
        reg.setOperator(opX);
        vm.recordLogs();
        vm.prank(alice);
        reg.removeOperator();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], ISeerAgentRegistry.PendingOperatorCleared.selector);
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(alice))));
        assertEq(logs[0].topics[2], bytes32(uint256(uint160(opX))));
    }

    /// @dev Active op and pending op: one event for each.
    function test_removeOperator_bothEvents() public {
        _join(alice, MIN);
        _bindOp(alice, opX);
        vm.prank(alice);
        reg.setOperator(opY);
        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.OperatorRemoved(alice, opX);
        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.PendingOperatorCleared(alice, opY);
        vm.prank(alice);
        reg.removeOperator();
    }

    /// @dev An adjudicator can check isJoined before credit.
    function test_isJoined() public {
        assertFalse(reg.isJoined(alice));
        _join(alice, MIN);
        assertTrue(reg.isJoined(alice));
        _bindOp(alice, opX);
        assertFalse(reg.isJoined(opX));
        vm.prank(alice);
        reg.requestExit();
        assertTrue(reg.isJoined(alice)); // credit still works while exiting
        vm.warp(T0 + UNBOND);
        vm.prank(alice);
        reg.withdraw();
        assertFalse(reg.isJoined(alice));
        vm.prank(sA);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.credit(alice, 1);
    }
}
