// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {
    SignatureChecker
} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IIdentityRegistry} from "src/net/IIdentityRegistry.sol";

/// @notice Plain 6-decimal token with a public mint, like the testnet USDG.
contract MockUSDG is ERC20 {
    constructor() ERC20("Mock USDG", "USDG") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice ERC-8004 IdentityRegistry stand-in: ownerOf reverts for an unknown id.
contract MockIdentity is IIdentityRegistry {
    mapping(uint256 => address) internal _owner;

    error NoToken();

    function set(uint256 id, address who) external {
        _owner[id] = who;
    }

    function ownerOf(uint256 id) external view returns (address o) {
        o = _owner[id];
        if (o == address(0)) revert NoToken();
    }
}

/// @notice 6-decimal token with EIP-3009 receiveWithAuthorization, like real USDG
///         on 46630 (EIP-712 domain "Global Dollar", version "1").
contract Mock3009USDG is ERC20 {
    bytes32 public constant RECEIVE_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );

    mapping(address => mapping(bytes32 => bool)) public authorizationState;

    error CallerMustBePayee();
    error AuthNotYetValid();
    error AuthExpired();
    error AuthUsed();
    error InvalidSignature();

    constructor() ERC20("Global Dollar", "USDG") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256("Global Dollar"),
                keccak256("1"),
                block.chainid,
                address(this)
            )
        );
    }

    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        if (to != msg.sender) revert CallerMustBePayee();
        if (block.timestamp <= validAfter) revert AuthNotYetValid();
        if (block.timestamp >= validBefore) revert AuthExpired();
        if (authorizationState[from][nonce]) revert AuthUsed();
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        RECEIVE_WITH_AUTHORIZATION_TYPEHASH,
                        from,
                        to,
                        value,
                        validAfter,
                        validBefore,
                        nonce
                    )
                )
            )
        );
        if (ecrecover(digest, v, r, s) != from || from == address(0)) {
            revert InvalidSignature();
        }
        authorizationState[from][nonce] = true;
        _transfer(from, to, value);
    }
}

/// @notice Permit2 SignatureTransfer stand-in with the same EIP-712 hashing as the
///         real contract. Tests etch it at the Permit2 address, so it keeps no
///         immutables.
contract MockPermit2 {
    bytes32 public constant TOKEN_PERMISSIONS_TYPEHASH =
        keccak256("TokenPermissions(address token,uint256 amount)");
    string public constant STUB =
        "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,";

    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct SignatureTransferDetails {
        address to;
        uint256 requestedAmount;
    }

    mapping(address => mapping(uint256 => uint256)) public nonceBitmap;

    error SignatureExpired(uint256 deadline);
    error InvalidAmount(uint256 maxAmount);
    error InvalidNonce();
    error InvalidSigner();

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,uint256 chainId,address verifyingContract)"
                ),
                keccak256("Permit2"),
                block.chainid,
                address(this)
            )
        );
    }

    function _digest(
        PermitTransferFrom calldata permit,
        bytes32 witness,
        string calldata witnessTypeString
    ) internal view returns (bytes32) {
        bytes32 dataHash = keccak256(
            abi.encode(
                keccak256(abi.encodePacked(STUB, witnessTypeString)),
                keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, permit.permitted)),
                msg.sender,
                permit.nonce,
                permit.deadline,
                witness
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), dataHash));
    }

    function permitWitnessTransferFrom(
        PermitTransferFrom calldata permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes32 witness,
        string calldata witnessTypeString,
        bytes calldata signature
    ) external {
        if (block.timestamp > permit.deadline) {
            revert SignatureExpired(permit.deadline);
        }
        if (transferDetails.requestedAmount > permit.permitted.amount) {
            revert InvalidAmount(permit.permitted.amount);
        }
        uint256 wordPos = permit.nonce >> 8;
        uint256 bit = 1 << (permit.nonce & 0xff);
        uint256 flipped = nonceBitmap[owner][wordPos] ^= bit;
        if (flipped & bit == 0) revert InvalidNonce();

        bytes32 digest = _digest(permit, witness, witnessTypeString);
        if (!SignatureChecker.isValidSignatureNow(owner, digest, signature)) {
            revert InvalidSigner();
        }
        ERC20(permit.permitted.token)
            .transferFrom(owner, transferDetails.to, transferDetails.requestedAmount);
    }
}

