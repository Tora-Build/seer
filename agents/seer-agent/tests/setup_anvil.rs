//! The setup wizard's owner plans against the real contracts on anvil (chain id
//! 46630): MockUSDG (EIP-3009) and SeerAgentRegistry from contracts/out.
//!
//! - mode auth: the plan mints the short amount; the owner signs the typed-data
//!   JSON the page sends to the wallet; the operator relays joinWithAuthorization
//!   and is bound in the same transaction.
//! - mode approve: the owner sends the plan calls (mint, exact approve, join,
//!   setOperator, gas to the operator); the operator accepts; no allowance is left.
//! - the kill switch: the owner signs RemoveOperator; a third address relays it.
//!
//! Needs `anvil` on PATH and `forge build` in contracts/. Else it fails. Set
//! SEER_SKIP_ANVIL=1 to skip it on purpose (it then prints a note).

use alloy::dyn_abi::TypedData;
use alloy::network::{EthereumWallet, TransactionBuilder};
use alloy::node_bindings::Anvil;
use alloy::primitives::{Address, B256, Bytes, U256};
use alloy::providers::{DynProvider, Provider, ProviderBuilder};
use alloy::rpc::types::TransactionRequest;
use alloy::signers::{SignerSync, local::PrivateKeySigner};
use alloy::sol_types::{SolCall, SolValue};
use seer_agent::abi::{IERC20, SeerAgentRegistry};
use seer_agent::handoff::{self, JoinParams, Mode, Names};
use seer_agent::hashes;
use seer_agent::setup::{resolve_domain, token_caps};
use std::path::PathBuf;

const MIN: u128 = 100_000_000;
const STAKE: u128 = 150_000_000;
const DAY: u64 = 86_400;

/// True when anvil and the forge output are here. When they are not, the test
/// fails, unless SEER_SKIP_ANVIL=1 asks to skip it (then false).
fn anvil_ready() -> bool {
    let ok = std::process::Command::new("anvil")
        .arg("--version")
        .output()
        .is_ok()
        && out_dir().join("MockUSDG.sol").exists()
        && out_dir().join("SeerNetPanel.sol").exists();
    if ok {
        return true;
    }
    if std::env::var("SEER_SKIP_ANVIL").as_deref() == Ok("1") {
        eprintln!("setup_anvil skipped (SEER_SKIP_ANVIL=1)");
        return false;
    }
    panic!(
        "setup_anvil needs anvil on PATH and `forge build` in contracts/. Set SEER_SKIP_ANVIL=1 to skip it on purpose"
    );
}

fn out_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../contracts/out")
}

fn code(file: &str, name: &str) -> Vec<u8> {
    let p = out_dir().join(file).join(format!("{name}.json"));
    let j: serde_json::Value = serde_json::from_slice(&std::fs::read(&p).unwrap()).unwrap();
    hex::decode(
        j["bytecode"]["object"]
            .as_str()
            .unwrap()
            .trim_start_matches("0x"),
    )
    .unwrap()
}

async fn send(p: &DynProvider, from: Address, to: Address, value: U256, data: Bytes) {
    let tx = TransactionRequest::default()
        .from(from)
        .to(to)
        .value(value)
        .input(data.into());
    let r = p
        .send_transaction(tx)
        .await
        .unwrap()
        .get_receipt()
        .await
        .unwrap();
    assert!(r.status(), "call to {to} reverted");
}

async fn deploy(p: &DynProvider, from: Address, mut bytecode: Vec<u8>, args: Vec<u8>) -> Address {
    bytecode.extend(args);
    let tx = TransactionRequest::default()
        .from(from)
        .with_deploy_code(Bytes::from(bytecode));
    let r = p
        .send_transaction(tx)
        .await
        .unwrap()
        .get_receipt()
        .await
        .unwrap();
    assert!(r.status(), "deploy reverted");
    r.contract_address.unwrap()
}

