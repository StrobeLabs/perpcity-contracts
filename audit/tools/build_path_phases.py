#!/usr/bin/env python3
"""Classify each entry-point's execution trace into semantic lifecycle phases.

Reads audit/analysis/paths.json (per-entry-point AST-order step traces) and
findings.json, and emits audit/analysis/path_phases.json: for each entry point,
its steps bucketed into the 8 canonical position-lifecycle phases, denoised
(internal-call / StateLibrary / math dust dropped), each phase annotated with the
mechanisms that harden it and the findings that live there.
"""
import json
from pathlib import Path

ANALYSIS = Path(__file__).resolve().parent.parent / "analysis"

# ---- the canonical lifecycle phases (order = execution order) ----
PHASES = [
    ("guard",    "Guard",            "caller validation — params, deadline, reduce-only"),
    ("accrue",   "Accrue",           "funding / util / EMA checkpoint"),
    ("price",    "Price & mark",     "beacon index, price-impact band, mark"),
    ("execute",  "Swap / execute",   "AMM swap + tick traversal"),
    ("capacity", "OI & capacity",    "open interest + utilization"),
    ("settle",   "Fee & loss settle","swap/util fees, insurance, bad-debt waterfall"),
    ("gate",     "Health gate",      "margin ratios, health check"),
    ("transfer", "Margin transfer",  "payout / escrow / socialization"),
]
PHASE_ORDER = {k: i for i, (k, _, _) in enumerate(PHASES)}

# mechanism -> primary phase it hardens
MECH_PHASE = {
    "A": "price", "Y": "price", "G": "price", "I": "price",
    "J": "accrue", "Z": "accrue",
    "F": "execute", "W": "execute",
    "D": "capacity",
    "C": "settle", "E": "settle", "K": "settle", "M": "settle", "R": "settle",
    "B": "gate", "L": "gate", "H": "gate",
    "N": "transfer", "V": "transfer",
}
# validation status per mechanism (from the ledger)
MECH_STATUS = {m: "verified" for m in ["A", "Y", "B", "C", "D", "E", "F", "G", "I", "J", "N", "Z"]}
MECH_STATUS.update({m: "progress" for m in ["K", "L"]})
for m in ["H", "M", "O", "P", "Q", "R", "S", "T", "V", "W"]:
    MECH_STATUS.setdefault(m, "todo")

# ---- step -> phase classifier ----
# drop pure plumbing: internal call recursion + library/math externals with no state meaning
DROP_DETAIL = {
    "keccak256", "abi.encodePacked", "abi.encode", "abi.decode", "PoolId.unwrap",
    "Delta.wrap", "mulmod", "type", "StateLibrary.getSlot0",
}

