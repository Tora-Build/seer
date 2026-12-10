// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NodeAFork, INodeAFactory} from "./NodeAFork.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicator} from "src/adjudicators/SeerIMDAdjudicator.sol";
import {IMarketFactory} from "test/node/IMarketFactory.sol";
import {IAMMEngine} from "test/node/IAMMEngine.sol";
import {DeployIMDAdjudicator} from "../../script/DeployIMDAdjudicator.s.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @notice Test-only prototype, not for deployment: agents bet without holding a token.
 *         In one transaction it creates the market (so it is the creator, hence the
 *         resolver under SeerIMDAdjudicator) and places every seat's bet. Seats above
 *         the opening price bet YES, seats below bet NO, each `sharesEach` shares.
 *         Opposite bets are matched inside (a YES share plus a NO share is worth 1);
 *         only the difference is bought on the AMM, in one trade, before anyone else
 *         can trade. After settle, each winning seat is paid what its shares are worth.
 *
 *         Trust: the operator (the sponsor) is trusted to pass IMD's panel record as it
 *         is: the seat wallets and their probabilities. Nothing here checks them against
 *         IMD; every market's inputs are emitted in `Opened` so anyone can compare.
 *         Agents never sign: a forecast only picks a side, never a size or a payee.
 *
 *         Money: each market is funded by its own `budget`, pulled from the operator.
 *         It pays the seed and the net trade; the matched collateral stays reserved for
 *         that market; the rest goes back. A market never spends another's reserve.
 */
