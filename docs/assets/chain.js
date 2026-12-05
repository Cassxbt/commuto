// Read-only access to the live Commuto pair. No wallet, no libraries: JSON-RPC over fetch.

export const REACTIVE = "0x4E8336D49e3A988C5F9ECC3F2bC05E814238F087";
export const COMMUTO = "0xbDCaa73A0F346Bc1727F2cF519a7f390DcD39c86";
export const CALLBACK_PROXY = "0x476F44b11F5C942c58f4c8E3d0300E5710743585";
export const MORPHO = "0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb";
export const SYSTEM = "0x8888888888888888888888888888888888888888";
export const MARKET = "0x8de7f457d348380a9d9bfc69f685025a854ae00d332598de7ca60d320d4ef434";
export const REPO = "https://github.com/Cassxbt/commuto";

const RPCS = {
  base: ["https://base-sepolia-rpc.publicnode.com", "https://sepolia.base.org"],
  lasna: ["https://lasna-rpc.rnk.dev/"],
};

export const EXPLORER = {
  base: (kind, id) => `https://sepolia.basescan.org/${kind}/${id}`,
  lasna: (kind, id) => `https://lasna.reactscan.net/${kind}/${id}`,
};

// Reproduce with `cast keccak "<event>"` and `cast sig "<error>"`.
export const TOPIC = {
  checked: "0xfdb4f66c4ecaebce179569e6abc11148ac3e76b9a2f0e8af3dbc6743de451766",
  moved: "0xd699c23e43b8496042f4e62cde0f94f042687c9a1adb41e7cbe21cca9194d9a5",
  refused: "0x0099cd880cb8199608fa5a5a1830e98b5d4e2f57bca3fcf60879f11a4e468ec5",
  checkRequested: "0xe48cb2530835175bcbb7900c08fde5b1e02d63ba7c0b98b992c7711ab53f50a4",
  accrueInterest: "0x9d9bd501d0657d7dfe415f779a620a62b78bc508ddc0891fbbd8b7ac0f8fce87",
};
export const ERRORS = {
  "0x88c96034": "DebtAboveCap",
  "0x4b19f2a5": "SpreadGone",
  "0x56c1a3db": "LtvAboveCap",
  "0x8deff50f": "MissingAuthorization",
  "0xc55ddc97": "NotAuthorized",
  "0x4e4cd248": "CallbackNotAuthorized",
  "0x14d4a4e8": "OnlySelf",
  "0x5fc483c5": "OnlyOwner",
};
export const OUTCOMES = ["NotRegistered", "NoPosition", "Held", "Armed", "Waiting", "Cooldown", "LowGas", "Moved", "Refused"];
const TRIGGERS = ["heartbeat", "rate"];
const claimedOutcome = (text) =>
  OUTCOMES.find((o) => o === text.trim().split(/\s+/)[0]) ??
  OUTCOMES.find((o) => new RegExp(`\\b${o}\\b`).test(text));
const claimedTrigger = (text) =>
  /on the heartbeat/i.test(text) ? "heartbeat" : /by the rate trigger/i.test(text) ? "rate" : undefined;

export const SEL = {
  quote: "0x999b93af",
  state: "0xc19d93fb",
  settings: "0xe06174e4",
  commuto: "0x42de5571",
  callbackSender: "0x1dc18e11",
  destChain: "0xb0750611",
  owner: "0x8da5cb5b",
  debt: "0x9b6c56ec",
  heartbeatOn: "0x396d1729",
  rateFeedOn: "0x58512e56",
};

export async function rpc(chain, method, params) {
  let last;
  for (const url of RPCS[chain]) {
    try {
      const res = await fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
        signal: AbortSignal.timeout(10000),
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const body = await res.json();
      if (body.error) {
        const err = new Error(body.error.message);
        err.data = body.error.data;
        err.rpc = true;
        throw err;
      }
      return body.result;
    } catch (err) {
      if (err.rpc) throw err;
      last = err;
    }
  }
  throw last;
}

