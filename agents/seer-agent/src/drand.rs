//! drand quicknet beacons for the panel draw.
//!
//! SeerNetPanel seeds each draw with the drand quicknet beacon of the draw slot and
//! checks it on chain (EIP-2537 precompiles). drand gives the signature as a
//! compressed G1 point (48 bytes). The contract takes the uncompressed EIP-2537
//! form (128 bytes: x and y, each as 16 zero bytes and 48 bytes). This module
//! fetches a beacon over HTTP, checks it, and decompresses it.
//!
//! The chain does the BLS check. A wrong beacon only makes the draw revert in the
//! simulation, so nothing bad is sent.

use alloy::primitives::ruint::Uint;
use anyhow::{Context, Result, anyhow, bail, ensure};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// drand quicknet chain hash (beacon id "quicknet", scheme bls-unchained-g1-rfc9380).
pub const QUICKNET_HASH: &str = "52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971";
/// quicknet genesis time and period (from /info).
pub const QUICKNET_GENESIS: u64 = 1_692_803_367;
pub const QUICKNET_PERIOD: u64 = 3;

/// Default drand HTTP relays.
pub const DEFAULT_URLS: [&str; 4] = [
    "https://api.drand.sh",
    "https://api2.drand.sh",
    "https://api3.drand.sh",
    "https://drand.cloudflare.com",
];

/// The hash-to-curve DST of quicknet.
pub const DST: &[u8] = b"BLS_SIG_BLS12381G1_XMD:SHA-256_SSWU_RO_NUL_";

type U384 = Uint<384, 6>;
type U512 = Uint<512, 8>;

/// The BLS12-381 base field modulus p.
fn p() -> U384 {
    U384::from_str_radix(
        "1a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab",
        16,
    )
    .expect("p")
}

/// The drand message of a round: sha256 of the round as 8 bytes big-endian.
pub fn round_message(round: u64) -> [u8; 32] {
    Sha256::digest(round.to_be_bytes()).into()
}

/// RFC 9380 expand_message_xmd with SHA-256 and the quicknet DST, 128 bytes out.
pub fn expand_message(msg: &[u8; 32]) -> [u8; 128] {
    let mut dst_prime = DST.to_vec();
    dst_prime.push(DST.len() as u8);
    let mut h = Sha256::new();
    h.update([0u8; 64]);
    h.update(msg);
    h.update([0u8, 128, 0]);
    h.update(&dst_prime);
    let b0: [u8; 32] = h.finalize().into();
    let mut out = [0u8; 128];
    let mut prev = [0u8; 32];
    for i in 0..4 {
        let mut h = Sha256::new();
        if i == 0 {
            h.update(b0);
        } else {
            let x: Vec<u8> = b0.iter().zip(prev.iter()).map(|(a, b)| a ^ b).collect();
            h.update(&x);
        }
        h.update([(i + 1) as u8]);
        h.update(&dst_prime);
        prev = h.finalize().into();
        out[i * 32..(i + 1) * 32].copy_from_slice(&prev);
    }
    out
}

/// The two field elements u0, u1 of a round's hash to G1, each in the EIP-2537 Fp
/// form (64 bytes: 16 zero bytes, then 48 bytes). MAP_FP_TO_G1 (0x10) of each,
/// then G1ADD (0x0b), gives H(round).
pub fn hash_to_field(round: u64) -> [[u8; 64]; 2] {
    let e = expand_message(&round_message(round));
    let pm = U512::from_be_slice(&p().to_be_bytes::<48>());
    let mut out = [[0u8; 64]; 2];
    for (i, o) in out.iter_mut().enumerate() {
        let u = U512::from_be_slice(&e[i * 64..(i + 1) * 64]) % pm;
        o.copy_from_slice(&u.to_be_bytes::<64>());
    }
    out
}

