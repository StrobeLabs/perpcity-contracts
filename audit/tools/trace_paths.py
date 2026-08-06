#!/usr/bin/env python3
"""Extract the execution paths that ACTUALLY run, from Foundry test traces.

Method (dynamic half). `forge test -vvvv --json` emits a structured call arena per test.
We decode each call node by 4-byte selector against a selector table built from the compiled
artifacts, then flatten each test's Execution arena into an ordered call sequence.

This is ground truth for ordering — including re-entry through `unlockCallback`, which a
static walk cannot show. Its blind spot is the inverse of the static walk's: it only covers
what the tests exercise, so paths missing here are a coverage gap.

Output: audit/analysis/traces.json
"""

from __future__ import annotations

import json
import subprocess
import sys
from collections import Counter, OrderedDict
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ANALYSIS = REPO / "audit" / "analysis"
OUT = REPO / "out"


def selector_table() -> dict[str, list[str]]:
    """4-byte selector -> ["Contract.fn(args)", ...] from every compiled artifact."""
    table: dict[str, list[str]] = {}
    for art in OUT.rglob("*.json"):
        if "build-info" in art.parts:
            continue
        try:
            data = json.loads(art.read_text(encoding="utf-8"))
        except Exception:
            continue
        ids = data.get("methodIdentifiers")
        if not ids:
            continue
        contract = art.stem
        for sig, sel in ids.items():
            key = "0x" + sel.lower()
            entry = f"{contract}.{sig}"
            table.setdefault(key, [])
            if entry not in table[key]:
                table[key].append(entry)
    return table


def label(sel: str, table: dict[str, list[str]], prefer: tuple[str, ...]) -> str:
    """Resolve a selector, preferring our own contracts when several match."""
    cands = table.get(sel)
    if not cands:
        return f"<{sel}>"
    for p in prefer:
        for c in cands:
            if c.startswith(p + "."):
                return c
    return cands[0]


PREFER = ("Perp", "PerpLogic", "PerpFactory", "PerpGuardHook", "AccountingToken",
          "ProtocolFeeManager", "ModuleRegistry", "Pricing", "Fees", "Funding",
          "MarginRatios", "PriceImpact", "PoolManager", "StandaloneBeacon", "CompositeBeacon")

# Entry points we care about. A test is attributed to every one of these it enters, each
# scoped to its own call subtree — attributing to the first hit alone would credit a
# liquidation's calls to whichever entry point set the position up.
ENTRY_HINTS = ("Perp.openTaker", "Perp.adjustTaker", "Perp.openMaker", "Perp.adjustMaker",
               "Perp.liquidateTaker", "Perp.liquidateMaker", "Perp.backstopTaker",
               "Perp.backstopMaker", "Perp.touch", "Perp.donate", "Perp.setBeacon",
               "PerpFactory.createPerp")


