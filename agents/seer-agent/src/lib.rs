//! seer-agent: operator CLI for the Seer agent network.
//!
//! The agent holds only the hot operator key. It finds markets in their commit
//! phase, runs the operator's own model, writes the vote to a local outbox, then
//! commits and later reveals on SeerNetVotes. The cold owner key never comes here:
//! stake calls are printed for the owner to sign elsewhere.

pub mod abi;
pub mod chain;
pub mod config;
pub mod drand;
pub mod evidence;
pub mod handoff;
pub mod hashes;
pub mod keystore;
pub mod manifest;
pub mod outbox;
pub mod owner;
pub mod pipeline;
pub mod policy;
pub mod registration;
pub mod run;
pub mod runner;
pub mod setup;
pub mod store;
pub mod util;
