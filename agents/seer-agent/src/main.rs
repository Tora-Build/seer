//! seer-agent CLI.

use alloy::primitives::{Address, U256};
use alloy::providers::Provider;
use anyhow::{Context, Result, bail};
use clap::{Parser, Subcommand};
use seer_agent::chain::Chain;
use seer_agent::config::{Config, home_dir};
use seer_agent::owner::{self, Stake, Via};
use seer_agent::pipeline::Fetcher;
use seer_agent::policy::{MarketFacts, Policy};
use seer_agent::run::Agent;
use seer_agent::runner::Runner;
use seer_agent::util::{day, now, parse_units6, write_atomic};
use seer_agent::{evidence, keystore, registration};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};

/// Doctor lines as NDJSON events (setup --json).
static JSON_LINES: AtomicBool = AtomicBool::new(false);

#[derive(Parser)]
#[command(
    name = "seer-agent",
    version,
    about = "Operator CLI for the Seer agent network"
)]
struct Cli {
    /// Agent home folder (default: $SEER_AGENT_HOME or ~/.seer-agent).
    #[arg(long, global = true)]
    home: Option<PathBuf>,
    /// Read the keystore password from this file (else SEER_AGENT_PASSWORD, else a prompt).
    #[arg(long, global = true)]
    password_file: Option<PathBuf>,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Set up an agent step by step: key, config, model, owner hand-off, service.
    /// It can run again at any time; it skips the steps that are done on chain.
    /// Exit codes: 0 done, 10 waiting for the owner, 11 waiting for funds,
    /// 2 cancelled, 1 error.
    Setup(Box<seer_agent::setup::SetupArgs>),
    /// Kill switch: the owner signs RemoveOperator (on a local page or the app
    /// link); anyone can relay it. With --relay, send a signed one.
    StopOperator {
        /// Owner address (default: the owner of this operator on chain).
        #[arg(long)]
        owner: Option<Address>,
        /// page (local browser page), link (app link and QR) or json (typed data).
        #[arg(long, default_value = "page")]
        via: String,
        /// Seconds the signature stays valid.
        #[arg(long, default_value_t = 3600)]
        valid_secs: u64,
        /// Send a signed RemoveOperator with the operator key.
        #[arg(long)]
        relay: bool,
        #[arg(long)]
        deadline: Option<u64>,
        #[arg(long)]
        sig: Option<String>,
        /// Base URL of the app.
        #[arg(long, default_value = seer_agent::handoff::APP_URL)]
        app_url: String,
    },
    /// Make the operator key, config.toml, policy.toml and the ERC-8004 registration file.
    Init {
        /// Distinct machine name for the registration file (not a bare "Seer").
        #[arg(long)]
        name: String,
        /// Optional web page of the operator.
        #[arg(long)]
        web: Option<String>,
    },
    /// Print the owner's steps to join (the agent never holds the owner key).
    Join(StakeArgs),
    /// Send a signed join (EIP-3009 or Permit2) with the operator key.
    JoinRelay(RelayArgs),
    /// Print the owner's steps to add stake.
    TopUp(StakeArgs),
    /// Send a signed top-up with the operator key.
    TopUpRelay(RelayArgs),
    /// Print the owner's SetOperator message for this operator key.
    SetOperator {
        #[arg(long)]
        owner: Address,
        /// Seconds the signature stays valid.
        #[arg(long, default_value_t = 86_400)]
        valid_secs: u64,
    },
    /// Send the owner's SetOperator signature with the operator key.
    SetOperatorRelay {
        #[arg(long)]
        owner: Address,
        #[arg(long)]
        deadline: u64,
        #[arg(long)]
        sig: String,
    },
    /// Print the owner's RemoveOperator message (for a lost or stolen key).
    RemoveOperator {
        #[arg(long)]
        owner: Address,
        #[arg(long, default_value_t = 86_400)]
        valid_secs: u64,
    },
    /// Accept the operator role that the owner proposed (setOperator).
    AcceptOperator {
        #[arg(long)]
        owner: Address,
    },
    /// Print the owner's requestExit call.
    Exit,
    /// Print the owner's withdraw call (or withdrawFree with --free).
    Withdraw {
        /// Withdraw this much free stake while staying active (token units).
        #[arg(long)]
        free: Option<String>,
    },
    /// Run the vote loop.
    Run {
        /// One pass, then stop.
        #[arg(long)]
        once: bool,
    },
    /// Claim payouts and release locks (on SeerNetPayouts).
    Claim {
        #[arg(long)]
        market: Option<Address>,
    },
    /// Relay the drand beacon and draw the panel of a market now (in its draw window).
    Draw {
        #[arg(long)]
        market: Address,
    },
    /// Print the draw state and the seats of each round of a market (no key needed).
    Panel {
        #[arg(long)]
        market: Address,
    },
    /// Check RPC, chain id, key, stake tree, seat room, freeze, drand, model CLI and clock.
    Doctor,
    /// Policy tools.
    Policy {
        #[command(subcommand)]
        cmd: PolicyCmd,
    },
    /// Validate an evidence file against the schema and print its hash.
    Evidence { file: PathBuf },
}

