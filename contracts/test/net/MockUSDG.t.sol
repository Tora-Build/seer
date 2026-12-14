// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockUSDG} from "src/mocks/MockUSDG.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {MockPanel, Mock1271Wallet} from "test/net/Mocks.sol";

/// @notice MockUSDG: metadata, mint, EIP-2612 (v,r,s and bytes, ERC-1271) and
///         EIP-3009 as in Paxos lib/EIP3009.sol.
contract MockUSDGTest is Test {
    MockUSDG t;
    address alice;
    uint256 alicePk;
    address bob = makeAddr("bob");
    address eve = makeAddr("eve");

    event AuthorizationUsed(address indexed authorizer, bytes32 indexed nonce);
    event AuthorizationCanceled(address indexed authorizer, bytes32 indexed nonce);
    event AuthorizationAlreadyUsed(address indexed authorizer, bytes32 indexed nonce);

    function setUp() public {
        vm.warp(1_000_000);
        t = new MockUSDG();
        (alice, alicePk) = makeAddrAndKey("alice");
        t.mint(alice, 1_000e6);
    }

    function _digest(bytes32 structHash) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", t.DOMAIN_SEPARATOR(), structHash));
    }

    function _auth(
        uint256 pk,
        bytes32 typeHash,
        address from,
        address to,
        uint256 value,
        uint256 va,
        uint256 vb,
        bytes32 nonce
    ) internal view returns (uint8 v, bytes32 r, bytes32 s) {
        return vm.sign(
            pk, _digest(keccak256(abi.encode(typeHash, from, to, value, va, vb, nonce)))
        );
    }

    // ------------------------------------------------------------ basics

    function test_metadataAndMint() public {
        assertEq(t.name(), "Mock USDG");
        assertEq(t.symbol(), "USDG");
        assertEq(t.decimals(), 6);
        vm.prank(eve); // anyone may mint
        t.mint(bob, 5e6);
        assertEq(t.balanceOf(bob), 5e6);
        bytes32 dom = keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256("Mock USDG"),
                keccak256("1"),
                block.chainid,
                address(t)
            )
        );
        assertEq(t.DOMAIN_SEPARATOR(), dom);
    }

    /// The typehashes are the Paxos (and EIP-3009 / EIP-2612) ones.
    function test_typehashes() public view {
        assertEq(
            t.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(),
            keccak256(
                "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
            )
        );
        assertEq(
            t.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
            keccak256(
                "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
            )
        );
        assertEq(
            t.CANCEL_AUTHORIZATION_TYPEHASH(),
            keccak256("CancelAuthorization(address authorizer,bytes32 nonce)")
        );
        assertEq(
            t.PERMIT_TYPEHASH(),
            keccak256(
                "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
            )
        );
    }

    // ------------------------------------------------------------ EIP-2612

    function test_permit_vrsAndBytes() public {
        uint256 dl = block.timestamp + 1 hours;
        bytes32 sh = keccak256(abi.encode(t.PERMIT_TYPEHASH(), alice, bob, 7e6, 0, dl));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(alicePk, _digest(sh));
        t.permit(alice, bob, 7e6, dl, v, r, s);
        assertEq(t.allowance(alice, bob), 7e6);
        assertEq(t.nonces(alice), 1);
        // Replay fails (the nonce moved).
        vm.expectRevert();
        t.permit(alice, bob, 7e6, dl, v, r, s);
        // The bytes overload with the next nonce.
        sh = keccak256(abi.encode(t.PERMIT_TYPEHASH(), alice, bob, 9e6, 1, dl));
        (v, r, s) = vm.sign(alicePk, _digest(sh));
        t.permit(alice, bob, 9e6, dl, abi.encodePacked(r, s, v));
        assertEq(t.allowance(alice, bob), 9e6);
        // Expired.
        vm.warp(dl + 1);
        vm.expectRevert(MockUSDG.PermitExpired.selector);
        t.permit(alice, bob, 1, dl, abi.encodePacked(r, s, v));
    }

    function test_permit_erc1271Wallet() public {
        Mock1271Wallet w = new Mock1271Wallet(alice);
        uint256 dl = block.timestamp + 1 hours;
        bytes32 sh = keccak256(abi.encode(t.PERMIT_TYPEHASH(), address(w), bob, 3e6, 0, dl));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(alicePk, _digest(sh));
        t.permit(address(w), bob, 3e6, dl, abi.encodePacked(r, s, v));
        assertEq(t.allowance(address(w), bob), 3e6);
        // A signature by another key is refused.
        (, uint256 evePk) = makeAddrAndKey("eve2");
        sh = keccak256(abi.encode(t.PERMIT_TYPEHASH(), address(w), bob, 3e6, 1, dl));
        (v, r, s) = vm.sign(evePk, _digest(sh));
        vm.expectRevert(MockUSDG.InvalidSignature.selector);
        t.permit(address(w), bob, 3e6, dl, abi.encodePacked(r, s, v));
    }

    // ------------------------------------------------------------ EIP-3009

    function test_transferWithAuthorization_vrsAndBytes() public {
        bytes32 th = t.TRANSFER_WITH_AUTHORIZATION_TYPEHASH();
        uint256 vb = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _auth(alicePk, th, alice, bob, 10e6, 0, vb, "n1");
        vm.expectEmit(address(t));
        emit AuthorizationUsed(alice, "n1");
        vm.prank(eve); // anyone may send it
        t.transferWithAuthorization(alice, bob, 10e6, 0, vb, "n1", v, r, s);
        assertEq(t.balanceOf(bob), 10e6);
        assertTrue(t.authorizationState(alice, "n1"));

        (v, r, s) = _auth(alicePk, th, alice, bob, 4e6, 0, vb, "n2");
        t.transferWithAuthorization(alice, bob, 4e6, 0, vb, "n2", abi.encodePacked(r, s, v));
        assertEq(t.balanceOf(bob), 14e6);
    }

    /// Paxos: a used nonce does not revert. It emits AuthorizationAlreadyUsed and
    /// moves nothing.
    function test_usedNonce_isNoOp() public {
        bytes32 th = t.TRANSFER_WITH_AUTHORIZATION_TYPEHASH();
        uint256 vb = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _auth(alicePk, th, alice, bob, 10e6, 0, vb, "n1");
        t.transferWithAuthorization(alice, bob, 10e6, 0, vb, "n1", v, r, s);
        vm.expectEmit(address(t));
        emit AuthorizationAlreadyUsed(alice, "n1");
        t.transferWithAuthorization(alice, bob, 10e6, 0, vb, "n1", v, r, s);
        assertEq(t.balanceOf(bob), 10e6);
    }

    function test_validityWindow() public {
        bytes32 th = t.TRANSFER_WITH_AUTHORIZATION_TYPEHASH();
        uint256 va = block.timestamp + 10;
        uint256 vb = block.timestamp + 20;
        (uint8 v, bytes32 r, bytes32 s) = _auth(alicePk, th, alice, bob, 1e6, va, vb, "w");
        vm.warp(va); // validAfter is exclusive
        vm.expectRevert(MockUSDG.AuthorizationInvalid.selector);
        t.transferWithAuthorization(alice, bob, 1e6, va, vb, "w", v, r, s);
        vm.warp(vb); // validBefore is exclusive
        vm.expectRevert(MockUSDG.AuthorizationExpired.selector);
        t.transferWithAuthorization(alice, bob, 1e6, va, vb, "w", v, r, s);
        vm.warp(va + 1);
        t.transferWithAuthorization(alice, bob, 1e6, va, vb, "w", v, r, s);
        assertEq(t.balanceOf(bob), 1e6);
    }

    /// receiveWithAuthorization: only the payee may send it, and a receive
    /// signature is not a transfer signature (another typehash).
    function test_receiveWithAuthorization_onlyPayee() public {
        bytes32 th = t.RECEIVE_WITH_AUTHORIZATION_TYPEHASH();
        uint256 vb = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _auth(alicePk, th, alice, bob, 10e6, 0, vb, "r");
        vm.prank(eve);
        vm.expectRevert(MockUSDG.CallerMustBePayee.selector);
        t.receiveWithAuthorization(alice, bob, 10e6, 0, vb, "r", v, r, s);
        vm.prank(eve);
        vm.expectRevert(MockUSDG.CallerMustBePayee.selector);
        t.receiveWithAuthorization(alice, bob, 10e6, 0, vb, "r", abi.encodePacked(r, s, v));
        // The same signature through transferWithAuthorization does not verify.
        vm.prank(eve);
        vm.expectRevert(MockUSDG.InvalidSignature.selector);
        t.transferWithAuthorization(alice, bob, 10e6, 0, vb, "r", v, r, s);
        vm.prank(bob);
        t.receiveWithAuthorization(alice, bob, 10e6, 0, vb, "r", v, r, s);
        assertEq(t.balanceOf(bob), 10e6);
        // The bytes overload.
        (v, r, s) = _auth(alicePk, th, alice, bob, 2e6, 0, vb, "r2");
        vm.prank(bob);
        t.receiveWithAuthorization(alice, bob, 2e6, 0, vb, "r2", abi.encodePacked(r, s, v));
        assertEq(t.balanceOf(bob), 12e6);
    }

    function test_cancelAuthorization() public {
        bytes32 th = t.TRANSFER_WITH_AUTHORIZATION_TYPEHASH();
        uint256 vb = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _auth(alicePk, th, alice, bob, 10e6, 0, vb, "c");
        (uint8 cv, bytes32 cr, bytes32 cs) = vm.sign(
            alicePk,
            _digest(keccak256(abi.encode(t.CANCEL_AUTHORIZATION_TYPEHASH(), alice, bytes32("c"))))
        );
        _cancelByOtherKeyFails();
        vm.expectEmit(address(t));
        emit AuthorizationCanceled(alice, "c");
        t.cancelAuthorization(alice, "c", cv, cr, cs);
        assertTrue(t.authorizationState(alice, "c"));
        // A canceled nonce moves nothing.
        t.transferWithAuthorization(alice, bob, 10e6, 0, vb, "c", v, r, s);
        assertEq(t.balanceOf(bob), 0);
        // Cancel again: AuthorizationAlreadyUsed, no revert. The bytes overload.
        vm.expectEmit(address(t));
        emit AuthorizationAlreadyUsed(alice, "c");
        t.cancelAuthorization(alice, "c", abi.encodePacked(cr, cs, cv));
    }

    function _cancelByOtherKeyFails() internal {
        (, uint256 evePk) = makeAddrAndKey("eve3");
        (uint8 ev, bytes32 er, bytes32 es) = vm.sign(
            evePk,
            _digest(keccak256(abi.encode(t.CANCEL_AUTHORIZATION_TYPEHASH(), alice, bytes32("c"))))
        );
        vm.expectRevert(MockUSDG.InvalidSignature.selector);
        t.cancelAuthorization(alice, "c", ev, er, es);
    }

    /// An ERC-1271 wallet signs EIP-3009 (v,r,s or bytes, as in Paxos).
    function test_erc1271_authorization() public {
        Mock1271Wallet w = new Mock1271Wallet(alice);
        t.mint(address(w), 50e6);
        bytes32 th = t.RECEIVE_WITH_AUTHORIZATION_TYPEHASH();
        uint256 vb = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _auth(alicePk, th, address(w), bob, 20e6, 0, vb, "s");
        vm.prank(bob);
        t.receiveWithAuthorization(address(w), bob, 20e6, 0, vb, "s", v, r, s);
        assertEq(t.balanceOf(bob), 20e6);
        // A signature by another key is refused.
        (, uint256 evePk) = makeAddrAndKey("eve4");
        (v, r, s) = _auth(evePk, th, address(w), bob, 20e6, 0, vb, "s2");
        vm.prank(bob);
        vm.expectRevert(MockUSDG.InvalidSignature.selector);
        t.receiveWithAuthorization(address(w), bob, 20e6, 0, vb, "s2", v, r, s);
    }

    /// Fuzz: a signed transfer moves exactly `value` once; any other value, payee or
    /// signer fails.
    function testFuzz_transferWithAuthorization(
        uint96 value,
        bytes32 nonce,
        address to,
        uint96 other
    ) public {
        vm.assume(to != address(0) && to != alice);
        value = uint96(bound(value, 0, 1_000e6));
        bytes32 th = t.TRANSFER_WITH_AUTHORIZATION_TYPEHASH();
        uint256 vb = block.timestamp + 1;
        (uint8 v, bytes32 r, bytes32 s) = _auth(alicePk, th, alice, to, value, 0, vb, nonce);
        if (other != value) {
            vm.expectRevert(MockUSDG.InvalidSignature.selector);
            t.transferWithAuthorization(alice, to, other, 0, vb, nonce, v, r, s);
        }
        uint256 before = t.balanceOf(to);
        t.transferWithAuthorization(alice, to, value, 0, vb, nonce, v, r, s);
        assertEq(t.balanceOf(to) - before, value);
        t.transferWithAuthorization(alice, to, value, 0, vb, nonce, v, r, s);
        assertEq(t.balanceOf(to) - before, value);
    }
}

