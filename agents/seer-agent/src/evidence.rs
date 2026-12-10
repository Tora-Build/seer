//! The evidence file of one vote, its canonical JSON and its hash.

use alloy::primitives::{Address, B256, keccak256};
use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::sync::OnceLock;

/// The published JSON Schema (schema/evidence.schema.json).
pub const SCHEMA: &str = include_str!("../schema/evidence.schema.json");
pub const SCHEMA_ID: &str = "https://seer.zone/schema/seer-evidence-v1.json";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Evidence {
    #[serde(rename = "$schema")]
    pub schema: String,
    pub version: u32,
    pub chain_id: u64,
    pub votes: Address,
    pub market: Address,
    pub round: u8,
    pub question_hash: B256,
    pub outcome: String,
    pub summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confidence_bps: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub predicted_share_bps: Option<u16>,
    pub citations: Vec<Citation>,
    pub inference: Inference,
    pub pipeline: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Citation {
    pub url: String,
    pub content_hash: B256,
    pub content_hash_algo: String,
    pub content_normalization: String,
    pub retrieved_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub published_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archive_url: Option<String>,
    pub quote: String,
    pub source_domain: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attestation: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Inference {
    pub model: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_version: Option<String>,
    pub model_family: String,
    pub provider: String,
    pub prompt_hash: B256,
    pub output_hash: B256,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run_log_uri: Option<String>,
}

/// Canonical JSON: object keys sorted, no spaces, UTF-8, integers only (RFC 8785
/// for the values the schema allows).
pub fn canonical(v: &Value) -> Result<String> {
    let mut out = String::new();
    write_canonical(v, &mut out)?;
    Ok(out)
}

fn write_canonical(v: &Value, out: &mut String) -> Result<()> {
    match v {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => {
            if !(n.is_i64() || n.is_u64()) {
                bail!("canonical JSON allows integers only, not {n}");
            }
            out.push_str(&n.to_string());
        }
        Value::String(s) => out.push_str(&serde_json::to_string(s)?),
        Value::Array(a) => {
            out.push('[');
            for (i, x) in a.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_canonical(x, out)?;
            }
            out.push(']');
        }
        Value::Object(m) => {
            // RFC 8785 sorts by UTF-16 code units.
            let mut keys: Vec<&String> = m.keys().collect();
            keys.sort_by(|a, b| a.encode_utf16().cmp(b.encode_utf16()));
            out.push('{');
            for (i, k) in keys.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&serde_json::to_string(k)?);
                out.push(':');
                write_canonical(&m[*k], out)?;
            }
            out.push('}');
        }
    }
    Ok(())
}

/// keccak256 of the canonical JSON.
pub fn hash_value(v: &Value) -> Result<B256> {
    Ok(keccak256(canonical(v)?.as_bytes()))
}

fn validator() -> &'static jsonschema::Validator {
    static V: OnceLock<jsonschema::Validator> = OnceLock::new();
    V.get_or_init(|| {
        let schema: Value = serde_json::from_str(SCHEMA).expect("schema is JSON");
        jsonschema::validator_for(&schema).expect("schema compiles")
    })
}

/// Checks a JSON value against the published schema.
pub fn validate_value(v: &Value) -> Result<()> {
    let errs: Vec<String> = validator().iter_errors(v).map(|e| e.to_string()).collect();
    if !errs.is_empty() {
        bail!("evidence does not match the schema: {}", errs.join("; "));
    }
    Ok(())
}

impl Evidence {
    pub fn to_value(&self) -> Result<Value> {
        Ok(serde_json::to_value(self)?)
    }

    /// Validates, then returns (canonical JSON, evidenceHash).
    pub fn seal(&self) -> Result<(String, B256)> {
        let v = self.to_value()?;
        validate_value(&v)?;
        let c = canonical(&v)?;
        let h = keccak256(c.as_bytes());
        Ok((c, h))
    }
}

/// Reads a stored evidence file, validates it and checks its hash.
pub fn load_checked(bytes: &[u8], expect: B256) -> Result<(Value, String)> {
    let v: Value = serde_json::from_slice(bytes)?;
    validate_value(&v)?;
    let c = canonical(&v)?;
    let h = keccak256(c.as_bytes());
    if h != expect {
        bail!("evidence hash {h} is not the committed {expect}");
    }
    Ok((v, c))
}

#[cfg(test)]
mod tests {
    use super::*;

    pub fn sample() -> Evidence {
        Evidence {
            schema: SCHEMA_ID.into(),
            version: 1,
            chain_id: 46630,
            votes: Address::repeat_byte(0x22),
            market: Address::repeat_byte(0x33),
            round: 0,
            question_hash: keccak256("q"),
            outcome: "YES".into(),
            summary: "It happened.".into(),
            confidence_bps: Some(9000),
            predicted_share_bps: None,
            citations: vec![Citation {
                url: "https://example.org/a".into(),
                content_hash: keccak256("page"),
                content_hash_algo: "sha256".into(),
                content_normalization: "raw-bytes".into(),
                retrieved_at: "2026-12-10T10:00:00Z".into(),
                published_at: None,
                archive_url: None,
                quote: "X happened".into(),
                source_domain: "example.org".into(),
                attestation: None,
            }],
            inference: Inference {
                model: "mock".into(),
                model_version: None,
                model_family: "mock".into(),
                provider: "local".into(),
                prompt_hash: keccak256("p"),
                output_hash: keccak256("o"),
                run_log_uri: None,
            },
            pipeline: "route-solve-oversee-v1".into(),
            created_at: "2026-12-10T10:00:00Z".into(),
        }
    }

    #[test]
    fn seal_and_check() {
        let e = sample();
        let (c, h) = e.seal().unwrap();
        let (_, c2) = load_checked(c.as_bytes(), h).unwrap();
        assert_eq!(c, c2);
        // Pretty JSON with other key order has the same hash.
        let pretty = serde_json::to_vec_pretty(&e).unwrap();
        assert!(load_checked(&pretty, h).is_ok());
        assert!(load_checked(&pretty, B256::ZERO).is_err());
    }

    #[test]
    fn schema_rejects_bad_files() {
        let mut v = sample().to_value().unwrap();
        v["outcome"] = "MAYBE".into();
        assert!(validate_value(&v).is_err());
        let mut v = sample().to_value().unwrap();
        v["extra"] = 1.into();
        assert!(validate_value(&v).is_err());
        let mut v = sample().to_value().unwrap();
        v["citations"][0]["url"] = "file:///etc/passwd".into();
        assert!(validate_value(&v).is_err());
        let mut v = sample().to_value().unwrap();
        v["inference"].as_object_mut().unwrap().remove("promptHash");
        assert!(validate_value(&v).is_err());
    }

    #[test]
    fn floats_refused() {
        assert!(canonical(&serde_json::json!({"a": 1.5})).is_err());
    }
}