def classify(step):
    ph = step.get("phase")
    kind = step.get("kind")
    d = (step.get("detail") or "")
    line = step.get("line") or 0

    # noise: internal call recursion and math/lib externals
    if d in DROP_DETAIL:
        return None
    if kind in ("internal", "call") and ph == "call" and "modules" not in d:
        return None

    dl = d.lower()

    # --- by revert name (a revert names the gate it guards) ---
    reverts = {
        "margintoolow": "guard", "zerodelta": "guard", "maxamtexceeded": "execute",
        "minamtunmet": "execute", "insufficientliquiditytofill": "execute",
        "priceimpacttoohigh": "price", "longutilizationexceeded": "capacity",
        "shortutilizationexceeded": "capacity", "marginratiotoolow": "gate",
        "nosystemfunds": "settle", "notliquidatable": "gate", "negativemargin": "gate",
    }
    if kind == "revert" and dl in reverts:
        return reverts[dl]

    # --- module reads name their phase ---
    if "beacon" in dl or "priceimpact" in dl or "pricing" in dl:
        return "price"
    if "marginratios" in dl:
        return "gate"
    if "modules.fees" in dl or "modules.funding" in dl:
        return "settle"

    # --- accrue / rate refresh ---
    if ph == "accrue" or "calcemas" in dl or "cumulativesaccrued" in dl or "refreshratesandemas" in dl \
       or "ratesandemasrefreshed" in dl:
        return "accrue"

    # --- swap / tick execution ---
    if ph in ("v4-call", "v4-unlock") or "swap" in dl or "tickscrossed" in dl:
        return "execute"

    # --- state writes -> phase by target ---
    if kind in ("write", "mutate", "delete") or ph == "state-write":
        if any(t in d for t in ("cumls.", "s.emas", "s.rates")):
            return "accrue"
        if "s.oi" in d or "s.cap" in d or "capacity" in dl:
            return "capacity"
        if "tickInfo.cumlFunding" in d:
            return "execute"
        if "feeFund" in d or "badDebt" in d or "insurance" in d:
            return "settle"
        if "totalMargin" in d:
            # totalMargin near transferMargin (~1113) = transfer; fee removal (~767) = settle
            return "transfer" if line >= 1100 else "settle"
        if "positions" in d or "takers" in d or "makers" in d or "nextPosId" in d:
            return "gate"
        return "settle"

    # --- payout / transfer ---
    if ph == "payout" or "transfermargin" in dl or "safetransfer" in dl or "payoutorescrow" in dl \
       or "margintransferred" in dl:
        # socializeLoss/LossSocialized inside transferMargin (line >=1100) vs fee path
        if "socializeloss" in dl or "losssocialized" in dl:
            return "transfer" if line >= 1100 else "settle"
        return "transfer"
    if "socializeloss" in dl or "losssocialized" in dl or "accountbaddebt" in dl or "baddebtaccounted" in dl:
        return "transfer" if line >= 1100 else "settle"

    # --- events by name ---
    if kind == "emit":
        emap = {
            "cumulativesaccrued": "accrue", "ratesandemasrefreshed": "accrue",
            "tickscrossed": "execute", "openinterestupdated": "capacity",
            "capacityupdated": "capacity", "losssocialized": "settle",
            "baddebtaccounted": "settle", "margintransferred": "transfer",
        }
        for key, ph2 in emap.items():
            if key in dl:
                return ph2
        return None  # position-lifecycle emits (TakerOpened etc.) are terminal noise

    if kind == "revert":
        return "guard"  # unmapped caller checks
    return None


def build():
    paths = json.loads((ANALYSIS / "paths.json").read_text())
    eps = paths["entry_points"] if isinstance(paths, dict) and "entry_points" in paths \
        else (paths if isinstance(paths, list) else list(paths.values()))
    findings = json.loads((ANALYSIS / "findings.json").read_text())
    frows = findings if isinstance(findings, list) else findings.get("findings", [])

    # finding -> mechanism (final): use plan_input members (authoritative A–Y mapping)
    plan = json.loads((ANALYSIS / "plan_input.json").read_text())
    uid_mech = {}
    for m in plan:
        for f in m["members"]:
            uid_mech[f["uid"]] = m["id"]
    # reattributions discovered during validation (override the plan)
    uid_mech.update({
        "rd3-H-02": "A", "rd3-H-04": "D", "rd3-H-08": "A",
        "rd3-M-11": "G", "rd3-L-09": "G", "rd1-M-06": "CG",
    })

    out = {"phases": [{"key": k, "label": l, "desc": d} for k, l, d in PHASES], "entries": []}
    for e in eps:
        buckets = {k: [] for k, _, _ in PHASES}
        for s in e.get("steps", []):
            ph = classify(s)
            if ph is None:
                continue
            buckets[ph].append({
                "seq": s["seq"], "kind": s.get("kind"), "detail": s.get("detail"),
                "line": s.get("line"), "file": (s.get("file") or "").split("/")[-1],
            })
        active = [k for k, _, _ in PHASES if buckets[k]]
        # mechanisms per active phase
        phase_mechs = {k: sorted({m for m, p in MECH_PHASE.items() if p == k}) for k in active}
        out["entries"].append({
            "name": e["name"], "contract": e.get("contract"),
            "mutability": e.get("mutability"), "crosses_unlock": e.get("crosses_unlock"),
            "reads": len(e.get("state_reads", [])), "writes": len(e.get("state_writes", [])),
            "module_calls": e.get("module_calls", []),
            "active": active,
            "buckets": buckets,
            "phase_mechs": phase_mechs,
        })
    (ANALYSIS / "path_phases.json").write_text(json.dumps(out, indent=1))
    # summary
    core = ["openTaker", "adjustTaker", "liquidateTaker", "backstopTaker", "openMaker", "adjustMaker"]
    print("wrote path_phases.json —", len(out["entries"]), "entries")
    for e in out["entries"]:
        if e["name"] in core:
            counts = " ".join(f"{k}:{len(e['buckets'][k])}" for k in e["active"])
            print(f"  {e['name']:<16} active[{len(e['active'])}]: {counts}")


if __name__ == "__main__":
    build()
