#!/usr/bin/env python3
"""Reconstruct the end-to-end semantic call-flow graph from the depth traces.

Entry points are first-class nodes (leftmost "Action" column) so a focus-cone
spans action -> ... -> leaf. Edges are rebuilt with a proper call stack that
collapses library/plumbing frames: a meaningful callee connects to its nearest
meaningful ancestor (an internal protocol function or the entry point).
Emits audit/analysis/call_graph.json.
"""
import json
from collections import defaultdict, Counter
from pathlib import Path

A = Path(__file__).resolve().parent.parent / "analysis"
paths = json.loads((A / "paths.json").read_text())
eps = paths["entry_points"] if isinstance(paths, dict) and "entry_points" in paths else list(paths.values())

PHASE = {
    "accrue": "accrue", "calcEmas": "accrue", "refreshRatesAndEmas": "accrue", "makerCumlFunding": "accrue",
    "takerFeesAccrued": "accrue", "makerFeesAccrued": "accrue",
    "index": "price", "markPrice": "price", "fairPrice": "price", "sqrtPriceBounds": "price",
    "swap": "execute", "poolState": "execute", "applyTakerSwapState": "execute", "crossTicks": "execute",
    "modifyLiq": "execute", "unlock": "execute",
    "updateOpenInterest": "capacity", "checkUtilization": "capacity", "updateCapacity": "capacity",
    "calcCapacity": "capacity", "proratedCapacity": "capacity", "valPnl": "capacity",
    "fees": "settle", "utilFees": "settle", "funding": "settle", "removeSwapFeesFromMargin": "settle",
    "socializeLoss": "settle", "accountBadDebt": "settle", "creditInsurance": "settle",
    "isHealthy": "gate", "takerMarginRatios": "gate", "makerMarginRatios": "gate",
    "transferMargin": "transfer", "safeTransfer": "transfer", "safeTransferFrom": "transfer",
}
MECH = {
    "index": ["G", "I"], "markPrice": ["A"], "fairPrice": ["A"], "sqrtPriceBounds": ["Y"],
    "accrue": ["J"], "calcEmas": ["J"], "refreshRatesAndEmas": ["J"], "makerCumlFunding": ["J"],
    "takerFeesAccrued": ["J"], "makerFeesAccrued": ["J"],
    "swap": ["F"], "crossTicks": ["F"], "modifyLiq": ["F"], "poolState": ["I"], "applyTakerSwapState": ["J"],
    "updateOpenInterest": ["D"], "checkUtilization": ["D"], "updateCapacity": ["D"],
    "calcCapacity": ["D"], "proratedCapacity": ["D"], "valPnl": ["L"],
    "fees": ["E"], "utilFees": ["E"], "funding": ["Z", "K"], "removeSwapFeesFromMargin": ["C"],
    "socializeLoss": ["C", "K"], "accountBadDebt": ["C"], "creditInsurance": ["C"],
    "isHealthy": ["B"], "takerMarginRatios": ["B"], "makerMarginRatios": ["B"],
    "transferMargin": ["N"], "safeTransfer": ["N"], "safeTransferFrom": ["N"],
}
# mechanism status + per-finding disposition come from validation.json (never hand-maintained)
_val = json.loads((A / "validation.json").read_text()) if (A / "validation.json").exists() else {"findings": {}, "mechanisms": {}}
VF = _val.get("findings", {})
VMECH = _val.get("mechanisms", {})
_ALLMECH = ["A", "Y", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
            "N", "O", "P", "Q", "R", "S", "T", "V", "W", "Z"]
STATUS = {m: ("ok" if VMECH.get(m, {}).get("status") == "verified"
             else "wip" if VMECH.get(m, {}).get("status") == "poc" else "todo") for m in _ALLMECH}
COLS = ["action", "accrue", "price", "execute", "capacity", "settle", "gate", "transfer"]
CALL_KINDS = {"internal", "call", "v4-call", "v4-unlock"}


