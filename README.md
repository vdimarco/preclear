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
ACT=budget ./script/demo.sh          # 60 + 60 across chains against a budget of 100
ACT=latency N=20 ./script/demo.sh   # measure clearance time (NET=uni for Unichain)
ACT=reset ./script/demo.sh           # owner re-arms and unlocks after a refusal
```

## Deployed addresses and transactions

Deployed 4 December 2026. Explorers: [Lasna](https://lasna.reactscan.net/),
[Base Sepolia](https://sepolia.basescan.org/), [Unichain Sepolia](https://sepolia.uniscan.xyz/).

| Contract | Chain | Address |
|---|---|---|
| Clearinghouse (reactive) | Reactive Lasna, 5318007 | `0x600793D772ed206D792E08419fb1164733Ab12D6` |
| ClearedVault | Base Sepolia, 84532 | `0x98C0AEf663A008E42F2c3fb3F6F620DfDe5945b1` |
| ClearedVault | Unichain Sepolia, 1301 | `0x98C0AEf663A008E42F2c3fb3F6F620DfDe5945b1` |
| DemoToken (dUSD) | both | `0x05b88334960422AFC44717F21aB4340705361834` |

The vault and token share an address on both chains because the same deployer used the
same nonces. Roles: agent `0xEc2E31d4A56B5e34BF266C92a9efA717114c25EA`, allowed merchant
`0x337B4fEAED62E897F3364297238dEd26Fd684B97`, thief `0x5A2923cF48B333Ac7E2251083c6197D8a67e3b7c`.

### Full loops from `./script/demo.sh`

Each row is one request: the agent's request on the origin chain, the reactive transaction
on Lasna, and the callback that answered it on the origin chain.

**Allowed payment on Base, released** (5 dUSD to the merchant)
- request `0xbab5f9d22bcc1ef778aa5cd4b515c455d87b975b681f35a6a42dbedc7c140891`
- reactive `0xb4dfb7a51d24c7fda2aa5a5831848e71c193975028111736f70daa04bb30d765`
- callback `0xbc3d39287e778e12ef61b8ad77c723fddd5209a2afaf2702f552369ed7d2681e`

**Allowed payment on Unichain, released** (5 dUSD to the merchant)
- request `0x28981a66d7e808c7bd13a28368daa484bf92f055978ba6d1e242cee55340d3ec`
- reactive `0xb1174f3df69a2c457779c08669d2bd416ec4fb5d2d26fc30da06b316a9ca3ce3`
- callback `0x2bb18873d9a748c38bec6726d3d965aef3cbe8c2366a7f2ab06b657fafdcfe71`

**Thief on Base, denied** (500 dUSD to an address off the allowlist; thief balance stayed 0,
both vaults read `locked() == true` afterwards)
- request `0x6870d60794ec2899374997ba60f4db56c3cee7b06954258675466cbecc441e5d`
- reactive `0x48e094bec8dd2a715dd6697e8f295857dffad9eec5b17451aea99bb100d4398e`
- callback `0x280d54a28b59f802e6deb638257577af19ac3bcb5940629678ae7c69af225f2a`

**Cross-chain budget, `ACT=budget`** (budget 100: 60 on Base is released, then 60 on
Unichain is denied, though Unichain itself had seen only 60)
- Base request `0xd75b0866693b3a2839d91fc27b3c00b764552196c78b7ed7df712cbea854931d`,
  reactive `0x83496448022a49223f6101f929198c8919199ac20c39466479fefca041144176`,
  callback `0x9b1581290601b7eaec266bf47d8cdb72ce8e12ef388beb385ef26176af384116`
- Unichain request `0x539ea4af750485a873ebee653495c0705628518f4668bf8389d7c4ff1d487c0d`,
  reactive `0xd6688e000319035eb559dddb6b7d8b996b7d6fae688f2fa04c9892d19bee27b5`,
  callback `0x701ae37988dea60851671c498133fd5d4c1e7f5ae25ee4286bf71260181c7172`

Every request, with all three hashes, is in `deployments/demo-log.jsonl`.

### Measured clearance time

30 clean payments, all 30 released. "Chain" is the callback's block timestamp minus the
request's block timestamp, so it has one-second resolution. "Wall" is from submitting the
request to reading the answer over a public RPC, so it also includes the request being mined.

| Origin chain | Runs | Chain, median (range) | Wall, median (range) |
|---|---|---|---|
| Base Sepolia | 20 | 1 s (0 to 2 s) | 1.68 s (1.24 to 2.26 s) |
| Unichain Sepolia | 10 | 2 s (2 to 3 s) | 4.86 s (3.88 to 6.10 s) |

Unichain's wall time is mostly its public RPC: the on-chain gap there is 2 s. One run,
one afternoon, public testnets; treat these as a first measurement, not a benchmark.

## Limits, stated plainly

- The budget adds raw token units across tokens. A real version needs prices.
- A cleared amount counts against the budget even if the release later fails on the
  destination chain.
- The demo token is a mintable test ERC-20.
- `deploy.sh` hit a nonce race on Unichain on its one live run ("replacement transaction
  underpriced"); the last three steps were finished by hand. It now pauses between sends,
  and that fix has not been re-run live.
