// Shared helpers for the x402-style inference demo. Chain access goes through foundry's `cast`.
import { spawnSync } from "child_process";
import { join } from "path";

export const ROOT = join(import.meta.dir, "..");
const PATH = `${join(ROOT, "node_modules/.bin")}:${process.env.PATH}`;
const need = (k: string) => { const v = process.env[k]; if (!v) throw new Error(`missing ${k} (run with --env-file=.env --env-file=deployments/testnet.env)`); return v; };

export const NETS = {
  base: { name: "base-sepolia", chainId: 84532, rpc: () => need("BASE_RPC"), vault: () => need("BASE_VAULT"), token: () => need("BASE_TOKEN") },
  unichain: { name: "unichain-sepolia", chainId: 1301, rpc: () => need("UNI_RPC"), vault: () => need("UNI_VAULT"), token: () => need("UNI_TOKEN") },
} as const;
export type NetKey = keyof typeof NETS;
export const env = { need };

export function cast(args: string[]): string {
  const r = spawnSync("cast", args, { env: { ...process.env, PATH }, encoding: "utf8" });
  if (r.status !== 0) throw new Error(`cast ${args[0]} failed: ${(r.stderr || "").trim().split("\n").pop()}`);
  return r.stdout.trim();
}
export const tryCast = (args: string[]) => { try { return cast(args); } catch { return ""; } };

export type Req = { token: string; to: string; amount: bigint; status: number };
/** Reads requests(id) from a vault. status: 0 none, 1 pending, 2 released, 3 denied, 4 expired. */
export function readRequest(net: NetKey, id: number | bigint): Req | undefined {
  const out = tryCast(["call", NETS[net].vault(), "requests(uint256)(address,address,uint256,uint64,uint8)", String(id), "--rpc-url", NETS[net].rpc()]);
  const l = out.split("\n");
  if (l.length < 5) return undefined;
  return { token: l[0].trim(), to: l[1].trim(), amount: BigInt(l[2].trim().split(" ")[0]), status: Number(l[4].trim()) };
}
export const short = (a: string) => `${a.slice(0, 6)}…${a.slice(-4)}`;
export const units = (wei: bigint | string) => String(BigInt(wei) / 10n ** 18n);
export const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