/// Signs the typed-data JSON exactly as a wallet would (eth_signTypedData_v4).
fn sign_json(k: &PrivateKeySigner, td: &serde_json::Value) -> alloy::primitives::Signature {
    let t: TypedData = serde_json::from_value(td.clone()).unwrap();
    k.sign_hash_sync(&t.eip712_signing_hash().unwrap()).unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn setup_plans_on_real_contracts() {
    if !anvil_ready() {
        return;
    }
    let anvil = Anvil::new().args(["--chain-id", "46630"]).spawn();
    let keys: Vec<PrivateKeySigner> = anvil
        .keys()
        .iter()
        .map(|k| PrivateKeySigner::from(k.clone()))
        .collect();
    let op_a = PrivateKeySigner::random();
    let op_b = PrivateKeySigner::random();
    let mut wallet = EthereumWallet::from(keys[0].clone());
    for k in keys[1..].iter().chain([&op_a, &op_b]) {
        wallet.register_signer(k.clone());
    }
    let p = ProviderBuilder::new()
        .wallet(wallet)
        .connect_http(anvil.endpoint_url())
        .erased();
    assert_eq!(p.get_chain_id().await.unwrap(), 46630);
    let deployer = keys[0].address();
    let token = deploy(&p, deployer, code("MockUSDG.sol", "MockUSDG"), vec![]).await;
    let reg_args = (
        token,
        Address::ZERO,
        U256::from(MIN),
        U256::from(20_000_000u64),
        U256::from(DAY),
        U256::from(2 * DAY),
        U256::from(3),
        U256::from(30 * DAY),
        U256::from(7 * DAY),
        U256::from(1_000_000_000u64),
    )
        .abi_encode_params();
    let registry = deploy(
        &p,
        deployer,
        code("SeerAgentRegistry.sol", "SeerAgentRegistry"),
        reg_args,
    )
    .await;
    let reg = SeerAgentRegistry::new(registry, &p);
    let tok = IERC20::new(token, &p);

    // The wizard's token checks on the real MockUSDG.
    let caps = token_caps(&p.get_code_at(token).await.unwrap());
    assert!(caps.mint && caps.auth, "{caps:?}");
    let sep = tok.DOMAIN_SEPARATOR().call().await.unwrap();
    let (tn, tv) = resolve_domain(sep, 46630, token).expect("Mock USDG domain");
    assert_eq!(tn, "Mock USDG");
    let now = p
        .get_block_by_number(Default::default())
        .await
        .unwrap()
        .unwrap()
        .header
        .timestamp;

    // ---- mode auth: owner A, operator A, no owner tokens at the start.
    let owner_a = &keys[1];
    let names_a = Names {
        chain_id: 46630,
        registry,
        token,
        permit2: hashes::PERMIT2,
        operator: op_a.address(),
        identity: None,
        foreign: false,
    };
    let salt = B256::repeat_byte(0x5a);
    let plan = handoff::join_plan(
        &names_a,
        &JoinParams {
            owner: owner_a.address(),
            amount: STAKE,
            agent_id: U256::ZERO,
            mode: Mode::Auth,
            mint: STAKE,
            permit2_allowance: 0,
            operator_gas: U256::ZERO,
            joined: false,
            deadline: now + 3600,
            salt,
            nonce: U256::ZERO,
            token_name: tn.clone(),
            token_version: tv.clone(),
        },
    )
    .unwrap();
    assert_eq!(plan.calls.len(), 1, "only the test mint");
    for c in &plan.calls {
        let v = U256::from_str_radix(c.value.trim_start_matches("0x"), 16).unwrap();
        send(&p, owner_a.address(), c.to, v, c.data.clone()).await;
    }
    let s = plan.sign.as_ref().unwrap();
    // The on-chain joinNonce equals the one in the message.
    let n_chain = reg
        .joinNonce(
            owner_a.address(),
            op_a.address(),
            U256::ZERO,
            alloy::primitives::aliases::U96::from(STAKE),
            salt,
        )
        .call()
        .await
        .unwrap();
    assert_eq!(
        s.typed_data["message"]["nonce"].as_str().unwrap(),
        n_chain.to_string()
    );
    let sig = sign_json(owner_a, &s.typed_data);
    let blob = serde_json::json!({ "owner": owner_a.address().to_string(), "amount": STAKE.to_string(),
        "agentId": "0", "operator": op_a.address().to_string(),
        "auth": { "validAfter": "0", "validBefore": (now + 3600).to_string(), "salt": salt.to_string(),
                  "v": 27 + sig.v() as u8, "r": B256::from(sig.r()).to_string(),
                  "s": B256::from(sig.s()).to_string() } });
    let sj = handoff::parse_signed(&blob.to_string()).unwrap();
    sj.check_auth(&names_a, &tn, &tv, now).unwrap();
    // Gas for operator A, then it relays.
    send(
        &p,
        deployer,
        op_a.address(),
        U256::from(10u128.pow(17)),
        Bytes::new(),
    )
    .await;
    send(&p, op_a.address(), registry, U256::ZERO, sj.relay_data()).await;
    assert_eq!(
        reg.ownerOfOp(op_a.address()).call().await.unwrap(),
        owner_a.address()
    );
    assert_eq!(
        reg.agents(owner_a.address())
            .call()
            .await
            .unwrap()
            .stake
            .to::<u128>(),
        STAKE
    );
    // A replay of the same blob moves nothing and reverts.
    let replay = p
        .call(
            TransactionRequest::default()
                .from(op_a.address())
                .to(registry)
                .input(sj.relay_data().into()),
        )
        .await;
    assert!(replay.is_err());

    // ---- mode approve: owner B, operator B (no gas: the plan sends it).
    let owner_b = &keys[2];
    let names_b = Names {
        operator: op_b.address(),
        ..names_a.clone()
    };
    let plan = handoff::join_plan(
        &names_b,
        &JoinParams {
            owner: owner_b.address(),
            amount: STAKE,
            agent_id: U256::ZERO,
            mode: Mode::Approve,
            mint: STAKE,
            permit2_allowance: 0,
            operator_gas: U256::from(5_000_000_000_000_000u64),
            joined: false,
            deadline: 0,
            salt: B256::ZERO,
            nonce: U256::ZERO,
            token_name: tn.clone(),
            token_version: tv.clone(),
        },
    )
    .unwrap();
    let fns: Vec<&str> = plan.calls.iter().map(|c| c.function.as_str()).collect();
    assert_eq!(fns, ["mint", "approve", "join", "setOperator", "send ETH"]);
    for c in &plan.calls {
        let v = U256::from_str_radix(c.value.trim_start_matches("0x"), 16).unwrap();
        send(&p, owner_b.address(), c.to, v, c.data.clone()).await;
    }
    assert_eq!(
        tok.allowance(owner_b.address(), registry)
            .call()
            .await
            .unwrap(),
        U256::ZERO,
        "the exact approve leaves no allowance"
    );
    let a = reg.agents(owner_b.address()).call().await.unwrap();
    assert_eq!(a.pendingOp, op_b.address());
    send(
        &p,
        op_b.address(),
        registry,
        U256::ZERO,
        SeerAgentRegistry::acceptOperatorCall {
            owner: owner_b.address(),
        }
        .abi_encode()
        .into(),
    )
    .await;
    assert_eq!(
        reg.ownerOfOp(op_b.address()).call().await.unwrap(),
        owner_b.address()
    );

    // ---- kill switch: owner A signs RemoveOperator; keys[3] relays it.
    let nonce = reg.nonces(owner_a.address()).call().await.unwrap();
    let stop = handoff::stop_plan(&names_a, owner_a.address(), nonce, now + 3600).unwrap();
    let sig = sign_json(owner_a, &stop.sign.as_ref().unwrap().typed_data);
    send(
        &p,
        keys[3].address(),
        registry,
        U256::ZERO,
        SeerAgentRegistry::removeOperatorBySigCall {
            owner: owner_a.address(),
            deadline: U256::from(now + 3600),
            sig: Bytes::from(sig.as_bytes().to_vec()),
        }
        .abi_encode()
        .into(),
    )
    .await;
    assert_eq!(
        reg.ownerOfOp(op_a.address()).call().await.unwrap(),
        Address::ZERO
    );
}

// ---------------------------------------------------------------- the wizard

const TEST_PK: &str = concat!(
    "000000000000000000000000000000000e4236a57c5f2c7711c1a7a016ed641416bdee346536b8f034104630b0ae68da354e4e399186023d15e64728f77b6590",
    "0000000000000000000000000000000004c6d2c5e292d0bb7c49581d718a90620263150e7b679987c83eccbe048a2b7b368982a4077c10dc10b5169799be7981",
    "000000000000000000000000000000000e356d13fce9e68493da772fc4075f60986c65bb796a5c9a14aecf035d42ce16348d939ec8116da29a0d0e179b9f25fc",
    "000000000000000000000000000000000bddcc4a57a7edc0a69feb578a2f698bf4cf8e7af6a7eff0c189295c494da39957055bf0d6566b058ff97d8cad4500a5"
);
const NOBLE_ROUND: u64 = 1234;
const NOBLE_SIG: &str = concat!(
    "000000000000000000000000000000000928a25d4c3160cff82a88d2351fc3c56a8e604a1bbdc3516e3f6766afcb14edc26d678b9f1ef95176a5128f47772509",
    "000000000000000000000000000000000591a96900c29474392f58f9c40a2441f54f4879a536e7733ab1d6e451188a2f17968c92a3fc39384ff8910dffbf05a9"
);

alloy::sol! {
    #[sol(rpc)]
    interface IMockW {
        function mint(address to, uint256 amount) external;
        function approve(address spender, uint256 amount) external returns (bool);
    }
}

/// A local drand relay that answers only the quicknet info (the preflight check).
async fn drand_info_server() -> String {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = l.accept().await else {
                continue;
            };
            tokio::spawn(async move {
                let mut b = [0u8; 4096];
                let _ = s.read(&mut b).await;
                let body = serde_json::json!({ "hash": seer_agent::drand::QUICKNET_HASH,
                    "genesis_time": seer_agent::drand::QUICKNET_GENESIS,
                    "period": seer_agent::drand::QUICKNET_PERIOD })
                .to_string();
                let r = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = s.write_all(r.as_bytes()).await;
            });
        }
    });
    format!("http://127.0.0.1:{port}")
}

