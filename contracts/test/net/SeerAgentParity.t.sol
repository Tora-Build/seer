// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NetBase} from "test/net/NetBase.sol";

/// @notice Fixed test vectors that seer-agent (Rust) must match. The same numbers
///         are in agents/seer-agent/tests/parity.rs. If you change a hash rule in a
///         contract, change both files.
contract SeerAgentParityTest is NetBase {
    address constant OWNER = address(0x1111);
    address constant VOTES = address(0x2222);
    address constant MARKET = address(0x3333);
    address constant REGISTRY = address(0x4444);
    address constant TOKEN = address(0x5555);
    address constant OPERATOR = address(0x6666);
    address constant USDG = 0x7E955252E15c84f5768B83c41a71F9eba181802F;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint256 constant CHAIN = 46630;
    uint256 constant AGENT_ID = 42;
    uint96 constant AMOUNT = 100e6;
    uint256 constant DEADLINE_SIG = 2_000_000_000;
    uint256 constant P2_NONCE = 7;

    bytes32 constant EXPECT_COMMIT =
        0xb3f2484158dda2868cba1d24df3f6901e1aae14dc3c6379bf23f9b5e876b9cd1;
    bytes32 constant EXPECT_JOIN_NONCE =
        0xfecf6253aa8e8319a15aa35d15017fbe07c4033fdccfacb89615de3dc08ec684;
    bytes32 constant EXPECT_TOPUP_NONCE =
        0x6d38088364e42ab592281cc0e4310ee39170b581b5dc53196634c6c48f81c1ce;
    bytes32 constant EXPECT_3009 =
        0x74263272be4153e22c04102c2a0d4bb20816150e2428ab9ae7a1ab37bb352511;
    bytes32 constant EXPECT_PERMIT2 =
        0x2f13b978db388e505aa02fa997d1c13c6969fee146c69ec69c93af2a8062f216;
    bytes32 constant EXPECT_SET_OP =
        0x318d0e07aa488b7f1e7feb8646ab42746e243b30ea26605172c3a4f2acbb0d05;
    bytes32 constant EXPECT_EVIDENCE =
        0x4123fbf32133b0a7ef370c086c1668a2b0ef6a95c11b3b51da2ac62c39a0ff05;

    string constant EVIDENCE_JSON =
        unicode'{"a":1,"b":[true,null,"x"],"c":{"d":"é\\n","e":-2}}';

    function _commit(
        address owner,
        address votes_,
        uint256 chain,
        address market,
        bytes32 qh,
        bytes32 cr,
        uint8 outcome,
        bytes32 ev,
        bytes32 salt
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(owner, votes_, chain, market, qh, cr, outcome, ev, salt));
    }

    function _joinNonce(address reg_, uint256 chain) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(keccak256("SeerJoin"), reg_, chain, OWNER, OPERATOR, AGENT_ID, AMOUNT, keccak256("salt"))
        );
    }

    function _topUpNonce(address reg_, uint256 chain) internal pure returns (bytes32) {
        return keccak256(abi.encode(keccak256("SeerTopUp"), reg_, chain, OWNER, AMOUNT, keccak256("salt")));
    }

    function _domain(string memory name, string memory version, uint256 chain, address vc)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chain,
                vc
            )
        );
    }

    function vectors()
        public
        pure
        returns (bytes32 commit, bytes32 jn, bytes32 tn, bytes32 d3009, bytes32 dp2, bytes32 dso, bytes32 ev)
    {
        commit = _commit(
            OWNER, VOTES, CHAIN, MARKET, keccak256("question"), keccak256("clarifications"), 1,
            keccak256("evidence"), keccak256("salt")
        );
        jn = _joinNonce(REGISTRY, CHAIN);
        tn = _topUpNonce(REGISTRY, CHAIN);

        bytes32 s3009 = keccak256(
            abi.encode(
                keccak256(
                    "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
                ),
                OWNER,
                REGISTRY,
                uint256(AMOUNT),
                uint256(0),
                DEADLINE_SIG,
                jn
            )
        );
        d3009 = keccak256(abi.encodePacked(hex"1901", _domain("Global Dollar", "1", CHAIN, USDG), s3009));

        // Permit2 domain has no version.
        bytes32 p2domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,uint256 chainId,address verifyingContract)"),
                keccak256("Permit2"),
                CHAIN,
                PERMIT2
            )
        );
        bytes32 witness = keccak256(
            abi.encode(
                keccak256("SeerStake(address operator,uint256 agentId,uint256 amount)"),
                OPERATOR,
                AGENT_ID,
                uint256(AMOUNT)
            )
        );
        bytes32 perm = keccak256(
            abi.encode(keccak256("TokenPermissions(address token,uint256 amount)"), TOKEN, uint256(AMOUNT))
        );
        bytes32 typeHash = keccak256(
            abi.encodePacked(
                "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
                "SeerStake witness)SeerStake(address operator,uint256 agentId,uint256 amount)TokenPermissions(address token,uint256 amount)"
            )
        );
        bytes32 sp2 = keccak256(abi.encode(typeHash, perm, REGISTRY, P2_NONCE, DEADLINE_SIG, witness));
        dp2 = keccak256(abi.encodePacked(hex"1901", p2domain, sp2));

        bytes32 sso = keccak256(
            abi.encode(
                keccak256("SetOperator(address owner,address operator,uint256 nonce,uint256 deadline)"),
                OWNER,
                OPERATOR,
                uint256(0),
                DEADLINE_SIG
            )
        );
        dso = keccak256(abi.encodePacked(hex"1901", _domain("SeerAgentRegistry", "1", CHAIN, REGISTRY), sso));

        ev = keccak256(bytes(EVIDENCE_JSON));
    }

    function test_fixedVectors() public pure {
        (bytes32 c, bytes32 jn, bytes32 tn, bytes32 d3009, bytes32 dp2, bytes32 dso, bytes32 ev) = vectors();
        assertEq(c, EXPECT_COMMIT, "commit hash");
        assertEq(jn, EXPECT_JOIN_NONCE, "join nonce");
        assertEq(tn, EXPECT_TOPUP_NONCE, "top-up nonce");
        assertEq(d3009, EXPECT_3009, "3009 digest");
        assertEq(dp2, EXPECT_PERMIT2, "permit2 digest");
        assertEq(dso, EXPECT_SET_OP, "set operator digest");
        assertEq(ev, EXPECT_EVIDENCE, "evidence hash");
    }

    /// The formulas above are the ones the live contracts use.
    function test_formulasMatchContracts() public {
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(0, 0), 0, "");
        vm.prank(CREATOR);
        votes.postClarification(m, keccak256("c1"), "ipfs://c1");
        bytes32 cr = keccak256(abi.encode(bytes32(0), uint8(0), keccak256("c1")));
        bytes32 qh = keccak256(bytes(SQF));
        bytes32 salt = keccak256("salt");
        assertEq(
            votes.commitHashOf(OWNER, m, 2, EV, salt),
            _commit(OWNER, address(votes), block.chainid, m, qh, cr, 2, EV, salt)
        );
        assertEq(
            reg.joinNonce(OWNER, OPERATOR, AGENT_ID, AMOUNT, salt),
            _joinNonce(address(reg), block.chainid)
        );
        assertEq(reg.topUpNonce(OWNER, AMOUNT, salt), _topUpNonce(address(reg), block.chainid));
        assertEq(reg.DOMAIN_SEPARATOR(), _domain("SeerAgentRegistry", "1", block.chainid, address(reg)));
    }
}