export const call = (chain, to, data, from) => rpc(chain, "eth_call", [{ to, data, ...(from && { from }) }, "latest"]);
export const words = (hex) => hex.slice(2).match(/.{64}/g)?.map((w) => BigInt("0x" + w)) ?? [];
export const addressOf = (hex) => "0x" + hex.slice(-40);
export const same = (a, b) => a.toLowerCase() === b.toLowerCase();
export const short = (h, n = 6) => `${h.slice(0, n + 2)}…${h.slice(-4)}`;
export const apr = (wad) => Number(wad) / 1e16;
export const pct = (n, d = 2) => `${n.toFixed(d)}%`;
export const usdc = (raw) => Number(raw) / 1e6;
export const eth = (wei) => Number(BigInt(wei)) / 1e18;
const logsOf = (receipt, emitter, topic) => receipt.logs.filter((l) => same(l.address, emitter) && l.topics[0] === topic);

export async function live() {
  const [quote, state, settings, commutoBal, reactiveBal, head] = await Promise.all([
    call("base", COMMUTO, SEL.quote),
    call("base", COMMUTO, SEL.state),
    call("base", COMMUTO, SEL.settings),
    rpc("base", "eth_getBalance", [COMMUTO, "latest"]),
    rpc("lasna", "eth_getBalance", [REACTIVE, "latest"]),
    rpc("base", "eth_getBlockByNumber", ["latest", false]),
  ]);
  const [onMorpho, debt, current, destination, feasible] = words(quote);
  const [spreadSince, retryAfter, refusals] = words(state);
  const [, maxLtv, minSpreadBps, minHold, maxDebt] = words(settings);
  return {
    onMorpho: onMorpho === 1n,
    debt: usdc(debt),
    current: apr(current),
    destination: apr(destination),
    feasible: feasible === 1n,
    spreadSince: Number(spreadSince),
    retryAfter: Number(retryAfter),
    refusals: Number(refusals),
    maxLtv: Number(maxLtv) / 1e16,
    minSpreadBps: Number(minSpreadBps),
    minHold: Number(minHold),
    maxDebt: usdc(maxDebt),
    commutoEth: eth(commutoBal),
    reactiveReact: eth(reactiveBal),
    block: Number(head.number),
    now: Number(head.timestamp),
  };
}

// Recent `Checked` receipts, newest first. Base Sepolia makes five blocks a second, so scan in chunks.
export async function receipts(headBlock, lookback = 40000, chunk = 10000) {
  const out = [];
  for (let to = headBlock; to > headBlock - lookback && out.length < 12; to -= chunk) {
    const from = Math.max(0, to - chunk + 1);
    const logs = await rpc("base", "eth_getLogs", [{
      address: COMMUTO,
      topics: [TOPIC.checked],
      fromBlock: "0x" + from.toString(16),
      toBlock: "0x" + to.toString(16),
    }]);
    for (const l of logs.reverse()) {
      const [outcome, onMorpho, current, destination, byCallback] = words(l.data);
      out.push({
        block: Number(l.blockNumber),
        tx: l.transactionHash,
        outcome: OUTCOMES[Number(outcome)],
        onMorpho: onMorpho === 1n,
        current: apr(current),
        destination: apr(destination),
        byCallback: byCallback === 1n,
      });
    }
  }
  return out;
}

export function decodeRevert(err) {
  const data = typeof err?.data === "string" ? err.data : err?.data?.data;
  if (!data || data.length < 10) return { name: "reverted", args: [] };
  const name = ERRORS[data.slice(0, 10)] ?? data.slice(0, 10);
  const args = words("0x" + data.slice(10)).map((w) => "0x" + w.toString(16).padStart(40, "0"));
  return { name, args };
}

// The README's verification rules, run in the browser. Each check resolves to one of four verdicts.
export async function verifyLeg(leg, pair) {
  try {
    const failure = await LEGS[leg.kind](leg, pair);
    return { verdict: failure ? "failed" : "confirmed", detail: failure ?? "" };
  } catch (err) {
    return { verdict: "unavailable", detail: err.message };
  }
}

