//! policy.toml: what the hot key may sign, and which markets the agent votes on.

use crate::config::Config;
use crate::util::{fmt_units6, parse_units6};
use alloy::primitives::Address;
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Policy {
    pub tx: TxPolicy,
    pub votes: VotePolicy,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TxPolicy {
    pub allow: Vec<Allow>,
    pub max_gas_per_tx: u64,
    pub max_gas_per_day: u64,
    /// Gas of the day kept for the agent's own votes (commitVote, revealVote).
    /// Relays for others (draw, noShow) may not use it, so a missed reveal never
    /// comes from relays.
    #[serde(default = "default_vote_reserve")]
    pub vote_reserve_gas: u64,
    #[serde(default = "zero")]
    pub max_x402_spend_per_day: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Allow {
    /// "votes", "registry", "payouts", "panel" or an address.
    pub contract: String,
    pub functions: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VotePolicy {
    pub max_votes_per_day: u32,
    #[serde(default = "zero")]
    pub min_bounty: String,
    #[serde(default)]
    pub topics: Vec<String>,
    #[serde(default)]
    pub skip_topics: Vec<String>,
    #[serde(default)]
    pub markets: Vec<Address>,
}

fn default_vote_reserve() -> u64 {
    5_000_000
}

/// Calls the agent sends for other markets or owners. They may not use the gas
/// kept for votes.
pub const RELAYS: [&str; 2] = ["draw", "noShow"];

fn zero() -> String {
    "0".into()
}

/// Spend so far today (kept in the agent state).
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct Usage {
    pub day: u64,
    pub votes: u32,
    pub gas: u64,
}

impl Usage {
    /// The usage for `day`, reset when the day changed.
    pub fn for_day(self, day: u64) -> Usage {
        if self.day == day {
            self
        } else {
            Usage {
                day,
                votes: 0,
                gas: 0,
            }
        }
    }
}

/// What the agent knows about a market when it decides to vote.
#[derive(Debug, Clone)]
pub struct MarketFacts<'a> {
    pub market: Address,
    pub question: &'a str,
    pub bounty: u128,
}

impl Policy {
    pub const EXAMPLE: &'static str = include_str!("../policy.example.toml");

    pub fn load(home: &Path) -> Result<Self> {
        let p = home.join("policy.toml");
        let s = std::fs::read_to_string(&p)
            .with_context(|| format!("read {} (copy policy.example.toml)", p.display()))?;
        let pol: Policy = toml::from_str(&s).with_context(|| format!("parse {}", p.display()))?;
        pol.check()?;
        Ok(pol)
    }

    pub fn parse(s: &str) -> Result<Self> {
        let p: Policy = toml::from_str(s)?;
        p.check()?;
        Ok(p)
    }

    fn check(&self) -> Result<()> {
        parse_units6(&self.votes.min_bounty).context("votes.min_bounty")?;
        let x = parse_units6(&self.tx.max_x402_spend_per_day).context("max_x402_spend_per_day")?;
        if x != 0 {
            bail!("tx.max_x402_spend_per_day must be 0: this agent has no x402 client");
        }
        Ok(())
    }

    fn contract_addr(name: &str, cfg: &Config) -> Option<Address> {
        match name {
            "votes" => Some(cfg.votes),
            "registry" => Some(cfg.registry),
            "payouts" => cfg.payouts,
            "panel" => cfg.panel,
            other => other.parse().ok(),
        }
    }

    /// Checks one transaction before it is signed.
    pub fn check_tx(
        &self,
        cfg: &Config,
        to: Address,
        function: &str,
        gas: u64,
        usage: Usage,
    ) -> Result<()> {
        let allowed = self.tx.allow.iter().any(|a| {
            Self::contract_addr(&a.contract, cfg) == Some(to)
                && to != Address::ZERO
                && a.functions.iter().any(|f| f == function)
        });
        if !allowed {
            bail!("policy: {function} on {to} is not in tx.allow");
        }
        if gas > self.tx.max_gas_per_tx {
            bail!(
                "policy: gas {gas} is above max_gas_per_tx {}",
                self.tx.max_gas_per_tx
            );
        }
        if usage.gas.saturating_add(gas) > self.tx.max_gas_per_day {
            bail!(
                "policy: gas today {} + {gas} is above max_gas_per_day {}",
                usage.gas,
                self.tx.max_gas_per_day
            );
        }
        let relay_cap = self
            .tx
            .max_gas_per_day
            .saturating_sub(self.tx.vote_reserve_gas);
        if RELAYS.contains(&function) && usage.gas.saturating_add(gas) > relay_cap {
            bail!(
                "policy: gas today {} + {gas} for {function} is above {relay_cap} \
                 (max_gas_per_day less vote_reserve_gas, kept for commits and reveals)",
                usage.gas
            );
        }
        Ok(())
    }

    /// Checks if the agent may vote on a market. Returns the reasons to skip.
    pub fn market_filter(&self, f: &MarketFacts, usage: Usage) -> Vec<String> {
        let mut why = Vec::new();
        if usage.votes >= self.votes.max_votes_per_day {
            why.push(format!(
                "max_votes_per_day {} reached",
                self.votes.max_votes_per_day
            ));
        }
        let min = parse_units6(&self.votes.min_bounty).unwrap_or(0);
        if f.bounty < min {
            why.push(format!(
                "bounty {} is below min_bounty {}",
                fmt_units6(f.bounty),
                fmt_units6(min)
            ));
        }
        if !self.votes.markets.is_empty() && !self.votes.markets.contains(&f.market) {
            why.push("market is not in votes.markets".into());
        }
        let q = f.question.to_lowercase();
        if !self.votes.topics.is_empty()
            && !self
                .votes
                .topics
                .iter()
                .any(|t| q.contains(&t.to_lowercase()))
        {
            why.push("no topic in votes.topics matches".into());
        }
        if let Some(t) = self
            .votes
            .skip_topics
            .iter()
            .find(|t| q.contains(&t.to_lowercase()))
        {
            why.push(format!("skip topic {t:?} matches"));
        }
        why
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg() -> Config {
        let mut c = Config::starter();
        c.votes = Address::repeat_byte(1);
        c.registry = Address::repeat_byte(2);
        c.payouts = Some(Address::repeat_byte(3));
        c
    }

    #[test]
    fn example_parses() {
        Policy::parse(Policy::EXAMPLE).unwrap();
    }

    #[test]
    fn x402_must_be_zero() {
        let s = Policy::EXAMPLE.replace(
            "max_x402_spend_per_day = \"0\"",
            "max_x402_spend_per_day = \"1\"",
        );
        assert!(Policy::parse(&s).is_err());
    }

    #[test]
    fn tx_rules() {
        let p = Policy::parse(Policy::EXAMPLE).unwrap();
        let c = cfg();
        let u = Usage::default();
        assert!(p.check_tx(&c, c.votes, "commitVote", 200_000, u).is_ok());
        assert!(p.check_tx(&c, c.votes, "reportLeak", 200_000, u).is_err());
        assert!(
            p.check_tx(&c, c.registry, "commitVote", 200_000, u)
                .is_err()
        );
        assert!(
            p.check_tx(&c, Address::repeat_byte(9), "commitVote", 1, u)
                .is_err()
        );
        assert!(p.check_tx(&c, c.votes, "draw", 2_000_000, u).is_ok());
        assert!(p.check_tx(&c, c.votes, "noShow", 200_000, u).is_err());
        assert!(p.check_tx(&c, c.votes, "claim", 200_000, u).is_err());
        let pay = c.payouts.unwrap();
        assert!(p.check_tx(&c, pay, "claim", 200_000, u).is_ok());
        assert!(p.check_tx(&c, pay, "reclaimBounty", 200_000, u).is_err());
        assert!(p.check_tx(&c, c.registry, "sync", 200_000, u).is_ok());
        // No payouts address known yet: a "payouts" rule allows nothing.
        let mut c0 = c.clone();
        c0.payouts = None;
        assert!(p.check_tx(&c0, Address::ZERO, "claim", 200_000, u).is_err());
        assert!(p.check_tx(&c, c.votes, "commitVote", 6_000_000, u).is_err());
        // A re-vote draw (15 seats) with a few hundred agents fits one tx.
        assert!(p.check_tx(&c, c.votes, "draw", 3_800_000, u).is_ok());
        let full = Usage {
            day: 0,
            votes: 0,
            gas: 29_900_000,
        };
        assert!(
            p.check_tx(&c, c.votes, "commitVote", 200_000, full)
                .is_err()
        );
    }

    /// Relays (draw, noShow) cannot use the gas kept for the agent's own votes.
    #[test]
    fn relays_leave_the_vote_reserve() {
        let s = Policy::EXAMPLE.replace(
            "{ contract = \"votes\", functions = [\"commitVote\", \"revealVote\", \"finalize\", \"draw\"] }",
            "{ contract = \"votes\", functions = [\"commitVote\", \"revealVote\", \"finalize\", \"draw\", \"noShow\"] }",
        );
        let p = Policy::parse(&s).unwrap();
        assert_eq!(p.tx.vote_reserve_gas, 5_000_000);
        let c = cfg();
        let used = Usage {
            day: 0,
            votes: 0,
            gas: 24_500_000,
        };
        // 24.5M + 1M is above 30M - 5M: no draw or noShow.
        assert!(p.check_tx(&c, c.votes, "draw", 1_000_000, used).is_err());
        assert!(p.check_tx(&c, c.votes, "noShow", 1_000_000, used).is_err());
        // The reveal still fits.
        assert!(p.check_tx(&c, c.votes, "revealVote", 300_000, used).is_ok());
        assert!(p.check_tx(&c, c.votes, "commitVote", 300_000, used).is_ok());
        let low = Usage {
            gas: 1_000_000,
            ..used
        };
        assert!(p.check_tx(&c, c.votes, "draw", 1_000_000, low).is_ok());
    }
}
