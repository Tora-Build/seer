//! Hash parity with the contracts. The same fixed vectors are asserted in
//! contracts/test/net/SeerAgentParity.t.sol (test_fixedVectors), which also checks
//! that the formulas match the deployed contract code (test_formulasMatchContracts).

use alloy::primitives::{Address, B256, U256, address, b256, keccak256};
use seer_agent::evidence;
use seer_agent::hashes::{self, types};
use seer_agent::owner::{self, Stake, Via};

const OWNER: Address = address!("0x0000000000000000000000000000000000001111");
const VOTES: Address = address!("0x0000000000000000000000000000000000002222");
const MARKET: Address = address!("0x0000000000000000000000000000000000003333");
const REGISTRY: Address = address!("0x0000000000000000000000000000000000004444");
const TOKEN: Address = address!("0x0000000000000000000000000000000000005555");
const OPERATOR: Address = address!("0x0000000000000000000000000000000000006666");
const USDG: Address = address!("0x7E955252E15c84f5768B83c41a71F9eba181802F");
const CHAIN: u64 = 46630;
const AMOUNT: u128 = 100_000_000;
const DEADLINE: u64 = 2_000_000_000;

#[test]
fn commit_hash() {
    let h = hashes::commit_hash(
        OWNER,
        VOTES,
        CHAIN,
        MARKET,
        keccak256("question"),
        keccak256("clarifications"),
        hashes::YES,
        keccak256("evidence"),
        keccak256("salt"),
    );
    assert_eq!(
        h,
        b256!("0xb3f2484158dda2868cba1d24df3f6901e1aae14dc3c6379bf23f9b5e876b9cd1")
    );
}

#[test]
fn stake_nonces() {
    let jn = hashes::join_nonce(
        REGISTRY,
        CHAIN,
        OWNER,
        OPERATOR,
        U256::from(42),
        AMOUNT,
        keccak256("salt"),
    );
    assert_eq!(
        jn,
        b256!("0xfecf6253aa8e8319a15aa35d15017fbe07c4033fdccfacb89615de3dc08ec684")
    );
    let tn = hashes::top_up_nonce(REGISTRY, CHAIN, OWNER, AMOUNT, keccak256("salt"));
    assert_eq!(
        tn,
        b256!("0x6d38088364e42ab592281cc0e4310ee39170b581b5dc53196634c6c48f81c1ce")
    );
}

#[test]
fn eip3009_digest() {
    let jn = hashes::join_nonce(
        REGISTRY,
        CHAIN,
        OWNER,
        OPERATOR,
        U256::from(42),
        AMOUNT,
        keccak256("salt"),
    );
    let msg = types::ReceiveWithAuthorization {
        from: OWNER,
        to: REGISTRY,
        value: U256::from(AMOUNT),
        validAfter: U256::ZERO,
        validBefore: U256::from(DEADLINE),
        nonce: jn,
    };
    let s = hashes::to_sign(&msg, &hashes::usdg_domain(CHAIN, USDG));
    assert_eq!(
        s.digest,
        b256!("0x74263272be4153e22c04102c2a0d4bb20816150e2428ab9ae7a1ab37bb352511")
    );
    // The printed plan carries the same digest and the hard-coded USDG domain.
    let mut cfg = seer_agent::config::Config::starter();
    (cfg.registry, cfg.token, cfg.chain_id) = (REGISTRY, USDG, CHAIN);
    let st = Stake {
        owner: OWNER,
        operator: OPERATOR,
        amount: AMOUNT,
        agent_id: U256::from(42),
        deadline: DEADLINE,
        salt: keccak256("salt"),
        nonce: U256::ZERO,
    };
    let plan = owner::join_plan(&cfg, &st, Via::Eip3009).unwrap();
    let step = &plan["steps"][0];
    assert_eq!(step["digest"].as_str().unwrap(), format!("{}", s.digest));
    assert_eq!(step["typedData"]["domain"]["name"], "Global Dollar");
    assert_eq!(step["typedData"]["domain"]["version"], "1");
}

#[test]
fn permit2_digest() {
    let msg = types::stake::PermitWitnessTransferFrom {
        permitted: types::stake::TokenPermissions {
            token: TOKEN,
            amount: U256::from(AMOUNT),
        },
        spender: REGISTRY,
        nonce: U256::from(7),
        deadline: U256::from(DEADLINE),
        witness: types::stake::SeerStake {
            operator: OPERATOR,
            agentId: U256::from(42),
            amount: U256::from(AMOUNT),
        },
    };
    let s = hashes::to_sign(&msg, &hashes::permit2_domain(CHAIN));
    assert_eq!(
        s.digest,
        b256!("0x2f13b978db388e505aa02fa997d1c13c6969fee146c69ec69c93af2a8062f216")
    );
}

#[test]
fn set_operator_digest() {
    let msg = types::SetOperator {
        owner: OWNER,
        operator: OPERATOR,
        nonce: U256::ZERO,
        deadline: U256::from(DEADLINE),
    };
    let s = hashes::to_sign(&msg, &hashes::registry_domain(CHAIN, REGISTRY));
    assert_eq!(
        s.digest,
        b256!("0x318d0e07aa488b7f1e7feb8646ab42746e243b30ea26605172c3a4f2acbb0d05")
    );
}

#[test]
fn evidence_canonical_hash() {
    // Other key order and spaces; same canonical bytes as the Solidity string.
    let v: serde_json::Value = serde_json::from_str(
        "{ \"c\": {\"e\": -2, \"d\": \"\u{e9}\\n\"}, \"b\": [true, null, \"x\"], \"a\": 1 }",
    )
    .unwrap();
    let c = evidence::canonical(&v).unwrap();
    assert_eq!(
        c,
        "{\"a\":1,\"b\":[true,null,\"x\"],\"c\":{\"d\":\"\u{e9}\\n\",\"e\":-2}}"
    );
    assert_eq!(
        evidence::hash_value(&v).unwrap(),
        b256!("0x4123fbf32133b0a7ef370c086c1668a2b0ef6a95c11b3b51da2ac62c39a0ff05")
    );
}

#[test]
fn signature_split() {
    use alloy::signers::{SignerSync, local::PrivateKeySigner};
    let k = PrivateKeySigner::random();
    let sig = k.sign_hash_sync(&B256::repeat_byte(1)).unwrap();
    let hex = format!("0x{}", hex::encode(sig.as_bytes()));
    let (v, r, s) = owner::split_sig(&hex).unwrap();
    assert!(v == 27 || v == 28);
    assert_eq!(r, B256::from(sig.r()));
    assert_eq!(s, B256::from(sig.s()));
    assert!(owner::split_sig("0x1234").is_err());
}
