#!/usr/bin/env node
// Re-checks the live evidence in README.md against Reactive Lasna and Base Sepolia.
// No wallet and no dependencies: node scripts/verify.mjs [--lasna <rpc>] [--base <rpc>]
// Exits 1 if any claim fails, 2 if one could not be checked. An unchecked claim is never a pass.

import { readFileSync } from "node:fs";

const flag = (name) => {
  const i = process.argv.indexOf(name);
  return i > 0 ? process.argv[i + 1] : undefined;
};
const RPC = {
  lasna: flag("--lasna") ? [flag("--lasna")] : ["https://lasna-rpc.rnk.dev/"],
  base: flag("--base") ? [flag("--base")] : ["https://sepolia.base.org", "https://base-sepolia-rpc.publicnode.com"],
};

const REACTIVE = "0x4E8336D49e3A988C5F9ECC3F2bC05E814238F087";
const COMMUTO = "0xbDCaa73A0F346Bc1727F2cF519a7f390DcD39c86";
const CALLBACK_PROXY = "0x476F44b11F5C942c58f4c8E3d0300E5710743585";
const MORPHO = "0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb";
const SYSTEM = "0x8888888888888888888888888888888888888888";
const BASE_SEPOLIA = 84532n;

// Reproduce with `cast keccak "<event>"` and `cast sig "<error>"`.
const TOPIC = {
  checked: "0xfdb4f66c4ecaebce179569e6abc11148ac3e76b9a2f0e8af3dbc6743de451766",
  moved: "0xd699c23e43b8496042f4e62cde0f94f042687c9a1adb41e7cbe21cca9194d9a5",
  refused: "0x0099cd880cb8199608fa5a5a1830e98b5d4e2f57bca3fcf60879f11a4e468ec5",
  checkRequested: "0xe48cb2530835175bcbb7900c08fde5b1e02d63ba7c0b98b992c7711ab53f50a4",
  accrueInterest: "0x9d9bd501d0657d7dfe415f779a620a62b78bc508ddc0891fbbd8b7ac0f8fce87",
};
const ERRORS = {
  "0x88c96034": "DebtAboveCap",
  "0x4b19f2a5": "SpreadGone",
  "0x56c1a3db": "LtvAboveCap",
  "0x8deff50f": "MissingAuthorization",
};
const OUTCOMES = ["NotRegistered", "NoPosition", "Held", "Armed", "Waiting", "Cooldown", "LowGas", "Moved", "Refused"];
const TRIGGERS = ["heartbeat", "rate"];
// The outcome a row claims is its first backticked word, e.g. `Moved`.
const claimedOutcome = (text) => OUTCOMES.find((o) => o === text.match(/`(\w+)`/)?.[1]) ?? OUTCOMES.find((o) => new RegExp(`\\b${o}\\b`).test(text));
const claimedTrigger = (text) => (/on the heartbeat/i.test(text) ? "heartbeat" : /by the rate trigger/i.test(text) ? "rate" : undefined);
const zero = (hex) => words(hex)[0] === 0n;

async function rpc(chain, method, params) {
  let lastErr;
  for (const url of RPC[chain]) {
    try {
      const res = await fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const body = await res.json();
      if (body.error) throw new Error(body.error.message);
      return body.result;
    } catch (e) {
      lastErr = e;
    }
  }
  throw lastErr;
}

const call = (chain, to, data) => rpc(chain, "eth_call", [{ to, data }, "latest"]);
const words = (hex) => hex.slice(2).match(/.{64}/g)?.map((w) => BigInt("0x" + w)) ?? [];
const addressOf = (hex) => "0x" + hex.slice(-40);
const same = (a, b) => a.toLowerCase() === b.toLowerCase();
const logsOf = (receipt, emitter, topic) =>
  receipt.logs.filter((l) => same(l.address, emitter) && l.topics[0] === topic);

const results = [];
const record = (claim, verdict, detail = "") => results.push({ claim, verdict, detail });

async function check(claim, fn) {
  try {
    const failure = await fn();
    record(claim, failure ? "failed" : "confirmed", failure ?? "");
  } catch (err) {
    record(claim, "unavailable", err.message);
  }
}

