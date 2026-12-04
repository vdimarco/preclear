# Preclear

Pre-clearance for AI agent spending, across chains, in about a second.

An agent holding a key can be prompt-injected, buggy or stolen. Most guards watch what it
spends and freeze the wallet afterwards, which means the first bad payment is already gone.
Preclear puts the check in front of the payment instead. The agent cannot move funds at
all. It can only ask, and the money leaves when a reactive contract says yes.

Built for the Reactive Omni Buildathon, track "Reactive Meets AI".

## How it works

```
 Base Sepolia / Unichain Sepolia                 Reactive Network (Lasna)

 agent ── request(token, to, amount) ─▶ ClearedVault
                                          │ emits SpendRequested
                                          └────────────────────────▶ Clearinghouse.react()
                                                                      checks, across ALL chains:
                                                                       · recipient on the allowlist?
                                                                       · rolling budget not exceeded?
            ClearedVault ◀── release(id) ── callback ◀── yes ─────────┘
              pays the recipient

            ClearedVault ◀── deny(id) ───── callback ◀── no
            every vault  ◀── lock() ─────── callback      (one refusal closes every chain)
```

- `src/ClearedVault.sol` sits on each destination chain and holds the tokens. `request()`
  records a pending spend and emits an event. Funds move only inside `release()`, which
  accepts calls solely from that chain's callback proxy on behalf of our Clearinghouse.
- `src/Clearinghouse.sol` is the reactive contract. It subscribes to `SpendRequested` on
  every registered vault and keeps the one piece of state no single chain can hold: the
  agent's allowlist and running total across all of them.

## Why this needs Omni's 1-second blocks

Clearance is in the payment path, so its latency is paid on every single agent action.
On ~7s blocks an agent making ten payments waits over a minute for approvals, and
developers switch the guard off. At ~1s it costs about what a card authorisation does.
A freeze-after-the-fact guard works at any speed and always loses the first payment;
pre-clearance loses none, and only becomes usable when the check is this fast.

## What it guarantees

- The first bad payment never leaves. A request to an address off the allowlist is denied.
- Limits are cross-chain. 60 on Base plus 60 on Unichain trips a budget of 100, though
  neither chain alone saw more than 60.
- One refusal locks every vault, and requests already in flight are denied.
- Fail-closed. If Reactive Network never answers, nothing is paid; anyone can expire the
  request after two minutes and the funds stay in the vault.
- The owner can always withdraw, and decides when to `rearm()` and `unlock()`.

## Run the tests

```
bun install
git clone --depth 1 https://github.com/Reactive-Network/reactive-lib-omni lib/reactive-lib-omni
git clone --depth 1 https://github.com/foundry-rs/forge-std lib/forge-std
./node_modules/.bin/forge test
```

16 tests. They replace the system contract at `0x8888…8888` with a mock that records
subscriptions and callback requests, then deliver each callback through the proxy address
with the sender injected into the first argument, the way the network does.

## Deploy and run the demo (testnets)

Copy `.env.example` to `.env` and fill in two throwaway testnet keys. The deployer needs
lREACT on Lasna and a little ETH on Base Sepolia and Unichain Sepolia.

```
./script/deploy.sh          # Clearinghouse on Lasna, a vault and demo token on each chain
./script/demo.sh            # two clean payments, then a thief: denied, both chains lock
ACT=latency N=20 ./script/demo.sh   # measure clearance time
```

## Deployed addresses and transactions

Not deployed yet. This section will hold contract addresses, the transaction hashes for a
full loop (request, reactive transaction, callback), and measured clearance times.

## Limits, stated plainly

- The budget adds raw token units across tokens. A real version needs prices.
- A cleared amount counts against the budget even if the release later fails on the
  destination chain.
- The demo token is a mintable test ERC-20.
- Scripts have been syntax-checked but not yet run against the live testnets.