type Sink = std::sync::Arc<std::sync::Mutex<Vec<serde_json::Value>>>;

/// One wizard run with the real RPC world, as `seer-agent setup --no-input --yes`.
async fn wizard_run(
    args: &seer_agent::setup::SetupArgs,
    net: &seer_agent::manifest::Net,
    home: &std::path::Path,
    drand: &str,
) -> (seer_agent::setup::Exit, Vec<serde_json::Value>) {
    use seer_agent::setup::{NoInput, Out, RpcWorld, State, Wizard};
    let mut w = RpcWorld::new(&args.rpc_url, net.clone(), home.to_path_buf(), None, false)
        .await
        .unwrap();
    w.drand_urls = vec![drand.to_string()];
    let sink: Sink = Default::default();
    let mut wz = Wizard {
        w,
        ask: NoInput { yes: true },
        out: Out {
            json: true,
            sink: Some(sink.clone()),
        },
        args,
        home: home.to_path_buf(),
        net: net.clone(),
        manifest_src: "test manifest".into(),
        st: State::load(home).unwrap(),
        password_file: None,
    };
    let e = wz.run().await;
    let ev = sink.lock().unwrap().clone();
    match e {
        Ok(e) => (e, ev),
        Err(err) => panic!("wizard error: {err:#}\nevents: {ev:#?}"),
    }
}

