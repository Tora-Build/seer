//! Outbox crash safety: the vote is on disk before the commit, a second vote for
//! the same round is refused, and a restart finds the right next step from the
//! chain without making a new salt.

use alloy::primitives::{Address, B256};
use seer_agent::outbox::{ChainVote, Entry, Next, Outbox, Stage, mask_key, next};

fn entry(round: u8) -> Entry {
    Entry {
        market: Address::repeat_byte(3),
        round,
        owner: Address::repeat_byte(1),
        outcome: 1,
        salt: B256::repeat_byte(5),
        evidence_hash: B256::repeat_byte(6),
        commit_hash: B256::repeat_byte(7),
        evidence_file: "e.json".into(),
        stage: Stage::Prepared,
        commit_tx: None,
        reveal_tx: None,
        note: None,
        created_at: 1,
        masked: false,
    }
}

fn none() -> ChainVote {
    ChainVote {
        commit_hash: B256::ZERO,
        round: 0,
        committed: false,
        revealed: false,
    }
}
fn ours(round: u8, revealed: bool) -> ChainVote {
    ChainVote {
        commit_hash: B256::repeat_byte(7),
        round,
        committed: true,
        revealed,
    }
}

#[test]
fn prepare_is_durable_and_unique() {
    let d = tempfile::tempdir().unwrap();
    let ob = Outbox::open(d.path()).unwrap();
    let e = entry(0);
    ob.prepare(&e).unwrap();
    // A crash here: the process dies. A new process opens the same folder.
    drop(ob);
    let ob = Outbox::open(d.path()).unwrap();
    assert_eq!(ob.get(e.market, 0).unwrap().unwrap(), e);
    // A second vote (new salt) for the same round is refused.
    let mut e2 = entry(0);
    e2.salt = B256::repeat_byte(9);
    assert!(ob.prepare(&e2).is_err());
    assert_eq!(ob.get(e.market, 0).unwrap().unwrap().salt, e.salt);
    // A later round is a new entry.
    ob.prepare(&entry(1)).unwrap();
    assert_eq!(ob.of_market(e.market).unwrap().len(), 2);
}

#[test]
fn update_keeps_vote_fields() {
    let d = tempfile::tempdir().unwrap();
    let ob = Outbox::open(d.path()).unwrap();
    let mut e = entry(0);
    ob.prepare(&e).unwrap();
    e.stage = Stage::Committed;
    ob.update(&e).unwrap();
    let mut bad = e.clone();
    bad.salt = B256::ZERO;
    assert!(ob.update(&bad).is_err());
    let mut bad = e.clone();
    bad.outcome = 2;
    assert!(ob.update(&bad).is_err());
    assert_eq!(
        ob.get(e.market, 0).unwrap().unwrap().stage,
        Stage::Committed
    );
}

#[test]
fn torn_temp_file_is_ignored() {
    let d = tempfile::tempdir().unwrap();
    let ob = Outbox::open(d.path()).unwrap();
    let e = entry(0);
    ob.prepare(&e).unwrap();
    // A crash in the middle of a later write leaves a partial temp file.
    let tmp = d.path().join(format!(".{:#x}-r0.json.tmp", e.market));
    std::fs::write(&tmp, b"{\"market\": \"0x").unwrap();
    let all = ob.all().unwrap();
    assert_eq!(all, vec![e]);
}

#[test]
fn restart_decisions() {
    let e = entry(0);
    // Crash before the commit was sent: send the SAME hash again.
    assert_eq!(next(&e, &none(), true, false), Next::SendCommit);
    // Crash after the commit landed but before the outbox update.
    assert_eq!(next(&e, &ours(0, false), true, false), Next::MarkCommitted);
    assert_eq!(next(&e, &ours(0, false), false, true), Next::MarkCommitted);
    // The commit phase ended and the commit never landed.
    assert_eq!(next(&e, &none(), false, true), Next::Abandon);
    // The chain holds another hash for us (another machine): never reveal ours.
    let other = ChainVote {
        commit_hash: B256::repeat_byte(8),
        round: 0,
        committed: true,
        revealed: false,
    };
    assert_eq!(next(&e, &other, true, false), Next::Abandon);

    let mut c = entry(0);
    c.stage = Stage::Committed;
    assert_eq!(next(&c, &ours(0, false), true, false), Next::Wait);
    assert_eq!(next(&c, &ours(0, false), false, true), Next::SendReveal);
    // Crash after the reveal landed but before the outbox update.
    assert_eq!(next(&c, &ours(0, true), false, true), Next::MarkRevealed);
    // RPC lag right after our commit.
    assert_eq!(next(&c, &none(), true, false), Next::Wait);
    // Reveal phase over without a reveal.
    assert_eq!(next(&c, &ours(0, false), false, false), Next::Abandon);
    // The chain moved to a later round.
    assert_eq!(next(&c, &ours(1, false), false, true), Next::Abandon);

    let mut r = entry(0);
    r.stage = Stage::Revealed;
    assert_eq!(next(&r, &ours(0, true), false, false), Next::Done);
}

/// With a mask key, the file on disk never holds the clear salt. The same key
/// reads it back; no key (or another key) cannot reveal with it.
#[test]
fn salt_is_masked_on_disk() {
    let d = tempfile::tempdir().unwrap();
    let key = mask_key(B256::repeat_byte(0x11));
    let ob = Outbox::open_masked(d.path(), key).unwrap();
    let mut e = entry(0);
    ob.prepare(&e).unwrap();
    e.stage = Stage::Committed;
    ob.update(&e).unwrap();
    let raw = std::fs::read_to_string(d.path().join(format!("{:#x}-r0.json", e.market))).unwrap();
    assert!(
        !raw.contains(&alloy::hex::encode(e.salt)),
        "clear salt on disk"
    );
    assert!(raw.contains("\"masked\": true"));
    assert_eq!(ob.get(e.market, 0).unwrap().unwrap(), e);
    // The secrets list (for the URL check) has the clear salt.
    assert!(ob.secrets().unwrap().contains(&alloy::hex::encode(e.salt)));
    // Without the key the entry does not load.
    assert!(Outbox::open(d.path()).unwrap().get(e.market, 0).is_err());
    // Another key gives another salt, never the real one.
    let other = Outbox::open_masked(d.path(), mask_key(B256::repeat_byte(0x22))).unwrap();
    assert_ne!(other.get(e.market, 0).unwrap().unwrap().salt, e.salt);
    // Old entries with a clear salt still load.
    let d2 = tempfile::tempdir().unwrap();
    Outbox::open(d2.path()).unwrap().prepare(&entry(0)).unwrap();
    let ob2 = Outbox::open_masked(d2.path(), key).unwrap();
    assert_eq!(ob2.get(e.market, 0).unwrap().unwrap().salt, entry(0).salt);
}