#[derive(Subcommand)]
enum PolicyCmd {
    /// Dry run: what the agent would do with each known market and each call.
    Simulate {
        #[arg(long)]
        market: Option<Address>,
    },
}

#[derive(clap::Args)]
struct StakeArgs {
    /// Cold owner address.
    #[arg(long)]
    owner: Address,
    /// Amount in token units ("100" = 100 USDG).
    #[arg(long)]
    amount: String,
    /// ERC-8004 agent id the owner holds (0 = none). Join only.
    #[arg(long, default_value_t = 0)]
    agent_id: u64,
    #[arg(long, value_enum, default_value = "approve")]
    via: Via,
    /// Seconds the signature stays valid.
    #[arg(long, default_value_t = 86_400)]
    valid_secs: u64,
}

#[derive(clap::Args)]
struct RelayArgs {
    #[arg(long, value_enum)]
    via: Via,
    #[arg(long)]
    owner: Address,
    #[arg(long)]
    amount: String,
    #[arg(long, default_value_t = 0)]
    agent_id: u64,
    /// EIP-3009 salt from the printed message.
    #[arg(long)]
    salt: Option<alloy::primitives::B256>,
    /// Permit2 nonce from the printed message.
    #[arg(long)]
    nonce: Option<U256>,
    #[arg(long)]
    deadline: u64,
    #[arg(long)]
    sig: String,
}

fn print(v: &serde_json::Value) {
    println!("{}", serde_json::to_string_pretty(v).unwrap_or_default());
}

fn operator_address(home: &std::path::Path) -> Result<Address> {
    let s = std::fs::read_to_string(home.join("operator.txt"))
        .context("read operator.txt (run init)")?;
    s.trim().parse().context("bad operator.txt")
}

