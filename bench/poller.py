"""Polling-keeper baseline for Commuto's Reactive trigger.

Polls a Morpho market every PERIOD seconds, the way a keeper bot would, and records when it first
sees each new rate update. Lag is measured on the chain's own clock: the timestamp of the latest
block at the poll that noticed the update, minus the market's `lastUpdate` (the block that changed
the rate). Compare with Commuto's callback block minus the same `lastUpdate`.

usage: python3 bench/poller.py RPC_URL MARKET_ID PERIOD_SECONDS OUT_CSV
"""

import csv
import json
import sys
import time
import urllib.request

MORPHO = "0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb"
MARKET_SELECTOR = "0x5c60e39a"  # market(bytes32)


def rpc(url, method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(url, body, {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.load(resp)["result"]


def last_update(url, market_id):
    data = MARKET_SELECTOR + market_id.removeprefix("0x")
    out = rpc(url, "eth_call", [{"to": MORPHO, "data": data}, "latest"])
    return int(out[2 + 64 * 4 : 2 + 64 * 5], 16)


def main():
    url, market_id, period, path = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4]
    seen = last_update(url, market_id)
    with open(path, "a", newline="") as f:
        writer = csv.writer(f)
        while True:
            time.sleep(period)
            try:
                update = last_update(url, market_id)
                if update == seen:
                    continue
                head = rpc(url, "eth_getBlockByNumber", ["latest", False])
                seen_at = int(head["timestamp"], 16)
                writer.writerow([update, int(head["number"], 16), seen_at, seen_at - update, period])
                f.flush()
                seen = update
            except Exception as err:  # keep polling through transient RPC errors, like a real keeper
                print(f"rpc error: {err}", file=sys.stderr)


if __name__ == "__main__":
    main()
