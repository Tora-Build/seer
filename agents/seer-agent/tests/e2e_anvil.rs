//! End to end on anvil (Prague, for the EIP-2537 precompiles): deploy the network
//! contracts from the forge build output (contracts/out) with a local drand test
//! key, join four agents with different stakes, open two markets with a bounty,
//! and let four seer-agent instances (mock model runner) relay the beacon, draw
//! the panels, commit only where they hold seats, reveal, finalize, send a
//! no-show strike and claim per seat.
//!
//! The test key signs each beacon through the anvil precompiles (MAP_FP_TO_G1,
//! G1ADD, G1MSM), as contracts/test/net/DrandTestKey.sol does in forge.
//!
//! Needs `anvil` on PATH and `forge build` in contracts/. Else it prints a note
//! and passes without running.

use alloy::network::{EthereumWallet, TransactionBuilder};
use alloy::node_bindings::Anvil;
use alloy::primitives::{Address, B256, Bytes, U256, aliases::U96, hex, keccak256};
use alloy::providers::{DynProvider, Provider, ProviderBuilder, ext::AnvilApi};
use alloy::rpc::types::TransactionRequest;
use alloy::signers::local::PrivateKeySigner;
use alloy::sol;
use alloy::sol_types::{SolCall, SolValue};
use seer_agent::abi::{
    SeerAgentRegistry, SeerNetAdjudicator, SeerNetPanel, SeerNetPayouts, SeerNetVotes,
};
use seer_agent::config::Config;
use seer_agent::drand::{self, BeaconSource};
use seer_agent::outbox::Stage;
use seer_agent::pipeline::Fetcher;
use seer_agent::policy::{Allow, Policy};
use seer_agent::run::{Agent, Report};
use seer_agent::runner::Runner;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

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
/// Chain start (a whole hour), so every run draws the same seats.
const T0: u64 = 1_800_000_000;

/// The drand test key of contracts/test/net/DrandTestKey.sol (tests only).
const TEST_SK: B256 = B256::new(hex!(
    "00005eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed"
));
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

/// eth_call only: Ok if the call would not revert.
async fn try_call<C: SolCall>(p: &DynProvider, from: Address, to: Address, c: C) -> bool {
    let tx = TransactionRequest::default()
        .from(from)
        .to(to)
        .input(Bytes::from(c.abi_encode()).into());
    p.call(tx).await.is_ok()
}

async fn chain_now(p: &DynProvider) -> u64 {
    p.get_block_by_number(Default::default())
        .await
        .unwrap()
        .unwrap()
        .header
        .timestamp
}

/// Moves chain time to `t` (mines one block at t).
async fn warp_to(p: &DynProvider, t: u64) {
    let now = chain_now(p).await;
    assert!(t > now, "warp back from {now} to {t}");
    p.anvil_increase_time(t - now).await.unwrap();
    p.evm_mine(None).await.unwrap();
}

async fn warp(p: &DynProvider, secs: u64) {
    p.anvil_increase_time(secs).await.unwrap();
    p.evm_mine(None).await.unwrap();
}

/// eth_call of a precompile.
async fn pre(p: &DynProvider, addr: u8, input: Vec<u8>) -> Vec<u8> {
    let mut a = [0u8; 20];
    a[19] = addr;
    let tx = TransactionRequest::default()
        .to(Address::from(a))
        .input(Bytes::from(input).into());
    p.call(tx).await.unwrap().to_vec()
}