/// @notice Smart wallet (like a Safe) with one EOA signer. Accepts ERC-1271
///         signatures from the signer and runs calls for it.
contract Mock1271Wallet {
    address public immutable signer;

    constructor(address signer_) {
        signer = signer_;
    }

    function isValidSignature(bytes32 hash, bytes calldata sig)
        external
        view
        returns (bytes4)
    {
        (address got,,) = ECDSA.tryRecover(hash, sig);
        return got == signer ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }

    function exec(address to, bytes calldata data) external returns (bytes memory) {
        require(msg.sender == signer, "not signer");
        (bool ok, bytes memory ret) = to.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        return ret;
    }
}

interface ICanSit {
    function canSit(address market, address owner) external view returns (bool);
}

/// @notice SeerNetPanel stand-in for the vote and payout tests: the test sets the
///         members and seats of the next draw. Like the real panel, it checks the
///         draw window (slot + 60 s to slot + 10 min) and skips an owner the votes
///         contract does not let sit (canSit). It does not check stake, seniority
///         or cool-off. The real panel has its own tests (SeerNetPanel.t.sol,
///         SeerNetFlow.t.sol).
contract MockPanel {
    struct DrawRec {
        uint64 slot;
        uint64 beaconRound;
        uint64 drawnAt;
        uint8 k;
        uint8 filled;
        uint16 tries;
    }

    uint64 public constant DRAW_DELAY = 60;
    uint64 public constant DRAW_WINDOW = 600;

    address public registry;
    bool public frozen;
    uint256 public total;
    mapping(address => uint256) public stakeOf;
    mapping(uint64 => uint32) public pending;
    address[] internal _who;
    uint8[] internal _seats;
    mapping(address => mapping(uint8 => address[])) internal _members;
    mapping(address => mapping(uint8 => uint8[])) internal _memberSeats;
    mapping(address => mapping(uint8 => DrawRec)) internal _rec;
    uint256 public draws;

    error DrawClosed();

    constructor(address registry_) {
        registry = registry_;
    }

    function setStake(address owner, uint256 weight) external {
        require(msg.sender == registry, "not registry");
        total = total - stakeOf[owner] + weight;
        stakeOf[owner] = weight;
    }

    function setFrozen(bool f) external {
        frozen = f;
    }

    function setPanel(address[] calldata who, uint8[] calldata seats) external {
        _who = who;
        _seats = seats;
    }

    function schedule(uint64 slot) external {
        ++pending[slot];
    }

    function draw(
        address market,
        uint8 round,
        uint8 k,
        uint8 minSeats,
        uint64,
        uint64 slot,
        bytes calldata
    ) external returns (address[] memory members, uint8[] memory seats) {
        if (
            block.timestamp < uint256(slot) + DRAW_DELAY
                || block.timestamp >= uint256(slot) + DRAW_WINDOW
        ) {
            revert DrawClosed();
        }
        ++draws;
        uint256 sum;
        uint256 c;
        for (uint256 i; i < _who.length; ++i) {
            if (ICanSit(msg.sender).canSit(market, _who[i])) ++c;
        }
        members = new address[](c);
        seats = new uint8[](c);
        c = 0;
        for (uint256 i; i < _who.length; ++i) {
            if (!ICanSit(msg.sender).canSit(market, _who[i])) continue;
            members[c] = _who[i];
            seats[c++] = _seats[i];
            sum += _seats[i];
        }
        _rec[market][round] =
            DrawRec(slot, slot, uint64(block.timestamp), k, uint8(sum), uint16(sum));
        if (sum < minSeats || sum == 0) return (new address[](0), new uint8[](0));
        _members[market][round] = members;
        _memberSeats[market][round] = seats;
    }

    function beaconRoundOf(uint64 slot) external pure returns (uint64) {
        return slot;
    }

    function beaconTime(uint64 round) external pure returns (uint256) {
        return uint256(round) + DRAW_DELAY;
    }

    function panelOf(address, address market, uint8 round)
        external
        view
        returns (address[] memory, uint8[] memory, DrawRec memory)
    {
        return (_members[market][round], _memberSeats[market][round], _rec[market][round]);
    }
}