contract BatchBetLauncher {
    using SafeERC20 for IERC20;

    struct Bets {
        address human; // who may commit the IMD request (the paying creator)
        address[] seats; // IMD's recorded seat wallets, strictly ascending
        uint16[] probBps; // each seat's parsed probability of YES
        uint256 sharesEach; // WAD shares per seat
        uint256 maxNetCost; // WAD cap on the one AMM trade
        uint256 budget; // native: the most this market may take from the operator
    }

    struct Book {
        address human;
        address token;
        uint256 full; // one seat's winning shares, native
        uint256 reserve; // matched collateral held for this market, native
        uint256 lpId;
        uint256 lpUnits;
        address[] seats;
        uint8[] sides; // 0 NO, 1 YES, 2 no bet (at the opening price)
        bool netBought;
        bool paid;
        bool lpReclaimed;
    }

    INodeAFactory public immutable factory;
    IAMMEngine public immutable amm;
    SeerIMDAdjudicator public immutable adj;
    address public immutable operator;
    mapping(address market => Book) internal books;

    event Opened(address indexed market, address human, address[] seats, uint16[] probBps, uint256 sharesEach);

    error NotOperator();
    error NotHuman();
    error UnknownMarket();
    error NotSettled();
    error AlreadyPaid();
    error AlreadyReclaimed();
    error BadInput();
    error OverBudget();

    constructor(INodeAFactory factory_, IAMMEngine amm_, SeerIMDAdjudicator adj_, address operator_) {
        (factory, amm, adj, operator) = (factory_, amm_, adj_, operator_);
    }

    /// Create the market and place every seat's bet, within `b.budget`.
    function open(IMarketFactory.MarketParams calldata p, Bets calldata b) external returns (address market) {
        if (msg.sender != operator) revert NotOperator();
        uint256 scale = _check(p, b);
        IERC20 t = IERC20(p.tokenA);
        uint256 start = t.balanceOf(address(this)); // other markets' reserves: never spent here
        t.safeTransferFrom(msg.sender, address(this), b.budget);

        uint256 lpId;
        t.forceApprove(address(factory), p.maxInputNative);
        (market, lpId) = factory.createMarket(p);
        t.forceApprove(address(factory), 0);
        uint256 reserve = _bet(market, lpId, p, b, scale);

        uint256 held = t.balanceOf(address(this));
        if (held < start + reserve) revert OverBudget();
        if (held > start + reserve) t.safeTransfer(operator, held - start - reserve);
        emit Opened(market, b.human, b.seats, b.probBps, b.sharesEach);
    }

    /// Record the market's book and place the one net AMM trade. Returns the reserve.
    function _bet(address market, uint256 lpId, IMarketFactory.MarketParams calldata p, Bets calldata b, uint256 scale)
        internal
        returns (uint256)
    {
        Book storage k = books[market];
        (k.human, k.token, k.full, k.lpId, k.seats) = (b.human, p.tokenA, b.sharesEach / scale, lpId, b.seats);
        (,,,,, k.lpUnits) = IMarketFactoryState(address(factory)).markets(market);
        (uint256 yes, uint256 no) = _sides(k, b.probBps, p.initialProbabilityWad / 1e14);
        k.reserve = (yes < no ? yes : no) * k.full;
        if (yes != no) {
            IERC20 t = IERC20(p.tokenA);
            t.forceApprove(address(amm), (b.maxNetCost + scale - 1) / scale);
            amm.tradePositions(market, yes > no ? 1 : 0, int256((yes > no ? yes - no : no - yes) * b.sharesEach), b.maxNetCost);
            t.forceApprove(address(amm), 0);
            k.netBought = true;
        }
        return k.reserve;
    }

    /// The launcher is the market's resolver; only the recorded human may use that.
    function commitRequest(address market, bytes32 requestId) external {
        if (msg.sender != books[market].human) revert NotHuman();
        adj.commitRequest(market, requestId);
    }

    /// After settle: collect the AMM position and pay each winning seat (half each on
    /// INVALID) from this market's reserve and position only. Anything left goes back.
    function payWinners(address market) external {
        Book storage k = books[market];
        if (k.human == address(0)) revert UnknownMarket();
        if (!ITruthMarket(market).isSettled()) revert NotSettled();
        if (k.paid) revert AlreadyPaid();
        k.paid = true;
        IERC20 t = IERC20(k.token);
        uint256 start = t.balanceOf(address(this));
        if (k.netBought) amm.settlePosition(market);
        uint256 pot = k.reserve + (t.balanceOf(address(this)) - start);
        k.reserve = 0;
        uint8 outcome = ITruthMarket(market).winningOutcome();
        for (uint256 i; i < k.seats.length; ++i) {
            uint8 side = k.sides[i];
            if (side == 2) continue;
            uint256 amount = outcome == 2 ? k.full / 2 : side == outcome ? k.full : 0;
            if (amount == 0) continue;
            pot -= amount; // reverts rather than touch another market's money
            t.safeTransfer(k.seats[i], amount);
        }
        if (pot != 0) t.safeTransfer(operator, pot);
    }

    /// After settle: the seed's LP position goes back to the operator.
    function reclaimLp(address market) external {
        if (msg.sender != operator) revert NotOperator();
        Book storage k = books[market];
        if (k.human == address(0)) revert UnknownMarket();
        if (!ITruthMarket(market).isSettled()) revert NotSettled();
        if (k.lpReclaimed) revert AlreadyReclaimed();
        k.lpReclaimed = true;
        IERC20 t = IERC20(k.token);
        uint256 start = t.balanceOf(address(this));
        amm.claimAvailable(market, k.lpId, k.lpUnits);
        uint256 got = t.balanceOf(address(this)) - start;
        if (got != 0) t.safeTransfer(operator, got);
    }

    /// The inputs this contract can check. Returns WAD units per native unit.
    function _check(IMarketFactory.MarketParams calldata p, Bets calldata b) internal view returns (uint256 scale) {
        uint256 n = b.seats.length;
        if (p.adjudicator != address(adj) || b.human == address(0) || n == 0 || n != b.probBps.length) revert BadInput();
        address prev;
        for (uint256 i; i < n; ++i) {
            // Strictly ascending: no seat twice, no zero address.
            if (b.seats[i] <= prev || b.probBps[i] > 10_000) revert BadInput();
            prev = b.seats[i];
        }
        scale = 10 ** (18 - IERC20Metadata(p.tokenA).decimals());
        // Whole native units, and an even number of them, so INVALID halves pay exactly.
        if (b.sharesEach == 0 || b.sharesEach % (2 * scale) != 0) revert BadInput();
    }

    function _sides(Book storage k, uint16[] calldata probBps, uint256 opening)
        internal
        returns (uint256 yes, uint256 no)
    {
        for (uint256 i; i < probBps.length; ++i) {
            uint8 side = probBps[i] > opening ? 1 : probBps[i] < opening ? 0 : 2;
            k.sides.push(side);
            if (side == 1) ++yes;
            else if (side == 0) ++no;
        }
    }
}

/// MarketFactory's public market record (sooth-factory MarketFactory.sol:30-41).
interface IMarketFactoryState {
    function markets(address market)
        external
        view
        returns (address creator, uint256 lpPositionId, address tokenA, uint8 tokenADecimals, uint256 bBase, uint256 creatorDeposit);
}

