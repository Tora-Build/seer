//! End to end on anvil: deploy the network contracts from the forge build output
//! (contracts/out), join three agents, open a market with a bounty, and let three
//! seer-agent instances (mock model runner) commit, reveal, finalize and claim.
//!
//! Needs `anvil` on PATH and `forge build` in contracts/. Else it prints a note
//! and passes without running.

use alloy::network::{EthereumWallet, TransactionBuilder};
use alloy::node_bindings::Anvil;
use alloy::primitives::{Address, Bytes, U256, aliases::U96, keccak256};
use alloy::providers::{DynProvider, Provider, ProviderBuilder, ext::AnvilApi};
use alloy::rpc::types::TransactionRequest;
use alloy::signers::local::PrivateKeySigner;
use alloy::sol;
use alloy::sol_types::{SolCall, SolValue};
use seer_agent::abi::{SeerAgentRegistry, SeerNetAdjudicator, SeerNetVotes};
use seer_agent::config::Config;
use seer_agent::outbox::Stage;
use seer_agent::pipeline::Fetcher;
use seer_agent::policy::Policy;
use seer_agent::run::Agent;
use seer_agent::runner::Runner;
use std::path::PathBuf;

sol! {
    #[sol(rpc)]
    interface IMock {
        function mint(address to, uint256 amount) external;
        function approve(address spender, uint256 amount) external returns (bool);
        function balanceOf(address) external view returns (uint256);
    }
}

const SQF: &str =
    "§question Will X happen?\n§rule YES if X; NO otherwise.\n§deadline 2027-01-01T00:00:00Z";
const MIN: u128 = 100_000_000;
const LOCK: u128 = 20_000_000;
const BOUNTY: u128 = 30_000_000;
const DAY: u64 = 86_400;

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

async fn call<C: SolCall>(p: &DynProvider, from: Address, to: Address, c: C) {
    let tx = TransactionRequest::default()
        .from(from)
        .to(to)
        .input(Bytes::from(c.abi_encode()).into());
    let r = p
        .send_transaction(tx)
        .await
        .unwrap()
        .get_receipt()
        .await
        .unwrap();
    assert!(r.status(), "{} reverted", C::SIGNATURE);
}

async fn warp(p: &DynProvider, secs: u64) {
    p.anvil_increase_time(secs).await.unwrap();
    p.evm_mine(None).await.unwrap();
}