/// Decompresses a G1 point (48 bytes, ZCash format, as drand gives it) into the
/// EIP-2537 form (128 bytes). Refuses the point at infinity, a field element at or
/// above p, and an x with no point on the curve. It does not check the subgroup:
/// the pairing precompile does that.
pub fn decompress_g1(c: &[u8]) -> Result<[u8; 128]> {
    ensure!(c.len() == 48, "G1 point: {} bytes, want 48", c.len());
    let flags = c[0] & 0xe0;
    ensure!(flags & 0x80 != 0, "G1 point is not compressed");
    ensure!(flags & 0x40 == 0, "G1 point at infinity");
    let big = flags & 0x20 != 0;
    let mut xb = [0u8; 48];
    xb.copy_from_slice(c);
    xb[0] &= 0x1f;
    let p = p();
    let x = U384::from_be_bytes(xb);
    ensure!(x < p, "G1 x is not below p");
    // y^2 = x^3 + 4. p = 3 mod 4, so sqrt(a) = a^((p + 1) / 4).
    let y2 = x.mul_mod(x, p).mul_mod(x, p).add_mod(U384::from(4u8), p);
    let e = (p + U384::from(1u8)) >> 2;
    let mut y = y2.pow_mod(e, p);
    ensure!(y.mul_mod(y, p) == y2, "G1 x is not on the curve");
    // The flag says y is the larger of y and p - y.
    let half = (p - U384::from(1u8)) >> 1;
    if (y > half) != big {
        y = p - y;
    }
    let mut out = [0u8; 128];
    out[16..64].copy_from_slice(&x.to_be_bytes::<48>());
    out[80..128].copy_from_slice(&y.to_be_bytes::<48>());
    Ok(out)
}

/// One beacon from a drand relay, checked.
#[derive(Debug, Clone)]
pub struct Beacon {
    pub round: u64,
    /// The compressed signature (48 bytes).
    pub compressed: Vec<u8>,
    /// The EIP-2537 signature that the panel takes (128 bytes).
    pub sig: Vec<u8>,
}

/// Checks a relay's JSON answer for `round` and decompresses the signature.
pub fn parse_beacon(v: &serde_json::Value, round: u64) -> Result<Beacon> {
    let got = v["round"].as_u64().context("beacon: no round")?;
    ensure!(got == round, "beacon: round {got}, want {round}");
    let sig = hex::decode(v["signature"].as_str().context("beacon: no signature")?)
        .context("beacon: signature hex")?;
    let rnd = hex::decode(v["randomness"].as_str().context("beacon: no randomness")?)
        .context("beacon: randomness hex")?;
    let h: [u8; 32] = Sha256::digest(&sig).into();
    ensure!(
        rnd.as_slice() == h.as_slice(),
        "beacon: randomness is not sha256(signature)"
    );
    Ok(Beacon {
        round,
        sig: decompress_g1(&sig)?.to_vec(),
        compressed: sig,
    })
}

/// Fixed EIP-2537 signatures by round (tests).
pub type FixedMap = Arc<Mutex<HashMap<u64, Vec<u8>>>>;

/// Where the agent gets beacons.
#[derive(Clone)]
pub enum BeaconSource {
    /// drand HTTP relays, tried in order.
    Http {
        urls: Vec<String>,
        timeout: Duration,
    },
    /// Fixed EIP-2537 signatures by round (tests with a local test key).
    Fixed(FixedMap),
    /// Several fixed sources, tried in order like relays (tests of a bad relay).
    FixedList(Vec<FixedMap>),
}

impl std::fmt::Debug for BeaconSource {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Http { urls, .. } => write!(f, "Http({urls:?})"),
            Self::Fixed(_) => write!(f, "Fixed"),
            Self::FixedList(l) => write!(f, "FixedList({})", l.len()),
        }
    }
}

impl BeaconSource {
    pub fn http(urls: &[String], timeout_secs: u64) -> Self {
        Self::Http {
            urls: urls.to_vec(),
            timeout: Duration::from_secs(timeout_secs.clamp(1, 60)),
        }
    }

    /// The EIP-2537 signature of a quicknet round, from the first relay that
    /// gives one. The BLS check is not done here (see `sig_from`).
    pub async fn sig(&self, round: u64) -> Result<Vec<u8>> {
        self.sig_from(round, 0).await.map(|(s, _)| s)
    }