fn load_signer(
    home: &std::path::Path,
    cfg: &Config,
    pw: Option<&std::path::Path>,
) -> Result<alloy::signers::local::PrivateKeySigner> {
    let p = keystore::password(pw, false)?;
    keystore::open(&cfg.keystore_path(home), &p)
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "seer_agent=info".into()),
        )
        .with_writer(std::io::stderr)
        .init();
    let cli = Cli::parse();
    let home = home_dir(cli.home.clone());
    let pw = cli.password_file.as_deref();

    match cli.cmd {
        Cmd::Setup(a) => {
            let code = setup(&home, pw, *a).await;
            std::process::exit(code);
        }
        Cmd::StopOperator {
            owner,
            via,
            valid_secs,
            relay,
            deadline,
            sig,
            app_url,
        } => {
            stop_operator(
                &home,
                pw,
                StopArgs {
                    owner,
                    via,
                    valid_secs,
                    relay,
                    deadline,
                    sig,
                    app_url,
                },
            )
            .await?
        }
        Cmd::Init { name, web } => {
            let n = name.trim();
            if n.is_empty() || n.eq_ignore_ascii_case("seer") {
                bail!("use a distinct machine name, not a bare \"Seer\"");
            }
            std::fs::create_dir_all(&home)?;
            let cfgp = home.join("config.toml");
            if !cfgp.exists() {
                write_atomic(
                    &cfgp,
                    toml::to_string_pretty(&Config::starter())?.as_bytes(),
                    false,
                )?;
            }
            let polp = home.join("policy.toml");
            if !polp.exists() {
                write_atomic(&polp, Policy::EXAMPLE.as_bytes(), false)?;
            }
            let cfg = Config::load(&home)?;
            let ks = cfg.keystore_path(&home);
            let signer = if ks.exists() {
                eprintln!("keystore exists: {}", ks.display());
                load_signer(&home, &cfg, pw)?
            } else {
                let p = keystore::password(pw, true)?;
                keystore::create(&ks, &p)?
            };
            write_atomic(
                &home.join("operator.txt"),
                format!("{}\n", signer.address()).as_bytes(),
                false,
            )?;
            let reg = registration::registration(
                n,
                cfg.chain_id,
                cfg.registry,
                registration::IDENTITY_46630,
                web.as_deref(),
            );
            write_atomic(
                &home.join("registration.json"),
                serde_json::to_string_pretty(&reg)?.as_bytes(),
                false,
            )?;
            println!("operator: {}", signer.address());
            eprintln!("home: {}", home.display());
            eprintln!(
                "next: set the contract addresses in config.toml, then `seer-agent join --owner <cold owner> --amount 100`."
            );
            eprintln!(
                "ERC-8004 (optional): upload registration.json and call register(uri) from the owner wallet."
            );
        }
        Cmd::Join(a) => {
            let cfg = Config::load(&home)?;
            let s = stake(&a, operator_address(&home)?)?;
            print(&owner::join_plan(&cfg, &s, a.via)?);
        }
        Cmd::TopUp(a) => {
            let cfg = Config::load(&home)?;
            let s = stake(&a, operator_address(&home)?)?;
            print(&owner::top_up_plan(&cfg, &s, a.via)?);
        }
        Cmd::JoinRelay(r) => {
            let (cfg, policy, chain, s) = relay_setup(&home, pw, &r).await?;
            let mut u = Default::default();
            let tx = match r.via {
                Via::Eip3009 => {
                    chain
                        .send(
                            &policy,
                            &mut u,
                            cfg.registry,
                            owner::join_3009_call(&s, &r.sig)?,
                        )
                        .await?
                }
                Via::Permit2 => {
                    chain
                        .send(
                            &policy,
                            &mut u,
                            cfg.registry,
                            owner::join_permit2_call(&s, &r.sig)?,
                        )
                        .await?
                }
                Via::Approve => bail!("approve joins are sent by the owner"),
            };
            println!("joined in {tx}");
        }
        Cmd::TopUpRelay(r) => {
            let (cfg, policy, chain, s) = relay_setup(&home, pw, &r).await?;
            let mut u = Default::default();
            let tx = match r.via {
                Via::Eip3009 => {
                    chain
                        .send(
                            &policy,
                            &mut u,
                            cfg.registry,
                            owner::top_up_3009_call(&s, &r.sig)?,
                        )
                        .await?
                }
                Via::Permit2 => {
                    chain
                        .send(
                            &policy,
                            &mut u,
                            cfg.registry,
                            owner::top_up_permit2_call(&s, &r.sig)?,
                        )
                        .await?
                }
                Via::Approve => bail!("approve top-ups are sent by the owner"),
            };
            println!("topped up in {tx}");
        }
        Cmd::SetOperator {
            owner: o,
            valid_secs,
        } => {
            let cfg = Config::load(&home)?;
            let chain = Chain::connect(&cfg, None).await?;
            chain.check_chain_id().await?;
            let nonce = chain.registry().nonces(o).call().await?;
            print(&owner::set_operator_plan(
                &cfg,
                o,
                operator_address(&home)?,
                nonce,
                now() + valid_secs,
            ));
        }
        Cmd::SetOperatorRelay {
            owner: o,
            deadline,
            sig,
        } => {
            let cfg = Config::load(&home)?;
            let policy = Policy::load(&home)?;
            let signer = load_signer(&home, &cfg, pw)?;
            let op = signer.address();
            let chain = Chain::connect(&cfg, Some(signer)).await?;
            chain.check_chain_id().await?;
            let call = seer_agent::abi::SeerAgentRegistry::setOperatorBySigCall {
                owner: o,
                newOp: op,
                deadline: U256::from(deadline),
                sig: hex::decode(sig.trim_start_matches("0x"))?.into(),
            };
            let tx = chain
                .send(&policy, &mut Default::default(), cfg.registry, call)
                .await?;
            println!("operator set in {tx}");
        }
        Cmd::RemoveOperator {
            owner: o,
            valid_secs,
        } => {
            let cfg = Config::load(&home)?;
            let chain = Chain::connect(&cfg, None).await?;
            let nonce = chain.registry().nonces(o).call().await?;
            print(&owner::remove_operator_plan(
                &cfg,
                o,
                nonce,
                now() + valid_secs,
            ));
        }
        Cmd::AcceptOperator { owner: o } => {
            let cfg = Config::load(&home)?;
            let policy = Policy::load(&home)?;
            let chain = Chain::connect(&cfg, Some(load_signer(&home, &cfg, pw)?)).await?;
            chain.check_chain_id().await?;
            let call = seer_agent::abi::SeerAgentRegistry::acceptOperatorCall { owner: o };
            let tx = chain
                .send(&policy, &mut Default::default(), cfg.registry, call)
                .await?;
            println!("accepted in {tx}");
        }
        Cmd::Exit => print(&owner::exit_plan(&Config::load(&home)?)),
        Cmd::Withdraw { free } => {
            let cfg = Config::load(&home)?;
            let f = free.map(|s| parse_units6(&s)).transpose()?;
            print(&owner::withdraw_plan(&cfg, f));
        }
        Cmd::Run { once } => {
            let mut agent = agent(&home, pw).await?;
            if once {
                let r = agent.tick().await?;
                println!("{r:#?}");
            } else {
                agent.run_forever().await?;
            }
        }
        Cmd::Claim { market } => {
            let mut agent = agent(&home, pw).await?;
            for (m, s) in agent.claim(market).await? {
                println!("{m}: {s}");
            }
        }
        Cmd::Draw { market } => {
            // No agent home lock: this works while the service runs on this home
            // (it reads no outbox or store). Its gas is not added to the service's
            // daily usage.
            let cfg = Config::load(&home)?;
            let policy = Policy::load(&home)?;
            let signer = load_signer(&home, &cfg, pw)?;
            let mut chain = Chain::connect(&cfg, Some(signer)).await?;
            chain.check_chain_id().await?;
            chain.bind_net().await?;
            let nm = chain.net_market(market).await?;
            let t = chain.chain_time().await?;
            if !nm.voting() || nm.drawn() {
                bail!(
                    "no draw is due: round {} is drawn or no round runs",
                    nm.round
                );
            }
            let br = chain.clock.round_of(nm.draw_at);
            let bt = chain.clock.time_of(br);
            if t < bt || t >= nm.draw_ends() {
                bail!(
                    "the draw window is {} to {} (chain time {})",
                    seer_agent::util::rfc3339(bt),
                    seer_agent::util::rfc3339(nm.draw_ends()),
                    seer_agent::util::rfc3339(t)
                );
            }
            let beacons =
                seer_agent::drand::BeaconSource::http(&cfg.drand.urls, cfg.drand.timeout_secs);
            let mut usage = Default::default();
            let tx = seer_agent::run::send_draw(
                &chain,
                &policy,
                &mut usage,
                &beacons,
                &mut Default::default(),
                chain.cfg.votes,
                market,
                br,
            )
            .await?;
            println!("drawn in {tx} (beacon round {br})");
            panel(&chain, market).await?;
        }
        Cmd::Panel { market } => {
            let cfg = Config::load(&home)?;
            let mut chain = Chain::connect(&cfg, None).await?;
            chain.check_chain_id().await?;
            chain.bind_net().await?;
            panel(&chain, market).await?;
        }
        Cmd::Doctor => doctor(&home, pw).await?,
        Cmd::Policy {
            cmd: PolicyCmd::Simulate { market },
        } => simulate(&home, market).await?,
        Cmd::Evidence { file } => {
            let b = std::fs::read(&file)?;
            let v: serde_json::Value = serde_json::from_slice(&b)?;
            evidence::validate_value(&v)?;
            println!("valid; evidenceHash {}", evidence::hash_value(&v)?);
        }
    }
    Ok(())
}

