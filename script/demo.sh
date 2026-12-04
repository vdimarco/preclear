#!/usr/bin/env bash
# Plays the agent and prints, for each request, the outcome, how long clearance took and
# the three transactions of the loop (request, reactive transaction, callback).
#   ACT=all (default)  two normal payments, then one to an address off the allowlist:
#                      it is denied, the thief gets nothing, and both vaults lock
#   ACT=budget         60 on each chain against a shared budget of 100: the second is refused
#   ACT=latency N=10   N clean payments on NET=base|uni, to measure clearance time
#   ACT=reset          owner re-arms the clearinghouse and unlocks both vaults
# Appends one JSON line per request to deployments/demo-log.jsonl.
#
# Two times are reported:
#   wall   seconds from submitting the request to seeing the vault's answer on its RPC
#          (includes waiting for the request itself to be mined, and RPC polling)
#   chain  callback block timestamp minus request block timestamp (whole seconds)
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; source deployments/testnet.env; set +a
PATH="$PWD/node_modules/.bin:$PATH"
LOG=deployments/demo-log.jsonl
BASE_ID=84532; UNI_ID=1301

RELEASED=$(cast keccak "Released(uint256,address,uint256,uint256)")
DENIED=$(cast keccak "Denied(uint256,uint256,uint256)")
CLEARED=$(cast keccak "Cleared(uint256,address,uint256,address,uint256,uint256)")
REFUSED=$(cast keccak "Refused(uint256,address,uint256,address,uint256,uint256)")

now() { date +%s.%N; }
pad() { cast to-uint256 "$1"; }
field() { grep -o "\"$1\":\"[^\"]*\"" | head -1 | cut -d'"' -f4; }
blockts() { cast block "$2" -f timestamp --rpc-url "$1"; }

# request <label> <chainId> <rpc> <vault> <token> <to> <amount>
request() {
  local label=$1 chain=$2 rpc=$3 vault=$4 token=$5 to=$6 amount=$7
  local id tx status="" start end wall outcome
  id=$(cast call "$vault" "nextId()(uint256)" --rpc-url "$rpc")
  [ -n "$id" ] || { echo "could not read nextId from $rpc" >&2; return 1; }
  start=$(now)
  tx=$(cast send "$vault" "request(address,address,uint256)" "$token" "$to" "$amount" \
        --rpc-url "$rpc" --private-key "$AGENT_KEY" --async)
  # status is the 5th field of requests(id): 0 not seen yet, 1 pending, 2 released, 3 denied
  for _ in $(seq 1 400); do
    status=$(cast call "$vault" "requests(uint256)(address,address,uint256,uint64,uint8)" "$id" --rpc-url "$rpc" 2>/dev/null | tail -1 || true)
    case "$status" in 2|3|4) break;; esac
    sleep 0.1
  done
  end=$(now)
  wall=$(awk -v a="$end" -v b="$start" 'BEGIN { printf "%.2f", a - b }')
  case "$status" in 2) outcome=released;; 3) outcome=denied;; *) outcome=unanswered;; esac

  # the three transactions of the loop
  local reqblock reqts cb="" cbts chainsecs="" rtx="" sig rsig head
  reqblock=$(cast receipt "$tx" blockNumber --rpc-url "$rpc")
  reqts=$(blockts "$rpc" "$reqblock")
  if [ "$outcome" != unanswered ]; then
    if [ "$outcome" = released ]; then sig=$RELEASED; rsig=$CLEARED; else sig=$DENIED; rsig=$REFUSED; fi
    local cblog
    cblog=$(cast logs --address "$vault" --from-block "$reqblock" --rpc-url "$rpc" --json "$sig" "$(pad "$id")")
    cb=$(echo "$cblog" | field transactionHash)
    cbts=$(blockts "$rpc" "$(cast to-dec "$(echo "$cblog" | field blockNumber)")")
    chainsecs=$((cbts - reqts))
    head=$(cast block-number --rpc-url "$LASNA_RPC")
    rtx=$(cast logs --address "$HOUSE" --from-block $((head - 5000)) --rpc-url "$LASNA_RPC" --json \
            "$rsig" "$(pad "$chain")" "$(pad "$vault")" "$(pad "$id")" | field transactionHash)
  fi
  printf '%-20s id %-3s %-10s wall %5ss  chain %ss\n    request  %s\n    reactive %s\n    callback %s\n' \
    "$label" "$id" "$outcome" "$wall" "${chainsecs:-?}" "$tx" "${rtx:-none}" "${cb:-none}"
  printf '{"label":"%s","chain":%s,"id":%s,"outcome":"%s","wall_seconds":%s,"chain_seconds":%s,"request_tx":"%s","reactive_tx":"%s","callback_tx":"%s"}\n' \
    "$label" "$chain" "$id" "$outcome" "$wall" "${chainsecs:-null}" "$tx" "$rtx" "$cb" >> "$LOG"
}

base() { request "$1" $BASE_ID "$BASE_RPC" "$BASE_VAULT" "$BASE_TOKEN" "$2" "$3"; }
uni()  { request "$1" $UNI_ID  "$UNI_RPC"  "$UNI_VAULT"  "$UNI_TOKEN"  "$2" "$3"; }
state() {
  echo "thief balance on Base:     $(cast call "$BASE_TOKEN" 'balanceOf(address)(uint256)' "$THIEF" --rpc-url "$BASE_RPC")"
  echo "Base vault locked:         $(cast call "$BASE_VAULT" 'locked()(bool)' --rpc-url "$BASE_RPC")"
  echo "Unichain vault locked:     $(cast call "$UNI_VAULT" 'locked()(bool)' --rpc-url "$UNI_RPC")"
}

case "${ACT:-all}" in
  latency)  # N clean payments to measure clearance time
    for i in $(seq 1 "${N:-10}"); do
      if [ "${NET:-base}" = uni ]; then uni "unichain clean #$i" "$MERCHANT" 1ether; else base "base clean #$i" "$MERCHANT" 1ether; fi
    done ;;
  budget)   # 60 on each chain against a budget of 100: second one is refused
    base "base 60"     "$MERCHANT" 60ether
    uni  "unichain 60" "$MERCHANT" 60ether
    sleep 3; state ;;
  reset)    # owner: new window on the clearinghouse, then reopen both vaults
    cast send "$HOUSE" "rearm()" --rpc-url "$LASNA_RPC" --private-key "$DEPLOYER_KEY" >/dev/null
    cast send "$BASE_VAULT" "unlock()" --rpc-url "$BASE_RPC" --private-key "$DEPLOYER_KEY" >/dev/null
    cast send "$UNI_VAULT"  "unlock()" --rpc-url "$UNI_RPC"  --private-key "$DEPLOYER_KEY" >/dev/null
    state ;;
  all)
    base "base, merchant"     "$MERCHANT" 5ether
    uni  "unichain, merchant" "$MERCHANT" 5ether
    base "base, THIEF"        "$THIEF"    500ether
    sleep 3; state ;;
esac
