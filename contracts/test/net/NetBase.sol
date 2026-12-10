// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockTruthMarket} from "test/seer/audit/MockTruthMarket.sol";
import {MockUSDG} from "test/net/Mocks.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerNetAdjudicator} from "src/net/SeerNetAdjudicator.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";
import {SeerNetLens} from "src/net/SeerNetLens.sol";

/// @notice MockTruthMarket plus the core's permissionless timeout: at or after
///         deadline + buffer, anyone ends the market INVALID.
contract NetMockMarket is MockTruthMarket {
    constructor(
        address factory_,
        address adjudicator_,
        address creator_,
        string memory sqf,
        uint64 deadline_,
        uint64 buffer_
    ) MockTruthMarket(factory_, adjudicator_, creator_, sqf, deadline_, buffer_) {}

    function invalidate() external {
        require(block.timestamp >= uint256(deadline) + invalidationBuffer, "early");
        require(state != State.SETTLED, "settled");
        winningOutcome = 2;
        state = State.SETTLED;
    }
}

/// @notice Shared setup: a registry with testnet values, a SeerNetAdjudicator (its
///         votes contract bound as the slasher), five joined agents and one market.
abstract contract NetBase is Test {
    string internal constant SQF =
        unicode"§question Will X happen?\n§rule YES if X; NO otherwise; INVALID only if X is cancelled.\n§deadline 2026-10-20T21:30:00Z";
    uint48 internal constant VETO = 3600;
    uint64 internal constant BUF = 7 days;
    uint64 internal constant FROM = 23_000_000;
    uint96 internal constant MIN = 100e6;
    uint96 internal constant LOCK = 20e6;
    uint96 internal constant BOUNTY = 30e6;
    uint64 internal constant COMMIT = 12 hours;
    uint64 internal constant REVEAL = 6 hours;
    uint64 internal constant NET_VETO = 24 hours;
    bytes32 internal constant SPEC = keccak256("spec");
    bytes32 internal constant EV = keccak256("evidence");

    uint8 internal constant YES = 1;
    uint8 internal constant NO = 2;
    uint8 internal constant INVALID = 3;
    uint8 internal constant TOO_EARLY = 4;

    address internal constant CREATOR = address(0xE80B);
    address internal constant GUARD = address(0x6A4D);
    address internal constant FEES = address(0xFEE5);
    address internal constant STRANGER = address(0x5757);
    uint256 internal constant PK = 0xA77E57;

    IERC20 internal usdg;
    SeerAgentRegistry internal reg;
    SeerNetAdjudicator internal adj;
    SeerNetVotes internal votes;
    SeerNetLens internal lens;
    uint64 internal DEADLINE;
    address internal m;
    address[] internal agents;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        usdg = _newToken();
        reg = new SeerAgentRegistry(usdg, address(0), MIN, LOCK, 1 days, 2 days, 3, 30 days, 7 days);
        adj = new SeerNetAdjudicator(address(this), VETO, GUARD, FEES, vm.addr(PK), 86400, NET_VETO, reg);
        votes = adj.votes();
        lens = new SeerNetLens(votes);
        address[] memory s = new address[](1);
        s[0] = address(votes);
        reg.bindSlashers(s);
        for (uint256 i; i < 6; ++i) {
            address a = makeAddr(string.concat("agent", vm.toString(i)));
            agents.push(a);
            _mint(a, MIN);
            vm.startPrank(a);
            usdg.approve(address(reg), type(uint256).max);
            reg.join(MIN, 0, "");
            vm.stopPrank();
        }
        DEADLINE = uint64(block.timestamp) + 3 days;
        m = _market();
        _mint(CREATOR, 1_000e6);
        vm.prank(CREATOR);
        usdg.approve(address(votes), type(uint256).max);
    }

    // ─── token ─────────────────────────────────────────────────────

    function _newToken() internal virtual returns (IERC20) {
        return IERC20(address(new MockUSDG()));
    }

    function _mint(address to, uint256 amount) internal {
        MockUSDG(address(usdg)).mint(to, amount);
    }

    // ─── market ────────────────────────────────────────────────────

    function _market() internal returns (address mk) {
        mk = address(new NetMockMarket(address(this), address(adj), CREATOR, SQF, DEADLINE, BUF));
        adj.configureMarket(
            mk, abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3)))
        );
    }

    function _cfg(uint64 resolveAfter, uint96 bounty) internal pure returns (ISeerNet.NetConfig memory c) {
        c.question = bytes(SQF);
        c.resolutionSpecHash = SPEC;
        c.resolveAfter = resolveAfter;
        c.bounty = bounty;
    }

    function _open(uint96 bounty) internal {
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(0, bounty), 0, "");
    }

    // ─── votes ─────────────────────────────────────────────────────

    function _salt(address a) internal pure returns (bytes32) {
        return keccak256(abi.encode("salt", a));
    }

    function _commit(address a, uint8 outcome) internal {
        bytes32 h = votes.commitHashOf(a, m, outcome, EV, _salt(a));
        vm.prank(a);
        votes.commitVote(m, h);
    }

    function _reveal(address a, uint8 outcome) internal {
        vm.prank(a);
        votes.revealVote(m, outcome, EV, _salt(a), "ipfs://ev");
    }

    /// Commit at the round start, reveal in the reveal phase, warp past it.
    function _round(uint8[] memory outs) internal {
        uint64 start = votes.netMarket(m).roundStart;
        if (block.timestamp < start) vm.warp(start);
        for (uint256 i; i < outs.length; ++i) {
            if (outs[i] != 0) _commit(agents[i], outs[i]);
        }
        vm.warp(start + COMMIT);
        for (uint256 i; i < outs.length; ++i) {
            if (outs[i] != 0) _reveal(agents[i], outs[i]);
        }
        vm.warp(start + COMMIT + REVEAL);
    }

    function _outs(uint8 a, uint8 b, uint8 c) internal pure returns (uint8[] memory o) {
        o = new uint8[](3);
        (o[0], o[1], o[2]) = (a, b, c);
    }

    function _outs5(uint8 a, uint8 b, uint8 c, uint8 d, uint8 e) internal pure returns (uint8[] memory o) {
        o = new uint8[](5);
        (o[0], o[1], o[2], o[3], o[4]) = (a, b, c, d, e);
    }

    // ─── IMD ───────────────────────────────────────────────────────

    function _proof(bytes32 id, uint256 answer, uint64 issuedAt) internal view returns (bytes memory) {
        IMDAttestation.Certificate memory c;
        (bytes32 qh,,,, uint16 panel, uint16 quorum) = adj.semanticBindings(m);
        c.requestId = id;
        c.chainId = 1;
        c.questionHash = qh;
        c.answerType = 3;
        c.answer = abi.encode(answer);
        c.fromBlock = FROM;
        c.toBlock = FROM;
        c.blockHash = bytes32(uint256(1));
        c.panelJobId = id;
        c.panelSize = panel;
        c.quorum = quorum;
        c.agreed = quorum;
        c.issuedAt = issuedAt;
        c.expiresAt = issuedAt + 86000;
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(adj)));
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, digest);
        return abi.encode(c, abi.encodePacked(r, s, v));
    }

    /// Commit an IMD request now (as `who`) and relay its answer 5 minutes later.
    function _imd(address who, bytes32 id, uint256 answer) internal {
        vm.prank(who);
        adj.commitRequest(m, id);
        uint64 at = uint64(block.timestamp) + 60;
        vm.warp(block.timestamp + 300);
        adj.relayCommitted(m, _proof(id, answer, at));
    }

    function _settle() internal {
        vm.warp(adj.getMarketState(m).vetoEndsAt);
        adj.settle(m);
    }

    function _state() internal view returns (uint8) {
        return lens.netState(m);
    }

    function _free(address a) internal view returns (uint96) {
        return reg.freeStake(a);
    }
}