fn stake(a: &StakeArgs, operator: Address) -> Result<Stake> {
    Ok(Stake {
        owner: a.owner,
        operator,
        amount: parse_units6(&a.amount)?,
        agent_id: U256::from(a.agent_id),
        deadline: now() + a.valid_secs,
        salt: owner::random_b256(),
        nonce: U256::from_be_bytes(owner::random_b256().0),
    })
}

async fn relay_setup(
    home: &std::path::Path,
    pw: Option<&std::path::Path>,
    r: &RelayArgs,
) -> Result<(Config, Policy, Chain, Stake)> {
    let cfg = Config::load(home)?;
    let policy = Policy::load(home)?;
    let signer = load_signer(home, &cfg, pw)?;
    let s = Stake {
        owner: r.owner,
        operator: signer.address(),
        amount: parse_units6(&r.amount)?,
        agent_id: U256::from(r.agent_id),
        deadline: r.deadline,
        salt: r.salt.unwrap_or_default(),
        nonce: r.nonce.unwrap_or_default(),
    };
    if r.via == Via::Eip3009 && r.salt.is_none() {
        bail!("--salt is needed for --via 3009");
    }
    if r.via == Via::Permit2 && r.nonce.is_none() {
        bail!("--nonce is needed for --via permit2");
    }
    let chain = Chain::connect(&cfg, Some(signer)).await?;
    chain.check_chain_id().await?;
    Ok((cfg, policy, chain, s))
}

async fn agent(home: &std::path::Path, pw: Option<&std::path::Path>) -> Result<Agent> {
    let cfg = Config::load(home)?;
    let policy = Policy::load(home)?;
    let signer = load_signer(home, &cfg, pw)?;
    let runner = Runner::from_config(&cfg.runner)?;
    let fetcher = if cfg.fetch_citations {
        Fetcher::http()?
    } else {
        Fetcher::Fixed(vec![])
    };
    Agent::new(home, cfg, policy, signer, runner, fetcher).await
}

fn line(ok: bool, what: &str, detail: String) -> bool {
    if JSON_LINES.load(Ordering::Relaxed) {
        let st = if ok { "ok" } else { "fail" };
        println!(
            "{}",
            serde_json::json!({ "event": "doctor", "status": st, "what": what, "detail": detail })
        );
    } else {
        println!("{:5} {what}: {detail}", if ok { "OK" } else { "FAIL" });
    }
    ok
}

fn warn(what: &str, detail: String) {
    if JSON_LINES.load(Ordering::Relaxed) {
        println!(
            "{}",
            serde_json::json!({ "event": "doctor", "status": "warn", "what": what, "detail": detail })
        );
    } else {
        println!("{:5} {what}: {detail}", "WARN");
    }
}

/// Prints the draw state and the seats of each round of a market.
async fn panel(chain: &Chain, market: Address) -> Result<()> {
    use seer_agent::util::rfc3339;
    let nm = chain.net_market(market).await?;
    let t = chain.chain_time().await?;
    let br = chain.clock.round_of(nm.draw_at);
    let bt = chain.clock.time_of(br);
    println!("market {market}: state {} round {}", nm.state, nm.round);
    if nm.drawn() {
        println!(
            "round {}: drawn {}; {} of {} seats, {} agents; {} seats revealed by {} agents ({} needed)",
            nm.round,
            rfc3339(nm.drawn_at),
            nm.filled,
            nm.k,
            nm.agents_drawn,
            nm.revealed,
            nm.revealers,
            nm.min_seats()
        );
    } else if nm.voting() {
        let when = if t < nm.draw_at {
            "waiting for the slot"
        } else if t < bt {
            "frozen, waiting for the beacon"
        } else if t < nm.draw_ends() {
            "draw is due now"
        } else {
            "draw window missed: finalize ends the round"
        };
        println!(
            "round {}: not drawn; slot {}, beacon round {br} at {}, window ends {} ({when})",
            nm.round,
            rfc3339(nm.draw_at),
            rfc3339(bt),
            rfc3339(nm.draw_ends())
        );
    }
    for r in 0..=nm.round {
        let (members, seats) = chain.panel_of(market, r).await?;
        if members.is_empty() {
            println!("round {r}: no panel");
            continue;
        }
        println!("round {r}:");
        for (o, n) in members.iter().zip(seats) {
            println!("  {o} x{n}");
        }
    }
    Ok(())
}

