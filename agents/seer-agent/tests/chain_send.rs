//! The send path on anvil: the nonce comes from the chain for each send (a send
//! from elsewhere, or a failed send, never leaves a stale nonce), and a receipt
//! wait has a time limit.
//!
//! Needs `anvil` on PATH. Else it prints a note and passes without running.

use alloy::network::{EthereumWallet, TransactionBuilder};
use alloy::node_bindings::Anvil;
use alloy::primitives::{Address, U256};
use alloy::providers::{Provider, ProviderBuilder};
use alloy::rpc::types::TransactionRequest;
use alloy::signers::local::PrivateKeySigner;
use seer_agent::abi::SeerAgentRegistry;
use seer_agent::chain::Chain;
use seer_agent::config::Config;
use seer_agent::policy::Policy;
use std::time::Duration;

fn have_anvil() -> bool {
    std::process::Command::new("anvil")
        .arg("--version")
        .output()
        .is_ok()
}

fn setup(endpoint: String, chain_id: u64) -> (Config, Policy) {
    let mut cfg = Config::starter();
    cfg.rpc_url = endpoint;
    cfg.chain_id = chain_id;
    // An address with no code: calls to it succeed, so the policy-checked send
    // path runs without a deployed contract.
    cfg.registry = Address::repeat_byte(0x42);
    let d = tempfile::tempdir().unwrap();
    std::fs::write(d.path().join("policy.toml"), Policy::EXAMPLE).unwrap();
    (cfg, Policy::load(d.path()).unwrap())
}

#[tokio::test]
async fn nonce_is_read_from_chain_each_send() {
    if !have_anvil() {
        eprintln!("skipped: needs anvil on PATH");
        return;
    }
    let anvil = Anvil::new().spawn();
    let key: PrivateKeySigner = anvil.keys()[0].clone().into();
    let (cfg, pol) = setup(anvil.endpoint(), anvil.chain_id());
    let chain = Chain::connect(&cfg, Some(key.clone())).await.unwrap();
    let call = || SeerAgentRegistry::acceptOperatorCall {
        owner: Address::repeat_byte(1),
    };
    chain
        .send(&pol, &mut Default::default(), cfg.registry, call())
        .await
        .unwrap();
    // Another sender with the same key moves the chain nonce on. A cached nonce
    // would now be stale ("nonce too low"), as after a failed send.
    let other = ProviderBuilder::new()
        .wallet(EthereumWallet::from(key.clone()))
        .connect_http(anvil.endpoint_url());
    other
        .send_transaction(
            TransactionRequest::default()
                .with_to(Address::repeat_byte(9))
                .with_value(U256::from(1)),
        )
        .await
        .unwrap()
        .get_receipt()
        .await
        .unwrap();
    chain
        .send(&pol, &mut Default::default(), cfg.registry, call())
        .await
        .unwrap();
    assert_eq!(
        chain
            .provider
            .get_transaction_count(key.address())
            .await
            .unwrap(),
        3
    );
}

#[tokio::test]
async fn receipt_wait_has_a_limit() {
    if !have_anvil() {
        eprintln!("skipped: needs anvil on PATH");
        return;
    }
    // No mining: the transaction stays in the pool and no receipt comes.
    let anvil = Anvil::new().arg("--no-mining").spawn();
    let key: PrivateKeySigner = anvil.keys()[0].clone().into();
    let (cfg, pol) = setup(anvil.endpoint(), anvil.chain_id());
    let mut chain = Chain::connect(&cfg, Some(key)).await.unwrap();
    chain.receipt_timeout = Duration::from_secs(2);
    let t = std::time::Instant::now();
    let e = chain
        .send(
            &pol,
            &mut Default::default(),
            cfg.registry,
            SeerAgentRegistry::acceptOperatorCall {
                owner: Address::repeat_byte(1),
            },
        )
        .await
        .unwrap_err();
    assert!(format!("{e:#}").contains("no receipt"), "{e:#}");
    assert!(t.elapsed() < Duration::from_secs(30));
}
