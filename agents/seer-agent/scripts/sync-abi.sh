#!/bin/sh
# Copy the contract ABIs from the forge output into abi/.
# Run 'forge build' in contracts/ first. The sol! bindings read abi/*.json.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
out="$here/../../contracts/out"
for c in SeerAgentRegistry SeerNetAdjudicator SeerNetPanel SeerNetPayouts; do
  jq '.abi' "$out/$c.sol/$c.json" > "$here/abi/$c.json"
done
# netMarket returns a struct with more than 24 fields. sol! takes at most 24, so
# the agent reads it with a raw call (src/chain.rs, decode_net_market).
jq '.abi | map(select(.name != "netMarket"))' \
  "$out/SeerNetVotes.sol/SeerNetVotes.json" > "$here/abi/SeerNetVotes.json"
echo "abi/ updated from $out"