async fn doctor(home: &std::path::Path, pw: Option<&std::path::Path>) -> Result<()> {
    use seer_agent::chain::{ROOM_SEATS, next_slot};
    use seer_agent::util::{fmt_units6, rfc3339};
    let cfg = Config::load(home)?;
    let mut all = true;
    let policy = Policy::load(home);
    all &= line(policy.is_ok(), "policy.toml", "parsed".into());
    for (n, a) in [
        ("registry", cfg.registry),
        ("votes", cfg.votes),
        ("adjudicator", cfg.adjudicator),
        ("token", cfg.token),
    ] {
        all &= line(a != Address::ZERO, n, format!("{a}"));
    }
    let mut chain = Chain::connect(&cfg, None).await?;
    match chain.check_chain_id().await {
        Ok(id) => line(true, "rpc", format!("{} chain {id}", cfg.rpc_url)),
        Err(e) => {
            line(false, "rpc", format!("{e:#}"));
            bail!("doctor: RPC check failed");
        }
    };
    let net = chain.bind_net().await;
    all &= line(
        net.is_ok(),
        "panel and payouts",
        match &net {
            Ok(()) => format!(
                "panel {}, payouts {}",
                chain.cfg.panel.unwrap_or_default(),
                chain.cfg.payouts.unwrap_or_default()
            ),
            Err(e) => format!("{e:#}"),
        },
    );
    if let Ok(p) = &policy {
        let u = Default::default();
        let c = &chain.cfg;
        let need = [
            (c.votes, "draw"),
            (c.votes, "commitVote"),
            (c.votes, "revealVote"),
            (c.payouts.unwrap_or_default(), "claim"),
        ];
        let miss: Vec<&str> = need
            .iter()
            .filter(|(to, f)| p.check_tx(c, *to, f, 1_000_000, u).is_err())
            .map(|(_, f)| *f)
            .collect();
        all &= line(
            miss.is_empty(),
            "policy calls",
            if miss.is_empty() {
                "draw, commitVote, revealVote, payouts.claim allowed at 1M gas".into()
            } else {
                format!(
                    "not allowed: {} (copy tx.allow from policy.example.toml)",
                    miss.join(", ")
                )
            },
        );
    }
    let t = chain.chain_time().await.unwrap_or(0);
    // drand: a relay answers with quicknet, and the panel takes a recent beacon
    // (eth_call of verifyBeacon: the on-chain BLS check, no transaction).
    if net.is_ok() {
        let src = seer_agent::drand::BeaconSource::http(&cfg.drand.urls, cfg.drand.timeout_secs);
        let clock = chain.clock;
        let ok = clock.genesis == seer_agent::drand::QUICKNET_GENESIS
            && clock.period == seer_agent::drand::QUICKNET_PERIOD;
        all &= line(
            ok,
            "panel clock",
            format!("genesis {} period {} s", clock.genesis, clock.period),
        );
        match src.check_info().await {
            Ok(u) => {
                line(true, "drand", format!("{u} serves quicknet"));
                // A round some minutes old, so every relay has it. Not a slot
                // beacon round: the panel never stored it, so verifyBeacon does
                // the full BLS check.
                let r = clock.round_of(t.saturating_sub(600) / 3600 * 3600) + 1;
                let checked = match src.sig(r).await {
                    Ok(sig) => chain
                        .panel()
                        .verifyBeacon(r, sig.into())
                        .call()
                        .await
                        .map(|_| ())
                        .map_err(|e| anyhow::anyhow!("{e}")),
                    Err(e) => Err(e),
                };
                all &= line(
                    checked.is_ok(),
                    "beacon check",
                    match checked {
                        Ok(()) => format!("round {r} verifies on the panel (eth_call)"),
                        Err(e) => format!("round {r}: {e:#}"),
                    },
                );
            }
            Err(e) => all &= line(false, "drand", format!("{e:#}")),
        }
        let frozen = chain.frozen().await.unwrap_or(false);
        let ns = next_slot(t);
        let pend = chain.panel().pending(ns).call().await.unwrap_or(0);
        line(
            true,
            "freeze",
            format!(
                "{} now; next slot {} has {pend} due draws",
                if frozen { "frozen" } else { "not frozen" },
                rfc3339(ns)
            ),
        );
    }
    let signer = load_signer(home, &cfg, pw);
    all &= line(
        signer.is_ok(),
        "operator key",
        match &signer {
            Ok(s) => format!("{} ({})", s.address(), cfg.keystore_path(home).display()),
            Err(e) => format!("{e:#}"),
        },
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(cfg.keystore_path(home))
            .map(|m| m.permissions().mode() & 0o777)
            .unwrap_or(0);
        all &= line(mode == 0o600, "keystore mode", format!("{mode:o}"));
    }
    if let Ok(s) = &signer {
        let op = s.address();
        let bal = chain.provider.get_balance(op).await.unwrap_or_default();
        all &= line(!bal.is_zero(), "operator gas", format!("{bal} wei"));
        match chain.owner_of(op).await {
            Ok(o) => {
                line(true, "owner", format!("{o}"));
                let r = chain.registry();
                let lock = r.LOCK().call().await.map(|v| v.to::<u128>()).unwrap_or(0);
                let min = r
                    .MIN_STAKE()
                    .call()
                    .await
                    .map(|v| v.to::<u128>())
                    .unwrap_or(0);
                let sen = r.SENIORITY().call().await.unwrap_or(0);
                match chain.agent_rec(o).await {
                    Ok(a) => {
                        let room = a.room(lock);
                        let free = a.stake.saturating_sub(a.locked);
                        let d = format!(
                            "{} free = {room} seats (one seat locks {})",
                            fmt_units6(free),
                            fmt_units6(lock)
                        );
                        if room == 0 {
                            all &= line(false, "seat room", d);
                        } else if room < ROOM_SEATS {
                            warn(
                                "seat room",
                                format!("{d}; keep {ROOM_SEATS} seats free for a re-vote"),
                            );
                        } else {
                            line(true, "seat room", d);
                        }
                        if net.is_ok() {
                            let w = chain.panel().stakeOf(o).call().await.unwrap_or_default();
                            let tot = chain.panel().total().call().await.unwrap_or_default();
                            let share = if tot.is_zero() {
                                0.0
                            } else {
                                w.to::<u128>() as f64 * 100.0 / tot.to::<u128>() as f64
                            };
                            line(
                                true,
                                "stake tree",
                                format!(
                                    "weight {} of {} ({share:.1}%)",
                                    fmt_units6(w.to::<u128>()),
                                    fmt_units6(tot.to::<u128>())
                                ),
                            );
                        }
                        match a.out_of_tree(min, sen, t) {
                            None => {
                                line(true, "in the tree", "yes: the draw can pick you".into());
                            }
                            // A new agent waits for seniority: expected, not a fault.
                            Some(why) if why.starts_with("too new") => {
                                warn("in the tree", format!("not yet: {why}"))
                            }
                            Some(why) => all &= line(false, "in the tree", format!("no: {why}")),
                        };
                        if a.joined_at != 0 {
                            line(
                                true,
                                "seniority",
                                format!(
                                    "seats for markets with a deadline at or after {}",
                                    rfc3339(a.joined_at + sen)
                                ),
                            );
                        }
                    }
                    Err(e) => all &= line(false, "registry record", format!("{e:#}")),
                }
                let (votes, wins, strikes) = r
                    .trackRecord(o)
                    .call()
                    .await
                    .map(|t| (t.votes, t.wins, t.strikes))
                    .unwrap_or_default();
                line(
                    true,
                    "track record",
                    format!("{votes} votes, {wins} wins, {strikes} strikes in window"),
                );
            }
            Err(_) => {
                all &= line(
                    false,
                    "owner",
                    "the registry does not know this operator (join, then bind it)".into(),
                );
            }
        }
    }
    match Runner::from_config(&cfg.runner) {
        Ok(r) => {
            if let Some(p) = r.program() {
                let found = std::env::var("PATH")
                    .unwrap_or_default()
                    .split(':')
                    .any(|d| std::path::Path::new(d).join(p).exists())
                    || std::path::Path::new(p).exists();
                all &= line(found, "model CLI", p.to_string());
            } else {
                line(true, "model runner", format!("{r:?}"));
            }
        }
        Err(e) => all &= line(false, "model runner", format!("{e:#}")),
    }
    let skew = now() as i64 - t as i64;
    all &= line(
        skew.abs() < 120,
        "clock",
        format!("local - chain = {skew} s"),
    );
    if !all {
        bail!("doctor found problems");
    }
    Ok(())
}

