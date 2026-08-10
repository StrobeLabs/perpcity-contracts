#!/usr/bin/env python3
"""Partition the execution model into REGIONS and score choke points.

Why this exists. The audit produced 20 free-text clusters by reading finding bodies.
Prashanth's stated doubt is that those clusters track how the *findings read* rather than
how the *code runs* — so a cluster can span three unrelated code paths, and a single code
path can be split across three clusters. This tool re-derives the grouping from the other
direction: purely from the execution structure (which storage a path touches, in which
temporal phase, across which module seam), with no reference to the finding text. The point
is to get a grouping we can DIFF against the hand clusters (regions.py output vs findings.json
`cluster`), so divergences flag taxonomy we should not trust.

Two orthogonal axes come straight out of paths.json:

  * STATE PARTITION — every storage slot the static walk saw, bucketed into a region by an
    ownership rule below. Regions own disjoint slot sets; a path's region signature is the
    set of regions whose slots it reads or writes. This is the "where in state" axis.

  * TEMPORAL SPINE — the ordered `phase` tags on each step (validate -> accrue -> module-read
    -> v4-unlock -> state-write -> payout -> emit). Every mutating entry point walks a prefix
    of this same spine; that shared prefix is why one fix at the right phase can cover many
    entry points. This is the "when in the call" axis.

CHOKE POINTS fall out of the state partition: a slot written by many entry points is a place
where one hardening change has wide blast radius (good for fixes, dangerous for bugs). A
region that is a mandatory prefix of nearly every path (e.g. the accrual engine) is the
highest-leverage place to simplify.

Input:  audit/analysis/paths.json (static, from extract_paths.py)
        audit/analysis/traces.json (dynamic coverage, from trace_paths.py)
Output: audit/analysis/regions.json
"""

from __future__ import annotations

import json
import re
from collections import Counter, defaultdict
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ANALYSIS = REPO / "audit" / "analysis"


# --- Region ownership rules -------------------------------------------------
# Each region owns a set of storage slots (matched by prefix on the slot label as it appears
# in paths.json state_reads/state_writes), plus the module-seam call targets that belong to
# it, plus the source files whose findings should land here when they carry a location.
# Rules are grounded in the slot/seam vocabulary dumped from paths.json, not invented.
#
# Order matters: the first region whose slot-prefix matches a slot claims it, so more specific
# prefixes (tick-scoped funding) come before the general ones (accrual).

REGIONS = [
    {
        "key": "tick-funding",
        "name": "Tick-scoped funding accumulators",
        "blurb": "Per-tick cumulative funding snapshots crossed during maker range traversal.",
        "slot_prefixes": ["tickInfo.", "s.ticks[].cuml", "tickLower.", "tickUpper."],
        "seams": [],
        "files": ["src/libraries/PerpTickLogic.sol"],
    },
    {
        "key": "accrual",
        "name": "Funding / accrual engine",
        "blurb": "Global cumulative funding, util payments/earnings, EMAs and rate checkpoint. "
                 "The mandatory prefix nearly every mutating entry point walks first.",
        "slot_prefixes": ["s.cumls", "s.emas", "s.rates"],
        "seams": ["env.modules.funding.funding", "env.modules.beacon.index",
                  "modules.beacon.index"],
        "files": ["src/libraries/Funding.sol"],
    },
    {
        "key": "capacity",
        "name": "Open interest & capacity",
        "blurb": "Long/short open interest and per-side capacity caps that gate new exposure.",
        "slot_prefixes": ["s.oi", "s.cap"],
        "seams": [],
        "files": [],
    },
    {
        "key": "positions",
        "name": "Position & liquidity ledger",
        "blurb": "Taker positions, maker ranges, tick liquidity, position-id issuance.",
        "slot_prefixes": ["s.positions", "s.takers", "s.makers", "s.ticks", "nextPosId"],
        "seams": [],
        "files": [],
    },
    {
        "key": "solvency",
        "name": "Solvency & bad-debt accounting",
        "blurb": "Total margin custody and socialized bad-debt ledger.",
        "slot_prefixes": ["s.solvencyState", "solvency."],
        "seams": [],
        "files": [],
    },
    {
        "key": "fees",
        "name": "Fee fund & protocol fees",
        "blurb": "Insurance / creator / protocol fee sub-funds and the protocol fee rate.",
        "slot_prefixes": ["s.feeFund", "protocolFee"],
        "seams": ["env.modules.fees.utilFees", "env.modules.fees.fees"],
        "files": ["src/modules/Fees.sol"],
    },
    {
        "key": "margin-gate",
        "name": "Margin ratio gate",
        "blurb": "Taker/maker margin-ratio lookups that decide open-eligibility and liquidation.",
        "slot_prefixes": [],
        "seams": ["env.modules.marginRatios.takerMarginRatios",
                  "env.modules.marginRatios.makerMarginRatios"],
        "files": ["src/modules/MarginRatios.sol"],
    },
    {
        "key": "amm-settlement",
        "name": "AMM swap, price-impact & V4 settlement",
        "blurb": "Uniswap V4 unlock/swap, price-impact sqrt bounds, mark/pricing at execution.",
        "slot_prefixes": [],
        "seams": ["env.modules.priceImpact.sqrtPriceBounds", "env.modules.pricing.mark",
                  "env.modules.pricing"],
        "files": ["src/modules/PriceImpact.sol", "src/modules/Pricing.sol"],
    },
    {
        "key": "admin-config",
        "name": "Admin / timelock / module config",
        "blurb": "Timelock queue, abdication, module pointers, market metadata, factory registry.",
        "slot_prefixes": ["executableAt", "abdicated", "timelock", "modules", "isInitialized",
                           "name_", "symbol_", "tokenUri_", "perps", "protocolFee"],
        "seams": [],
        "files": ["src/PerpFactory.sol", "src/ModuleRegistry.sol"],
    },
]