/// @notice On node A (a 46630 fork): a contract creates a Seer market and bets for
///         5 seats in the same transaction; the market settles through SeerIMDAdjudicator;
///         only winning seats are paid, from that market's own money.
contract BatchBetTest is NodeAFork {
    string internal constant SQF =
        unicode"§question Will X happen?\n§rule YES if X; NO otherwise; INVALID only if X is cancelled.\n§deadline 2026-10-20T21:30:00Z";
    uint48 internal constant VETO = 3600;
    uint64 internal constant FROM = 23_000_000;
    address internal constant HUMAN = address(0xE80B); // pays and commits the IMD request
    address internal constant SPONSOR = address(0x5905); // the operator: funds every stake
    address internal constant GUARD = address(0x6A4D);
    address internal constant STRANGER = address(0x5757);
    uint256 internal constant PK = 0xA77E57; // stands in for IMD's oracle key
    uint256 internal constant SHARES = 10e18; // per seat: 10 shares, worth 10 USDG if they win
    uint256 internal constant BUDGET = 200e6;
    IAMMEngine internal constant amm = IAMMEngine(AMM);

    SeerIMDAdjudicator internal adj;
    BatchBetLauncher internal launcher;
    uint64 internal DEADLINE;
    address[] internal seats;
    uint16[] internal probs;

    function setUp() public override {
        super.setUp();
        DEADLINE = uint64(block.timestamp) + 3 days;
        DeployIMDAdjudicator s = new DeployIMDAdjudicator();
        adj = s.deploy(DeployIMDAdjudicator.Config(address(mf), HUMAN, GUARD, vm.addr(PK), VETO, 86400));
        launcher = new BatchBetLauncher(mf, amm, adj, SPONSOR);
        _admit(address(adj), address(launcher));
        stable.mint(SPONSOR, 10_000e6);
        vm.prank(SPONSOR);
        stable.approve(address(launcher), type(uint256).max);
        // Five seats; the opening price is their median, 60%: 3 above, 1 below, 1 at it.
        uint16[5] memory p = [uint16(7000), 6500, 6000, 5500, 8000];
        for (uint256 i; i < 5; ++i) {
            seats.push(address(uint160(0x5EA7_0000 + i)));
            probs.push(p[i]);
        }
    }

    function _params(uint64 deadline) internal view returns (IMarketFactory.MarketParams memory p) {
        p.question = SQF;
        p.startTime = uint64(block.timestamp);
        p.deadline = deadline;
        p.adjudicator = address(adj);
        p.tokenA = address(stable);
        p.bBase = 100e18;
        p.initialProbabilityWad = 0.6e18;
        // The launcher creates, so it is the creator and the resolver.
        p.adjudicatorConfig = abi.encode(address(launcher), deadline, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3), true));
        p.maxInputNative = 100e6;
        p.quoteDeadline = uint64(block.timestamp + 5 minutes);
        _nodeTerms(p);
        p.resolutionTermsHash = keccak256(bytes(SQF));
        p.expectedProfileHash = adj.profileHash();
    }

    function _bets(address[] memory s, uint16[] memory pr, uint256 budget)
        internal
        pure
        returns (BatchBetLauncher.Bets memory)
    {
        return BatchBetLauncher.Bets(HUMAN, s, pr, SHARES, 100e18, budget);
    }

    function _open() internal returns (address) {
        return _openWith(DEADLINE, _bets(seats, probs, BUDGET));
    }

    function _openWith(uint64 deadline, BatchBetLauncher.Bets memory b) internal returns (address) {
        IMarketFactory.MarketParams memory p = _params(deadline);
        vm.prank(SPONSOR);
        return launcher.open(p, b);
    }

    /// The certificate IMD would sign for `answer`, and the relay proof.
    function _proof(address m, uint256 answer) internal view returns (bytes memory) {
        (bytes32 qh,,,, uint16 panel, uint16 quorum) = adj.semanticBindings(m);
        IMDAttestation.Certificate memory c;
        (c.requestId, c.chainId, c.questionHash, c.answerType, c.answer) = ("req-1", 1, qh, 3, abi.encode(answer));
        (c.fromBlock, c.toBlock, c.blockHash, c.panelJobId) = (FROM, FROM, bytes32(uint256(1)), "req-1");
        (c.panelSize, c.quorum, c.agreed) = (panel, quorum, quorum);
        (c.issuedAt, c.expiresAt) = (DEADLINE + 300, DEADLINE + 300 + 86000);
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(adj)));
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(PK, keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c))));
        return abi.encode(c, abi.encodePacked(r, s, v));
    }

    function _settleAs(address m, uint256 answer) internal {
        vm.warp(DEADLINE + 60);
        vm.prank(HUMAN);
        launcher.commitRequest(m, "req-1");
        vm.warp(DEADLINE + 400);
        vm.prank(STRANGER);
        adj.relayCommitted(m, _proof(m, answer));
        vm.warp(block.timestamp + VETO);
        adj.settle(m);
        assertEq(ITruthMarket(m).winningOutcome(), answer);
    }

    function _balances() internal view returns (uint256[] memory b) {
        b = new uint256[](seats.length);
        for (uint256 i; i < seats.length; ++i) b[i] = stable.balanceOf(seats[i]);
    }

    // ─── create and bet in one transaction ─────────────────────────

    function test_createAndBetInOneTransaction() public {
        uint256 before = stable.balanceOf(SPONSOR);
        address m = _open();
        assertEq(ITruthMarket(m).creator(), address(launcher));
        assertEq(adj.resolverOf(m), address(launcher));
        // 3 YES, 1 NO, 1 at the price: one AMM trade for the 2 unmatched YES bets.
        (uint256 yes, uint256 no) = amm.getPosition(m, address(launcher));
        assertEq(yes, 2 * SHARES);
        assertEq(no, 0);
        // Only the matched pair's 10 USDG stays; the rest of the budget went back.
        assertEq(stable.balanceOf(address(launcher)), 10e6);
        assertLt(before - stable.balanceOf(SPONSOR), BUDGET);
        // No standing allowance to the factory or the AMM.
        assertEq(IERC20(address(stable)).allowance(address(launcher), address(mf)), 0);
        assertEq(IERC20(address(stable)).allowance(address(launcher), AMM), 0);
        // Nobody else holds a position: the bets went in before anyone could trade.
        (uint256 sy, uint256 sn) = amm.getPosition(m, STRANGER);
        assertEq(sy + sn, 0);
        // The market is open to everyone once the transaction ends.
        stable.mint(STRANGER, 100e6);
        vm.startPrank(STRANGER);
        stable.approve(AMM, type(uint256).max);
        amm.tradePositions(m, 0, 1e18, 10e18);
        vm.stopPrank();
    }

    // ─── who may do what ───────────────────────────────────────────

    function test_onlyTheOperatorOpens() public {
        IMarketFactory.MarketParams memory p = _params(DEADLINE);
        BatchBetLauncher.Bets memory b = _bets(seats, probs, BUDGET);
        stable.mint(STRANGER, BUDGET);
        vm.startPrank(STRANGER);
        stable.approve(address(launcher), type(uint256).max);
        vm.expectRevert(BatchBetLauncher.NotOperator.selector);
        launcher.open(p, b);
        vm.stopPrank();
    }

    function test_badInputsAreRefused() public {
        BatchBetLauncher.Bets memory b;
        address[] memory s = seats;
        // A seat twice (not strictly ascending).
        s[1] = s[0];
        b = _bets(s, probs, BUDGET);
        _expectBadInput(b);
        // Descending.
        s = new address[](2);
        (s[0], s[1]) = (seats[1], seats[0]);
        uint16[] memory two = new uint16[](2);
        (two[0], two[1]) = (7000, 5000);
        _expectBadInput(_bets(s, two, BUDGET));
        // Lengths differ.
        _expectBadInput(_bets(seats, two, BUDGET));
        // A probability above 100%.
        uint16[] memory pr = probs;
        pr[0] = 10_001;
        _expectBadInput(_bets(seats, pr, BUDGET));
        // No human.
        b = _bets(seats, probs, BUDGET);
        b.human = address(0);
        _expectBadInput(b);
        // Shares that are not an even number of whole USDG.
        b = _bets(seats, probs, BUDGET);
        b.sharesEach = 1e18 + 1;
        _expectBadInput(b);
        b.sharesEach = 1e12; // one native unit: INVALID would pay half a unit
        _expectBadInput(b);
    }

    function _expectBadInput(BatchBetLauncher.Bets memory b) internal {
        IMarketFactory.MarketParams memory p = _params(DEADLINE);
        vm.prank(SPONSOR);
        vm.expectRevert(BatchBetLauncher.BadInput.selector);
        launcher.open(p, b);
    }

    function test_onlyTheRecordedHumanCommitsTheRequest() public {
        address m = _open();
        vm.warp(DEADLINE + 60);
        vm.prank(STRANGER);
        vm.expectRevert(BatchBetLauncher.NotHuman.selector);
        launcher.commitRequest(m, "req-1");
        // A seat cannot either: agents never resolve.
        vm.prank(seats[0]);
        vm.expectRevert(BatchBetLauncher.NotHuman.selector);
        launcher.commitRequest(m, "req-1");
        vm.prank(HUMAN);
        launcher.commitRequest(m, "req-1");
    }

    // ─── money stays with its market ───────────────────────────────

    function test_aMarketCannotSpendAnothersReserve() public {
        uint256 before = stable.balanceOf(SPONSOR);
        _open(); // holds 10 USDG for its matched pair
        uint256 cost = before - stable.balanceOf(SPONSOR); // seed + net trade + reserve
        // The same market again, one unit short: only the first market's reserve could cover it.
        IMarketFactory.MarketParams memory p = _params(DEADLINE + 1);
        p.adjudicatorConfig = abi.encode(address(launcher), DEADLINE + 1, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3), true));
        BatchBetLauncher.Bets memory b = _bets(seats, probs, cost - 1);
        vm.prank(SPONSOR);
        vm.expectRevert(BatchBetLauncher.OverBudget.selector);
        launcher.open(p, b);
        // With the full cost it opens, and the two reserves sit side by side.
        b.budget = cost;
        vm.prank(SPONSOR);
        launcher.open(p, b);
        assertEq(stable.balanceOf(address(launcher)), 20e6);
    }

    function test_noPayoutBeforeSettle() public {
        // Fully matched (70 YES, 50 NO, 60 at the price): no AMM trade, so nothing else would stop it.
        address[] memory s = new address[](3);
        uint16[] memory pr = new uint16[](3);
        for (uint256 i; i < 3; ++i) s[i] = seats[i];
        (pr[0], pr[1], pr[2]) = (7000, 5000, 6000);
        address matched = _openWith(DEADLINE, _bets(s, pr, BUDGET));
        vm.expectRevert(BatchBetLauncher.NotSettled.selector);
        launcher.payWinners(matched);
        vm.expectRevert(BatchBetLauncher.UnknownMarket.selector);
        launcher.payWinners(STRANGER);
    }

    // ─── only winners are paid ─────────────────────────────────────

    function test_yesWins_theThreeYesSeatsArePaid() public {
        address m = _open();
        _settleAs(m, 1);
        uint256[] memory before = _balances();
        launcher.payWinners(m);
        uint256[] memory gained = _balances();
        // probs 70, 65, 60 (at the price), 55, 80
        assertEq(gained[0] - before[0], 10e6);
        assertEq(gained[1] - before[1], 10e6);
        assertEq(gained[2] - before[2], 0); // no bet
        assertEq(gained[3] - before[3], 0); // bet NO, lost
        assertEq(gained[4] - before[4], 10e6);
        // 10 from the matched reserve, 20 from the AMM position: nothing left behind.
        assertEq(stable.balanceOf(address(launcher)), 0);
    }

    function test_noWins_theNoSeatIsPaidFromMatchedCollateral() public {
        address m = _open();
        _settleAs(m, 0);
        uint256[] memory before = _balances();
        launcher.payWinners(m);
        uint256[] memory gained = _balances();
        assertEq(gained[3] - before[3], 10e6);
        for (uint256 i; i < 5; ++i) if (i != 3) assertEq(gained[i], before[i]);
        assertEq(stable.balanceOf(address(launcher)), 0);
    }

    function test_invalid_everyBetPaysHalf() public {
        address m = _open();
        _settleAs(m, 2);
        uint256[] memory before = _balances();
        launcher.payWinners(m);
        uint256[] memory gained = _balances();
        for (uint256 i; i < 5; ++i) assertEq(gained[i] - before[i], i == 2 ? 0 : 5e6);
        assertEq(stable.balanceOf(address(launcher)), 0);
    }

    function test_paysOnce() public {
        address m = _open();
        _settleAs(m, 1);
        launcher.payWinners(m);
        vm.expectRevert(BatchBetLauncher.AlreadyPaid.selector);
        launcher.payWinners(m);
    }

    function test_theSeedGoesBackToTheSponsor_andWinnersAreStillPaid() public {
        address m = _open();
        vm.prank(SPONSOR);
        vm.expectRevert(BatchBetLauncher.NotSettled.selector);
        launcher.reclaimLp(m);
        _settleAs(m, 1);
        vm.prank(STRANGER);
        vm.expectRevert(BatchBetLauncher.NotOperator.selector);
        launcher.reclaimLp(m);
        uint256 before = stable.balanceOf(SPONSOR);
        vm.prank(SPONSOR);
        launcher.reclaimLp(m);
        assertGt(stable.balanceOf(SPONSOR), before);
        // The LP claim did not take the traders' share: the winners are paid in full.
        uint256[] memory b0 = _balances();
        launcher.payWinners(m);
        uint256[] memory b1 = _balances();
        assertEq(b1[0] - b0[0] + b1[1] - b0[1] + b1[4] - b0[4], 30e6);
        vm.prank(SPONSOR);
        vm.expectRevert(BatchBetLauncher.AlreadyReclaimed.selector);
        launcher.reclaimLp(m);
    }
}