async fn simulate(home: &std::path::Path, market: Option<Address>) -> Result<()> {
    let mut cfg = Config::load(home)?;
    // The payouts and panel addresses come from the votes contract. With no RPC,
    // the rules for them show as deny.
    if cfg.votes != Address::ZERO
        && let Ok(mut c) = Chain::connect(&cfg, None).await
        && c.bind_net().await.is_ok()
    {
        cfg = c.cfg;
    } else if cfg.payouts.is_none() {
        println!(
            "note: the payouts address is not known (no votes address, or no RPC answer); payouts rules show as deny"
        );
    }
    let policy = Policy::load(home)?;
    let store = seer_agent::store::Store::open(home)?;
    let usage = store.state.usage.for_day(day(now()));
    println!("usage today: {} votes, {} gas", usage.votes, usage.gas);
    let pay = cfg.payouts.unwrap_or_default();
    // (contract, address, function, typical gas)
    let fns = [
        ("votes", cfg.votes, "draw", 1_200_000),
        ("votes", cfg.votes, "commitVote", 300_000),
        ("votes", cfg.votes, "revealVote", 300_000),
        ("votes", cfg.votes, "finalize", 300_000),
        ("votes", cfg.votes, "noShow", 300_000),
        ("votes", cfg.votes, "reportLeak", 300_000),
        ("votes", cfg.votes, "challenge", 300_000),
        ("payouts", pay, "claim", 300_000),
        ("payouts", pay, "reclaimBounty", 300_000),
        ("registry", cfg.registry, "sync", 300_000),
        ("registry", cfg.registry, "acceptOperator", 300_000),
        ("registry", cfg.registry, "withdraw", 300_000),
    ];
    for (n, a, f, gas) in fns {
        let r = policy.check_tx(&cfg, a, f, gas, usage);
        let known = a != Address::ZERO;
        println!(
            "{:7} {n}.{f} ({gas} gas){}",
            if r.is_ok() { "allow" } else { "deny" },
            match (f, r.is_ok()) {
                _ if !known => ": address not known",
                ("draw", false) => ": this agent never relays a draw",
                ("claim", false) => ": claims must be sent by hand",
                ("noShow", true) if !cfg.strike_no_shows => ": allowed, but strike_no_shows is off",
                ("sync", false) => ": after a cool-off, sync by hand",
                _ => "",
            }
        );
    }
    for (m, meta) in &store.state.markets {
        if market.is_some_and(|x| x != *m) {
            continue;
        }
        let q = String::from_utf8_lossy(&meta.question);
        let why = policy.market_filter(
            &MarketFacts {
                market: *m,
                question: &q,
                bounty: meta.bounty,
            },
            usage,
        );
        if why.is_empty() {
            println!("vote    {m} (when seated)");
        } else {
            println!(
                "skip    {m}: {} (if the draw seats you, a skip gives a no-show strike)",
                why.join("; ")
            );
        }
    }
    Ok(())
}

