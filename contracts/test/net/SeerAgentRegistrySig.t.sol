// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {RegistryBase} from "test/net/SeerAgentRegistry.t.sol";
import {Mock3009USDG, MockPermit2, Mock1271Wallet} from "test/net/Mocks.sol";

/// @notice Signed paths: EIP-3009 join and top-up, Permit2 join and top-up, owner
///         signatures for the operator (ECDSA and ERC-1271), the track record, and
///         proof that the operator key cannot move or change stake.
contract SeerAgentRegistrySigTest is RegistryBase {
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    string constant STAKE_TYPE =
        "SeerStake witness)SeerStake(address operator,uint256 agentId,uint256 amount)TokenPermissions(address token,uint256 amount)";
    string constant TOPUP_TYPE =
        "SeerTopUp witness)SeerTopUp(uint256 amount)TokenPermissions(address token,uint256 amount)";

    Mock3009USDG gusd;
    SeerAgentRegistry reg3009;

    address own;
    uint256 ownPk;
    address opHot;
    uint256 opPk;
    address relayer = makeAddr("relayer");

    function setUp() public override {
        super.setUp();
        (own, ownPk) = makeAddrAndKey("coldOwner");
        (opHot, opPk) = makeAddrAndKey("hotOp");
        vm.etch(PERMIT2, address(new MockPermit2()).code);

        gusd = new Mock3009USDG();
        reg3009 = new SeerAgentRegistry(
            IERC20(address(gusd)),
            address(idReg),
            MIN,
            LOCK,
            SENIORITY,
            UNBOND,
            LIMIT,
            WINDOW,
            COOL,
            0
        );
        gusd.mint(own, 1_000e6);
        usdg.mint(own, 1_000e6);
        vm.prank(own);
        usdg.approve(PERMIT2, type(uint256).max);
    }

    // ------------------------------------------------------------ helpers

    function _auth3009(uint96 amount, bytes32 nonce, uint256 vb)
        internal
        view
        returns (SeerAgentRegistry.Auth memory a)
    {
        return _auth3009For(ownPk, own, amount, nonce, vb, bytes32(0));
    }

    function _auth3009For(
        uint256 pk,
        address from,
        uint96 amount,
        bytes32 nonce,
        uint256 vb,
        bytes32 salt
    ) internal view returns (SeerAgentRegistry.Auth memory a) {
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                gusd.DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        gusd.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
                        from,
                        address(reg3009),
                        uint256(amount),
                        uint256(0),
                        vb,
                        nonce
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        a = SeerAgentRegistry.Auth(0, vb, salt, v, r, s);
    }

    function _permit2Sig(
        uint256 pk,
        uint256 amount,
        uint256 nonce,
        uint256 deadline,
        bytes32 witness,
        string memory wType
    ) internal view returns (bytes memory) {
        bytes32 tp = keccak256(
            abi.encode(
                keccak256("TokenPermissions(address token,uint256 amount)"),
                address(usdg),
                amount
            )
        );
        bytes32 typeHash = keccak256(
            abi.encodePacked(
                "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
                wType
            )
        );
        bytes32 dataHash =
            keccak256(abi.encode(typeHash, tp, address(reg), nonce, deadline, witness));
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01", MockPermit2(PERMIT2).DOMAIN_SEPARATOR(), dataHash
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _stakeWitness(address op, uint256 agentId, uint256 amount)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encode(
                keccak256("SeerStake(address operator,uint256 agentId,uint256 amount)"),
                op,
                agentId,
                amount
            )
        );
    }

    function _ownerSig(uint256 pk, bytes32 structHash)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", reg.DOMAIN_SEPARATOR(), structHash)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _setOpHash(address owner_, address op, uint256 nonce, uint256 deadline)
        internal
        view
        returns (bytes32)
    {
        return
            keccak256(
                abi.encode(reg.SET_OPERATOR_TYPEHASH(), owner_, op, nonce, deadline)
            );
    }

    function _joinPermit2(address op, address sender) internal {
        bytes memory sig = _permit2Sig(
            ownPk,
            MIN,
            1,
            block.timestamp + 1 hours,
            _stakeWitness(op, 0, MIN),
            STAKE_TYPE
        );
        vm.prank(sender);
        reg.joinWithPermit2(own, MIN, 0, op, 1, block.timestamp + 1 hours, sig);
    }

    // ------------------------------------------------------------ EIP-3009

    function test_3009_relayerJoinsForOwner() public {
        bytes32 salt = keccak256("s1");
        bytes32 n = reg3009.joinNonce(own, opHot, 0, MIN, salt);
        SeerAgentRegistry.Auth memory a =
            _auth3009For(ownPk, own, MIN, n, block.timestamp + 1 hours, salt);
        vm.expectEmit(address(reg3009));
        emit ISeerAgentRegistry.Joined(own, MIN, 0, "");
        vm.prank(relayer);
        reg3009.joinWithAuthorization(own, MIN, 0, opHot, a);

        (uint96 stake,, uint64 joinedAt,,,, address op, address pending,) =
            reg3009.agents(own);
        assertEq(stake, MIN);
        assertEq(joinedAt, block.timestamp);
        assertEq(op, address(0));
        assertEq(pending, opHot);
        assertEq(gusd.balanceOf(address(reg3009)), MIN);
        assertEq(gusd.balanceOf(relayer), 0);
        assertTrue(gusd.authorizationState(own, n));
    }

    function test_3009_operatorSendsAndIsSetAtOnce() public {
        bytes32 n = reg3009.joinNonce(own, opHot, 0, MIN, 0);
        SeerAgentRegistry.Auth memory a = _auth3009(MIN, n, block.timestamp + 1 hours);
        vm.prank(opHot);
        reg3009.joinWithAuthorization(own, MIN, 0, opHot, a);
        assertEq(reg3009.ownerOfOp(opHot), own);
        assertEq(reg3009.resolve(opHot), own);
    }

    function test_3009_relayerCannotChangeFields() public {
        bytes32 n = reg3009.joinNonce(own, opHot, 0, MIN, 0);
        SeerAgentRegistry.Auth memory a = _auth3009(MIN, n, block.timestamp + 1 hours);
        vm.startPrank(relayer);
        // Other operator: the nonce changes, so the signature fails.
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        reg3009.joinWithAuthorization(own, MIN, 0, relayer, a);
        // No operator.
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        reg3009.joinWithAuthorization(own, MIN, 0, address(0), a);
        // Other agent id.
        idReg.set(7, own);
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        reg3009.joinWithAuthorization(own, MIN, 7, opHot, a);
        // Other amount.
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        reg3009.joinWithAuthorization(own, MIN + 1, 0, opHot, a);
        // Other salt.
        a.salt = bytes32(uint256(1));
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        reg3009.joinWithAuthorization(own, MIN, 0, opHot, a);
        vm.stopPrank();
    }

    function test_3009_joinAuthIsNotATopUp() public {
        // Join first with the approve path, then try to use a join authorization
        // as a top-up.
        gusd.mint(bob, MIN);
        vm.startPrank(bob);
        gusd.approve(address(reg3009), MIN);
        reg3009.join(MIN, 0, "");
        vm.stopPrank();
        vm.prank(own);
        gusd.approve(address(reg3009), MIN);
        vm.prank(own);
        reg3009.join(MIN, 0, "");

        bytes32 n = reg3009.joinNonce(own, address(0), 0, 50e6, 0);
        SeerAgentRegistry.Auth memory a = _auth3009(50e6, n, block.timestamp + 1 hours);
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        reg3009.topUpWithAuthorization(own, 50e6, a);
    }

    function test_3009_topUp() public {
        bytes32 n = reg3009.joinNonce(own, address(0), 0, MIN, 0);
        reg3009.joinWithAuthorization(
            own, MIN, 0, address(0), _auth3009(MIN, n, block.timestamp + 1)
        );

        bytes32 salt = keccak256("t");
        bytes32 tn = reg3009.topUpNonce(own, 30e6, salt);
        SeerAgentRegistry.Auth memory a =
            _auth3009For(ownPk, own, 30e6, tn, block.timestamp + 1, salt);
        vm.prank(relayer);
        reg3009.topUpWithAuthorization(own, 30e6, a);
        (uint96 stake,,,,,,,,) = reg3009.agents(own);
        assertEq(stake, MIN + 30e6);
        assertEq(reg3009.totalStake(), MIN + 30e6);
        // Replay fails: the token marks the nonce as used.
        vm.expectRevert(Mock3009USDG.AuthUsed.selector);
        reg3009.topUpWithAuthorization(own, 30e6, a);
    }

    function test_3009_topUpNeedsJoined() public {
        bytes32 tn = reg3009.topUpNonce(own, 30e6, 0);
        SeerAgentRegistry.Auth memory a = _auth3009(30e6, tn, block.timestamp + 1);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg3009.topUpWithAuthorization(own, 30e6, a);
    }

    function test_3009_expired() public {
        bytes32 n = reg3009.joinNonce(own, address(0), 0, MIN, 0);
        SeerAgentRegistry.Auth memory a = _auth3009(MIN, n, block.timestamp + 10);
        vm.warp(block.timestamp + 10);
        vm.expectRevert(Mock3009USDG.AuthExpired.selector);
        reg3009.joinWithAuthorization(own, MIN, 0, address(0), a);
    }

    function test_3009_otherSignerFails() public {
        // The relayer signs for the owner: the token rejects it.
        (, uint256 badPk) = makeAddrAndKey("thief");
        bytes32 n = reg3009.joinNonce(own, address(0), 0, MIN, 0);
        SeerAgentRegistry.Auth memory a =
            _auth3009For(badPk, own, MIN, n, block.timestamp + 10, 0);
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        reg3009.joinWithAuthorization(own, MIN, 0, address(0), a);
    }

    function test_3009_identityIsCheckedOnOwner() public {
        idReg.set(5, own);
        idReg.set(6, relayer);
        bytes32 n6 = reg3009.joinNonce(own, address(0), 6, MIN, 0);
        SeerAgentRegistry.Auth memory a6 = _auth3009(MIN, n6, block.timestamp + 10);
        vm.prank(relayer);
        vm.expectRevert(ISeerAgentRegistry.NotIdentityOwner.selector);
        reg3009.joinWithAuthorization(own, MIN, 6, address(0), a6);

        bytes32 n5 = reg3009.joinNonce(own, address(0), 5, MIN, 0);
        SeerAgentRegistry.Auth memory a5 = _auth3009(MIN, n5, block.timestamp + 10);
        vm.prank(relayer);
        reg3009.joinWithAuthorization(own, MIN, 5, address(0), a5);
        (,,,,,,,, uint256 agentId) = reg3009.agents(own);
        assertEq(agentId, 5);
    }

    function test_3009_badOperatorReverts() public {
        bytes32 n = reg3009.joinNonce(own, own, 0, MIN, 0);
        SeerAgentRegistry.Auth memory a = _auth3009(MIN, n, block.timestamp + 10);
        vm.expectRevert(ISeerAgentRegistry.BadOperator.selector);
        reg3009.joinWithAuthorization(own, MIN, 0, own, a);
    }

    // ------------------------------------------------------------ Permit2

    function test_permit2_relayerJoins() public {
        _joinPermit2(opHot, relayer);
        assertEq(_stake(own), MIN);
        (address op, address pending) = _op(own);
        assertEq(op, address(0));
        assertEq(pending, opHot);
        assertEq(usdg.balanceOf(address(reg)), MIN);
    }

    function test_permit2_operatorSendsAndIsSetAtOnce() public {
        _joinPermit2(opHot, opHot);
        assertEq(reg.ownerOfOp(opHot), own);
    }

    function test_permit2_relayerCannotChangeFields() public {
        uint256 dl = block.timestamp + 1 hours;
        bytes memory sig =
            _permit2Sig(ownPk, MIN, 1, dl, _stakeWitness(opHot, 0, MIN), STAKE_TYPE);
        vm.startPrank(relayer);
        vm.expectRevert(MockPermit2.InvalidSigner.selector);
        reg.joinWithPermit2(own, MIN, 0, relayer, 1, dl, sig);
        idReg.set(9, own);
        vm.expectRevert(MockPermit2.InvalidSigner.selector);
        reg.joinWithPermit2(own, MIN, 9, opHot, 1, dl, sig);
        vm.expectRevert(MockPermit2.InvalidSigner.selector);
        reg.joinWithPermit2(own, MIN + 1, 0, opHot, 1, dl, sig);
        vm.expectRevert(MockPermit2.InvalidSigner.selector);
        reg.joinWithPermit2(own, MIN, 0, opHot, 1, dl + 1, sig);
        vm.stopPrank();
    }

    function test_permit2_expired() public {
        uint256 dl = block.timestamp;
        bytes memory sig =
            _permit2Sig(ownPk, MIN, 1, dl, _stakeWitness(address(0), 0, MIN), STAKE_TYPE);
        vm.warp(dl + 1);
        vm.expectRevert(abi.encodeWithSelector(MockPermit2.SignatureExpired.selector, dl));
        reg.joinWithPermit2(own, MIN, 0, address(0), 1, dl, sig);
    }

    function test_permit2_topUpAndReplay() public {
        _joinPermit2(address(0), relayer);
        uint256 dl = block.timestamp + 1 hours;
        bytes32 w =
            keccak256(abi.encode(keccak256("SeerTopUp(uint256 amount)"), uint256(40e6)));
        bytes memory sig = _permit2Sig(ownPk, 40e6, 2, dl, w, TOPUP_TYPE);
        vm.prank(relayer);
        reg.topUpWithPermit2(own, 40e6, 2, dl, sig);
        assertEq(_stake(own), MIN + 40e6);
        vm.expectRevert(MockPermit2.InvalidNonce.selector);
        reg.topUpWithPermit2(own, 40e6, 2, dl, sig);
    }

    function test_permit2_joinSigIsNotATopUp() public {
        _joinPermit2(address(0), relayer);
        uint256 dl = block.timestamp + 1 hours;
        bytes memory sig = _permit2Sig(
            ownPk, 40e6, 3, dl, _stakeWitness(address(0), 0, 40e6), STAKE_TYPE
        );
        vm.expectRevert(MockPermit2.InvalidSigner.selector);
        reg.topUpWithPermit2(own, 40e6, 3, dl, sig);
    }

    function test_permit2_1271OwnerJoins() public {
        Mock1271Wallet w = new Mock1271Wallet(own);
        usdg.mint(address(w), MIN);
        vm.prank(own);
        w.exec(
            address(usdg), abi.encodeCall(IERC20.approve, (PERMIT2, type(uint256).max))
        );
        uint256 dl = block.timestamp + 1 hours;
        // The signer key signs; Permit2 asks the wallet (ERC-1271).
        bytes memory sig =
            _permit2Sig(ownPk, MIN, 1, dl, _stakeWitness(opHot, 0, MIN), STAKE_TYPE);
        vm.prank(opHot);
        reg.joinWithPermit2(address(w), MIN, 0, opHot, 1, dl, sig);
        assertEq(_stake(address(w)), MIN);
        assertEq(reg.ownerOfOp(opHot), address(w));
    }

    // ------------------------------------------------------------ owner signatures

    function test_sig_setOperatorByRelayerIsPending() public {
        _joinPermit2(address(0), relayer);
        uint256 dl = block.timestamp + 1 hours;
        bytes memory sig = _ownerSig(ownPk, _setOpHash(own, opHot, 0, dl));
        vm.prank(relayer);
        reg.setOperatorBySig(own, opHot, dl, sig);
        (address op, address pending) = _op(own);
        assertEq(op, address(0));
        assertEq(pending, opHot);
        assertEq(reg.nonces(own), 1);
        // Replay: the nonce moved on.
        vm.expectRevert(ISeerAgentRegistry.BadSignature.selector);
        reg.setOperatorBySig(own, opHot, dl, sig);
        vm.prank(opHot);
        reg.acceptOperator(own);
        assertEq(reg.ownerOfOp(opHot), own);
    }

    function test_sig_setOperatorByOperatorIsSet() public {
        _joinPermit2(address(0), relayer);
        uint256 dl = block.timestamp + 1 hours;
        bytes memory sig = _ownerSig(ownPk, _setOpHash(own, opHot, 0, dl));
        vm.prank(opHot);
        reg.setOperatorBySig(own, opHot, dl, sig);
        assertEq(reg.ownerOfOp(opHot), own);
    }

    function test_sig_badSignerAndExpired() public {
        _joinPermit2(address(0), relayer);
        uint256 dl = block.timestamp + 1 hours;
        // The operator key signs for the owner: rejected.
        bytes memory bad = _ownerSig(opPk, _setOpHash(own, opHot, 0, dl));
        vm.expectRevert(ISeerAgentRegistry.BadSignature.selector);
        reg.setOperatorBySig(own, opHot, dl, bad);
        // Signed for another operator.
        bytes memory other = _ownerSig(ownPk, _setOpHash(own, carol, 0, dl));
        vm.expectRevert(ISeerAgentRegistry.BadSignature.selector);
        reg.setOperatorBySig(own, opHot, dl, other);
        // Expired.
        bytes memory good = _ownerSig(ownPk, _setOpHash(own, opHot, 0, dl));
        vm.warp(dl + 1);
        vm.expectRevert(ISeerAgentRegistry.Expired.selector);
        reg.setOperatorBySig(own, opHot, dl, good);
        // Owner not joined.
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.setOperatorBySig(carol, opHot, dl, good);
    }

    function test_sig_useNonceCancels() public {
        _joinPermit2(address(0), relayer);
        uint256 dl = block.timestamp + 1 hours;
        bytes memory sig = _ownerSig(ownPk, _setOpHash(own, opHot, 0, dl));
        vm.prank(own);
        reg.useNonce();
        vm.expectRevert(ISeerAgentRegistry.BadSignature.selector);
        reg.setOperatorBySig(own, opHot, dl, sig);
    }

    function test_sig_removeOperatorBySig() public {
        _joinPermit2(opHot, opHot);
        uint256 dl = block.timestamp + 1 hours;
        bytes32 h =
            keccak256(abi.encode(reg.REMOVE_OPERATOR_TYPEHASH(), own, uint256(0), dl));
        // The operator key cannot sign for the owner.
        bytes memory opRm = _ownerSig(opPk, h);
        vm.expectRevert(ISeerAgentRegistry.BadSignature.selector);
        reg.removeOperatorBySig(own, dl, opRm);
        bytes memory ownRm = _ownerSig(ownPk, h);
        vm.prank(relayer);
        reg.removeOperatorBySig(own, dl, ownRm);
        assertEq(reg.ownerOfOp(opHot), address(0));
        vm.expectRevert(ISeerAgentRegistry.NotAgent.selector);
        reg.resolve(opHot);
    }

    function test_sig_1271OwnerSetsOperator() public {
        Mock1271Wallet w = new Mock1271Wallet(own);
        usdg.mint(address(w), MIN);
        vm.startPrank(own);
        w.exec(address(usdg), abi.encodeCall(IERC20.approve, (address(reg), MIN)));
        w.exec(address(reg), abi.encodeCall(SeerAgentRegistry.join, (MIN, 0, "safe")));
        vm.stopPrank();
        uint256 dl = block.timestamp + 1 hours;
        bytes memory sig = _ownerSig(ownPk, _setOpHash(address(w), opHot, 0, dl));
        vm.prank(opHot);
        reg.setOperatorBySig(address(w), opHot, dl, sig);
        assertEq(reg.ownerOfOp(opHot), address(w));
        // A signature from another key is rejected by the wallet.
        bytes memory bad = _ownerSig(opPk, _setOpHash(address(w), carol, 1, dl));
        vm.expectRevert(ISeerAgentRegistry.BadSignature.selector);
        reg.setOperatorBySig(address(w), carol, dl, bad);
    }

    // ------------------------------------------------------------ operator has no money power

    function test_operatorCannotMoveOrChangeStake() public {
        _joinPermit2(opHot, opHot);
        assertEq(reg.resolve(opHot), own);
        usdg.mint(opHot, 500e6);
        vm.startPrank(opHot);
        usdg.approve(address(reg), type(uint256).max);
        usdg.approve(PERMIT2, type(uint256).max);
        // Every money and state path is keyed by msg.sender as the owner.
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.withdrawFree(1);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.requestExit();
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.withdraw();
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.topUp(1);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.setOperator(carol);
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.removeOperator();
        vm.expectRevert(ISeerAgentRegistry.NotJoined.selector);
        reg.setAgentId(0);
        // It cannot join as an owner while it is an operator.
        vm.expectRevert(ISeerAgentRegistry.IsOperator.selector);
        reg.join(MIN, 0, "");
        // It cannot sign for the owner.
        uint256 dl = block.timestamp + 1 hours;
        bytes memory bad = _ownerSig(opPk, _setOpHash(own, carol, 0, dl));
        vm.expectRevert(ISeerAgentRegistry.BadSignature.selector);
        reg.setOperatorBySig(own, carol, dl, bad);
        bytes32 rh =
            keccak256(abi.encode(reg.REMOVE_OPERATOR_TYPEHASH(), own, uint256(0), dl));
        bytes memory opRm = _ownerSig(opPk, rh);
        vm.expectRevert(ISeerAgentRegistry.BadSignature.selector);
        reg.removeOperatorBySig(own, dl, opRm);
        // A top-up signed by the operator key for the owner fails in Permit2.
        bytes32 w =
            keccak256(abi.encode(keccak256("SeerTopUp(uint256 amount)"), uint256(1e6)));
        bytes memory psig = _permit2Sig(opPk, 1e6, 9, dl, w, TOPUP_TYPE);
        vm.expectRevert(MockPermit2.InvalidSigner.selector);
        reg.topUpWithPermit2(own, 1e6, 9, dl, psig);
        // Its own nonce is not the owner's nonce.
        reg.useNonce();
        vm.stopPrank();

        assertEq(_stake(own), MIN);
        assertEq(reg.nonces(own), 0);
        assertEq(usdg.balanceOf(opHot), 500e6);
        (,,,,,, address op,,) = reg.agents(own);
        assertEq(op, opHot);
        (,, uint64 joinedAt, uint64 exitAt,,,,,) = reg.agents(own);
        assertGt(joinedAt, 0);
        assertEq(exitAt, 0);
    }

    // ------------------------------------------------------------ track record

    function test_tally_onlySlasherAndCounts() public {
        _join(alice, MIN);
        vm.expectRevert(ISeerAgentRegistry.NotSlasher.selector);
        reg.tally(alice, true);

        vm.expectEmit(address(reg));
        emit ISeerAgentRegistry.Tallied(alice, true, 1, 1);
        vm.prank(sA);
        reg.tally(alice, true);
        vm.prank(sB);
        reg.tally(alice, false);
        vm.prank(sA);
        reg.strike(alice);
        (uint32 votes, uint32 wins, uint8 strikes) = reg.trackRecord(alice);
        assertEq(votes, 2);
        assertEq(wins, 1);
        assertEq(strikes, 1);
    }

    function test_tally_staysAfterWithdraw() public {
        _join(alice, MIN);
        vm.prank(sA);
        reg.tally(alice, true);
        vm.prank(alice);
        reg.requestExit();
        vm.warp(block.timestamp + UNBOND);
        vm.prank(alice);
        reg.withdraw();
        (uint32 votes, uint32 wins,) = reg.trackRecord(alice);
        assertEq(votes, 1);
        assertEq(wins, 1);
    }
}
