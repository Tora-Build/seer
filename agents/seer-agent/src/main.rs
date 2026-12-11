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
    /// Claim payouts and release locks.
    Claim {
        #[arg(long)]
        market: Option<Address>,
    },
    /// Check RPC, chain id, key, stake, lock room, model CLI and clock.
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
    println!("{:5} {what}: {detail}", if ok { "OK" } else { "FAIL" });
    ok
}

async fn doctor(home: &std::path::Path, pw: Option<&std::path::Path>) -> Result<()> {
    let cfg = Config::load(home)?;
    let mut all = true;
    all &= line(Policy::load(home).is_ok(), "policy.toml", "parsed".into());
    for (n, a) in [
        ("registry", cfg.registry),
        ("votes", cfg.votes),
        ("adjudicator", cfg.adjudicator),
        ("token", cfg.token),
    ] {
        all &= line(a != Address::ZERO, n, format!("{a}"));
    }
    let chain = Chain::connect(&cfg, None).await?;
    match chain.check_chain_id().await {
        Ok(id) => line(true, "rpc", format!("{} chain {id}", cfg.rpc_url)),
        Err(e) => {
            line(false, "rpc", format!("{e:#}"));
            bail!("doctor: RPC check failed");
        }
    };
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
                let free = r
                    .freeStake(o)
                    .call()
                    .await
                    .map(|v| v.to::<u128>())
                    .unwrap_or(0);
                let lock = r.LOCK().call().await.map(|v| v.to::<u128>()).unwrap_or(0);
                let room = free.checked_div(lock).unwrap_or(0);
                all &= line(
                    room > 0,
                    "lock room",
                    format!(
                        "{} free, {} votes",
                        seer_agent::util::fmt_units6(free),
                        room
                    ),
                );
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
                let t = chain.chain_time().await.unwrap_or(0);
                let el = r.eligible(o, t + 86_400).call().await.unwrap_or(false);
                all &= line(
                    el,
                    "eligible",
                    "for a market with a deadline in 1 day".into(),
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
    let t = chain.chain_time().await.unwrap_or(0);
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
    let cfg = Config::load(home)?;
    let policy = Policy::load(home)?;
    let store = seer_agent::store::Store::open(home)?;
    let usage = store.state.usage.for_day(day(now()));
    println!("usage today: {} votes, {} gas", usage.votes, usage.gas);
    let fns = [
        ("votes", cfg.votes, "commitVote"),
        ("votes", cfg.votes, "revealVote"),
        ("votes", cfg.votes, "finalize"),
        ("votes", cfg.votes, "claim"),
        ("votes", cfg.votes, "reportLeak"),
        ("votes", cfg.votes, "challenge"),
        ("registry", cfg.registry, "acceptOperator"),
        ("registry", cfg.registry, "withdraw"),
    ];
    for (n, a, f) in fns {
        let r = policy.check_tx(&cfg, a, f, 300_000, usage);
        println!("{:7} {n}.{f}", if r.is_ok() { "allow" } else { "deny" });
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
            println!("vote    {m}");
        } else {
            println!("skip    {m}: {}", why.join("; "));
        }
    }
    Ok(())
}