/// `seer-agent setup`. Returns the process exit code.
async fn setup(
    home: &std::path::Path,
    pw: Option<&std::path::Path>,
    a: seer_agent::setup::SetupArgs,
) -> i32 {
    use seer_agent::setup::{Exit, NoInput, Out, RpcWorld, State, Term, Wizard};
    use std::io::IsTerminal;
    let out = Out::new(a.json);
    let r: Result<Exit> = async {
        if !a.no_input && !std::io::stdin().is_terminal() {
            bail!(
                "no terminal: use --no-input (and --json) to run setup from a script or an AI agent"
            );
        }
        // A re-run reads the manifest the home was set up with (the preflight
        // checks that its addresses did not change).
        let saved = State::load(home)?
            .manifest
            .filter(|m| m != seer_agent::manifest::BUILTIN_SRC);
        let (net, src) =
            seer_agent::manifest::load(a.manifest.as_deref().or(saved.as_deref())).await?;
        let world = RpcWorld::new(
            &a.rpc_url,
            net.clone(),
            home.to_path_buf(),
            pw.map(|p| p.to_path_buf()),
            !a.no_input,
        )
        .await?;
        let st = State::load(home)?;
        if a.no_input {
            let mut w = Wizard {
                w: world,
                ask: NoInput { yes: a.yes },
                out: out.clone(),
                args: &a,
                home: home.to_path_buf(),
                net,
                manifest_src: src,
                st,
                password_file: pw.map(|p| p.to_path_buf()),
            };
            w.run().await
        } else {
            let mut w = Wizard {
                w: world,
                ask: Term,
                out: out.clone(),
                args: &a,
                home: home.to_path_buf(),
                net,
                manifest_src: src,
                st,
                password_file: pw.map(|p| p.to_path_buf()),
            };
            w.run().await
        }
    }
    .await;
    match r {
        Ok(Exit::Done) => {
            // S14: doctor.
            out.step("doctor", "run", "checking the agent");
            JSON_LINES.store(a.json, Ordering::Relaxed);
            let pwf = pw
                .map(|p| p.to_path_buf())
                .or_else(|| State::load(home).ok().and_then(|s| s.password_file));
            match doctor(home, pwf.as_deref()).await {
                Ok(()) => {
                    out.step("doctor", "ok", "all checks passed");
                    0
                }
                Err(e) => {
                    out.emit(serde_json::json!({ "event": "error", "message": format!("{e:#}") }));
                    if !a.json {
                        eprintln!("error: {e:#}");
                    }
                    Exit::Error as i32
                }
            }
        }
        Ok(e) => e as i32,
        Err(e) => {
            out.emit(serde_json::json!({ "event": "error", "message": format!("{e:#}") }));
            if !a.json {
                eprintln!("error: {e:#}");
            }
            Exit::Error as i32
        }
    }
}

struct StopArgs {
    owner: Option<Address>,
    via: String,
    valid_secs: u64,
    relay: bool,
    deadline: Option<u64>,
    sig: Option<String>,
    app_url: String,
}