    /// The signature of a quicknet round from the first relay at index `start` or
    /// later that gives one, and that relay's index. A caller that finds the
    /// signature bad (the on-chain BLS check) asks again from index + 1.
    pub async fn sig_from(&self, round: u64, start: usize) -> Result<(Vec<u8>, usize)> {
        match self {
            Self::Fixed(m) => {
                ensure!(start == 0, "no other fixed beacon for round {round}");
                let s = m
                    .lock()
                    .map_err(|_| anyhow!("beacon map lock"))?
                    .get(&round)
                    .cloned()
                    .with_context(|| format!("no fixed beacon for round {round}"))?;
                Ok((s, 0))
            }
            Self::FixedList(list) => {
                for (i, m) in list.iter().enumerate().skip(start) {
                    let got = m
                        .lock()
                        .map_err(|_| anyhow!("beacon map lock"))?
                        .get(&round)
                        .cloned();
                    if let Some(s) = got {
                        return Ok((s, i));
                    }
                }
                bail!("no fixed source from {start} has round {round}")
            }
            Self::Http { urls, timeout } => {
                let c = client(*timeout)?;
                let mut errs = Vec::new();
                for (i, u) in urls.iter().enumerate().skip(start) {
                    let url = format!("{}/{QUICKNET_HASH}/public/{round}", u.trim_end_matches('/'));
                    match get_json(&c, &url)
                        .await
                        .and_then(|v| parse_beacon(&v, round))
                    {
                        Ok(b) => return Ok((b.sig, i)),
                        Err(e) => errs.push(format!("{u}: {e:#}")),
                    }
                }
                if errs.is_empty() {
                    bail!("no other drand relay for round {round}");
                }
                bail!("no drand relay gave round {round}: {}", errs.join("; "))
            }
        }
    }

    /// Reads /info from the first relay that answers, and checks the chain hash,
    /// genesis and period against quicknet. Returns the relay URL.
    pub async fn check_info(&self) -> Result<String> {
        let Self::Http { urls, timeout } = self else {
            return Ok("fixed beacons (test)".into());
        };
        let c = client(*timeout)?;
        let mut errs = Vec::new();
        for u in urls {
            let url = format!("{}/{QUICKNET_HASH}/info", u.trim_end_matches('/'));
            match get_json(&c, &url).await {
                Ok(v) => {
                    let hash = v["hash"].as_str().unwrap_or_default();
                    ensure!(hash == QUICKNET_HASH, "{u}: chain hash {hash}");
                    ensure!(
                        v["genesis_time"].as_u64() == Some(QUICKNET_GENESIS)
                            && v["period"].as_u64() == Some(QUICKNET_PERIOD),
                        "{u}: genesis or period is not quicknet"
                    );
                    return Ok(u.clone());
                }
                Err(e) => errs.push(format!("{u}: {e:#}")),
            }
        }
        bail!("no drand relay answered: {}", errs.join("; "))
    }
}

fn client(timeout: Duration) -> Result<reqwest::Client> {
    Ok(reqwest::Client::builder()
        .timeout(timeout)
        .user_agent("seer-agent")
        .build()?)
}