# Temporal spine — the canonical phase order. A path's "reach" along the spine is the deepest
# phase index it attains; findings at a given phase are candidates for a single-phase fix.
SPINE = ["validate", "accrue", "module-read", "v4-unlock", "v4-call",
         "state-write", "payout", "emit"]


def region_of_slot(slot: str) -> str | None:
    for r in REGIONS:
        for p in r["slot_prefixes"]:
            if slot.startswith(p):
                return r["key"]
    return None


def region_of_seam(seam: str) -> str | None:
    for r in REGIONS:
        if seam in r["seams"]:
            return r["key"]
    # fall back to prefix match on the module target (e.g. env.modules.pricing.*)
    for r in REGIONS:
        for s in r["seams"]:
            if seam.startswith(s):
                return r["key"]
    return None


def load(name: str) -> dict:
    return json.loads((ANALYSIS / name).read_text(encoding="utf-8"))


def norm_location(loc: str | None) -> str | None:
    if not loc:
        return None
    line = loc.strip().splitlines()[0].strip()
    m = re.search(r"blob/[0-9a-f]+/(src/[^\s#]+\.sol)", line)
    if m:
        return m.group(1)
    m = re.search(r"(src/[^\s#:]+\.sol)", line)
    if m:
        return m.group(1)
    return None


def region_of_file(path: str | None) -> str | None:
    if not path:
        return None
    for r in REGIONS:
        if path in r["files"]:
            return r["key"]
    return None