fn mock_runner(outcome: &'static str) -> Runner {
    let inverse = if outcome == "YES" { "NO" } else { "YES" };
    Runner::mock(move |prompt: &str| {
        if prompt.contains("STAGE: route") {
            r#"{"category":"other","resolvable_now":true,"reason":"done"}"#.into()
        } else if prompt.contains("STAGE: solve-inverse") {
            format!(r#"{{"outcome":"{inverse}","summary":"s","citations":[]}}"#)
        } else if prompt.contains("STAGE: solve") {
            format!(
                r#"{{"outcome":"{outcome}","confidence_bps":8000,"summary":"X is reported.","citations":[{{"url":"https://example.org/x","quote":"X happened"}}]}}"#
            )
        } else {
            r#"{"approve":true,"too_early":false,"reason":"ok"}"#.into()
        }
    })
}

#[tokio::test(flavor = "multi_thread")]
async fn e2e_commit_reveal_finalize_claim() {
    if std::process::Command::new("anvil")
        .arg("--version")
        .output()
        .is_err()
        || !out_dir().join("SeerNetAdjudicator.sol").exists()
    {
        eprintln!("e2e skipped: needs anvil on PATH and `forge build` in contracts/");
        return;
    }
    let anvil = Anvil::new().spawn();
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
    let creator = keys[1].address();
    let owners: Vec<Address> = keys[2..5].iter().map(|k| k.address()).collect();

    // Contracts: same settings as the deploy script defaults (UNBOND 2 days).
    let token = deploy(&p, deployer, code("Mocks.sol", "MockUSDG"), vec![]).await;
    let reg_args = (
        token,
        Address::ZERO,
        U256::from(MIN),
        U256::from(LOCK),
        U256::from(DAY),
        U256::from(2 * DAY),
        U256::from(3),
        U256::from(30 * DAY),
        U256::from(7 * DAY),
    )
        .abi_encode_params();
    let registry = deploy(
        &p,
        deployer,
        code("SeerAgentRegistry.sol", "SeerAgentRegistry"),
        reg_args,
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
    call(
        &p,
        deployer,
        registry,
        SeerAgentRegistry::bindSlashersCall { s: vec![votes] },
    )
    .await;

    // Owners join with approve; each proposes a fresh operator key.
    let operators: Vec<PrivateKeySigner> = (0..3).map(|_| PrivateKeySigner::random()).collect();
    for (i, o) in owners.iter().enumerate() {
        call(
            &p,
            deployer,
            token,
            IMock::mintCall {
                to: *o,
                amount: U256::from(MIN),
            },
        )
        .await;
        call(
            &p,
            *o,
            token,
            IMock::approveCall {
                spender: registry,
                amount: U256::MAX,
            },
        )
        .await;
        call(
            &p,
            *o,
            registry,
            SeerAgentRegistry::joinCall {
                amount: U96::from(MIN),
                agentId: U256::ZERO,
                uri: String::new(),
            },
        )
        .await;
        call(
            &p,
            *o,
            registry,
            SeerAgentRegistry::setOperatorCall {
                newOp: operators[i].address(),
            },
        )
        .await;
        let fund = TransactionRequest::default()
            .from(deployer)
            .to(operators[i].address())
            .value(U256::from(10u128.pow(18)));
        p.send_transaction(fund)
            .await
            .unwrap()
            .get_receipt()
            .await
            .unwrap();
    }

    // A market; the deployer acts as the market factory.
    let now = p
        .get_block_by_number(Default::default())
        .await
        .unwrap()
        .unwrap()
        .header
        .timestamp;
    let deadline = now + 3 * DAY;
    let market_args = (
        deployer,
        adj,
        creator,
        SQF.to_string(),
        U256::from(deadline),
        U256::from(7 * DAY),
    )
        .abi_encode_params();
    let market = deploy(
        &p,
        deployer,
        code("NetBase.sol", "NetMockMarket"),
        market_args,
    )
    .await;
    let type_cfg = (
        SQF.to_string(),
        1u64,
        23_000_000u64,
        23_000_000u64,
        5u16,
        3u16,
    )
        .abi_encode_params();
    let mcfg = (creator, deadline, Bytes::from(type_cfg)).abi_encode_params();
    call(
        &p,
        deployer,
        adj,
        SeerNetAdjudicator::configureMarketCall {
            market,
            config: mcfg.into(),
        },
    )
    .await;

    // The agents' homes.
    let tmp = tempfile::tempdir().unwrap();
    let mut agents = Vec::new();
    for (i, op) in operators.iter().enumerate() {
        let home = tmp.path().join(format!("agent{i}"));
        std::fs::create_dir_all(&home).unwrap();
        let mut cfg = Config::starter();
        cfg.rpc_url = anvil.endpoint();
        cfg.chain_id = anvil.chain_id();
        (cfg.registry, cfg.votes, cfg.adjudicator, cfg.token) = (registry, votes, adj, token);
        cfg.fetch_citations = false;
        cfg.runner.kind = "mock".into();
        std::fs::write(home.join("config.toml"), toml::to_string(&cfg).unwrap()).unwrap();
        std::fs::write(home.join("policy.toml"), Policy::EXAMPLE).unwrap();
        // The operator accepts the role through the policy-checked send path.
        let chain = seer_agent::chain::Chain::connect(&cfg, Some(op.clone()))
            .await
            .unwrap();
        let pol = Policy::load(&home).unwrap();
        chain
            .send(
                &pol,
                &mut Default::default(),
                registry,
                SeerAgentRegistry::acceptOperatorCall { owner: owners[i] },
            )
            .await
            .unwrap();
        let outcome = if i == 2 { "NO" } else { "YES" };
        let a = Agent::new(
            &home,
            Config::load(&home).unwrap(),
            pol,
            op.clone(),
            mock_runner(outcome),
            Fetcher::Fixed(b"page".to_vec()),
        )
        .await
        .unwrap();
        assert_eq!(a.owner, owners[i]);
        agents.push(a);
    }

    // The creator opens the network path with a bounty (approve).
    call(
        &p,
        deployer,
        token,
        IMock::mintCall {
            to: creator,
            amount: U256::from(BOUNTY),
        },
    )
    .await;
    call(
        &p,
        creator,
        token,
        IMock::approveCall {
            spender: votes,
            amount: U256::MAX,
        },
    )
    .await;
    let ncfg = seer_agent::abi::ISeerNet::NetConfig {
        question: Bytes::from(SQF.as_bytes().to_vec()),
        resolutionSpecHash: keccak256("spec"),
        resolveAfter: 0,
        bounty: U96::from(BOUNTY),
    };
    call(
        &p,
        creator,
        votes,
        SeerNetVotes::openNetCall {
            market,
            cfg: ncfg,
            how: 0,
            pay: Bytes::new(),
        },
    )
    .await;

    // Before the deadline: found, but no commit phase yet.
    for a in agents.iter_mut() {
        let r = a.tick().await.unwrap();
        assert_eq!(r.found, vec![market]);
        assert!(r.committed.is_empty());
    }

    // Commit phase (round 0 starts at the deadline).
    warp(&p, 3 * DAY + 60).await;
    for a in agents.iter_mut() {
        let r = a.tick().await.unwrap();
        assert_eq!(
            r.committed,
            vec![(market, 0)],
            "errors {:?} skipped {:?}",
            r.errors,
            r.skipped
        );
        let e = a.outbox.get(market, 0).unwrap().unwrap();
        assert_eq!(e.stage, Stage::Committed);
        // The evidence file is on disk and matches the committed hash.
        let ev = std::fs::read(a.home.join("evidence").join(&e.evidence_file)).unwrap();
        seer_agent::evidence::load_checked(&ev, e.evidence_hash).unwrap();
    }
    // A second pass in the same phase never commits again.
    for a in agents.iter_mut() {
        assert!(a.tick().await.unwrap().committed.is_empty());
    }

    // Reveal phase.
    warp(&p, 12 * 3600).await;
    for a in agents.iter_mut() {
        let r = a.tick().await.unwrap();
        assert_eq!(r.revealed, vec![(market, 0)], "errors {:?}", r.errors);
    }

    // After the reveal phase: one agent finalizes (2 YES, 1 NO: a 2/3 supermajority).
    warp(&p, 6 * 3600).await;
    let r = agents[0].tick().await.unwrap();
    assert_eq!(r.finalized, vec![market], "errors {:?}", r.errors);
    let r = agents[1].tick().await.unwrap();
    assert!(r.finalized.is_empty());

    // After the network answer's veto window, anyone settles.
    warp(&p, DAY + 60).await;
    call(&p, deployer, adj, SeerNetAdjudicator::settleCall { market }).await;

    for a in agents.iter_mut() {
        let r = a.tick().await.unwrap();
        assert_eq!(r.claimed, vec![market], "errors {:?}", r.errors);
    }
    // Winners split the bounty; the honest minority gets no pay and no slash.
    let bal = |o: Address| {
        let p = p.clone();
        async move { IMock::new(token, &p).balanceOf(o).call().await.unwrap() }
    };
    assert_eq!(bal(owners[0]).await, U256::from(BOUNTY / 2));
    assert_eq!(bal(owners[1]).await, U256::from(BOUNTY / 2));
    assert_eq!(bal(owners[2]).await, U256::ZERO);
    let reg = SeerAgentRegistry::new(registry, &p);
    for o in &owners {
        assert_eq!(reg.freeStake(*o).call().await.unwrap(), U96::from(MIN));
    }
    let t2 = reg.trackRecord(owners[2]).call().await.unwrap();
    assert_eq!((t2.votes, t2.wins, t2.strikes), (1, 0, 1));
    let t0 = reg.trackRecord(owners[0]).call().await.unwrap();
    assert_eq!((t0.votes, t0.wins, t0.strikes), (1, 1, 0));
    assert_eq!(
        agents[0].outbox.get(market, 0).unwrap().unwrap().stage,
        Stage::Claimed
    );

    // Market done for every agent: nothing more to do.
    for a in agents.iter_mut() {
        let r = a.tick().await.unwrap();
        assert!(r.committed.is_empty() && r.claimed.is_empty() && r.errors.is_empty());
    }
}
