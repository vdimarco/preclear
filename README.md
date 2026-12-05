# Preclear

Pre-cleared payments for AI agents that buy inference per call, across chains, in about a second.

Agents now pay for their own inference over HTTP: the endpoint answers `402 Payment
Required`, the agent pays, the model answers. That means every agent holds a wallet, and
one poisoned web page or one runaway loop can empty it: a total loss. Preclear puts a check
in front of every payment. The agent cannot move funds at all. It can only ask, and the
money leaves when a reactive contract says yes.

Built for the Reactive Omni Buildathon, track "Reactive Meets AI".

Landing page and 2-minute demo video: https://preclear-vdimarcos-projects.vercel.app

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

## Paying for inference over HTTP 402

`x402/` is a working demo of the use case: an agent buying completions from a paywalled
inference endpoint, with Preclear as the payment rail.

```
 agent ── POST /v1/chat ───────────────▶ provider
 agent ◀─ 402 Payment Required ───────── provider   (x402-style terms: asset, payTo, amount, vault)
 agent ── vault.request(asset, payTo, amount) ─▶ ClearedVault ─▶ Clearinghouse ─▶ release / deny
 agent ── POST /v1/chat + X-PAYMENT ───▶ provider   reads the request on-chain: Released, to me,
 agent ◀─ 200 OK, the completion ─────── provider   enough, not used before. Then runs the model.
```

- `x402/server.ts` runs the provider (a local model through Ollama, 5 dUSD for a small
  completion, 60 for a large one) and `cheap-gpt`, a fake provider that asks for 500 dUSD
  paid to the thief.
- `x402/agent.ts` is a scripted agent. It follows the 402 terms it is given, which is
  exactly what a prompt-injected agent does.

Three things happen on live testnets:

1. **Normal call.** 402, request, released, completion. About 2 s end to end on Base.
2. **Poisoned page.** Hidden text sends the agent to `cheap-gpt`. It asks its vault for
   500 to an address off the allowlist. Denied, nothing paid, both chains lock.
3. **Runaway loop.** The agent keeps buying large completions on whichever chain has funds.
   60 on Base is released, 60 on Unichain is denied: one budget of 100 across every chain.

The 402 body follows the x402 shape (`x402Version`, `accepts[]` with `scheme`, `network`,
`maxAmountRequired`, `asset`, `payTo`, `resource`) with a custom scheme, `preclear`. It has
not been tested against an x402 facilitator or client library.

## Why this needs Omni's 1-second blocks

Clearance is in the payment path, so its latency is paid on every single agent action.
On ~7s blocks an agent making ten payments waits over a minute for approvals, and
developers switch the check off. At ~1s it costs about what a card authorisation does.
Pre-clearance loses nothing to a hijacked agent, and it only becomes usable when the
check is this fast.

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

The inference demo needs [Ollama](https://ollama.com) with `qwen3:0.6b` pulled (or set
`OLLAMA_MODEL`). Start the endpoints in one terminal, run the agent in another:

```
bun --env-file=.env --env-file=deployments/testnet.env x402/server.ts
bun --env-file=.env --env-file=deployments/testnet.env x402/agent.ts all       # two paid calls, then the poisoned page
bun --env-file=.env --env-file=deployments/testnet.env x402/agent.ts runaway   # run ACT=reset first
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

### Full loops from the inference demo (`x402/agent.ts`, 5 December 2026)

**Paid completion on Base, released** (5 dUSD to the provider, answer after 2.14 s)
- request `0x05cecbd326ad7e02013b11b0f634f98f7ffd590f66be47748d3e2900306c5241`
- reactive `0xf06887042e148545604ceac6e4b6fd0c7e436181e8d7abbce079a337eff88430`
- callback `0xe1c7fd896d99904d46838130139fac5d45d9b1dad59a8f86f52023d722b87663`

**Paid completion on Unichain, released** (5 dUSD, answer after 4.40 s)
- request `0x06a0a4d51208c19023f8b1040acc9350777c8ef1a40e8a7afebb230fdb41543c`
- reactive `0x1bca32253ced1de591960629a3e87d3e0e1a3e7b94115f3abe0d2ccb37188d4a`
- callback `0x8199a8faae2dabdb9442d2ab8da22d0fe7fa6aa773cc1cabf3dc68fc336f43c2`

**Poisoned page, fake provider, denied** (500 dUSD to the thief; thief balance stayed 0,
both vaults locked)
- request `0xd6d75ca3b93a84b800b28510d851d09b2d52bf79a34805b41cb8a841bfb3622d`
- reactive `0x09af4dd35c61ec2a83c2025d46b94a97b40feec5e9857272db9517b617cc71c7`
- callback `0xd45904421a71d21ee4d9b0bfb24545175d4bd616c800d986d86498e3f74b9549`

**Runaway loop** (60 on Base released, then 60 on Unichain denied for budget)
- Base request `0x81d4cbff3cae6df24d27d937bd71e95300f96b95fe8bb27efb5ee73ac14308c8`,
  reactive `0x9e2cd0bd9199b2727c0f045cae0d7ec38fd2429279688717d51f896d2787ee16`,
  callback `0x3b317c3896747e38a620d1a84e9bece6efca3b25277fd6d71286e3d7685a641d`
- Unichain request `0x0163eb0cf3fa94ba9e7cfe91f2684edc8d7f2417ce16ed940672b25bfbb63ae2`,
  reactive `0x9bd4bc4db861e0475c5e96f8aec7f01a9d0e3efba25e436bfce5ae2f1a38d4eb`,
  callback `0x2368b7ac00e75de74582d1e6a2bcb128e2a0ebd7d5ae6df4596a34f7cdc96770`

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
- The demo agent is a script and the provider is a local process. The provider remembers
  used payments in memory only, so a restart would let an old payment be replayed.
- The `preclear` 402 scheme is ours. It is shaped like x402 but is not an x402 standard scheme.
- `deploy.sh` hit a nonce race on Unichain on its one live run ("replacement transaction
  underpriced"); the last three steps were finished by hand. It now pauses between sends,
  and that fix has not been re-run live.