def main() -> None:
    paths = load("paths.json")
    traces = load("traces.json")
    findings = load("findings.json")
    eps = paths["entry_points"]

    # --- per-entry-point region signature + spine reach ---------------------
    exercised = {e["entry"].split(".")[-1] for e in traces["entry_points"]}
    ep_records = []
    slot_writers: dict[str, set[str]] = defaultdict(set)
    slot_readers: dict[str, set[str]] = defaultdict(set)
    region_entrypoints: dict[str, set[str]] = defaultdict(set)

    for ep in eps:
        name = ep["name"]
        regions_touched: set[str] = set()
        for slot in ep["state_writes"]:
            slot_writers[slot].add(name)
            rk = region_of_slot(slot)
            if rk:
                regions_touched.add(rk)
                region_entrypoints[rk].add(name)
        for slot in ep["state_reads"]:
            slot_readers[slot].add(name)
            rk = region_of_slot(slot)
            if rk:
                regions_touched.add(rk)
        for seam in ep["module_calls"]:
            rk = region_of_seam(seam)
            if rk:
                regions_touched.add(rk)
                region_entrypoints[rk].add(name)
        if ep["crosses_unlock"]:
            regions_touched.add("amm-settlement")
            region_entrypoints["amm-settlement"].add(name)

        phases_present = [s.get("phase") for s in ep["steps"] if s.get("phase") in SPINE]
        reach = max((SPINE.index(p) for p in phases_present), default=-1)

        ep_records.append({
            "entry": name,
            "contract": ep["contract"],
            "file": ep["file"],
            "line": ep["line"],
            "regions": sorted(regions_touched),
            "spine_reach": SPINE[reach] if reach >= 0 else None,
            "crosses_unlock": ep["crosses_unlock"],
            "n_writes": len(ep["state_writes"]),
            "n_reads": len(ep["state_reads"]),
            "tested": name in exercised,
        })

    n_mutating = sum(1 for e in ep_records if e["n_writes"] > 0)
    # The honest denominator for "mandatory prefix" is the TRADING entry points — those that
    # touch position/liquidity state or cross the V4 unlock. Admin setters and the factory
    # mutate state too but never walk the accrual spine, so counting them hides the choke.
    trading = {e["entry"] for e in ep_records
               if e["crosses_unlock"] or ({"positions", "capacity"} & set(e["regions"]))}
    n_trading = len(trading)

    # --- choke-point scoring -----------------------------------------------
    # Blast radius of a slot = #entry points that write it (a write chokepoint is where one
    # change reaches the most paths). Read-only fan-in is reported too but weighted lower.
    chokepoints = []
    for slot, writers in slot_writers.items():
        readers = slot_readers.get(slot, set())
        chokepoints.append({
            "slot": slot,
            "region": region_of_slot(slot),
            "writers": len(writers),
            "readers": len(readers),
            "blast_radius": len(writers | readers),
        })
    chokepoints.sort(key=lambda c: (c["writers"], c["blast_radius"]), reverse=True)

    # --- region rollups -----------------------------------------------------
    region_rows = []
    for r in REGIONS:
        entrys = sorted(region_entrypoints.get(r["key"], set()))
        # is this region a mandatory prefix? -> traversed by (nearly) every TRADING entry point
        trading_touch = [e for e in entrys if e in trading]
        region_rows.append({
            "key": r["key"],
            "name": r["name"],
            "blurb": r["blurb"],
            "entry_points": entrys,
            "n_entry_points": len(entrys),
            "trading_coverage": f"{len(trading_touch)}/{n_trading}",
            "mandatory_prefix": len(trading_touch) >= max(1, int(0.8 * n_trading)),
            "owns_slots": sorted([c["slot"] for c in chokepoints if c["region"] == r["key"]]),
            "seams": r["seams"],
        })

    # --- join findings onto regions ----------------------------------------
    # Signal 1: normalized source location -> owning region (high confidence).
    # Signal 2: feature label -> region via a keyword map (medium confidence).
    # Findings that hit neither are left region=null and counted as UNMAPPED for the workflow
    # pass to resolve by reading the body. Beacon-internal scope is excluded up front.
    feature_hint = {
        "funding accrual and cumulatives": "accrual",
        "mark price and emas": "accrual",
        "capacity and utilization": "capacity",
        "taker swaps and open interest": "positions",
        "maker liquidity ranges and tick funding": "tick-funding",
        "liquidation and backstop": "solvency",
        "margin custody and solvency accounting": "solvency",
        "swap fee accounting": "fees",
        "module registry and pluggable modules": "admin-config",
        "timelocked admin controls": "admin-config",
        "per-market metadata and tokenuri": "admin-config",
        "factory market creation": "admin-config",
        "erc721 position nfts": "positions",
        "v4 unlock callback accounting": "amm-settlement",
    }
    region_findings: dict[str, list] = defaultdict(list)
    unmapped = []
    in_scope = 0
    for f in findings:
        if f.get("scope") == "beacon-internal":
            continue
        in_scope += 1
        loc = norm_location(f.get("location"))
        rk = region_of_file(loc)
        how = "location" if rk else None
        if not rk:
            rk = feature_hint.get((f.get("feature") or "").lower())
            how = "feature" if rk else None
        rec = {"uid": f["uid"], "severity": f["severity"], "sev_rank": f.get("severity_rank"),
               "cluster": f.get("cluster"), "feature": f.get("feature"),
               "title": f.get("title"), "mapped_by": how}
        if rk:
            region_findings[rk].append(rec)
        else:
            unmapped.append(rec)

    SEV = ["Critical", "High", "Medium", "Low", "Info"]
    for r in region_rows:
        fs = region_findings.get(r["key"], [])
        r["findings"] = sorted(fs, key=lambda x: x.get("sev_rank") or 99)
        r["severity_mix"] = {s: sum(1 for x in fs if x["severity"] == s) for s in SEV}
        r["n_findings"] = len(fs)
        # clusters that bleed across this region -> taxonomy tension signal
        r["clusters_present"] = sorted({x["cluster"] for x in fs if x.get("cluster")})

    # --- cross-tab: hand-cluster vs region (the diff the user asked for) ----
    cluster_to_regions: dict[str, Counter] = defaultdict(Counter)
    for rk, fs in region_findings.items():
        for x in fs:
            if x.get("cluster"):
                cluster_to_regions[x["cluster"]][rk] += 1
    split_clusters = {c: dict(rc) for c, rc in cluster_to_regions.items() if len(rc) > 1}

    # --- collapse candidates -----------------------------------------------
    # A region is a "collapse candidate" when one structural change at its checkpoint
    # plausibly neutralizes several findings at once: it is a mandatory prefix or owns a
    # high-blast choke slot, AND carries enough findings to matter. leverage = findings /
    # entry-points-that-must-be-touched-to-fix-them-individually — high leverage means the
    # region fix is far cheaper than point-fixing each finding on each path.
    max_blast = {r["key"]: max([c["blast_radius"] for c in chokepoints
                                if c["region"] == r["key"]], default=0)
                 for r in REGIONS}
    collapse = []
    for r in region_rows:
        if r["n_findings"] < 3:
            continue
        choke = max_blast.get(r["key"], 0)
        if not (r["mandatory_prefix"] or choke >= 5):
            continue
        sev_weight = sum({"Critical": 8, "High": 4, "Medium": 2, "Low": 1, "Info": 0}[s] * n
                         for s, n in r["severity_mix"].items())
        collapse.append({
            "region": r["key"],
            "name": r["name"],
            "n_findings": r["n_findings"],
            "severity_mix": r["severity_mix"],
            "severity_weight": sev_weight,
            "mandatory_prefix": r["mandatory_prefix"],
            "max_choke_blast": choke,
            "clusters_present": r["clusters_present"],
            "leverage": round(r["n_findings"] / max(1, r["n_entry_points"]), 2),
        })
    collapse.sort(key=lambda c: (c["severity_weight"], c["n_findings"]), reverse=True)

    payload = {
        "summary": {
            "n_entry_points": len(ep_records),
            "n_mutating_entry_points": n_mutating,
            "n_trading_entry_points": n_trading,
            "collapse_candidates": len(collapse),
            "n_regions": len(region_rows),
            "in_scope_findings": in_scope,
            "mapped_findings": in_scope - len(unmapped),
            "unmapped_findings": len(unmapped),
            "tested_entry_points": sum(1 for e in ep_records if e["tested"]),
        },
        "spine": SPINE,
        "regions": region_rows,
        "collapse_candidates": collapse,
        "entry_points": ep_records,
        "chokepoints": chokepoints,
        "unmapped_findings": unmapped,
        "cluster_region_split": split_clusters,
        "method": {
            "state_partition": "storage slots from paths.json bucketed by ownership rule",
            "temporal_spine": "phase tags on static steps, ordered validate..emit",
            "choke_scoring": "blast radius = #entry points reading|writing a slot; "
                             "writers ranked first",
            "finding_join": "location->region (high conf), else feature->region (med conf), "
                            "else UNMAPPED for the workflow read pass",
            "caveat": "regions are derived WITHOUT reading finding bodies, so region-vs-cluster "
                      "divergence is a signal about the hand taxonomy, not noise.",
        },
    }
    out = ANALYSIS / "regions.json"
    out.write_text(json.dumps(payload, indent=1), encoding="utf-8")

    # --- console report -----------------------------------------------------
    s = payload["summary"]
    print(f"wrote {out.relative_to(REPO)}  ({out.stat().st_size/1024:.0f} KB)")
    print(f"  {s['n_entry_points']} entry points ({s['n_mutating_entry_points']} mutating), "
          f"{s['tested_entry_points']} tested")
    print(f"  {s['in_scope_findings']} in-scope findings: "
          f"{s['mapped_findings']} mapped, {s['unmapped_findings']} unmapped")
    print("\n  REGION                         eps  prefix?  findings (C/H/M/L/I)")
    for r in region_rows:
        m = r["severity_mix"]
        flag = "MAND" if r["mandatory_prefix"] else "    "
        print(f"   {r['key']:<28} {r['n_entry_points']:>3}  {flag}    "
              f"{r['n_findings']:>3}  ({m['Critical']}/{m['High']}/{m['Medium']}/{m['Low']}/{m['Info']})")
    print("\n  TOP WRITE CHOKE POINTS (slot : writers/readers : region)")
    for c in chokepoints[:10]:
        print(f"   {c['writers']:>2}w {c['readers']:>2}r  {c['slot']:<32} {c['region']}")
    print("\n  COLLAPSE CANDIDATES (one region-fix neutralizes many findings)")
    for c in collapse:
        m = c["severity_mix"]
        why = "mandatory-prefix" if c["mandatory_prefix"] else f"choke blast={c['max_choke_blast']}"
        print(f"   {c['region']:<16} findings={c['n_findings']:>2} wt={c['severity_weight']:>3} "
              f"lev={c['leverage']:<4} [{why}]  C/H/M={m['Critical']}/{m['High']}/{m['Medium']}")
    print(f"\n  hand-clusters split across >1 region: {len(split_clusters)}")
    for c, rc in sorted(split_clusters.items(), key=lambda kv: -sum(kv[1].values()))[:8]:
        print(f"   {c:<48} {rc}")


if __name__ == "__main__":
    main()