async function sourcify(claim, chainId, address) {
  await check(claim, async () => {
    const res = await fetch(`https://sourcify.dev/server/v2/contract/${chainId}/${address}`);
    if (res.status === 404) return "not verified on Sourcify";
    const { match } = await res.json();
    return match === "exact_match" ? null : `Sourcify match: ${match}`;
  });
}

async function wiring() {
  await sourcify("Reactive contract source is verified (exact match)", 5318007, REACTIVE);
  await sourcify("Commuto source is verified (exact match)", 84532, COMMUTO);
  await check("Reactive contract targets Commuto", async () => {
    const target = addressOf(await call("lasna", REACTIVE, "0x42de5571"));
    return same(target, COMMUTO) ? null : `targets ${target}`;
  });
  await check("Reactive contract calls back to Base Sepolia", async () => {
    const [chain] = words(await call("lasna", REACTIVE, "0xb0750611"));
    return chain === BASE_SEPOLIA ? null : `destination chain ${chain}`;
  });
  await check("Commuto accepts only that Reactive contract", async () => {
    const sender = addressOf(await call("base", COMMUTO, "0x1dc18e11"));
    return same(sender, REACTIVE) ? null : `accepts ${sender}`;
  });
  await check("Reactive contract owes nothing to Reactive", async () =>
    zero(await call("lasna", SYSTEM, "0x9b6c56ec" + REACTIVE.slice(2).toLowerCase().padStart(64, "0"))) ? null : "in debt");
  await check("Commuto owes nothing to the callback proxy", async () =>
    zero(await call("base", CALLBACK_PROXY, "0x9b6c56ec" + COMMUTO.slice(2).toLowerCase().padStart(64, "0"))) ? null : "in debt");
  await check("Both feeds are on: heartbeat and rate trigger", async () => {
    const [heartbeat, rate] = await Promise.all([call("lasna", REACTIVE, "0x396d1729"), call("lasna", REACTIVE, "0x58512e56")]);
    return words(heartbeat)[0] === 1n && words(rate)[0] === 1n ? null : "a feed is off";
  });
  await check("Both halves have the same owner", async () => {
    const a = addressOf(await call("lasna", REACTIVE, "0x8da5cb5b"));
    const b = addressOf(await call("base", COMMUTO, "0x8da5cb5b"));
    return same(a, b) ? null : `${a} vs ${b}`;
  });
}

// A callback row claims an outcome; it must be a Checked event from Commuto, delivered through
// Reactive's callback proxy, with the same outcome (and reason or direction where the row names one).
async function callbackRow(label, text, hash, { reactive, commuto }) {
  await check(`${label} Base Sepolia ${hash.slice(0, 10)}`, async () => {
    const [receipt, tx] = await Promise.all([
      rpc("base", "eth_getTransactionReceipt", [hash]),
      rpc("base", "eth_getTransactionByHash", [hash]),
    ]);
    if (!receipt) return "no such transaction";
    if (receipt.status !== "0x1") return "transaction reverted";
    const claimed = claimedOutcome(text);
    const checked = logsOf(receipt, commuto, TOPIC.checked)[0];
    if (!checked) return "no Checked event from Commuto";
    if (!same(tx.to, CALLBACK_PROXY)) return `sent to ${tx.to}, not the callback proxy`;
    const [outcome, , , , byCallback] = words(checked.data);
    if (OUTCOMES[Number(outcome)] !== claimed) return `chain says ${OUTCOMES[Number(outcome)]}`;
    if (byCallback !== 1n) return "not marked as a callback";
    if (claimed === "Refused") {
      const data = logsOf(receipt, commuto, TOPIC.refused)[0]?.data ?? "";
      const reason = ERRORS["0x" + data.slice(130, 138)] ?? "unknown";
      const named = Object.values(ERRORS).find((e) => text.includes(e));
      if (named && named !== reason) return `refused with ${reason}`;
    }
    if (claimed === "Moved") {
      const moved = logsOf(receipt, commuto, TOPIC.moved)[0];
      if (!moved) return "no Moved event";
      const [toComet] = words(moved.data);
      if (/to (Comet|Compound)/i.test(text) && toComet !== 1n) return "moved to Morpho";
      if (/to Morpho/i.test(text) && toComet !== 0n) return "moved to Compound";
    }
    return null;
  });
}

