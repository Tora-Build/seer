// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {NetBase, NetMockMarket} from "test/net/NetBase.sol";
import {Mock3009USDG, MockPermit2, Mock1271Wallet} from "test/net/Mocks.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerNetPayouts} from "src/net/SeerNetPayouts.sol";

/// @notice The two signed bounty paths of openNet: EIP-3009 receiveWithAuthorization
///         (real USDG shape) and Permit2 permitWitnessTransferFrom (any ERC-20,
///         ERC-1271 owners too). A relayer sends; the creator only signs.
contract SeerNetBountySigTest is NetBase {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint256 internal constant CPK = 0xC4EA7012;
    address internal signer;
    address internal relayer = address(0x4E1A);

    function _newToken() internal override returns (IERC20) {
        return IERC20(address(new Mock3009USDG()));
    }

    function setUp() public override {
        super.setUp();
        signer = vm.addr(CPK);
        m = _marketBy(signer);
        _mint(signer, 1_000e6);
        vm.etch(PERMIT2, address(new MockPermit2()).code);
    }

    function _marketBy(address creator) internal returns (address mk) {
        mk = address(new NetMockMarket(address(this), address(adj), creator, SQF, DEADLINE, BUF));
        adj.configureMarket(
            mk, abi.encode(creator, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3)))
        );
    }

    // ─── EIP-3009 ──────────────────────────────────────────────────

    function _auth(uint96 amount, bytes32 spec, uint64 ra, bytes32 salt)
        internal
        view
        returns (bytes memory)
    {
        bytes32 nonce = payouts.bountyNonce(m, spec, ra, amount, salt);
        Mock3009USDG t = Mock3009USDG(address(usdg));
        bytes32 digest = keccak256(abi.encodePacked(
            "\x19\x01",
            t.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(t.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(), signer, address(payouts), uint256(amount), uint256(0), block.timestamp + 1 hours, nonce))
        ));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(CPK, digest);
        return abi.encode(SeerNetPayouts.Auth3009(0, block.timestamp + 1 hours, salt, v, r, s));
    }

    function test_3009_relayerOpens() public {
        bytes memory pay = _auth(BOUNTY, SPEC, 0, "s1");
        vm.prank(relayer);
        votes.openNet(m, _cfg(0, BOUNTY), 1, pay);
        assertEq(usdg.balanceOf(address(payouts)), BOUNTY);
        assertEq(payouts.moneyOf(m).collected, BOUNTY);
        assertEq(votes.netMarket(m).creator, signer);
    }

    /// The nonce binds the config: a relayer cannot change the spec, resolveAfter or
    /// the amount, and the authorization cannot open another market.
    function test_3009_bindsConfig() public {
        bytes memory pay = _auth(BOUNTY, SPEC, 0, "s1");
        ISeerNet.NetConfig memory c = _cfg(0, BOUNTY);
        c.resolutionSpecHash = keccak256("other");
        vm.prank(relayer);
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        votes.openNet(m, c, 1, pay);

        vm.prank(relayer);
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        votes.openNet(m, _cfg(DEADLINE + 1 hours, BOUNTY), 1, pay);

        vm.prank(relayer);
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        votes.openNet(m, _cfg(0, BOUNTY - 1), 1, pay);

        address other = _marketBy(signer);
        vm.prank(relayer);
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        votes.openNet(other, _cfg(0, BOUNTY), 1, pay);
    }

    /// A signature of someone other than the creator does not pay.
    function test_3009_wrongSigner() public {
        address mk = _marketBy(CREATOR);
        bytes memory pay = _auth(BOUNTY, SPEC, 0, "s1");
        vm.prank(relayer);
        vm.expectRevert(Mock3009USDG.InvalidSignature.selector);
        votes.openNet(mk, _cfg(0, BOUNTY), 1, pay);
    }

    // ─── Permit2 ───────────────────────────────────────────────────

    function _permitSig(uint256 key, address owner, uint96 amount, uint256 nonce, bytes32 witness)
        internal
        view
        returns (bytes memory)
    {
        owner;
        MockPermit2 p2 = MockPermit2(PERMIT2);
        string memory wt = "SeerBounty witness)SeerBounty(address market,bytes32 resolutionSpecHash,uint64 resolveAfter)TokenPermissions(address token,uint256 amount)";
        bytes32 dataHash = keccak256(abi.encode(
            keccak256(abi.encodePacked(p2.STUB(), wt)),
            keccak256(abi.encode(p2.TOKEN_PERMISSIONS_TYPEHASH(), address(usdg), uint256(amount))),
            address(payouts),
            nonce,
            block.timestamp + 1 hours,
            witness
        ));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", p2.DOMAIN_SEPARATOR(), dataHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function test_permit2_relayerOpens() public {
        vm.prank(signer);
        usdg.approve(PERMIT2, type(uint256).max);
        bytes memory sig = _permitSig(CPK, signer, BOUNTY, 7, payouts.bountyWitness(m, SPEC, 0));
        vm.prank(relayer);
        votes.openNet(m, _cfg(0, BOUNTY), 2, abi.encode(uint256(7), block.timestamp + 1 hours, sig));
        assertEq(usdg.balanceOf(address(payouts)), BOUNTY);
    }

    /// The witness binds the market, spec and resolveAfter.
    function test_permit2_bindsWitness() public {
        vm.prank(signer);
        usdg.approve(PERMIT2, type(uint256).max);
        bytes memory sig = _permitSig(CPK, signer, BOUNTY, 7, payouts.bountyWitness(m, SPEC, 0));
        ISeerNet.NetConfig memory c = _cfg(0, BOUNTY);
        c.resolutionSpecHash = keccak256("other");
        vm.prank(relayer);
        vm.expectRevert(MockPermit2.InvalidSigner.selector);
        votes.openNet(m, c, 2, abi.encode(uint256(7), block.timestamp + 1 hours, sig));
    }

    /// A Safe-like creator (ERC-1271) opens with Permit2.
    function test_permit2_erc1271Creator() public {
        Mock1271Wallet w = new Mock1271Wallet(signer);
        address mk = _marketBy(address(w));
        _mint(address(w), BOUNTY);
        vm.prank(signer);
        w.exec(address(usdg), abi.encodeCall(IERC20.approve, (PERMIT2, type(uint256).max)));
        bytes memory sig = _permitSig(CPK, address(w), BOUNTY, 1, payouts.bountyWitness(mk, SPEC, 0));
        vm.prank(relayer);
        votes.openNet(mk, _cfg(0, BOUNTY), 2, abi.encode(uint256(1), block.timestamp + 1 hours, sig));
        assertEq(payouts.moneyOf(mk).collected, BOUNTY);
    }
}
