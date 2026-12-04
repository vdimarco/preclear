#!/usr/bin/env bash
# Deploys the Clearinghouse on Reactive Lasna and one ClearedVault + demo token on
# Base Sepolia and Unichain Sepolia, then registers both vaults. Writes deployments/testnet.env.
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; set +a
PATH="$PWD/node_modules/.bin:$PATH"

BASE_ID=84532;  BASE_PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585
UNI_ID=1301;    UNI_PROXY=0x775c9B990ADe401060B78D0e98684eEf8d2466C1
BUDGET=${BUDGET:-100000000000000000000}        # 100 tokens per window, across both chains
WINDOW=${WINDOW:-3600}
HOUSE_FUND=${HOUSE_FUND:-1ether}               # lREACT for reactive transactions
VAULT_FUND=${VAULT_FUND:-0.002ether}           # ETH for callback delivery
AGENT=$(cast wallet address "$AGENT_KEY")

addr() { grep -m1 'Deployed to:' | awk '{print $3}'; }
create() { # rpc, value, contract, ctor args...
  local rpc=$1 value=$2 c=$3; shift 3
  forge create "$c" --rpc-url "$rpc" --private-key "$DEPLOYER_KEY" --broadcast --value "$value" --constructor-args "$@" | addr
}

echo "Clearinghouse on Lasna..."
HOUSE=$(create "$LASNA_RPC" "$HOUSE_FUND" src/Clearinghouse.sol:Clearinghouse "$BUDGET" "$WINDOW" "[$MERCHANT]")
echo "  $HOUSE"

deploy_chain() { # name rpc proxy
  local name=$1 rpc=$2 proxy=$3
  echo "Vault and token on $name..." >&2
  local vault token
  vault=$(create "$rpc" "$VAULT_FUND" src/ClearedVault.sol:ClearedVault "$proxy" "$HOUSE" "$AGENT")
  sleep 3  # let the RPC catch up on the nonce
  token=$(create "$rpc" 0 src/DemoToken.sol:DemoToken "Demo USD" "dUSD")
  sleep 3
  cast send "$token" "mint(address,uint256)" "$vault" 1000ether --rpc-url "$rpc" --private-key "$DEPLOYER_KEY" >/dev/null
  echo "  vault $vault  token $token" >&2
  echo "$vault $token"
}
read -r BASE_VAULT BASE_TOKEN < <(deploy_chain "Base Sepolia" "$BASE_RPC" "$BASE_PROXY")
read -r UNI_VAULT UNI_TOKEN < <(deploy_chain "Unichain Sepolia" "$UNI_RPC" "$UNI_PROXY")

echo "Registering vaults (this is what subscribes to their events)..."
cast send "$HOUSE" "addVault(uint256,address)" $BASE_ID "$BASE_VAULT" --rpc-url "$LASNA_RPC" --private-key "$DEPLOYER_KEY" >/dev/null
cast send "$HOUSE" "addVault(uint256,address)" $UNI_ID "$UNI_VAULT" --rpc-url "$LASNA_RPC" --private-key "$DEPLOYER_KEY" >/dev/null

mkdir -p deployments
cat > deployments/testnet.env <<OUT
HOUSE=$HOUSE
BASE_VAULT=$BASE_VAULT
BASE_TOKEN=$BASE_TOKEN
UNI_VAULT=$UNI_VAULT
UNI_TOKEN=$UNI_TOKEN
OUT
echo "Done. Addresses in deployments/testnet.env"