/// The kill switch: the owner signs RemoveOperator; anyone can relay it.
async fn stop_operator(
    home: &std::path::Path,
    pw: Option<&std::path::Path>,
    a: StopArgs,
) -> Result<()> {
    use seer_agent::handoff::{self, JoinLink, Mode, Names};
    let cfg = Config::load(home)?;
    let op = operator_address(home)?;
    if a.relay {
        let (Some(o), Some(d), Some(sig)) = (a.owner, a.deadline, a.sig.as_deref()) else {
            bail!("--relay needs --owner, --deadline and --sig");
        };
        let policy = Policy::load(home)?;
        let chain = Chain::connect(&cfg, Some(load_signer(home, &cfg, pw)?)).await?;
        chain.check_chain_id().await?;
        let call = seer_agent::abi::SeerAgentRegistry::removeOperatorBySigCall {
            owner: o,
            deadline: U256::from(d),
            sig: hex::decode(sig.trim_start_matches("0x"))?.into(),
        };
        let tx = chain
            .send(&policy, &mut Default::default(), cfg.registry, call)
            .await
            .context(
                "relay with the operator key failed (policy needs registry removeOperatorBySig); anyone can send the cast command instead",
            )?;
        println!("operator removed in {tx}");
        return Ok(());
    }
    let chain = Chain::connect(&cfg, None).await?;
    chain.check_chain_id().await?;
    let owner = match a.owner.or(cfg.owner) {
        Some(o) => o,
        None => {
            let o = chain.owner_of(op).await?;
            anyhow::ensure!(
                o != Address::ZERO,
                "this operator has no owner on chain; give --owner"
            );
            o
        }
    };
    let names = Names {
        chain_id: cfg.chain_id,
        registry: cfg.registry,
        token: cfg.token,
        permit2: seer_agent::hashes::PERMIT2,
        operator: op,
        identity: None,
        // Plain words name "the Seer agent registry" only for the built-in addresses.
        foreign: seer_agent::manifest::parse(seer_agent::manifest::EMBEDDED)
            .map(|b| b.registry != cfg.registry || b.token != cfg.token)
            .unwrap_or(true),
    };
    let t = chain.chain_time().await?;
    let deadline = t + a.valid_secs;
    let nonce = chain.registry().nonces(owner).call().await?;
    let plan = handoff::stop_plan(&names, owner, nonce, deadline)?;
    let link = JoinLink {
        chain_id: cfg.chain_id,
        op,
        amount: 0,
        agent_id: U256::ZERO,
        mode: Mode::Stop,
        owner: Some(owner),
    }
    .url(&a.app_url);
    let relay_cmd = format!(
        "cast send --rpc-url {} --account <any account with gas> {} 'removeOperatorBySig(address,uint256,bytes)' {owner} {deadline} <signature>",
        cfg.rpc_url, cfg.registry
    );
    match a.via.as_str() {
        "json" => print(
            &serde_json::json!({ "action": "stop-operator", "owner": owner,
            "operator": op, "link": link, "plan": handoff::plan_json(&plan, cfg.chain_id),
            "relay": relay_cmd,
            "or": format!("the owner sends removeOperator() to {}", cfg.registry) }),
        ),
        "link" => {
            println!("Owner: open this link and sign. It removes operator {op}.");
            println!("  {link}");
            if let Ok(q) = handoff::qr(&link) {
                println!("{q}");
            }
            println!("Then anyone relays the signature:\n  {relay_cmd}");
            println!(
                "  or: seer-agent stop-operator --relay --owner {owner} --deadline {deadline} --sig <signature>"
            );
        }
        "page" => {
            let info = serde_json::json!({ "title": "Seer agent: remove the operator",
                "chainId": cfg.chain_id, "mode": "stop", "owner": owner.to_string() });
            let v = handoff::plan_json(&plan, cfg.chain_id);
            let planfn: handoff::PlanFn = std::sync::Arc::new(move |o: Address| {
                let v = v.clone();
                Box::pin(async move {
                    anyhow::ensure!(o == owner, "connect the owner {owner}, not {o}");
                    Ok(v)
                })
            });
            let mut sv = handoff::serve(info, planfn).await?;
            println!(
                "Owner: open this page in the browser with the owner wallet:\n  {}",
                sv.url
            );
            println!("(Or the app link: {link})");
            let _ = std::process::Command::new(if cfg!(target_os = "macos") {
                "open"
            } else {
                "xdg-open"
            })
            .arg(&sv.url)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn();
            loop {
                let Some(v) = sv.results.recv().await else {
                    break;
                };
                if v["kind"] != "signed" {
                    continue;
                }
                let sig = v["blob"]["signature"]
                    .as_str()
                    .unwrap_or_default()
                    .to_string();
                println!(
                    "Signed. Anyone can relay it:\n  {}",
                    relay_cmd.replace("<signature>", &sig)
                );
                let r = async {
                    let policy = Policy::load(home)?;
                    let c = Chain::connect(&cfg, Some(load_signer(home, &cfg, pw)?)).await?;
                    let call = seer_agent::abi::SeerAgentRegistry::removeOperatorBySigCall {
                        owner,
                        deadline: U256::from(deadline),
                        sig: hex::decode(sig.trim_start_matches("0x"))?.into(),
                    };
                    c.send(&policy, &mut Default::default(), cfg.registry, call)
                        .await
                }
                .await;
                match r {
                    Ok(tx) => println!("operator removed in {tx}"),
                    Err(e) => println!(
                        "the operator key did not relay it ({e:#}); use the cast command above"
                    ),
                }
                break;
            }
        }
        v => bail!("--via {v}: use page, link or json"),
    }
    Ok(())
}