async function requestRow(label, text, hash, { reactive }) {
  await check(`${label} Lasna ${hash.slice(0, 10)}`, async () => {
    const receipt = await rpc("lasna", "eth_getTransactionReceipt", [hash]);
    if (!receipt) return "no such transaction";
    if (receipt.status !== "0x1") return "transaction reverted";
    const request = logsOf(receipt, reactive, TOPIC.checkRequested)[0];
    if (!request) return "no CheckRequested event from the Reactive contract";
    const trigger = TRIGGERS[Number(words(request.data)[0])];
    const named = claimedTrigger(text);
    return named && named !== trigger ? `trigger was ${trigger}` : null;
  });
}

async function originRow(label, hash) {
  await check(`${label} origin ${hash.slice(0, 10)}`, async () => {
    const receipt = await rpc("base", "eth_getTransactionReceipt", [hash]);
    if (!receipt) return "no such transaction";
    if (receipt.status !== "0x1") return "transaction reverted";
    return logsOf(receipt, MORPHO, TOPIC.accrueInterest).length ? null : "no Morpho AccrueInterest event";
  });
}

async function setupRow(label, chain, hash) {
  await check(`${label} ${chain} ${hash.slice(0, 10)}`, async () => {
    const receipt = await rpc(chain, "eth_getTransactionReceipt", [hash]);
    if (!receipt) return "no such transaction";
    return receipt.status === "0x1" ? null : "transaction reverted";
  });
}

// Each evidence block names the pair it belongs to:
// <!-- EVIDENCE:BEGIN reactive=0x... commuto=0x... --> rows <!-- EVIDENCE:END -->
async function evidence() {
  const readme = readFileSync(new URL("../README.md", import.meta.url), "utf8");
  const blocks = [...readme.matchAll(/<!-- EVIDENCE:BEGIN reactive=(0x\w{40}) commuto=(0x\w{40}) -->([\s\S]*?)<!-- EVIDENCE:END -->/g)];
  if (!blocks.length) return record("README evidence tables", "failed", "markers not found");
  if (!blocks.some(([, r, c]) => same(r, REACTIVE) && same(c, COMMUTO))) {
    record("README evidence covers the current pair", "failed", "no block for the verified addresses");
  }
  for (const [, reactive, commuto, body] of blocks) {
    const pair = { reactive, commuto };
    const rows = body.split("\n").filter((l) => /^\|\s*[\w-]+\s*\|/.test(l) && !/^\|\s*-/.test(l));
    for (const row of rows) {
      const cells = row.split("|").map((c) => c.trim());
      const label = `${commuto.slice(0, 6)} #${cells[1]}`;
      const text = cells.slice(2).join(" ");
      const base = [...row.matchAll(/sepolia\.basescan\.org\/tx\/(0x[0-9a-fA-F]{64})/g)].map((m) => m[1]);
      const lasna = [...row.matchAll(/reactscan\.net\/tx\/(0x[0-9a-fA-F]{64})/g)].map((m) => m[1]);
      if (!base.length && !lasna.length) {
        record(label, "reported", "no transaction to check");
        continue;
      }
      const isCheck = Boolean(claimedOutcome(text));
      for (const h of lasna) await (isCheck ? requestRow(label, text, h, pair) : setupRow(label, "lasna", h));
      // In a check row the last Base link is the callback; any before it is the origin transaction.
      const callback = isCheck ? base.pop() : undefined;
      for (const h of base) await (isCheck ? originRow(label, h) : setupRow(label, "base", h));
      if (callback) await callbackRow(label, text, callback, pair);
    }
  }
}

await wiring();
await evidence();

const width = Math.max(...results.map((r) => r.claim.length));
for (const r of results) console.log(`${r.verdict.padEnd(12)} ${r.claim.padEnd(width)}  ${r.detail}`);
const tally = results.reduce((t, r) => ({ ...t, [r.verdict]: (t[r.verdict] ?? 0) + 1 }), {});
console.log("\n" + Object.entries(tally).map(([k, v]) => `${v} ${k}`).join(", "));
process.exit(tally.failed ? 1 : tally.unavailable ? 2 : 0);