const LEGS = {
  async setup({ chain, hash }) {
    const r = await rpc(chain, "eth_getTransactionReceipt", [hash]);
    if (!r) return "no such transaction";
    return r.status === "0x1" ? null : "transaction reverted";
  },
  async origin({ hash }) {
    const r = await rpc("base", "eth_getTransactionReceipt", [hash]);
    if (!r) return "no such transaction";
    if (r.status !== "0x1") return "transaction reverted";
    return logsOf(r, MORPHO, TOPIC.accrueInterest).length ? null : "no Morpho AccrueInterest event";
  },
  async request({ hash, text }, { reactive }) {
    const r = await rpc("lasna", "eth_getTransactionReceipt", [hash]);
    if (!r) return "no such transaction";
    if (r.status !== "0x1") return "transaction reverted";
    const req = logsOf(r, reactive, TOPIC.checkRequested)[0];
    if (!req) return "no CheckRequested from the Reactive contract";
    const trigger = TRIGGERS[Number(words(req.data)[0])];
    const named = claimedTrigger(text);
    return named && named !== trigger ? `trigger was ${trigger}` : null;
  },
  async callback({ hash, text }, { commuto }) {
    const [r, tx] = await Promise.all([
      rpc("base", "eth_getTransactionReceipt", [hash]),
      rpc("base", "eth_getTransactionByHash", [hash]),
    ]);
    if (!r) return "no such transaction";
    if (r.status !== "0x1") return "transaction reverted";
    const claimed = claimedOutcome(text);
    const checked = logsOf(r, commuto, TOPIC.checked)[0];
    if (!checked) return "no Checked event from Commuto";
    if (!same(tx.to, CALLBACK_PROXY)) return "not delivered by the callback proxy";
    const [outcome, , , , byCallback] = words(checked.data);
    if (OUTCOMES[Number(outcome)] !== claimed) return `chain says ${OUTCOMES[Number(outcome)]}`;
    if (byCallback !== 1n) return "not marked as a callback";
    if (claimed === "Refused") {
      const data = logsOf(r, commuto, TOPIC.refused)[0]?.data ?? "";
      const reason = ERRORS["0x" + data.slice(130, 138)] ?? "unknown";
      const named = Object.values(ERRORS).find((e) => text.includes(e));
      if (named && named !== reason) return `refused with ${reason}`;
    }
    if (claimed === "Moved") {
      const moved = logsOf(r, commuto, TOPIC.moved)[0];
      if (!moved) return "no Moved event";
      const [toComet] = words(moved.data);
      if (/to (Compound|Comet)/i.test(text) && toComet !== 1n) return "moved to Morpho";
      if (/to Morpho/i.test(text) && toComet !== 0n) return "moved to Compound";
    }
    return null;
  },
};

export function legsOf(row) {
  const isCheck = Boolean(claimedOutcome(row.text));
  if (!isCheck) {
    return [
      ...row.lasna.map((hash) => ({ kind: "setup", chain: "lasna", hash })),
      ...row.base.map((hash) => ({ kind: "setup", chain: "base", hash })),
    ];
  }
  return [
    ...row.origin.map((hash) => ({ kind: "origin", chain: "base", hash, text: row.text })),
    ...row.lasna.map((hash) => ({ kind: "request", chain: "lasna", hash, text: row.text })),
    ...row.base.map((hash) => ({ kind: "callback", chain: "base", hash, text: row.text })),
  ];
}

export async function pool(items, limit, fn) {
  const queue = [...items.entries()];
  await Promise.all(Array.from({ length: limit }, async () => {
    while (queue.length) {
      const [i, item] = queue.shift();
      await fn(item, i);
    }
  }));
}

export const reducedMotion = () => window.matchMedia("(prefers-reduced-motion: reduce)").matches;

// Smooth numeric ticker when live chain figures arrive or change.
const prevNums = new WeakMap();
export function animateNumber(el, target, format, duration = 420) {
  if (!el || !Number.isFinite(target)) return;
  const from = prevNums.has(el) ? prevNums.get(el) : 0;
  prevNums.set(el, target);
  if (reducedMotion() || Math.abs(target - from) < 1e-9 || (Number.isInteger(target) && Number.isInteger(from) && Math.abs(target - from) <= 1)) {
    el.textContent = format(target);
    return;
  }
  const start = performance.now();
  const step = (now) => {
    const t = Math.min(1, (now - start) / duration);
    const eased = 1 - Math.pow(1 - t, 3);
    el.textContent = format(from + (target - from) * eased);
    if (t < 1) requestAnimationFrame(step);
    else el.textContent = format(target);
  };
  requestAnimationFrame(step);
}