async fn get_json(c: &reqwest::Client, url: &str) -> Result<serde_json::Value> {
    Ok(c.get(url).send().await?.error_for_status()?.json().await?)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fp(hex48: &str) -> String {
        format!("{}{hex48}", "0".repeat(32))
    }

    // Quicknet round 1000000 (from api.drand.sh, also in the contract tests).
    const SIG_1M: &str = "83ad29e4c409f9470fc2ef02f90214df49e02b441a1a241a82d622d9f608ef98fd8b11a029f1bee9d9e83b45088abe72";
    const RND_1M: &str = "b22aad4794f7451896f7a371aa46106fd84d919f3f569acd5b2fddf1d1440af3";

    #[test]
    fn round_message_vector() {
        assert_eq!(
            hex::encode(round_message(1_000_000)),
            "ce59b701970051bef0d7efdc1a4196c49ce1bbaaf9c5403626ad7adcc41737e7"
        );
    }

    #[test]
    fn hash_to_field_vector() {
        let [u0, u1] = hash_to_field(1_000_000);
        assert_eq!(
            hex::encode(u0),
            fp(
                "16468f66eb172d70cfafac794eddcd7a34c20a0f1509693fbd5e08dc01e5a7676e010f194278e2dc5bb159fdacd30c9d"
            )
        );
        assert_eq!(
            hex::encode(u1),
            fp(
                "0923cb3c137f776f1a4d1434af4d0d92e90e02940ba28612e87569548e64ab786ef8cc8b970c3cd1c96a19d070eff3b6"
            )
        );
    }

    #[test]
    fn decompress_vectors() {
        let s = decompress_g1(&hex::decode(SIG_1M).unwrap()).unwrap();
        assert_eq!(
            hex::encode(s),
            fp(
                "03ad29e4c409f9470fc2ef02f90214df49e02b441a1a241a82d622d9f608ef98fd8b11a029f1bee9d9e83b45088abe72"
            ) + &fp(
                "01776ff7408b39c5f6f9fa50746efd7eea17fbb61f2e7b9c849ff0528e5a3deeedd029d0df345199963d75ba93b5a02a"
            )
        );
        let s = decompress_g1(&hex::decode("af7b2626e3d726af1e3561f783fbad0d22b579a369f588aec620633854bac9720fceb247c8ca9306ef8742e8b98cbe30").unwrap()).unwrap();
        assert_eq!(
            hex::encode(s),
            fp(
                "0f7b2626e3d726af1e3561f783fbad0d22b579a369f588aec620633854bac9720fceb247c8ca9306ef8742e8b98cbe30"
            ) + &fp(
                "17322f4f30f1d6f877a2c6fffbd1911c97175320632492c5260f0f0d345f2883d9ee830cea2200141da9190afe94898b"
            )
        );
    }

    #[test]
    fn decompress_refuses_bad_points() {
        let good = hex::decode(SIG_1M).unwrap();
        assert!(decompress_g1(&good[..47]).is_err());
        let mut b = good.clone();
        b[0] &= 0x7f; // not compressed
        assert!(decompress_g1(&b).is_err());
        let mut inf = vec![0u8; 48];
        inf[0] = 0xc0;
        assert!(decompress_g1(&inf).is_err());
        let mut big = vec![0xffu8; 48];
        big[0] = 0x9f; // x >= p
        assert!(decompress_g1(&big).is_err());
        // Flipping the sign flag gives the other y (p - y).
        let mut neg = good.clone();
        neg[0] ^= 0x20;
        let a = decompress_g1(&good).unwrap();
        let n = decompress_g1(&neg).unwrap();
        assert_eq!(a[..64], n[..64]);
        assert_ne!(a[64..], n[64..]);
    }

    #[test]
    fn parse_checks_round_and_randomness() {
        let v = serde_json::json!({"round": 1_000_000, "signature": SIG_1M, "randomness": RND_1M});
        let b = parse_beacon(&v, 1_000_000).unwrap();
        assert_eq!(b.sig.len(), 128);
        assert_eq!(b.compressed, hex::decode(SIG_1M).unwrap());
        assert!(parse_beacon(&v, 1_000_001).is_err());
        let bad = serde_json::json!({"round": 1_000_000, "signature": SIG_1M, "randomness": "00".repeat(32)});
        assert!(parse_beacon(&bad, 1_000_000).is_err());
    }

    /// Network test (two light GETs): `cargo test live_quicknet -- --ignored`.
    #[tokio::test]
    #[ignore]
    async fn live_quicknet() {
        let urls: Vec<String> = DEFAULT_URLS.iter().map(|s| s.to_string()).collect();
        let src = BeaconSource::http(&urls, 10);
        src.check_info().await.unwrap();
        let sig = src.sig(1_000_000).await.unwrap();
        assert_eq!(sig, decompress_g1(&hex::decode(SIG_1M).unwrap()).unwrap());
    }
}