/// @notice SeerAgentRegistry with MockUSDG: the one-signature join and top-up
///         (EIP-3009) end to end, and the attacks on the authorization.
contract MockUSDGRegistryTest is Test {
    uint96 constant MIN = 100e6;
    uint96 constant LOCK = 20e6;

    MockUSDG t;
    SeerAgentRegistry reg;
    address own;
    uint256 ownPk;
    address op;
    address relayer = makeAddr("relayer");
    address eve = makeAddr("eve");

    function setUp() public {
        vm.warp(1_000_000);
        t = new MockUSDG();
        reg = new SeerAgentRegistry(
            IERC20(address(t)), address(0), MIN, LOCK, 1 days, 2 days, 3, 30 days, 7 days, 0
        );
        address[] memory s = new address[](1);
        s[0] = makeAddr("slasher");
        reg.bindSlashers(s, address(new MockPanel(address(reg))));
        (own, ownPk) = makeAddrAndKey("coldOwner");
        op = makeAddr("hotOp");
        t.mint(own, 1_000e6);
    }

    function _sign(uint256 pk, address from, uint96 amount, bytes32 nonce, uint256 vb, bytes32 salt)
        internal
        view
        returns (SeerAgentRegistry.Auth memory)
    {
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                t.DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        t.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
                        from,
                        address(reg),
                        uint256(amount),
                        uint256(0),
                        vb,
                        nonce
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return SeerAgentRegistry.Auth(0, vb, salt, v, r, s);
    }

    function _stake(address who) internal view returns (uint96 s) {
        (s,,,,,,,,) = reg.agents(who);
    }

    /// The owner signs once; a relayer (here the operator) sends the join. The
    /// owner sends no transaction.
    function test_joinAndTopUpWithAuthorization() public {
        uint256 vb = block.timestamp + 1 hours;
        bytes32 n = reg.joinNonce(own, op, 0, 150e6, "s1");
        SeerAgentRegistry.Auth memory a = _sign(ownPk, own, 150e6, n, vb, "s1");
        vm.prank(op); // the operator sends it, so it is set at once
        reg.joinWithAuthorization(own, 150e6, 0, op, a);
        assertEq(_stake(own), 150e6);
        assertEq(t.balanceOf(address(reg)), 150e6);
        assertEq(t.balanceOf(own), 850e6);
        assertEq(reg.ownerOfOp(op), own);
        assertTrue(t.authorizationState(own, n));

        bytes32 n2 = reg.topUpNonce(own, 50e6, "t1");
        SeerAgentRegistry.Auth memory b = _sign(ownPk, own, 50e6, n2, vb, "t1");
        vm.prank(relayer);
        reg.topUpWithAuthorization(own, 50e6, b);
        assertEq(_stake(own), 200e6);
        assertEq(t.balanceOf(address(reg)), 200e6);
        assertEq(reg.totalStake(), 200e6);
    }

    /// A front-runner who sees the join in the mempool cannot use the
    /// authorization: the token only lets the payee (the registry) send it, the
    /// receive signature is not a transfer signature, and the registry nonce binds
    /// the operator, agent id and amount.
    function test_frontRun_isNotPossible() public {
        uint256 vb = block.timestamp + 1 hours;
        bytes32 n = reg.joinNonce(own, op, 0, 150e6, "s1");
        SeerAgentRegistry.Auth memory a = _sign(ownPk, own, 150e6, n, vb, "s1");
        // 1. Direct to the token: only the payee (the registry) may send it, and
        //    the signature binds the payee, so eve cannot name herself.
        vm.prank(eve);
        vm.expectRevert(MockUSDG.CallerMustBePayee.selector);
        t.receiveWithAuthorization(own, address(reg), 150e6, 0, vb, n, a.v, a.r, a.s);
        vm.prank(eve);
        vm.expectRevert(MockUSDG.InvalidSignature.selector);
        t.receiveWithAuthorization(own, eve, 150e6, 0, vb, n, a.v, a.r, a.s);
        // 2. As a transfer: another typehash, so the signature does not verify.
        vm.prank(eve);
        vm.expectRevert(MockUSDG.InvalidSignature.selector);
        t.transferWithAuthorization(own, address(reg), 150e6, 0, vb, n, a.v, a.r, a.s);
        // 3. Through the registry with another operator: another nonce.
        vm.prank(eve);
        vm.expectRevert(MockUSDG.InvalidSignature.selector);
        reg.joinWithAuthorization(own, 150e6, 0, eve, a);
        // 4. Through the registry as a top-up of the same amount: another nonce.
        vm.prank(eve);
        vm.expectRevert(); // NotJoined first
        reg.topUpWithAuthorization(own, 150e6, a);
        assertEq(t.balanceOf(own), 1_000e6);
        // The real join still works.
        vm.prank(relayer);
        reg.joinWithAuthorization(own, 150e6, 0, op, a);
        assertEq(_stake(own), 150e6);
        (, address pending) = _ops(own);
        assertEq(pending, op); // a relayer only proposes the operator
    }

    function _ops(address who) internal view returns (address o, address p) {
        (,,,,,, o, p,) = reg.agents(who);
    }

    /// Paxos returns with no transfer on a used nonce. The registry checks its
    /// balance, so a replayed top-up cannot add stake for free.
    function test_replayedTopUp_givesNoFreeStake() public {
        uint256 vb = block.timestamp + 1 hours;
        bytes32 n = reg.joinNonce(own, address(0), 0, 100e6, "s");
        reg.joinWithAuthorization(own, 100e6, 0, address(0), _sign(ownPk, own, 100e6, n, vb, "s"));
        bytes32 n2 = reg.topUpNonce(own, 50e6, "t");
        SeerAgentRegistry.Auth memory b = _sign(ownPk, own, 50e6, n2, vb, "t");
        reg.topUpWithAuthorization(own, 50e6, b);
        vm.prank(eve);
        vm.expectRevert(ISeerAgentRegistry.NotPaid.selector);
        reg.topUpWithAuthorization(own, 50e6, b);
        assertEq(_stake(own), 150e6);
        assertEq(t.balanceOf(address(reg)), 150e6);
    }

    /// A rejoin after withdraw cannot replay the old join authorization.
    function test_replayedJoinAfterWithdraw_refused() public {
        uint256 vb = block.timestamp + 30 days;
        bytes32 n = reg.joinNonce(own, address(0), 0, 100e6, "s");
        SeerAgentRegistry.Auth memory a = _sign(ownPk, own, 100e6, n, vb, "s");
        reg.joinWithAuthorization(own, 100e6, 0, address(0), a);
        vm.prank(own);
        reg.requestExit();
        vm.warp(block.timestamp + 2 days);
        vm.prank(own);
        reg.withdraw();
        assertEq(t.balanceOf(own), 1_000e6);
        vm.prank(eve);
        vm.expectRevert(ISeerAgentRegistry.NotPaid.selector);
        reg.joinWithAuthorization(own, 100e6, 0, address(0), a);
    }

    /// The owner cancels a signed join before it is sent: the join then fails.
    function test_canceledAuthorization_refused() public {
        uint256 vb = block.timestamp + 1 hours;
        bytes32 n = reg.joinNonce(own, address(0), 0, 100e6, "s");
        SeerAgentRegistry.Auth memory a = _sign(ownPk, own, 100e6, n, vb, "s");
        (uint8 cv, bytes32 cr, bytes32 cs) = vm.sign(
            ownPk,
            keccak256(
                abi.encodePacked(
                    "\x19\x01",
                    t.DOMAIN_SEPARATOR(),
                    keccak256(abi.encode(t.CANCEL_AUTHORIZATION_TYPEHASH(), own, n))
                )
            )
        );
        t.cancelAuthorization(own, n, cv, cr, cs);
        vm.expectRevert(ISeerAgentRegistry.NotPaid.selector);
        reg.joinWithAuthorization(own, 100e6, 0, address(0), a);
        assertFalse(reg.isJoined(own));
    }

    /// A Safe-like ERC-1271 owner joins with EIP-3009: the token checks the wallet.
    function test_erc1271OwnerJoins() public {
        Mock1271Wallet w = new Mock1271Wallet(own);
        t.mint(address(w), 200e6);
        uint256 vb = block.timestamp + 1 hours;
        bytes32 n = reg.joinNonce(address(w), address(0), 0, 120e6, "w");
        SeerAgentRegistry.Auth memory a = _sign(ownPk, address(w), 120e6, n, vb, "w");
        vm.prank(relayer);
        reg.joinWithAuthorization(address(w), 120e6, 0, address(0), a);
        assertEq(_stake(address(w)), 120e6);
    }

    /// Fuzz: a join and a top-up of any valid amount move exactly that amount.
    function testFuzz_joinTopUp(uint96 j, uint96 u, bytes32 salt) public {
        j = uint96(bound(j, MIN, 600e6));
        u = uint96(bound(u, 1, 1_000e6 - j));
        uint256 vb = block.timestamp + 1 hours;
        bytes32 n = reg.joinNonce(own, address(0), 0, j, salt);
        reg.joinWithAuthorization(own, j, 0, address(0), _sign(ownPk, own, j, n, vb, salt));
        bytes32 n2 = reg.topUpNonce(own, u, salt);
        reg.topUpWithAuthorization(own, u, _sign(ownPk, own, u, n2, vb, salt));
        assertEq(_stake(own), uint256(j) + u);
        assertEq(t.balanceOf(address(reg)), uint256(j) + u);
        assertEq(t.balanceOf(own), 1_000e6 - uint256(j) - u);
    }
}