def run_tests() -> dict:
    cmd = ["forge", "test", "-vvvv", "--json"]
    res = subprocess.run(cmd, cwd=REPO, capture_output=True, text=True, timeout=1800)
    if not res.stdout.strip():
        sys.exit(f"forge test produced no JSON\n{res.stderr[-2000:]}")
    # Foundry may prepend build chatter; take the last JSON object on stdout.
    for line in reversed(res.stdout.splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                return json.loads(line)
            except json.JSONDecodeError:
                continue
    sys.exit("could not parse forge test --json output")


def node_label(node: dict, table: dict) -> str:
    tr = node.get("trace", {})
    data = tr.get("data") or ""
    sel = data[:10] if isinstance(data, str) and data.startswith("0x") else ""
    return label(sel, table, PREFER) if sel else "<raw>"


def subtree(arena: list, root: int, table: dict, limit: int = 2000) -> list[dict]:
    """Flatten only the calls made *beneath* one node, with depth relative to it.

    Scoping to the subtree is what makes per-entry-point attribution correct: a test that
    opens a position and then liquidates it must contribute the liquidation's calls to
    liquidateTaker, not to openTaker.
    """
    seq: list[dict] = []

    def visit(idx: int, depth: int):
        if idx >= len(arena) or len(seq) >= limit:
            return
        node = arena[idx]
        tr = node.get("trace", {})
        seq.append({
            "depth": depth,
            "kind": tr.get("kind"),
            "callee": node_label(node, table),
            "success": tr.get("success"),
            "gas": tr.get("gas_used"),
        })
        for c in node.get("children", []):
            visit(c, depth + 1)

    visit(root, 0)
    return seq


def find_entries(arena: list, table: dict) -> list[tuple[int, str]]:
    """Every node index that is a call into one of our entry points."""
    hits = []
    for idx, node in enumerate(arena):
        lbl = node_label(node, table)
        base = lbl.split("(")[0]
        if base in ENTRY_HINTS:
            hits.append((idx, base))
    return hits


def main() -> None:
    table = selector_table()
    print(f"selector table: {len(table)} selectors")

    results = run_tests()
    per_entry: dict[str, dict] = OrderedDict()
    tests_seen = 0
    failed = 0

    for suite, res in results.items():
        for tname, t in res.get("test_results", {}).items():
            tests_seen += 1
            if t.get("status") != "Success":
                failed += 1
            for kind, arena_obj in t.get("traces", []) or []:
                if kind != "Execution":
                    continue
                arena = arena_obj.get("arena", [])
                # Attribute to EVERY entry point the test enters, scoped to that call's own
                # subtree. Entry points are all external and never call one another, so no
                # de-duplication across hits is needed.
                for idx, base in find_entries(arena, table):
                    seq = subtree(arena, idx, table)
                    rec = per_entry.setdefault(base, {
                        "entry": base, "tests": [], "call_counter": Counter(),
                        "max_depth": 0, "sample_sequence": None, "reverted": 0, "succeeded": 0,
                    })
                    if tname not in rec["tests"]:
                        rec["tests"].append(tname)
                    if seq and seq[0].get("success") is False:
                        rec["reverted"] += 1
                    else:
                        rec["succeeded"] += 1
                    for s in seq:
                        rec["call_counter"][s["callee"].split("(")[0]] += 1
                        rec["max_depth"] = max(rec["max_depth"], s["depth"])
                    # Keep the deepest sample; a revert path is a poor representative.
                    cur = rec["sample_sequence"]
                    if seq and (cur is None or len(seq) > len(cur)):
                        rec["sample_sequence"] = [
                            {"depth": s["depth"], "kind": s["kind"],
                             "callee": s["callee"].split("(")[0]}
                            for s in seq[:400]
                        ]

    payload = {
        "tests_run": tests_seen,
        "tests_failed": failed,
        "entry_points": [
            {
                "entry": r["entry"],
                "test_count": len(r["tests"]),
                "tests": r["tests"][:12],
                "invocations_succeeded": r["succeeded"],
                "invocations_reverted": r["reverted"],
                "max_call_depth": r["max_depth"],
                "distinct_callees": len(r["call_counter"]),
                "top_callees": r["call_counter"].most_common(25),
                "sample_sequence": r["sample_sequence"],
            }
            for r in per_entry.values()
        ],
        "method": {
            "dynamic_source": "forge test -vvvv --json call arenas",
            "decoding": "4-byte selector matched against artifact methodIdentifiers",
            "caveat": "Covers only paths the test suite exercises. Absence here is a coverage "
                      "gap, not proof a path is unreachable.",
        },
    }
    ANALYSIS.mkdir(parents=True, exist_ok=True)
    out = ANALYSIS / "traces.json"
    out.write_text(json.dumps(payload, indent=1), encoding="utf-8")

    print(f"wrote {out.relative_to(REPO)}  ({out.stat().st_size/1024:.0f} KB)")
    print(f"  {tests_seen} tests ({failed} failed), {len(per_entry)} entry points exercised")
    for e in payload["entry_points"]:
        print(f"    {e['entry']:<28} tests={e['test_count']:>3} ok={e['invocations_succeeded']:>3} "
              f"rv={e['invocations_reverted']:>3} depth={e['max_call_depth']:>2} "
              f"callees={e['distinct_callees']:>3}")


if __name__ == "__main__":
    main()