/// The wizard with RpcWorld on the real contracts: link, relay (auth), the
/// OperatorProposed log scan, and accept. Nothing is mocked but drand.
#[tokio::test(flavor = "multi_thread")]
async fn wizard_links_relays_and_accepts_on_anvil() {
    use alloy::providers::ext::AnvilApi;
    use seer_agent::abi::{SeerNetAdjudicator, SeerNetPanel, SeerNetPayouts};
    use seer_agent::setup::{Exit, OwnerSign, SetupArgs, State, YesNo};
    if !anvil_ready() {
        return;
    }
    let anvil = Anvil::new()
        .args(["--chain-id", "46630", "--hardfork", "prague"])
        .spawn();
    let keys: Vec<PrivateKeySigner> = anvil
        .keys()
        .iter()
        .map(|k| PrivateKeySigner::from(k.clone()))
        .collect();
    let mut wallet = EthereumWallet::from(keys[0].clone());
    for k in &keys[1..] {
        wallet.register_signer(k.clone());
    }
    let p = ProviderBuilder::new()
        .wallet(wallet)
        .connect_http(anvil.endpoint_url())
        .erased();
    let deployer = keys[0].address();
    let sc = |c: Vec<u8>| Bytes::from(c);
    // The network, as DeploySeerNet does it.
    let token = deploy(&p, deployer, code("MockUSDG.sol", "MockUSDG"), vec![]).await;
    let reg_args = (
        token,
        Address::ZERO,
        U256::from(MIN),
        U256::from(20_000_000u64),
        U256::from(DAY),
        U256::from(2 * DAY),
        U256::from(3),
        U256::from(30 * DAY),
        U256::from(7 * DAY),
        U256::ZERO,
    )
        .abi_encode_params();
    let registry = deploy(
        &p,
        deployer,
        code("SeerAgentRegistry.sol", "SeerAgentRegistry"),
        reg_args,
    )
    .await;
    let start = p
        .get_block_by_number(Default::default())
        .await
        .unwrap()
        .unwrap()
        .header
        .timestamp;
    let panel_args = (
        registry,
        sc(hex::decode(TEST_PK).unwrap()),
        U256::from(start - DAY),
        U256::from(3),
        U256::from(NOBLE_ROUND),
        sc(hex::decode(NOBLE_SIG).unwrap()),
    )
        .abi_encode_params();
    let panel = deploy(
        &p,
        deployer,
        code("SeerNetPanel.sol", "SeerNetPanel"),
        panel_args,
    )
    .await;
    let payouts = deploy(
        &p,
        deployer,
        code("SeerNetPayouts.sol", "SeerNetPayouts"),
        registry.abi_encode(),
    )
    .await;
    let adj_args = (
        deployer,
        U256::from(3600),
        Address::repeat_byte(0x6a),
        Address::repeat_byte(0xfe),
        Address::repeat_byte(0xa7),
        U256::from(DAY),
        U256::from(DAY),
        registry,
        panel,
        payouts,
    )
        .abi_encode_params();
    let adj = deploy(
        &p,
        deployer,
        code("SeerNetAdjudicator.sol", "SeerNetAdjudicator"),
        adj_args,
    )
    .await;
    let votes = SeerNetAdjudicator::new(adj, &p)
        .votes()
        .call()
        .await
        .unwrap();
    let call = |to: Address, from: Address, data: Vec<u8>| {
        let p = p.clone();
        async move { send(&p, from, to, U256::ZERO, data.into()).await }
    };
    call(
        payouts,
        deployer,
        SeerNetPayouts::bindVotesCall { v: votes }.abi_encode(),
    )
    .await;
    call(
        panel,
        deployer,
        SeerNetPanel::bindVotesCall { v: vec![votes] }.abi_encode(),
    )
    .await;
    call(
        registry,
        deployer,
        SeerAgentRegistry::bindSlashersCall {
            s: vec![payouts],
            panel_: panel,
        }
        .abi_encode(),
    )
    .await;
    // Permit2 is not on a fresh anvil; the preflight only needs code there.
    p.anvil_set_code(hashes::PERMIT2, Bytes::from_static(&[0x00]))
        .await
        .unwrap();
    let manifest = serde_json::json!({ "chainId": 46630,
        "agentNetwork": { "deployBlock": 1, "token": token.to_string(),
            "SeerAgentRegistry": registry.to_string(), "SeerNetVotes": votes.to_string(),
            "SeerNetPanel": panel.to_string(), "SeerNetPayouts": payouts.to_string(),
            "permit2": hashes::PERMIT2.to_string() },
        "adjudicators": { "SeerNetAdjudicator": { "address": adj.to_string() } } });
    let net = seer_agent::manifest::parse(&manifest.to_string()).unwrap();
    let drand = drand_info_server().await;
    let reg = SeerAgentRegistry::new(registry, &p);
    let tmp = tempfile::tempdir().unwrap();
    let base = SetupArgs {
        rpc_url: anvil.endpoint(),
        allow_foreign_manifest: true,
        owner_sign: Some(OwnerSign::Link),
        runner: Some("openai".into()),
        runner_url: Some("http://127.0.0.1:9/v1".into()),
        model: Some("local".into()),
        test_prompt: Some(YesNo::No),
        service: Some(YesNo::No),
        ..Default::default()
    };
    let fund = |to: Address| {
        let p = p.clone();
        async move { send(&p, deployer, to, U256::from(10u128.pow(18)), Bytes::new()).await }
    };

    // ---- link and relay (mode auth). Owner A holds the stake.
    let owner_a = &keys[1];
    call(
        token,
        deployer,
        IMockW::mintCall {
            to: owner_a.address(),
            amount: U256::from(STAKE),
        }
        .abi_encode(),
    )
    .await;
    let home_a = tmp.path().join("a");
    let args_a = SetupArgs {
        owner: Some(owner_a.address()),
        ..base.clone()
    };
    // A new operator has no gas: exit 11 and a "need funds" event.
    let (e, ev) = wizard_run(&args_a, &net, &home_a, &drand).await;
    assert_eq!(e, Exit::Funds, "{ev:#?}");
    let op_a: Address = State::load(&home_a).unwrap().operator.unwrap();
    fund(op_a).await;
    // Now the owner must sign: exit 10 with the typed data.
    let (e, ev) = wizard_run(&args_a, &net, &home_a, &drand).await;
    assert_eq!(e, Exit::Owner, "{ev:#?}");
    let need = ev
        .iter()
        .rev()
        .find(|e| e["event"] == "need" && e["need"] == "owner_action")
        .unwrap();
    assert_eq!(need["mode"], "auth");
    let td = &need["typedData"];
    let sig = sign_json(owner_a, td);
    let plan = State::load(&home_a).unwrap().plan.unwrap();
    let blob = serde_json::json!({ "owner": owner_a.address().to_string(), "amount": STAKE.to_string(),
        "agentId": "0", "operator": op_a.to_string(),
        "auth": { "validAfter": td["message"]["validAfter"], "validBefore": td["message"]["validBefore"],
            "salt": plan.salt.to_string(), "v": 27 + sig.v() as u8,
            "r": B256::from(sig.r()).to_string(), "s": B256::from(sig.s()).to_string() } });
    let args_relay = SetupArgs {
        auth: Some(blob.to_string()),
        ..base.clone()
    };
    let (e, ev) = wizard_run(&args_relay, &net, &home_a, &drand).await;
    assert_eq!(e, Exit::Done, "{ev:#?}");
    assert_eq!(reg.ownerOfOp(op_a).call().await.unwrap(), owner_a.address());
    assert_eq!(
        reg.agents(owner_a.address())
            .call()
            .await
            .unwrap()
            .stake
            .to::<u128>(),
        STAKE
    );

    // ---- accept. Owner B proposes operator B; so does another joined address.
    let home_b = tmp.path().join("b");
    let (e, _) = wizard_run(&base, &net, &home_b, &drand).await;
    assert_eq!(e, Exit::Funds);
    let op_b: Address = State::load(&home_b).unwrap().operator.unwrap();
    fund(op_b).await;
    let owner_b = keys[2].address();
    let other = keys[3].address();
    for o in [other, owner_b] {
        call(
            token,
            deployer,
            IMockW::mintCall {
                to: o,
                amount: U256::from(STAKE),
            }
            .abi_encode(),
        )
        .await;
        call(
            token,
            o,
            IMockW::approveCall {
                spender: registry,
                amount: U256::from(STAKE),
            }
            .abi_encode(),
        )
        .await;
        call(
            registry,
            o,
            SeerAgentRegistry::joinCall {
                amount: alloy::primitives::aliases::U96::from(STAKE),
                agentId: U256::ZERO,
                uri: String::new(),
            }
            .abi_encode(),
        )
        .await;
        call(
            registry,
            o,
            SeerAgentRegistry::setOperatorCall { newOp: op_b }.abi_encode(),
        )
        .await;
    }
    // No owner given: the log scan finds both, and the wizard accepts neither.
    let (e, ev) = wizard_run(&base, &net, &home_b, &drand).await;
    assert_eq!(e, Exit::Owner, "{ev:#?}");
    let need = ev
        .iter()
        .find(|e| e["event"] == "need" && e["need"] == "owner_confirm")
        .unwrap_or_else(|| panic!("{ev:#?}"));
    let mut cands: Vec<String> = need["candidates"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c.as_str().unwrap().to_string())
        .collect();
    cands.sort();
    let mut want = vec![owner_b.to_string(), other.to_string()];
    want.sort();
    assert_eq!(cands, want);
    assert_eq!(reg.ownerOfOp(op_b).call().await.unwrap(), Address::ZERO);
    // The human names owner B: the operator accepts it on chain.
    let args_b = SetupArgs {
        owner: Some(owner_b),
        ..base.clone()
    };
    let (e, ev) = wizard_run(&args_b, &net, &home_b, &drand).await;
    assert_eq!(e, Exit::Done, "{ev:#?}");
    assert_eq!(reg.ownerOfOp(op_b).call().await.unwrap(), owner_b);
    // A re-run sends nothing and stays done.
    let (e, _) = wizard_run(&base, &net, &home_b, &drand).await;
    assert_eq!(e, Exit::Done);
}
