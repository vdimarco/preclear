#!/usr/bin/env bash
# Plays the agent and prints, for each request, the outcome and how long clearance took.
#   ACT=all (default)  two normal payments, then one to an address off the allowlist:
#                      it is denied, the thief gets nothing, and both vaults lock
#   ACT=budget         60 on each chain against a shared budget of 100: the second is refused
#   ACT=latency N=10   N clean payments, to measure clearance time
# Appends one JSON line per request to deployments/demo-log.jsonl.
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; source deployments/testnet.env; set +a
PATH="$PWD/node_modules/.bin:$PATH"
LOG=deployments/demo-log.jsonl

ts() { cast block "$(cast receipt "$2" blockNumber --rpc-url "$1")" -f timestamp --rpc-url "$1"; }

# request <label> <rpc> <vault> <token> <to> <amount>
request() {
  local label=$1 rpc=$2 vault=$3 token=$4 to=$5 amount=$6
  local id tx status t0 start
  id=$(cast call "$vault" "nextId()(uint256)" --rpc-url "$rpc")
  start=$(date +%s.%N)
  tx=$(cast send "$vault" "request(address,address,uint256)" "$token" "$to" "$amount" \
        --rpc-url "$rpc" --private-key "$AGENT_KEY" --json | grep -o '"transactionHash":"0x[0-9a-f]*"' | head -1 | cut -d'"' -f4)
  t0=$(date +%s.%N)
  # status is the 5th field of requests(id): 1 pending, 2 released, 3 denied
  for _ in $(seq 1 300); do
    status=$(cast call "$vault" "requests(uint256)(address,address,uint256,uint64,uint8)" "$id" --rpc-url "$rpc" | tail -1)
    [ "$status" != "1" ] && break
    sleep 0.2
  done
  local waited outcome
  waited=$(awk -v a="$(date +%s.%N)" -v b="$t0" 'BEGIN { printf "%.3f", a - b }')
  case "$status" in 2) outcome=released;; 3) outcome=denied;; *) outcome=unanswered;; esac
  printf '%-22s id %-3s %-10s %5.2fs after the request was mined   request tx %s\n' "$label" "$id" "$outcome" "$waited" "$tx"
  printf '{"label":"%s","id":%s,"outcome":"%s","seconds_after_mined":%.3f,"request_tx":"%s","sent_at":%s}\n' \
    "$label" "$id" "$outcome" "$waited" "$tx" "$start" >> "$LOG"
}

case "${ACT:-all}" in
  latency)  # N clean payments to measure clearance time
    for i in $(seq 1 "${N:-10}"); do request "base clean #$i" "$BASE_RPC" "$BASE_VAULT" "$BASE_TOKEN" "$MERCHANT" 1ether; done ;;
  budget)   # 60 on each chain against a budget of 100: second one is refused
    request "base 60"     "$BASE_RPC" "$BASE_VAULT" "$BASE_TOKEN" "$MERCHANT" 60ether
    request "unichain 60" "$UNI_RPC"  "$UNI_VAULT"  "$UNI_TOKEN"  "$MERCHANT" 60ether ;;
  all)
    request "base, merchant"     "$BASE_RPC" "$BASE_VAULT" "$BASE_TOKEN" "$MERCHANT" 5ether
    request "unichain, merchant" "$UNI_RPC"  "$UNI_VAULT"  "$UNI_TOKEN"  "$MERCHANT" 5ether
    request "base, THIEF"        "$BASE_RPC" "$BASE_VAULT" "$BASE_TOKEN" "$THIEF"    500ether
    sleep 3
    echo "thief balance on Base:     $(cast call "$BASE_TOKEN" 'balanceOf(address)(uint256)' "$THIEF" --rpc-url "$BASE_RPC")"
    echo "Base vault locked:         $(cast call "$BASE_VAULT" 'locked()(bool)' --rpc-url "$BASE_RPC")"
    echo "Unichain vault locked:     $(cast call "$UNI_VAULT" 'locked()(bool)' --rpc-url "$UNI_RPC")" ;;
esac
