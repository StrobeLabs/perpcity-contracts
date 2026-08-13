#!/usr/bin/env python3
"""The validation layer: mechanism status + per-finding disposition.

Single source of truth reconciling everything the rework validated (the ledger).
Emits audit/analysis/validation.json for the Atlas (Root-causes badges, Findings
status facet) and the trace-view risk overlay (per-finding FIX / ACCEPT / OPEN).
"""
import json
from pathlib import Path

A = Path(__file__).resolve().parent.parent / "analysis"

# ---- mechanisms (from mechanism-ledger.md) ----
MECH = {
    "A": ("Manipulation-resistant risk pricing", "verified", "rework/verify-A", "184/184", "A_Y.md"),
    "Y": ("Index-anchored price-impact band", "verified", "rework/verify-A", "184/184", "A_Y.md"),
    "B": ("Initial-margin gate keyed on exposure change", "verified", "rework/verify-B", "182/182", "B.md"),
    "C": ("Solvency-ledger consistency", "verified", "rework/verify-C", "182/182", "C.md"),
    "D": ("Executable capacity", "verified", "rework/verify-D", "183/183", "D.md"),
    "E": ("Fee basis, config validation, rounding", "verified", "rework/verify-E", "182/182", "E.md"),
    "F": ("Tick-traversal & maker/dust accounting", "verified", "rework/verify-F", "182/182", "F.md"),
    "G": ("Beacon liveness & index-domain validation", "verified", "rework/verify-G-I", "182/182", "G_I.md"),
    "I": ("AMM-spot integrity", "verified", "rework/verify-G-I", "182/182", "G_I.md"),
    "J": ("Checkpointed accrual at boundaries", "verified", "rework/verify-J", "182/182", "J.md"),
    "K": ("Swap-fee insolvency waterfall", "verified", "rework/verify-K-L", "182/182", "K_L.md"),
    "L": ("Cost/loss-inclusive valuation", "verified", "rework/verify-K-L", "182/182", "K_L.md"),
    "N": ("Unblockable liquidation fallback", "verified", "rework/verify-N", "182/182", "N.md"),
    "Z": ("Funding magnitude clamp", "verified", "rework/verify-Z", "188/188", "Z.md"),
    "H": ("Maker->taker conversion parity", "verified", "rework/verify-H", "184/184", "H.md"),
    "M": ("Type-boundary arithmetic", "verified", "rework/verify-M-R", "183/183", "M_R.md"),
    "O": ("Module trust surface", "verified", "rework/verify-O-P", "182/182", "O_P.md"),
    "P": ("Timelock lifecycle", "verified", "rework/verify-O-P", "182/182", "O_P.md"),
    "Q": ("Metadata / view surface", "verified", "rework/verify-Q-V-W", "186/186", "Q_V_W.md"),
    "R": ("Event fidelity", "verified", "rework/verify-M-R", "183/183", "M_R.md"),
    "S": ("Deployment / env config", "verified", "rework/verify-S-T", "182/182", "S_T.md"),
    "T": ("Permissionless pool init", "verified", "rework/verify-S-T", "182/182", "S_T.md"),
    "V": ("NFT self-transfer approvals", "verified", "rework/verify-Q-V-W", "186/186", "Q_V_W.md"),
    "W": ("Swap/open-path work bounds", "verified", "rework/verify-Q-V-W", "186/186", "Q_V_W.md"),
}
PAIRING = {"A": "Y", "Y": "A", "G": "I", "I": "G", "K": "L", "L": "K"}
NAMED = {
    "Funding-settlement symmetry": ("poc", "rework/probe-funding-symmetry", "lessons.md",
                                    "Consistent funding-leg rounding + belowX96->withinX96 handoff (rw-01)"),
    "Caller guards": ("todo", "", "A_Y.md",
                      "Caller-side execution guards (A's Change 4): rd2-H-03, rd3-H-01, rd3-L-16, rd1-M-06"),
    "Eager loss realization": ("open", "rework/verify-K-L", "K_L.md",
                               "Settle losses before an exit is paid: rd2-M-01, rd1-M-18"),
}

# ---- finding reattributions (final mechanism overrides the plan) ----
REATTR = {"rd3-H-02": "A", "rd3-H-04": "D", "rd3-H-08": "A", "rd3-M-11": "G", "rd3-L-09": "G",
          "rd1-M-06": "Caller guards", "rd2-H-03": "Caller guards", "rd3-H-01": "Caller guards",
          "rd3-L-16": "Caller guards", "rd2-M-01": "Eager loss realization",
          "rd1-M-18": "Eager loss realization", "rd2-L-07": "B"}
# corrects plan_input.json double-listings (last-wins picked the wrong cluster) — NOT real reattributions
PRIMARY = {"rd2-M-05": "C", "rd2-M-06": "C", "rd3-M-02b": "G", "rd3-L-09": "J", "rd1-L-09": "L"}
DUP = {"rd2-L-10": "rd3-L-07", "rd2-I-17": "rd3-M-16", "rd3-M-14": "rd1-M-17"}

