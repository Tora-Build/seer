//! Policy filtering of markets and transactions.

use alloy::primitives::Address;
use seer_agent::config::Config;
use seer_agent::policy::{MarketFacts, Policy, Usage};

fn policy(extra: &str) -> Policy {
    let base = Policy::EXAMPLE.split("[votes]").next().unwrap().to_string();
    Policy::parse(&format!("{base}[votes]\n{extra}")).unwrap()
}

fn facts(q: &str, bounty: u128) -> MarketFacts<'_> {
    MarketFacts {
        market: Address::repeat_byte(3),
        question: q,
        bounty,
    }
}

#[test]
fn votes_per_day() {
    let p = policy("max_votes_per_day = 2\n");
    let f = facts("Will X happen?", 0);
    assert!(
        p.market_filter(
            &f,
            Usage {
                day: 5,
                votes: 1,
                gas: 0
            }
        )
        .is_empty()
    );
    assert!(
        !p.market_filter(
            &f,
            Usage {
                day: 5,
                votes: 2,
                gas: 0
            }
        )
        .is_empty()
    );
    // A new day resets the count.
    let u = Usage {
        day: 5,
        votes: 2,
        gas: 100,
    }
    .for_day(6);
    assert_eq!(
        u,
        Usage {
            day: 6,
            votes: 0,
            gas: 0
        }
    );
    assert!(p.market_filter(&f, u).is_empty());
}

#[test]
fn min_bounty() {
    let p = policy("max_votes_per_day = 9\nmin_bounty = \"5\"\n");
    assert!(
        !p.market_filter(&facts("q", 4_999_999), Usage::default())
            .is_empty()
    );
    assert!(
        p.market_filter(&facts("q", 5_000_000), Usage::default())
            .is_empty()
    );
}

#[test]
fn topics() {
    let p = policy(
        "max_votes_per_day = 9\ntopics = [\"bitcoin\", \"ETH\"]\nskip_topics = [\"election\"]\n",
    );
    let u = Usage::default();
    assert!(
        p.market_filter(&facts("Will Bitcoin close above 100k?", 0), u)
            .is_empty()
    );
    assert!(
        p.market_filter(&facts("Will eth gas be low?", 0), u)
            .is_empty()
    );
    assert!(!p.market_filter(&facts("Will it rain?", 0), u).is_empty());
    assert!(
        !p.market_filter(&facts("Bitcoin election ad?", 0), u)
            .is_empty()
    );
}

#[test]
fn market_allowlist() {
    let p = policy(&format!(
        "max_votes_per_day = 9\nmarkets = [\"{}\"]\n",
        Address::repeat_byte(4)
    ));
    assert!(!p.market_filter(&facts("q", 0), Usage::default()).is_empty());
}

#[test]
fn hot_key_cannot_call_money_functions() {
    let p = Policy::parse(Policy::EXAMPLE).unwrap();
    let mut c = Config::starter();
    c.votes = Address::repeat_byte(1);
    c.registry = Address::repeat_byte(2);
    let u = Usage::default();
    for f in [
        "withdraw",
        "withdrawFree",
        "requestExit",
        "setOperator",
        "removeOperator",
        "setAgentId",
    ] {
        assert!(p.check_tx(&c, c.registry, f, 100_000, u).is_err(), "{f}");
    }
    for f in ["reportLeak", "challenge", "openNet", "reclaimBounty"] {
        assert!(p.check_tx(&c, c.votes, f, 100_000, u).is_err(), "{f}");
    }
    // Unknown fields are refused, so a typo cannot open a hole.
    assert!(Policy::parse(&Policy::EXAMPLE.replace("max_gas_per_tx", "max_gas_per_txx")).is_err());
}