def fnid(detail):
    d = (detail or "").replace("env.modules.", "").replace("SafeTransferLib.", "").replace("POOL_MANAGER.", "")
    tail = d.split(".")[-1]
    return tail if tail in PHASE else d


def build():
    edges = Counter()
    for e in eps:
        entry = e["name"]
        # stack of frames: (fn, depth, meaningful)
        stack = [(entry, -1, True)]
        for s in e.get("steps", []):
            depth = s.get("depth", 0)
            kind = s.get("kind")
            is_call = kind in CALL_KINDS or (s.get("phase") == "module-read")
            if not is_call:
                continue
            node = fnid(s.get("detail", ""))
            while len(stack) > 1 and stack[-1][1] >= depth:
                stack.pop()
            # nearest meaningful ancestor
            caller = entry
            for fn, d, m in reversed(stack):
                if m:
                    caller = fn
                    break
            meaningful = node in PHASE
            if meaningful and caller != node:
                edges[(caller, node)] += 1
            stack.append((node, depth, meaningful))

    # keep only entries that actually drive >=2 meaningful functions
    out_deg = defaultdict(int)
    for (s, d), w in edges.items():
        out_deg[s] += 1
    entry_names = {e["name"] for e in eps}
    keep_entries = {n for n in entry_names if out_deg.get(n, 0) >= 2}
    # filter edges to nodes we keep (internal nodes always kept)
    def kept(x):
        return x in PHASE or x in keep_entries
    edges = Counter({k: v for k, v in edges.items() if kept(k[0]) and kept(k[1])})

    fanin = defaultdict(set)
    for (s, d), w in edges.items():
        fanin[d].add(s)

    # nodes: entries in col 0, internals in their phase column (+1)
    nodes = []
    col_members = defaultdict(list)
    for n in keep_entries:
        col_members["action"].append(n)
    for n in PHASE:
        col_members[PHASE[n]].append(n)
    # order rows: entries by out-degree; internals by fan-in
    col_members["action"].sort(key=lambda n: (-out_deg.get(n, 0), n))
    for ph in COLS[1:]:
        col_members[ph].sort(key=lambda n: (-len(fanin.get(n, set())), n))
    for ph, members in col_members.items():
        cx = COLS.index(ph)
        for i, n in enumerate(members):
            is_entry = ph == "action"
            ms = [] if is_entry else MECH.get(n, [])
            st = (STATUS.get(ms[0], "todo") if ms else "todo")
            nodes.append({
                "id": n, "phase": ph, "col": cx, "row": i, "rows": len(members),
                "fanin": len(fanin.get(n, set())), "outdeg": out_deg.get(n, 0),
                "mech": ms, "status": st, "entry": is_entry,
            })

    # ---- attach findings to nodes (finding -> final mechanism -> representative node) ----
    REPNODE = {  # the iconic execution node each mechanism hardens
        "A": "markPrice", "Y": "sqrtPriceBounds", "B": "isHealthy", "C": "socializeLoss",
        "D": "updateOpenInterest", "E": "fees", "F": "crossTicks", "G": "index", "I": "poolState",
        "J": "accrue", "K": "socializeLoss", "L": "valPnl", "N": "transferMargin", "Z": "funding",
    }
    REATTR = {"rd3-H-02": "A", "rd3-H-04": "D", "rd3-H-08": "A", "rd3-M-11": "G", "rd3-L-09": "G", "rd2-L-07": "B"}
    PRIMARY = {"rd2-M-05": "C", "rd2-M-06": "C", "rd3-M-02b": "G", "rd3-L-09": "J", "rd1-L-09": "L"}
    SEVW = {"Critical": 8, "High": 4, "Medium": 2, "Low": 1, "Informational": 0, "Info": 0}
    plan = json.loads((A / "plan_input.json").read_text())
    uid_mech, uid_f = {}, {}
    for m in plan:
        for f in m["members"]:
            uid_mech[f["uid"]] = m["id"]
            uid_f[f["uid"]] = f
    uid_mech.update({u: mid for u, mid in PRIMARY.items() if u in uid_mech})
    node_finds = defaultdict(list)
    off_graph = 0
    def _hard(disp, mech):  # a finding is "hardened" if fixed on a verified mechanism, or accepted
        return disp == "accept" or (disp == "fix" and STATUS.get(mech) == "ok")
    for uid, planmech in uid_mech.items():
        f = uid_f[uid]
        vf = VF.get(uid, {})
        if vf.get("duplicate_of") or vf.get("disposition") == "duplicate":
            continue
        mech = vf.get("final_mech") or REATTR.get(uid, planmech)
        disp = vf.get("disposition", "pending")
        rec = {"uid": uid, "sev": f.get("severity", "?"), "title": f.get("title", ""),
               "mech": mech, "w": SEVW.get(f.get("severity"), 0),
               "disp": disp, "hard": _hard(disp, mech)}
        rn = REPNODE.get(mech)
        if rn:
            node_finds[rn].append(rec)
        else:
            off_graph += 1
    nf_by_id = {}
    for n in nodes:
        fs = sorted(node_finds.get(n["id"], []), key=lambda r: -r["w"])
        openfs = [r for r in fs if not r["hard"]]
        n["findings"] = fs
        n["nf"] = len(fs)
        n["worst"] = fs[0]["sev"] if fs else None
        n["danger"] = sum(r["w"] for r in fs)          # raw (original finding weight)
        n["nopen"] = len(openfs)                          # findings not yet hardened
        n["worstOpen"] = openfs[0]["sev"] if openfs else None
        n["residual"] = sum(r["w"] for r in openfs)       # residual (open) risk weight
        nf_by_id[n["id"]] = fs

    # transitive downstream reach per entry (BFS over edges)
    adj = defaultdict(list)
    for (s, d), w in edges.items():
        adj[s].append(d)
    reach, reach_edges = {}, {}
    for en in keep_entries:
        seen, se, st = set(), set(), [en]
        while st:
            x = st.pop()
            for y in adj.get(x, []):
                se.add((x, y))
                if y not in seen and y in PHASE:
                    seen.add(y)
                    st.append(y)
        reach[en] = sorted(seen)
        reach_edges[en] = [list(t) for t in se]

    # per-action danger profile: findings across the nodes its flow reaches
    danger = {}
    for en in keep_entries:
        prof = {"Critical": 0, "High": 0, "Medium": 0, "Low": 0, "Info": 0, "score": 0, "n": 0, "total": 0}
        for nid in reach[en]:
            for r in nf_by_id.get(nid, []):
                prof["total"] += 1
                if r["hard"]:            # hardened findings no longer count as flow risk
                    continue
                k = "Info" if r["sev"] in ("Informational", "Info") else r["sev"]
                prof[k] = prof.get(k, 0) + 1
                prof["score"] += r["w"]
                prof["n"] += 1
        danger[en] = prof

    out = {
        "cols": COLS,
        "nodes": nodes,
        "edges": [{"s": s, "d": d, "w": w} for (s, d), w in edges.items()],
        "reach": reach,
        "reach_edges": reach_edges,
        "danger": danger,
        "off_graph": off_graph,
    }
    (A / "call_graph.json").write_text(json.dumps(out))
    ni = sum(1 for n in nodes if not n["entry"])
    ne = sum(1 for n in nodes if n["entry"])
    hot = sorted([n for n in nodes if n["nf"]], key=lambda n: -n["danger"])[:8]
    print(f"call_graph.json — {len(nodes)} nodes ({ne} actions + {ni} functions), {len(out['edges'])} edges")
    print(f"  {off_graph} findings live off the execution graph (admin/periphery/emergent)")
    print("  hottest nodes:", ", ".join(f"{n['id']}({n['nf']},{n['worst']})" for n in hot))
    print("  danger by action:", ", ".join(f"{e}:{danger[e]['score']}" for e in sorted(danger, key=lambda e:-danger[e]['score'])[:6]))


if __name__ == "__main__":
    build()
