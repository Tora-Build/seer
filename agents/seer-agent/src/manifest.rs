//! The deployments manifest (docs/deployments.json). The setup wizard takes the
//! network addresses only from it: from a file or an https URL given by flag, or
//! from the copy built into the binary. The addresses are never literals in code.

use alloy::primitives::Address;
use anyhow::{Context, Result, bail};
use serde_json::Value;

/// The manifest of the repo at build time.
pub const EMBEDDED: &str = include_str!("../../../docs/deployments.json");

/// Where the built-in manifest comes from (the `src` that `load(None)` gives).
pub const BUILTIN_SRC: &str = "built-in copy of docs/deployments.json";

/// The agent network part of the manifest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Net {
    pub chain_id: u64,
    /// Block of the network deploy (config `from_block`).
    pub deploy_block: u64,
    pub token: Address,
    pub registry: Address,
    pub votes: Address,
    pub adjudicator: Address,
    /// Optional in the manifest. When set, it must equal votes.panel().
    pub panel: Option<Address>,
    /// Optional in the manifest. When set, it must equal votes.payouts().
    pub payouts: Option<Address>,
    pub permit2: Address,
    /// ERC-8004 identity registry, if the manifest names one.
    pub identity: Option<Address>,
    pub explorer: Option<String>,
}

impl Net {
    /// The contract addresses, with a name each.
    fn named(&self) -> Vec<(&'static str, Option<Address>)> {
        vec![
            ("token", Some(self.token)),
            ("SeerAgentRegistry", Some(self.registry)),
            ("SeerNetVotes", Some(self.votes)),
            ("SeerNetAdjudicator", Some(self.adjudicator)),
            ("SeerNetPanel", self.panel),
            ("SeerNetPayouts", self.payouts),
            ("permit2", Some(self.permit2)),
            ("erc8004.identity", self.identity),
        ]
    }

    /// A hash of the chain id and the contract addresses. The setup state keeps
    /// it, so a re-run cannot switch to other addresses.
    pub fn addr_hash(&self) -> alloy::primitives::B256 {
        let mut b = self.chain_id.to_be_bytes().to_vec();
        for (_, a) in self.named() {
            b.extend_from_slice(a.unwrap_or_default().as_slice());
        }
        alloy::primitives::keccak256(b)
    }

    /// The names of the addresses that are not the same as in the built-in
    /// manifest. Empty: this is the built-in network. An address the built-in
    /// manifest does not name (an optional one) counts only if this one names it.
    pub fn builtin_diff(&self) -> Vec<&'static str> {
        let b = parse(EMBEDDED).expect("built-in manifest");
        if b.chain_id != self.chain_id {
            return vec!["chainId"];
        }
        self.named()
            .into_iter()
            .zip(b.named())
            .filter(|((_, a), (_, x))| match (a, x) {
                (Some(a), Some(x)) => a != x,
                (Some(_), None) => true,
                (None, _) => false,
            })
            .map(|((n, _), _)| n)
            .collect()
    }
}

fn addr(v: &Value, path: &str) -> Result<Address> {
    let s = v
        .pointer(path)
        .and_then(Value::as_str)
        .with_context(|| format!("manifest: {path} is missing"))?;
    let a: Address = s
        .parse()
        .with_context(|| format!("manifest: {path} is not an address"))?;
    if a == Address::ZERO {
        bail!("manifest: {path} is the zero address (not deployed)");
    }
    Ok(a)
}

fn opt_addr(v: &Value, path: &str) -> Result<Option<Address>> {
    match v.pointer(path) {
        None | Some(Value::Null) => Ok(None),
        Some(_) => addr(v, path).map(Some),
    }
}

