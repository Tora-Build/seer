// Prints the drand quicknet values that DeploySeerNet.s.sol and the forge tests
// use, in the EIP-2537 form (each Fp element is 64 bytes: 16 zero bytes, then 48).
// It works offline: the inputs below were fetched on 2026-12-12 from
//   https://api.drand.sh/52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971/info
//   https://api.drand.sh/52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971/public/1000000
//   https://api.drand.sh/52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971/public/34766536
// It checks each beacon with @noble/curves (randomness = sha256(signature), and the
// BLS check), and prints one signature of the local test key, which the forge test
// DrandBeacon.t.sol compares with the signature its helper makes with the EIP-2537
// MSM precompile.
//
// Run (needs @noble/curves 1.9.x; give the folder that holds node_modules/@noble):
//   NOBLE_DIR=<dir> node script/drand-vectors.mjs
import { createRequire } from "node:module";
import { createHash } from "node:crypto";

const req = createRequire((process.env.NOBLE_DIR || process.cwd()) + "/");
const { bls12_381: bls } = req("@noble/curves/bls12-381");

const DST = "BLS_SIG_BLS12381G1_XMD:SHA-256_SSWU_RO_NUL_";
const QUICKNET = {
  chainHash: "52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971",
  genesis: 1692803367,
  period: 3,
  publicKey:
    "83cf0f2896adee7eb8b5f01fcad3912212c437e0073e911fb90022d3e760183c8c4b450b6a0a6c3ac6a5776a2d1064510d1fec758c921cc22b0e17e63aaf4bcb5ed66304de9cf809bd274ca73bab4af5a6e9c76a4bc09e76eae8991ef5ece45a",
  beacons: [
    {
      round: 1000000,
      signature:
        "83ad29e4c409f9470fc2ef02f90214df49e02b441a1a241a82d622d9f608ef98fd8b11a029f1bee9d9e83b45088abe72",
      randomness: "b22aad4794f7451896f7a371aa46106fd84d919f3f569acd5b2fddf1d1440af3",
    },
    {
      round: 34766536,
      signature:
        "af7b2626e3d726af1e3561f783fbad0d22b579a369f588aec620633854bac9720fceb247c8ca9306ef8742e8b98cbe30",
      randomness: "9a78b2590a224eae8c794c2e1311c245bb5b50006b391f1b3e79839070351de0",
    },
  ],
};
// Local test key for the forge flow tests. Not secret: tests only.
const TEST_SK = 0x5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eedn;
const TEST_ROUND = 1234;

const fp = (v) => v.toString(16).padStart(128, "0");
const g1 = (P) => {
  const a = P.toAffine();
  return fp(a.x) + fp(a.y);
};
const g2 = (P) => {
  const a = P.toAffine();
  return fp(a.x.c0) + fp(a.x.c1) + fp(a.y.c0) + fp(a.y.c1);
};
const roundMsg = (r) => {
  const b = Buffer.alloc(8);
  b.writeBigUInt64BE(BigInt(r));
  return createHash("sha256").update(b).digest();
};
const hashToG1 = (r) => bls.G1.hashToCurve(roundMsg(r), { DST });
const pairingOk = (sig, H, pk) =>
  bls.fields.Fp12.eql(bls.pairing(sig, bls.G2.ProjectivePoint.BASE), bls.pairing(H, pk));

const pk = bls.G2.ProjectivePoint.fromHex(QUICKNET.publicKey);
const out = { quicknet: { ...QUICKNET, publicKey256: "0x" + g2(pk), beacons: [] } };
for (const b of QUICKNET.beacons) {
  const sig = bls.G1.ProjectivePoint.fromHex(b.signature);
  const rnd = createHash("sha256").update(Buffer.from(b.signature, "hex")).digest("hex");
  if (rnd !== b.randomness) throw new Error(`randomness mismatch at ${b.round}`);
  if (!pairingOk(sig, hashToG1(b.round), pk)) throw new Error(`bad beacon ${b.round}`);
  out.quicknet.beacons.push({ round: b.round, signature128: "0x" + g1(sig) });
}

const tpk = bls.G2.ProjectivePoint.BASE.multiply(TEST_SK);
const tsig = hashToG1(TEST_ROUND).multiply(TEST_SK);
if (!pairingOk(tsig, hashToG1(TEST_ROUND), tpk)) throw new Error("bad test signature");
out.testKey = {
  secret: "0x" + TEST_SK.toString(16),
  publicKey256: "0x" + g2(tpk),
  round: TEST_ROUND,
  signature128: "0x" + g1(tsig),
};
console.log(JSON.stringify(out, null, 2));