// Scroll-reveal with subtle child stagger across every page.
export function initMotion() {
  const sections = [...document.querySelectorAll("main section, .reveal")];
  const unique = [...new Set(sections)];
  unique.forEach((sec) => {
    if (!sec.classList.contains("reveal") && !sec.classList.contains("first")) {
      sec.classList.add("reveal");
    }
    const items = sec.querySelectorAll(".grid > .panel, .grid > a.panel, .gates > .gate, .score > .panel, .attacks > .attack");
    items.forEach((child, idx) => {
      child.classList.add("stagger-child");
      child.style.setProperty("--d", `${Math.min(idx * 42, 320)}ms`);
    });
  });

  if (reducedMotion() || typeof IntersectionObserver === "undefined") {
    document.querySelectorAll(".reveal, .stagger-child").forEach((el) => el.classList.add("in"));
    return;
  }

  const io = new IntersectionObserver(
    (entries) => {
      for (const e of entries) {
        if (e.isIntersecting) {
          e.target.classList.add("in");
          io.unobserve(e.target);
        }
      }
    },
    { threshold: 0.06, rootMargin: "0px 0px -24px 0px" }
  );
  document.querySelectorAll(".reveal").forEach((el) => io.observe(el));

  // Immediately reveal first-section staggered cards on mount.
  requestAnimationFrame(() => {
    document.querySelectorAll("section.first .stagger-child").forEach((el) => el.classList.add("in"));
  });
}

const PAGES = [
  ["index.html", "Overview"],
  ["console.html", "Console"],
  ["proof.html", "Proof"],
  ["judges.html", "Break it"],
  ["how.html", "How it works"],
];

export function shell(active) {
  document.body.insertAdjacentHTML("afterbegin", `
    <div class="truth"><span class="dot live"></span>Testnet: Reactive Lasna 5318007 &rarr; Base Sepolia 84532 &middot; unaudited &middot; every figure here is read from chain as you watch</div>
    <header class="nav">
      <a class="brand" href="index.html" aria-label="Commuto">
        <svg viewBox="0 0 32 32" aria-hidden="true"><circle cx="7" cy="22" r="4"/><circle cx="25" cy="22" r="4"/><path d="M7 18 C 9 6, 23 6, 25 18" fill="none" stroke-width="2.4"/></svg>
        <span>Commuto</span>
      </a>
      <nav>${PAGES.map(([href, label]) => `<a href="${href}"${href === active ? ' aria-current="page"' : ""}>${label}</a>`).join("")}</nav>
      <div class="nav-meta"><span class="dot live"></span><span class="mono" id="head-block">Base Sepolia</span><a class="gh" href="${REPO}">GitHub</a></div>
    </header>`);
  document.body.insertAdjacentHTML("beforeend", `
    <footer class="foot">
      <div><strong>Commuto</strong> keeps your USDC loan at the cheaper lender. No bot, no server, no hot key.</div>
      <div class="mono">Reactive contract <a href="${EXPLORER.lasna("address", REACTIVE)}">${short(REACTIVE)}</a> &middot; Commuto <a href="${EXPLORER.base("address", COMMUTO)}">${short(COMMUTO)}</a></div>
      <div>Built by cassxbt for the Reactive Omni Buildathon, Set It and Forget It track. MIT. Testnets only; unaudited.</div>
    </footer>`);
  initMotion();
  const tick = async () => {
    try {
      const n = parseInt(await rpc("base", "eth_blockNumber", []), 16);
      document.getElementById("head-block").textContent = `Base Sepolia #${n.toLocaleString("en-US")}`;
    } catch {}
  };
  tick();
  setInterval(tick, 5000);
}

export const $ = (id) => document.getElementById(id);
export const ago = (sec) => {
  if (sec < 60) return `${Math.round(sec)} s`;
  if (sec < 3600) return `${Math.floor(sec / 60)} min ${Math.round(sec % 60)} s`;
  return `${Math.floor(sec / 3600)} h ${Math.round((sec % 3600) / 60)} min`;
};
export const clock = (unix) => new Date(unix * 1000).toISOString().slice(11, 19) + " UTC";