/// Parses the manifest text.
pub fn parse(text: &str) -> Result<Net> {
    let v: Value = serde_json::from_str(text).context("manifest is not JSON")?;
    let chain_id = v["chainId"]
        .as_u64()
        .context("manifest: chainId is missing")?;
    let deploy_block = v
        .pointer("/agentNetwork/deployBlock")
        .and_then(Value::as_u64)
        .context("manifest: agentNetwork.deployBlock is missing")?;
    if deploy_block == 0 {
        bail!("manifest: agentNetwork.deployBlock is 0");
    }
    Ok(Net {
        chain_id,
        deploy_block,
        token: addr(&v, "/agentNetwork/token")?,
        registry: addr(&v, "/agentNetwork/SeerAgentRegistry")?,
        votes: addr(&v, "/agentNetwork/SeerNetVotes")?,
        adjudicator: addr(&v, "/adjudicators/SeerNetAdjudicator/address")?,
        panel: opt_addr(&v, "/agentNetwork/SeerNetPanel")?,
        payouts: opt_addr(&v, "/agentNetwork/SeerNetPayouts")?,
        permit2: addr(&v, "/agentNetwork/permit2")?,
        identity: opt_addr(&v, "/agentNetwork/erc8004/identity")?,
        explorer: v["explorer"].as_str().map(String::from),
    })
}

/// Reads the manifest: a file path, an https URL, or (None) the built-in copy.
/// Returns the network and where it came from.
pub async fn load(src: Option<&str>) -> Result<(Net, String)> {
    let Some(src) = src else {
        return Ok((parse(EMBEDDED)?, BUILTIN_SRC.into()));
    };
    let text = if src.starts_with("http://") || src.starts_with("https://") {
        let u: url::Url = src.parse().context("manifest URL")?;
        if u.scheme() != "https" {
            bail!("manifest URL must use https");
        }
        let c = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(20))
            .build()?;
        let r = c.get(u).send().await.context("fetch manifest")?;
        if !r.status().is_success() {
            bail!("fetch manifest: HTTP {}", r.status());
        }
        r.text().await?
    } else {
        std::fs::read_to_string(src).with_context(|| format!("read manifest {src}"))?
    };
    Ok((parse(&text)?, src.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_parses() {
        let n = parse(EMBEDDED).unwrap();
        assert_eq!(n.chain_id, 46630);
        assert!(n.deploy_block > 0);
        assert_ne!(n.registry, Address::ZERO);
    }

    #[test]
    fn builtin_diff_names_each_changed_address() {
        let n = parse(EMBEDDED).unwrap();
        assert!(n.builtin_diff().is_empty());
        let mut f = n.clone();
        f.registry = Address::repeat_byte(0xee);
        f.token = Address::repeat_byte(0xef);
        assert_eq!(f.builtin_diff(), vec!["token", "SeerAgentRegistry"]);
        assert_ne!(f.addr_hash(), n.addr_hash());
        let mut c = n.clone();
        c.chain_id = 1;
        assert_eq!(c.builtin_diff(), vec!["chainId"]);
        // Only the deploy block differs: the same network.
        let mut d = n.clone();
        d.deploy_block += 1;
        assert!(d.builtin_diff().is_empty());
        assert_eq!(d.addr_hash(), n.addr_hash());
    }

    #[test]
    fn zero_and_missing_refused() {
        let mut v: Value = serde_json::from_str(EMBEDDED).unwrap();
        v["agentNetwork"]["SeerNetPanel"] = Value::String(format!("{}", Address::ZERO));
        assert!(format!("{:#}", parse(&v.to_string()).unwrap_err()).contains("zero address"));
        let mut v: Value = serde_json::from_str(EMBEDDED).unwrap();
        v["agentNetwork"]
            .as_object_mut()
            .unwrap()
            .remove("SeerNetVotes");
        assert!(parse(&v.to_string()).is_err());
        let mut v: Value = serde_json::from_str(EMBEDDED).unwrap();
        let p = Address::repeat_byte(7);
        v["agentNetwork"]["SeerNetPanel"] = Value::String(p.to_string());
        assert_eq!(parse(&v.to_string()).unwrap().panel, Some(p));
    }
}