/// The test key's beacon of `round`: SK * H(round), with H from the agent's
/// hash_to_field and the MAP_FP_TO_G1 and G1ADD precompiles, and the product
/// from G1MSM.
async fn test_beacon(p: &DynProvider, round: u64) -> Vec<u8> {
    let [u0, u1] = drand::hash_to_field(round);
    let mut h = pre(p, 0x10, u0.to_vec()).await;
    h.extend(pre(p, 0x10, u1.to_vec()).await);
    let mut msm = pre(p, 0x0b, h).await;
    assert_eq!(msm.len(), 128, "G1ADD");
    msm.extend_from_slice(TEST_SK.as_slice());
    let sig = pre(p, 0x0c, msm).await;
    assert_eq!(sig.len(), 128, "G1MSM");
    sig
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

/// A mock runner whose first call fails (a runner error, as a model time-out
/// gives); then it answers like mock_runner.
fn flaky_runner(outcome: &'static str) -> Runner {
    let failed = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let Runner::Mock(ok) = mock_runner(outcome) else {
        unreachable!()
    };
    Runner::mock(move |prompt: &str| {
        if !failed.swap(true, std::sync::atomic::Ordering::SeqCst) {
            "not json: the model timed out".into()
        } else {
            ok(prompt)
        }
    })
}

/// One blocking JSON-RPC call to anvil (for a mock runner, which is not async).
fn rpc_blocking(endpoint: &str, method: &str, params: &str) {
    use std::io::{Read, Write};
    let host = endpoint.trim_start_matches("http://").trim_end_matches('/');
    let body = format!(r#"{{"jsonrpc":"2.0","id":1,"method":"{method}","params":{params}}}"#);
    let mut c = std::net::TcpStream::connect(host).unwrap();
    write!(
        c,
        "POST / HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
    .unwrap();
    let mut out = String::new();
    c.read_to_string(&mut out).unwrap();
    assert!(out.contains("\"result\""), "{method}: {out}");
}

/// A mock runner whose first call takes `secs` of chain time (a slow model run):
/// it moves anvil's clock, then answers like mock_runner.
fn slow_runner(outcome: &'static str, endpoint: String, secs: u64) -> Runner {
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let Runner::Mock(ok) = mock_runner(outcome) else {
        unreachable!()
    };
    Runner::mock(move |prompt: &str| {
        if !done.swap(true, std::sync::atomic::Ordering::SeqCst) {
            rpc_blocking(&endpoint, "evm_increaseTime", &format!("[{secs}]"));
            rpc_blocking(&endpoint, "evm_mine", "[]");
        }
        ok(prompt)
    })
}

/// Ticks each agent once, in order. Fails on any tick error.
async fn tick_all(agents: &mut [Agent]) -> Vec<Report> {
    let mut out = Vec::new();
    for a in agents.iter_mut() {
        let r = a.tick().await.unwrap();
        assert!(
            r.errors.is_empty(),
            "agent {}: errors {:?}",
            a.owner,
            r.errors
        );
        out.push(r);
    }
    out
}

#[tokio::test(flavor = "multi_thread")]
async fn e2e_draw_commit_reveal_finalize_claim() {
    if std::process::Command::new("anvil")
        .arg("--version")
        .output()
        .is_err()
        || !out_dir().join("SeerNetPanel.sol").exists()
    {
        eprintln!("e2e skipped: needs anvil on PATH and `forge build` in contracts/");
        return;
    }
    let anvil = Anvil::new()
        .args(["--hardfork", "prague", "--timestamp", &T0.to_string()])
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
    let creator = keys[1].address();
    let owners: Vec<Address> = keys[2..6].iter().map(|k| k.address()).collect();
    let stakes: [u128; 4] = [200, 300, 400, 500].map(|x| x * 1_000_000);

    // The helper signs like the forge one: noble's round-1234 signature.
    assert_eq!(
        hex::encode(test_beacon(&p, NOBLE_ROUND).await),
        NOBLE_SIG,
        "test beacon helper"
    );

    // Contracts, in the deploy script order (UNBOND 2 days).
    let token = deploy(&p, deployer, code("MockUSDG.sol", "MockUSDG"), vec![]).await;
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
        U256::ZERO, // maxWeight: no cap (stakes here are under the 1000 USDG default)
    )
        .abi_encode_params();
    let registry = deploy(
        &p,
        deployer,
        code("SeerAgentRegistry.sol", "SeerAgentRegistry"),
        reg_args,
    )
    .await;
    let start = chain_now(&p).await;
    let panel_args = (
        registry,
        Bytes::from(hex::decode(TEST_PK).unwrap()),
        U256::from(start - DAY),
        U256::from(3),
        U256::from(NOBLE_ROUND),
        Bytes::from(hex::decode(NOBLE_SIG).unwrap()),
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
    call(
        &p,
        deployer,
        payouts,
        SeerNetPayouts::bindVotesCall { v: votes },
    )
    .await;
    call(
        &p,
        deployer,
        panel,
        SeerNetPanel::bindVotesCall { v: vec![votes] },
    )
    .await;
    call(
        &p,
        deployer,
        registry,
        SeerAgentRegistry::bindSlashersCall {
            s: vec![payouts],
            panel_: panel,
        },
    )
    .await;

    // Owners join with approve; each proposes a fresh operator key.
    let operators: Vec<PrivateKeySigner> = (0..4).map(|_| PrivateKeySigner::random()).collect();
    for (i, o) in owners.iter().enumerate() {
        call(
            &p,
            deployer,
            token,
            IMock::mintCall {
                to: *o,
                amount: U256::from(stakes[i]),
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
                amount: U96::from(stakes[i]),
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
    let pan = SeerNetPanel::new(panel, &p);
    let total: u128 = stakes.iter().sum();
    // New owners are not in the stake tree until they are SENIORITY old.
    assert_eq!(pan.total().call().await.unwrap(), U256::ZERO);

    // Two markets with the same deadline (the same draw slot); the deployer acts
    // as the market factory.
    let deadline = chain_now(&p).await + 3 * DAY;
    let mut markets = Vec::new();
    for _ in 0..2 {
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
        markets.push(market);
    }
    let (ma, mb) = (markets[0], markets[1]);

    // The agents' homes. All share one map of test beacons.
    let beacons: Arc<Mutex<HashMap<u64, Vec<u8>>>> = Default::default();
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
        let mut a = Agent::new(
            &home,
            Config::load(&home).unwrap(),
            pol,
            op.clone(),
            mock_runner("YES"),
            Fetcher::Fixed(b"page".to_vec()),
        )
        .await
        .unwrap();
        assert_eq!(a.owner, owners[i]);
        // bind_net read the panel and payouts from the votes contract.
        assert_eq!(
            (a.chain.cfg.panel, a.chain.cfg.payouts),
            (Some(panel), Some(payouts))
        );
        a.beacons = BeaconSource::Fixed(beacons.clone());
        agents.push(a);
    }
    // Agent 0 also sends no-show strikes.
    agents[0].cfg.strike_no_shows = true;
    agents[0].policy.tx.allow.push(Allow {
        contract: "votes".into(),
        functions: vec!["noShow".into()],
    });

    // The creator opens both network paths with a bounty (approve SeerNetPayouts).
    call(
        &p,
        deployer,
        token,
        IMock::mintCall {
            to: creator,
            amount: U256::from(2 * BOUNTY),
        },
    )
    .await;
    call(
        &p,
        creator,
        token,
        IMock::approveCall {
            spender: payouts,
            amount: U256::MAX,
        },
    )
    .await;
    for m in &markets {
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
                market: *m,
                cfg: ncfg,
                how: 0,
                pay: Bytes::new(),
            },
        )
        .await;
    }

    // Before the deadline: found, but no draw and no commit yet.
    for r in tick_all(&mut agents).await {
        assert_eq!(r.found, markets);
        assert!(r.drawn.is_empty() && r.committed.is_empty());
        assert!(!r.synced, "not SENIORITY old yet");
    }
    // One day later each agent puts its owner in the stake tree (sync).
    warp(&p, DAY).await;
    for r in tick_all(&mut agents).await {
        assert!(r.synced, "the agent syncs its owner after SENIORITY");
    }
    assert_eq!(pan.total().call().await.unwrap(), U256::from(total));
    let nm = agents[0].chain.net_market(ma).await.unwrap();
    let slot = nm.draw_at;
    assert_eq!(slot, deadline.div_ceil(3600) * 3600);
    assert_eq!((nm.drawn_at, nm.k), (0, 7));

    // The slot starts: the registry is frozen until the draws are done, and the
    // beacon is not out yet, so nobody draws.
    let top_up = || SeerAgentRegistry::topUpCall {
        amount: U96::from(1),
    };
    call(
        &p,
        deployer,
        token,
        IMock::mintCall {
            to: owners[0],
            amount: U256::from(1),
        },
    )
    .await;
    assert!(
        try_call(&p, owners[0], registry, top_up()).await,
        "topUp before the slot"
    );
    warp_to(&p, slot + 10).await;
    assert!(pan.frozen().call().await.unwrap());
    assert!(
        !try_call(&p, owners[0], registry, top_up()).await,
        "topUp in the freeze"
    );
    for r in tick_all(&mut agents).await {
        assert!(r.drawn.is_empty() && r.committed.is_empty());
    }

    // The beacon is out. Agent 0 relays it and draws both panels (the second draw
    // reuses the verified beacon), then commits where it has seats.
    let br = pan.beaconRoundOf(slot).call().await.unwrap();
    assert_eq!(br, agents[0].chain.clock.round_of(slot));
    let bt = pan.beaconTime(br).call().await.unwrap().to::<u64>();
    assert!(
        bt >= slot + 60 && bt < slot + 63,
        "beacon at slot + 60 s (period 3)"
    );
    assert_eq!(bt, agents[0].chain.clock.time_of(br));
    let sig = test_beacon(&p, br).await;
    beacons.lock().unwrap().insert(br, sig);
    warp_to(&p, bt + 300).await;
    // Agent 3 ticks first. Its first model run takes 5 minutes of chain time, so
    // the draw window (slot + 10 min) ends during it. It draws both panels before
    // any model work, so no market misses its draw.
    agents[3].runner = slow_runner("YES", anvil.endpoint(), 300);
    // Agent 3's first "relay" gives a bad signature (another round's beacon): the
    // panel refuses it (eth_call of verifyBeacon), and the agent uses the next one.
    let wrong = test_beacon(&p, br + 1).await;
    let bad: Arc<Mutex<HashMap<u64, Vec<u8>>>> = Default::default();
    bad.lock().unwrap().insert(br, wrong);
    agents[3].beacons = BeaconSource::FixedList(vec![bad, beacons.clone()]);
    let r3 = agents[3].tick().await.unwrap();
    assert!(r3.errors.is_empty(), "errors {:?}", r3.errors);
    assert_eq!(
        r3.drawn.iter().collect::<BTreeSet<_>>(),
        markets.iter().collect::<BTreeSet<_>>(),
        "agent 3 draws both before its slow model run"
    );
    assert!(
        chain_now(&p).await >= slot + 600,
        "the slow run passed the draw window"
    );
    let r0 = agents[0].tick().await.unwrap();
    assert!(r0.errors.is_empty(), "errors {:?}", r0.errors);
    assert!(r0.drawn.is_empty(), "the panels are drawn already");
    assert!(
        !pan.frozen().call().await.unwrap(),
        "freeze ends after the draws"
    );
    assert!(
        try_call(&p, owners[0], registry, top_up()).await,
        "topUp after the draws"
    );

    // Seats per market, from the panel.
    let mut seats: BTreeMap<Address, BTreeMap<Address, u8>> = BTreeMap::new();
    for m in &markets {
        let pr = pan.panelOf(votes, *m, 0).call().await.unwrap();
        let filled: u32 = pr.seats.iter().map(|s| *s as u32).sum();
        assert_eq!(filled, 7, "all seven seats filled on {m}");
        assert_eq!(pr.d.beaconRound, br);
        let nm = agents[0].chain.net_market(*m).await.unwrap();
        assert!(nm.drawn() && nm.filled == 7 && nm.agents_drawn as usize == pr.members.len());
        seats.insert(*m, pr.members.into_iter().zip(pr.seats).collect());
        eprintln!("panel {m}: {:?}", seats[m]);
    }
    let seats_of = |m: Address, o: Address| seats[&m].get(&o).copied().unwrap_or(0);
    // Each owner's lock is its seats times LOCK, over both markets.
    for o in &owners {
        let held = SeerAgentRegistry::new(registry, &p)
            .lockedBy(payouts, *o)
            .call()
            .await
            .unwrap();
        let want = (seats_of(ma, *o) as u128 + seats_of(mb, *o) as u128) * LOCK;
        assert_eq!(held, U96::from(want));
    }

    // One seated owner of market B (agent 1 or 2) skips it by policy: a no-show.
    let absent = (1..3)
        .filter(|i| seats_of(mb, owners[*i]) > 0)
        .min_by_key(|i| seats_of(mb, owners[*i]));
    if let Some(i) = absent {
        agents[i].policy.votes.markets = vec![ma];
    } else {
        eprintln!("no seated owner of B among agents 1..2: no-show path not run");
    }

    // One seated owner of market A has a model error on its first try: it is not
    // stored as a skip, and the agent tries again (no no-show strike). The error
    // hits the first seated market that agent reaches (A or B).
    let flaky = (1..3).find(|i| seats_of(ma, owners[*i]) > 0 && absent != Some(*i));
    if let Some(i) = flaky {
        agents[i].runner = flaky_runner("YES");
    } else {
        eprintln!("no seated owner of A among agents 1..2: retry path not run");
    }

    // The others tick: commit only where seated; "not seated" elsewhere.
    let mut reps = vec![r0];
    for a in agents[1..3].iter_mut() {
        let r = a.tick().await.unwrap();
        assert!(r.errors.is_empty(), "errors {:?}", r.errors);
        assert!(r.drawn.is_empty(), "the panels are drawn already");
        reps.push(r);
    }
    reps.push(r3);
    let mut committed: Vec<BTreeSet<Address>> = vec![BTreeSet::new(); 4];
    let mut retry_m: Option<Address> = None;
    for (i, r) in reps.iter().enumerate() {
        for m in &markets {
            let seated = seats_of(*m, owners[i]) > 0;
            let did = r.committed.contains(&(*m, 0));
            let skip = r
                .skipped
                .iter()
                .find(|(x, _)| x == m)
                .map(|(_, w)| w.clone());
            if !seated {
                assert!(!did && skip.as_deref().is_some_and(|w| w.starts_with("not seated")));
            } else if absent == Some(i) && *m == mb {
                assert!(!did && skip.as_deref().is_some_and(|w| w.starts_with("policy")));
            } else if flaky == Some(i) && !did && retry_m.is_none() {
                // Its first model run (on the first seated market it reached)
                // failed.
                assert!(
                    skip.as_deref()
                        .is_some_and(|w| w.starts_with("pipeline error")),
                    "skip {skip:?}"
                );
                assert!(
                    !agents[i].store.state.markets[m].skipped.contains_key(&0),
                    "a seated skip that can pass is not stored"
                );
                retry_m = Some(*m);
                committed[i].insert(*m);
            } else {
                assert!(did, "agent {i} seated on {m}: skipped {skip:?}");
                committed[i].insert(*m);
                let e = agents[i].outbox.get(*m, 0).unwrap().unwrap();
                assert_eq!(e.stage, Stage::Committed);
                let ev =
                    std::fs::read(agents[i].home.join("evidence").join(&e.evidence_file)).unwrap();
                seer_agent::evidence::load_checked(&ev, e.evidence_hash).unwrap();
            }
        }
    }
    // The flaky agent tries again after its wait (1 minute) and commits.
    if let Some(i) = flaky {
        let rm = retry_m.expect("the flaky agent skipped one market");
        let r = agents[i].tick().await.unwrap();
        assert!(
            !r.committed.contains(&(rm, 0)),
            "it waits before the next try"
        );
        warp(&p, seer_agent::run::retry_wait(0) + 1).await;
        let r = agents[i].tick().await.unwrap();
        assert!(r.errors.is_empty(), "errors {:?}", r.errors);
        assert!(
            r.committed.contains(&(rm, 0)),
            "retry commits: {:?}",
            r.skipped
        );
    }
    // A second pass in the same phase never commits again.
    for r in tick_all(&mut agents).await {
        assert!(r.committed.is_empty());
    }

    // Reveal phase. Agent 1: another process wrote over its evidence file; the
    // reveal still goes out (no URI). Agent 2: the RPC refuses every eth_getLogs
    // and the scan runs again from block 0; the reveal still goes out first.
    warp(&p, 12 * 3600).await;
    if let Some(m) = committed[1].iter().next() {
        let e1 = agents[1].outbox.get(*m, 0).unwrap().unwrap();
        std::fs::write(
            agents[1].home.join("evidence").join(&e1.evidence_file),
            b"{}",
        )
        .unwrap();
    }
    let proxy = logs_fail_proxy(anvil.endpoint()).await;
    let mut pcfg = agents[2].chain.cfg.clone();
    pcfg.rpc_url = proxy;
    let mut pchain = seer_agent::chain::Chain::connect(&pcfg, Some(operators[2].clone()))
        .await
        .unwrap();
    pchain.log_tries = 2;
    pchain.clock = agents[2].chain.clock;
    agents[2].chain = pchain;
    agents[2].store.state.cursor = 0;
    for (i, a) in agents.iter_mut().enumerate() {
        let r = a.tick().await.unwrap();
        assert!(r.errors.is_empty(), "errors {:?}", r.errors);
        let got: BTreeSet<Address> = r.revealed.iter().map(|(m, _)| *m).collect();
        assert_eq!(got, committed[i], "agent {i} reveals");
    }
    assert_eq!(agents[2].store.state.cursor, 0);

    // After the reveal phase: agents finalize; agent 0 strikes the no-show
    // (after B's finalize, so it may need a second tick).
    warp(&p, 6 * 3600).await;
    let mut finalized = BTreeSet::new();
    let mut no_shows = Vec::new();
    for _ in 0..2 {
        for r in tick_all(&mut agents).await {
            finalized.extend(r.finalized);
            no_shows.extend(r.no_shows);
        }
    }
    assert!(finalized.contains(&ma));
    let nma = agents[0].chain.net_market(ma).await.unwrap();
    assert_eq!(
        nma.state,
        seer_agent::chain::NS_ATTESTED,
        "all seats said YES"
    );
    assert_eq!((nma.revealed, nma.revealers), (7, nma.agents_drawn));
    let reg = SeerAgentRegistry::new(registry, &p);
    if let Some(i) = absent {
        assert_eq!(no_shows, vec![(mb, owners[i], 0)]);
        let v = SeerNetVotes::new(votes, &p)
            .voteOf(mb, owners[i])
            .call()
            .await
            .unwrap();
        assert_eq!((v.seated & 1, v.committed & 1, v.struck & 1), (1, 0, 1));
        assert_eq!(reg.strikesInWindow(owners[i]).call().await.unwrap(), 1);
    }

    // After the network answer's veto window, anyone settles market A.
    warp(&p, DAY + 60).await;
    call(
        &p,
        deployer,
        adj,
        SeerNetAdjudicator::settleCall { market: ma },
    )
    .await;
    for (i, r) in tick_all(&mut agents).await.into_iter().enumerate() {
        let claimed = r.claimed.contains(&ma);
        assert_eq!(claimed, seats_of(ma, owners[i]) > 0, "agent {i} claims A");
    }
    // Winners split the bounty by seats. Locks on B stay until B is final.
    let bal = |o: Address| {
        let p = p.clone();
        async move { IMock::new(token, &p).balanceOf(o).call().await.unwrap() }
    };
    for (i, o) in owners.iter().enumerate() {
        let s = seats_of(ma, *o) as u128;
        let mut want = BOUNTY * s / 7;
        if i == 0 {
            want += 1; // the 1 unit minted for the topUp checks
        }
        assert_eq!(bal(*o).await, U256::from(want), "owner {i} pay");
        assert_eq!(
            reg.lockedBy(payouts, *o).call().await.unwrap(),
            U96::from(seats_of(mb, *o) as u128 * LOCK)
        );
        let t = reg.trackRecord(*o).call().await.unwrap();
        let won = u32::from(s > 0);
        assert_eq!((t.votes, t.wins), (won, won), "owner {i} record");
    }
    for (i, a) in agents.iter().enumerate() {
        if seats_of(ma, owners[i]) > 0 {
            assert_eq!(a.outbox.get(ma, 0).unwrap().unwrap().stage, Stage::Claimed);
        }
    }

    // Market A is done for every agent: nothing more to do there.
    for r in tick_all(&mut agents).await {
        assert!(r.committed.is_empty() && !r.claimed.contains(&ma) && r.drawn.is_empty());
    }
    for a in &agents {
        assert!(a.store.state.markets[&ma].done);
    }
}

/// A JSON-RPC proxy to `upstream` that answers every eth_getLogs with an error
/// and forwards all other calls. Returns its URL.
async fn logs_fail_proxy(upstream: String) -> String {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    let http = reqwest::Client::new();
    tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = l.accept().await else {
                return;
            };
            let http = http.clone();
            let upstream = upstream.clone();
            tokio::spawn(async move {
                let mut buf = Vec::new();
                loop {
                    // Read one request: headers, then Content-Length bytes.
                    let head_end = loop {
                        if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                            break i + 4;
                        }
                        let mut tmp = [0u8; 8192];
                        match s.read(&mut tmp).await {
                            Ok(0) | Err(_) => return,
                            Ok(n) => buf.extend_from_slice(&tmp[..n]),
                        }
                    };
                    let head = String::from_utf8_lossy(&buf[..head_end]).to_ascii_lowercase();
                    let len: usize = head
                        .lines()
                        .find_map(|x| x.strip_prefix("content-length:"))
                        .and_then(|v| v.trim().parse().ok())
                        .unwrap_or(0);
                    while buf.len() < head_end + len {
                        let mut tmp = [0u8; 8192];
                        match s.read(&mut tmp).await {
                            Ok(0) | Err(_) => return,
                            Ok(n) => buf.extend_from_slice(&tmp[..n]),
                        }
                    }
                    let body: Vec<u8> = buf[head_end..head_end + len].to_vec();
                    buf.drain(..head_end + len);
                    let v: serde_json::Value = serde_json::from_slice(&body).unwrap_or_default();
                    let out = if v["method"] == "eth_getLogs" {
                        serde_json::json!({"jsonrpc": "2.0", "id": v["id"],
                            "error": {"code": -32005, "message": "too many requests"}})
                        .to_string()
                        .into_bytes()
                    } else {
                        http.post(&upstream)
                            .header("content-type", "application/json")
                            .body(body)
                            .send()
                            .await
                            .unwrap()
                            .bytes()
                            .await
                            .unwrap()
                            .to_vec()
                    };
                    let mut resp = format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
                        out.len()
                    )
                    .into_bytes();
                    resp.extend_from_slice(&out);
                    if s.write_all(&resp).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    url
}