# ---- explicit dispositions from the writeups (default = FIX for a verified mechanism) ----
ACCEPT = {  # accepted, not code-fixed (trusted-config / documented dust / periphery)
    "rd3-M-08", "rd3-L-14", "rd3-L-15", "rd2-L-09", "rd3-L-10", "rd3-L-02", "rd1-L-07", "rd3-I-04",
    "rd3-I-13", "rd3-I-14", "rd3-I-09", "rd3-I-21", "rd3-I-23", "rd2-I-12",  # E
    "rd2-I-10", "rd2-L-10",  # F
    "rd2-L-08",  # K
    "rd2-I-01", "rd3-M-11", "rd3-L-09",  # G/I residuals accepted on-branch
    "rd3-M-09", "rd1-I-02", "rd3-I-07",  # A — inherent MEV / informational
    "rd2-I-06",  # J — switch-first util-mark residual
    "rd1-L-06",  # O — registry enforcement is permissionless-by-design policy, not a fix (NatSpec strengthened)
    "rd1-L-03",  # S — hardcoded POOL_MANAGER/USDC constants; per-chain build profile, not a logic refactor
    "rd3-I-06", "rd3-I-01", "rd3-I-24",  # M — unreachable-magnitude wraps (trusted 6-dec bound / self-harm)
    "rd3-I-25",  # Q — malformed-UTF-8 names: off-chain consumer concern; metadata documented as untrusted bytes
    "rd2-I-09",  # W — tick-spam swap gas: economically bounded, client-acknowledged; a hard cap bricks deep swaps
}
OPEN = {  # real, not yet closed
    "rd2-H-03", "rd3-H-01", "rd3-L-16", "rd1-M-06",  # Caller guards
    "rd2-M-01", "rd1-M-18",  # Eager loss realization
    "rd3-H-02",  # closed only with A's same-block guard (verified but attribution notes residual)
}
POC_REWORKED = {"rd1-H-05", "rd2-H-01", "rd3-H-09", "rd2-H-04", "rd2-C-02", "rd1-H-11"}


def build():
    plan = json.loads((A / "plan_input.json").read_text())
    repro = json.loads((A / "repro_results.json").read_text()) if (A / "repro_results.json").exists() else {}
    uid_planmech, uid_meta = {}, {}
    for m in plan:
        for f in m["members"]:
            uid_planmech[f["uid"]] = m["id"]
            uid_meta[f["uid"]] = {"sev": f.get("severity"), "title": f.get("title")}
    for uid, mid in PRIMARY.items():   # override plan_input last-wins for double-listed findings
        if uid in uid_planmech:
            uid_planmech[uid] = mid

    findings = {}
    for uid, planmech in uid_planmech.items():
        final = REATTR.get(uid, planmech)
        mech_status = MECH.get(final, ("", "todo"))[1] if final in MECH else \
            (NAMED.get(final, ("", "todo"))[0] if final in NAMED else "todo")
        if uid in OPEN:
            disp = "open"
        elif uid in ACCEPT:
            disp = "accept"
        elif mech_status == "verified":
            disp = "fix"
        elif mech_status in ("poc", "open"):
            disp = "open"
        else:
            disp = "pending"
        if uid in DUP and disp == "fix":
            disp = "duplicate"
        r = repro.get(uid) or {}
        findings[uid] = {
            "plan_mech": planmech, "final_mech": final, "disposition": disp,
            "verified": mech_status == "verified" and disp == "fix",
            "reattributed_from": planmech if final != planmech else None,
            "duplicate_of": DUP.get(uid),
            "poc": bool(r.get("outcome") == "reproduced" or uid in POC_REWORKED),
            "sev": uid_meta[uid]["sev"],
        }

    mechs = {}
    for mid, (name, status, branch, suite, doc) in MECH.items():
        fixed = [u for u, f in findings.items() if f["final_mech"] == mid and f["disposition"] == "fix"]
        acc = [u for u, f in findings.items() if f["final_mech"] == mid and f["disposition"] == "accept"]
        mechs[mid] = {"name": name, "status": status, "branch": branch, "suite": suite,
                      "writeup": doc, "pair": PAIRING.get(mid), "n_fix": len(fixed), "n_accept": len(acc)}
    named = {k: {"name": k, "status": v[0], "branch": v[1], "writeup": v[2], "scope": v[3]}
             for k, v in NAMED.items()}
    emergent = {
        "rw-01": {"title": "Funding-settlement asymmetry", "sev": "High", "status": "poc",
                  "home": "Funding-settlement symmetry", "branch": "rework/probe-funding-symmetry"},
        "rw-02": {"title": "Unenforced funding-magnitude cap", "sev": "High", "status": "verified",
                  "home": "Z", "branch": "rework/verify-Z"},
        "rw-03": {"title": "maxPremiumRatio vs delta dependency", "sev": "Low-Med", "status": "poc",
                  "home": "A", "branch": "rework/probe-premium-delta"},
    }
    out = {"mechanisms": mechs, "named": named, "findings": findings, "emergent": emergent,
           "counts": {"verified": sum(1 for m in mechs.values() if m["status"] == "verified"),
                      "fix": sum(1 for f in findings.values() if f["disposition"] == "fix"),
                      "accept": sum(1 for f in findings.values() if f["disposition"] == "accept"),
                      "open": sum(1 for f in findings.values() if f["disposition"] == "open")}}
    (A / "validation.json").write_text(json.dumps(out, indent=1))
    c = out["counts"]
    print(f"validation.json — {c['verified']} mechs verified · {c['fix']} FIX · {c['accept']} ACCEPT · {c['open']} OPEN")
    print("  reattributed:", sum(1 for f in findings.values() if f["reattributed_from"]),
          "· dups:", len(DUP), "· with PoC:", sum(1 for f in findings.values() if f["poc"]))


if __name__ == "__main__":
    build()
