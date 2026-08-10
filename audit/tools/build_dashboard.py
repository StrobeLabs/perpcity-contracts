#!/usr/bin/env python3
"""Generate the self-contained findings dashboard from the normalized dataset.

Reads audit/analysis/findings.json + clusters.json and writes
audit/analysis/dashboard.html with the data embedded, so the page works
offline and can be published as an artifact without any external requests.
"""

from __future__ import annotations

import json
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ANALYSIS = REPO / "audit" / "analysis"

KEEP = (
    "uid round id title severity category client_status location scope nature "
    "baseline_applicability feature cluster one_line confidence notes duplicate_of "
    "seam_class md_path"
).split()

# Kinds worth showing in the Paths trace ribbon; the rest (internal plumbing) are elided.
STEP_KINDS = {"external", "write", "require", "emit", "revert", "call", "delete", "mutate"}


def _uid_to_region(regions: dict) -> dict:
    """Invert regions.json so every mapped finding carries its execution region."""
    m = {}
    for r in regions["regions"]:
        for f in r.get("findings", []):
            m[f["uid"]] = r["key"]
    return m


def _merge_entry_points(paths: dict, regions: dict) -> list:
    """One record per entry point: static detail (paths.json) + region signature (regions.json)."""
    by_name = {e["entry"]: e for e in regions["entry_points"]}
    out = []
    for ep in paths["entry_points"]:
        rr = by_name.get(ep["name"], {})
        steps = [
            {"p": s.get("phase"), "k": s["kind"], "d": s["detail"][:70], "x": s["depth"]}
            for s in ep["steps"] if s["kind"] in STEP_KINDS
        ]
        out.append({
            "name": ep["name"],
            "contract": ep["contract"],
            "file": ep["file"],
            "line": ep["line"],
            "mutability": ep["mutability"],
            "regions": rr.get("regions", []),
            "spine_reach": rr.get("spine_reach"),
            "crosses_unlock": ep["crosses_unlock"],
            "tested": rr.get("tested", False),
            "reads": ep["state_reads"],
            "writes": ep["state_writes"],
            "seams": ep["module_calls"],
            "reverts": ep["reverts"],
            "events": ep["events"],
            "steps": steps,
        })
    # Contract order: Perp trading entry points first, then factory/registry/token.
    order = {"Perp": 0, "PerpFactory": 1, "ModuleRegistry": 2, "AccountingToken": 3}
    out.sort(key=lambda e: (order.get(e["contract"], 9), e["name"]))
    return out


def build_payload() -> dict:
    findings = json.loads((ANALYSIS / "findings.json").read_text(encoding="utf-8"))
    clusters = json.loads((ANALYSIS / "clusters.json").read_text(encoding="utf-8"))
    regions = json.loads((ANALYSIS / "regions.json").read_text(encoding="utf-8"))
    paths = json.loads((ANALYSIS / "paths.json").read_text(encoding="utf-8"))
    traces = json.loads((ANALYSIS / "traces.json").read_text(encoding="utf-8"))
    repro_path = ANALYSIS / "repro_results.json"
    repro = json.loads(repro_path.read_text(encoding="utf-8")) if repro_path.exists() else {}
    recl_path = ANALYSIS / "reclustered.json"
    recl = json.loads(recl_path.read_text(encoding="utf-8")) if recl_path.exists() else {}
    cmap_path = ANALYSIS / "commit_map.json"
    cmap = json.loads(cmap_path.read_text(encoding="utf-8")) if cmap_path.exists() else {}

    uid_region = _uid_to_region(regions)
    # uid -> revised root-mechanism id/label (first membership is primary; a few findings split).
    uid_mech = {}
    for c in recl.get("clusters", []):
        for u in c.get("member_uids", []):
            uid_mech.setdefault(u, (c["id"], c["label"]))

    rows = []
    for f in findings:
        row = {k: f.get(k, "") for k in KEEP}
        row["region"] = uid_region.get(f["uid"], "")
        mid = uid_mech.get(f["uid"])
        row["mechanism"] = f"{mid[0]} · {mid[1]}" if mid else ""
        row["mech_id"] = mid[0] if mid else ""
        rp = repro.get(f["uid"])
        if rp:
            row["repro"] = "reproduced" if rp["outcome"] == "reproduced" else "not reproduced"
            row["repro_test"] = rp.get("test_name", "")
            row["repro_evidence"] = rp.get("forge_evidence", "")
            row["root"] = rp.get("root_name", "")
        else:
            row["repro"] = ""
        # Trim the longest free-text field; the full body is one click away on disk.
        if len(row["notes"]) > 600:
            row["notes"] = row["notes"][:600].rstrip() + "…"
        rows.append(row)

    used = {f.get("cluster", "") for f in findings}
    cl = [c for c in clusters if c["label"] in used]

    tested_names = {e["entry"].split(".")[-1] for e in traces["entry_points"]}

    return {
        "findings": rows,
        "clusters": cl,
        "regions": {
            "summary": regions["summary"],
            "spine": regions["spine"],
            "rows": regions["regions"],
            "collapse": regions["collapse_candidates"],
            "chokepoints": regions["chokepoints"][:16],
            "split": regions["cluster_region_split"],
            "unmapped": regions["unmapped_findings"],
        },
        "entry_points": _merge_entry_points(paths, regions),
        "coverage": {
            "total": len(paths["entry_points"]),
            "tested": len(tested_names),
            "tests_run": traces["tests_run"],
        },
        "rootcauses": {
            "headline": recl.get("headline", ""),
            "defs": recl.get("mechanisms", []),
            "clusters": recl.get("clusters", []),
            "old_to_new": recl.get("old_to_new", []),
        },
        "remediations": {
            "git": cmap.get("git", {}),
            "mech_labels": cmap.get("mech_labels", {}),
            "commits": cmap.get("commits", []),
            "unmerged": cmap.get("unmerged", {}),
        },
    }


CSS = """
:root{
  --ground:#FBFBFC; --surface:#FFFFFF; --surface-2:#F4F6F8; --raised:#FFFFFF;
  --ink:#12161C; --ink-2:#3D4754; --ink-3:#5A6472; --ink-4:#8A94A2;
  --line:#E3E7EC; --line-2:#CFD6DE;
  --accent:#0E7C86; --accent-ink:#FFFFFF; --accent-wash:#E4F2F3; --accent-line:#9CCBCF;
  --crit:#A81E12; --high:#C1571A; --med:#9A7015; --low:#4A6B8A; --info:#6B7280;
  --crit-wash:#F9E7E5; --high-wash:#FBEDE2; --med-wash:#F7F0DE; --low-wash:#E9EFF5; --info-wash:#EEF0F3;
  --shadow:0 1px 2px rgba(18,22,28,.06),0 8px 24px rgba(18,22,28,.06);
  --mono:ui-monospace,"SF Mono",SFMono-Regular,"JetBrains Mono",Menlo,Consolas,"Liberation Mono",monospace;
  --sans:ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;
}
@media (prefers-color-scheme:dark){
  :root{
    --ground:#0C1014; --surface:#141A21; --surface-2:#1A222B; --raised:#1B232C;
    --ink:#E6EAF0; --ink-2:#C3CCD7; --ink-3:#8B97A6; --ink-4:#69747F;
    --line:#232C36; --line-2:#2F3A46;
    --accent:#3DBFC9; --accent-ink:#07222A; --accent-wash:#123039; --accent-line:#2A6E77;
    --crit:#F2685C; --high:#F0904A; --med:#D9B14A; --low:#7FA8CC; --info:#9AA5B1;
    --crit-wash:#2E1614; --high-wash:#2C1D12; --med-wash:#28220F; --low-wash:#15212B; --info-wash:#1B2027;
    --shadow:0 1px 2px rgba(0,0,0,.5),0 8px 28px rgba(0,0,0,.4);
  }
}
:root[data-theme="dark"]{
  --ground:#0C1014; --surface:#141A21; --surface-2:#1A222B; --raised:#1B232C;
  --ink:#E6EAF0; --ink-2:#C3CCD7; --ink-3:#8B97A6; --ink-4:#69747F;
  --line:#232C36; --line-2:#2F3A46;
  --accent:#3DBFC9; --accent-ink:#07222A; --accent-wash:#123039; --accent-line:#2A6E77;
  --crit:#F2685C; --high:#F0904A; --med:#D9B14A; --low:#7FA8CC; --info:#9AA5B1;
  --crit-wash:#2E1614; --high-wash:#2C1D12; --med-wash:#28220F; --low-wash:#15212B; --info-wash:#1B2027;
  --shadow:0 1px 2px rgba(0,0,0,.5),0 8px 28px rgba(0,0,0,.4);
}
:root[data-theme="light"]{
  --ground:#FBFBFC; --surface:#FFFFFF; --surface-2:#F4F6F8; --raised:#FFFFFF;
  --ink:#12161C; --ink-2:#3D4754; --ink-3:#5A6472; --ink-4:#8A94A2;
  --line:#E3E7EC; --line-2:#CFD6DE;
  --accent:#0E7C86; --accent-ink:#FFFFFF; --accent-wash:#E4F2F3; --accent-line:#9CCBCF;
  --crit:#A81E12; --high:#C1571A; --med:#9A7015; --low:#4A6B8A; --info:#6B7280;
  --crit-wash:#F9E7E5; --high-wash:#FBEDE2; --med-wash:#F7F0DE; --low-wash:#E9EFF5; --info-wash:#EEF0F3;
  --shadow:0 1px 2px rgba(18,22,28,.06),0 8px 24px rgba(18,22,28,.06);
}
*{box-sizing:border-box}
body{margin:0;background:var(--ground);color:var(--ink);font-family:var(--sans);
  font-size:14px;line-height:1.5;-webkit-font-smoothing:antialiased;overflow-x:hidden}
h1,h2,h3{margin:0;text-wrap:balance;font-weight:620;letter-spacing:-.011em}
button{font:inherit;color:inherit;background:none;border:none;cursor:pointer}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:3px}
.num{font-family:var(--mono);font-variant-numeric:tabular-nums}
.eyebrow{font-family:var(--mono);font-size:10.5px;letter-spacing:.1em;text-transform:uppercase;color:var(--ink-4)}

/* ---- masthead ---- */
.masthead{border-bottom:1px solid var(--line);background:var(--surface);
  padding:18px 24px;display:flex;align-items:baseline;gap:18px;flex-wrap:wrap}
.masthead h1{font-size:17px}
.masthead .sub{color:var(--ink-3);font-size:13px}
.masthead .spacer{flex:1}
.viewtabs{display:flex;gap:2px;background:var(--surface-2);padding:3px;border-radius:7px}
.viewtabs button{padding:5px 13px;border-radius:5px;font-size:12.5px;font-weight:560;color:var(--ink-3)}
.viewtabs button[aria-selected="true"]{background:var(--raised);color:var(--ink);box-shadow:var(--shadow)}

/* ---- funnel ---- */
.funnel{display:flex;align-items:stretch;gap:0;flex-wrap:wrap;
  border-bottom:1px solid var(--line);background:var(--surface)}
.fstep{padding:13px 22px;border-right:1px solid var(--line);min-width:132px}
.fstep:last-child{border-right:none}
.fstep .v{font-family:var(--mono);font-size:23px;font-variant-numeric:tabular-nums;
  letter-spacing:-.02em;line-height:1.15}
.fstep .k{font-family:var(--mono);font-size:10.5px;letter-spacing:.08em;
  text-transform:uppercase;color:var(--ink-4);margin-top:3px}
.fstep.drop .v{color:var(--ink-4)}
.fstep.term{background:var(--accent-wash)}
.fstep.term .v{color:var(--accent)}
.fstep.term .k{color:var(--accent)}

/* ---- shell ---- */
.shell{display:grid;grid-template-columns:236px minmax(0,1fr);align-items:start}
@media (max-width:900px){.shell{grid-template-columns:1fr}}
.rail{border-right:1px solid var(--line);background:var(--surface);
  padding:16px 14px 40px;position:sticky;top:0;max-height:100vh;overflow-y:auto}
@media (max-width:900px){.rail{position:static;max-height:none;border-right:none;border-bottom:1px solid var(--line)}}
.searchbox{width:100%;padding:7px 10px;border:1px solid var(--line-2);border-radius:6px;
  background:var(--ground);color:var(--ink);font-family:var(--mono);font-size:12px;margin-bottom:14px}
.searchbox::placeholder{color:var(--ink-4)}
.presets{display:flex;flex-direction:column;gap:4px;margin-bottom:18px}
.preset{text-align:left;padding:6px 9px;border-radius:6px;font-size:12.5px;color:var(--ink-2);
  border:1px solid transparent}
.preset:hover{background:var(--surface-2)}
.preset[aria-pressed="true"]{background:var(--accent-wash);color:var(--accent);
  border-color:var(--accent-line);font-weight:560}
.facet{margin-bottom:15px}
.facet h3{font-family:var(--mono);font-size:10.5px;letter-spacing:.08em;text-transform:uppercase;
  color:var(--ink-4);margin-bottom:6px}
.opt{display:flex;align-items:center;gap:7px;width:100%;padding:3.5px 7px;border-radius:5px;
  font-size:12.5px;color:var(--ink-2);text-align:left}
.opt:hover{background:var(--surface-2)}
.opt[aria-pressed="true"]{background:var(--accent-wash);color:var(--accent);font-weight:560}
.opt .lbl{flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.opt .ct{font-family:var(--mono);font-size:11px;font-variant-numeric:tabular-nums;color:var(--ink-4)}
.opt[aria-pressed="true"] .ct{color:var(--accent)}
.clearbtn{font-size:11.5px;color:var(--ink-3);text-decoration:underline;padding:2px 0}

/* ---- main ---- */
.main{min-width:0;padding:0 0 60px}
.statusbar{display:flex;align-items:center;gap:14px;padding:11px 22px;
  border-bottom:1px solid var(--line);background:var(--surface);position:sticky;top:0;z-index:5;flex-wrap:wrap}
.count{font-family:var(--mono);font-size:12.5px;font-variant-numeric:tabular-nums;color:var(--ink-3)}
.count b{color:var(--ink);font-weight:620}
.sevbar{display:flex;height:7px;border-radius:4px;overflow:hidden;flex:1;min-width:120px;max-width:340px;
  background:var(--surface-2)}
.sevbar i{display:block}
.sevkey{display:flex;gap:11px;flex-wrap:wrap}
.sevkey span{font-family:var(--mono);font-size:11px;font-variant-numeric:tabular-nums;color:var(--ink-3);
  display:flex;align-items:center;gap:4px}
.dot{width:7px;height:7px;border-radius:2px;display:inline-block}

.tablewrap{overflow-x:auto}
table{width:100%;border-collapse:collapse;min-width:760px}
thead th{position:sticky;top:0;background:var(--ground);z-index:1;
  font-family:var(--mono);font-size:10.5px;letter-spacing:.07em;text-transform:uppercase;
  color:var(--ink-4);font-weight:500;text-align:left;padding:9px 10px;border-bottom:1px solid var(--line-2);
  white-space:nowrap;cursor:pointer;user-select:none}
thead th:hover{color:var(--ink-2)}
thead th .ar{opacity:.55}
tbody tr{border-bottom:1px solid var(--line);cursor:pointer}
tbody tr:hover{background:var(--surface-2)}
tbody tr[aria-selected="true"]{background:var(--accent-wash)}
td{padding:9px 10px;vertical-align:top}
td.uid{font-family:var(--mono);font-size:11.5px;white-space:nowrap;color:var(--ink-3);
  border-left:3px solid var(--sv);padding-left:11px}
td.ttl{min-width:220px}
td.ttl .t{font-weight:560;line-height:1.35}
td.ttl .o{color:var(--ink-3);font-size:12.5px;margin-top:2px;line-height:1.4}
td.meta{font-family:var(--mono);font-size:11px;color:var(--ink-3);white-space:nowrap}
.sev{font-family:var(--mono);font-size:10.5px;letter-spacing:.05em;text-transform:uppercase;
  font-weight:600;padding:1.5px 6px;border-radius:3px;background:var(--sv-wash);color:var(--sv);white-space:nowrap}
.tag{display:inline-block;font-family:var(--mono);font-size:10.5px;padding:1.5px 6px;border-radius:3px;
  background:var(--surface-2);color:var(--ink-3);border:1px solid var(--line);white-space:nowrap}
.tag.dup{background:var(--info-wash);color:var(--info);border-color:transparent}
.tag.repro{background:var(--accent-wash);color:var(--accent);border-color:var(--accent-line)}
.drawer .repro{border-left:3px solid var(--accent);background:var(--accent-wash);padding:10px 13px;
  border-radius:7px;margin-bottom:15px;font-size:12.5px;color:var(--ink-2);line-height:1.55}
.drawer .repro b{color:var(--accent);font-family:var(--mono);font-size:10px;letter-spacing:.06em;
  text-transform:uppercase;display:block;margin-bottom:4px}
.drawer .repro .tn{font-family:var(--mono);font-size:11px;color:var(--ink-3);word-break:break-all}
.empty{padding:56px 24px;text-align:center;color:var(--ink-3)}

/* ---- clusters ---- */
.clusters{padding:20px 22px;display:grid;gap:13px;grid-template-columns:repeat(auto-fill,minmax(330px,1fr))}
.card{border:1px solid var(--line);border-radius:9px;background:var(--surface);padding:15px 16px;
  box-shadow:var(--shadow)}
.card h3{font-size:14.5px;margin-bottom:3px}
.card .n{font-family:var(--mono);font-size:11.5px;color:var(--ink-4);font-variant-numeric:tabular-nums}
.card .mix{display:flex;height:5px;border-radius:3px;overflow:hidden;margin:9px 0 10px;background:var(--surface-2)}
.card .mix i{display:block}
.card p{margin:0 0 9px;font-size:12.5px;color:var(--ink-2);line-height:1.5}
.card .fix{font-size:12.5px;line-height:1.5;padding:9px 11px;border-radius:6px;
  background:var(--accent-wash);color:var(--ink-2);border-left:2px solid var(--accent)}
.card .fix b{font-family:var(--mono);font-size:10px;letter-spacing:.08em;text-transform:uppercase;
  color:var(--accent);display:block;margin-bottom:3px;font-weight:600}
.card button.open{margin-top:10px;font-size:12px;color:var(--accent);font-weight:560}

/* ---- drawer ---- */
.scrim{position:fixed;inset:0;background:rgba(12,16,20,.34);z-index:20;opacity:0;pointer-events:none;
  transition:opacity .16s ease}
.scrim.on{opacity:1;pointer-events:auto}
.drawer{position:fixed;top:0;right:0;height:100%;width:min(452px,94vw);background:var(--surface);
  border-left:1px solid var(--line);z-index:21;transform:translateX(100%);transition:transform .2s cubic-bezier(.32,.72,0,1);
  overflow-y:auto;padding:20px 22px 60px;box-shadow:var(--shadow)}
.drawer.on{transform:none}
@media (prefers-reduced-motion:reduce){.drawer,.scrim{transition:none}}
.drawer .close{position:absolute;top:14px;right:16px;font-size:19px;color:var(--ink-4);line-height:1}
.drawer .close:hover{color:var(--ink)}
.drawer h2{font-size:16px;margin:9px 0 10px;padding-right:26px;line-height:1.32}
.drawer .duid{font-family:var(--mono);font-size:11.5px;color:var(--ink-3)}
.drawer .lead{font-size:13.5px;color:var(--ink-2);line-height:1.55;margin:0 0 15px;
  padding-bottom:15px;border-bottom:1px solid var(--line)}
.kv{display:grid;grid-template-columns:112px minmax(0,1fr);gap:5px 12px;margin-bottom:15px;font-size:12.5px}
.kv dt{font-family:var(--mono);font-size:10.5px;letter-spacing:.07em;text-transform:uppercase;
  color:var(--ink-4);padding-top:2px}
.kv dd{margin:0;color:var(--ink-2);word-break:break-word}
.drawer .sec{font-family:var(--mono);font-size:10.5px;letter-spacing:.08em;text-transform:uppercase;
  color:var(--ink-4);margin:0 0 6px}
.drawer .notes{font-size:12.5px;color:var(--ink-2);line-height:1.55;background:var(--surface-2);
  padding:11px 13px;border-radius:7px;margin-bottom:15px;white-space:pre-wrap}
.drawer code{font-family:var(--mono);font-size:11.5px;background:var(--surface-2);padding:1px 4px;border-radius:3px}
.drawer .path{font-family:var(--mono);font-size:11px;color:var(--ink-3);word-break:break-all}

/* ---- shared: region chips ---- */
.rchip{display:inline-flex;align-items:center;gap:5px;font-family:var(--mono);font-size:10.5px;
  padding:2px 7px;border-radius:20px;background:var(--rc-wash,var(--surface-2));color:var(--rc,var(--ink-3));
  border:1px solid var(--rc-line,var(--line));white-space:nowrap}
.rdot{width:7px;height:7px;border-radius:50%;background:var(--rc,var(--ink-4));flex:none}

/* ---- regions view ---- */
.regionwrap{padding:26px 24px;max-width:1120px;margin:0 auto}
.rlede{max-width:720px;margin:0 0 20px;color:var(--ink-2);font-size:13.5px;line-height:1.6}
.rlede b{color:var(--ink)}
.rgrid{display:grid;gap:14px;grid-template-columns:repeat(auto-fill,minmax(360px,1fr))}
.rcard{border:1px solid var(--line);border-radius:11px;background:var(--surface);overflow:hidden;
  box-shadow:var(--shadow);border-top:3px solid var(--rc,var(--accent))}
.rcard .hd{padding:14px 16px 12px}
.rcard .hd .top{display:flex;align-items:center;gap:8px;margin-bottom:5px}
.rcard h3{font-size:15px}
.rcard .who{font-family:var(--mono);font-size:10.5px;color:var(--ink-4);margin-left:auto;text-align:right}
.rcard .bl{font-size:12.5px;color:var(--ink-2);line-height:1.5;margin:0}
.rcard .band{display:flex;height:6px;background:var(--surface-2)}
.rcard .band i{display:block}
.rcard .ft{display:flex;align-items:center;gap:14px;padding:10px 16px;border-top:1px solid var(--line);
  background:var(--surface-2);flex-wrap:wrap}
.rcard .stat{display:flex;flex-direction:column;gap:1px}
.rcard .stat .n{font-family:var(--mono);font-size:16px;font-variant-numeric:tabular-nums;letter-spacing:-.02em;line-height:1}
.rcard .stat .l{font-family:var(--mono);font-size:9.5px;letter-spacing:.06em;text-transform:uppercase;color:var(--ink-4)}
.rcard .flags{margin-left:auto;display:flex;gap:6px;flex-wrap:wrap;justify-content:flex-end}
.pill{font-family:var(--mono);font-size:9.5px;letter-spacing:.05em;text-transform:uppercase;font-weight:600;
  padding:2px 7px;border-radius:20px}
.pill.mand{background:var(--accent);color:var(--accent-ink)}
.pill.choke{background:var(--high-wash);color:var(--high);border:1px solid var(--high)}
.rcard .findlink{width:100%;text-align:left;padding:8px 16px;font-size:12px;color:var(--accent);
  font-weight:560;border-top:1px solid var(--line)}
.rcard .findlink:hover{background:var(--accent-wash)}

/* collapse-candidate leaderboard */
.collapse{margin:26px 0 8px}
.collapse h2{font-size:14px;margin-bottom:4px}
.collapse .sub{color:var(--ink-3);font-size:12.5px;margin-bottom:14px;max-width:680px;line-height:1.55}
.crow{display:grid;grid-template-columns:150px 1fr 78px;align-items:center;gap:14px;padding:9px 0;
  border-bottom:1px solid var(--line)}
.crow .lbl{display:flex;align-items:center;gap:8px;font-weight:560;font-size:13px}
.crow .meter{height:12px;border-radius:6px;background:var(--surface-2);overflow:hidden;position:relative}
.crow .meter i{display:block;height:100%;background:var(--rc,var(--accent))}
.crow .val{font-family:var(--mono);font-size:12px;text-align:right;color:var(--ink-2)}
.crow .why{font-family:var(--mono);font-size:10px;color:var(--ink-4);margin-top:2px}

/* taxonomy-tension table */
.split{margin:30px 0 8px}
.split h2{font-size:14px;margin-bottom:4px}
.split .sub{color:var(--ink-3);font-size:12.5px;margin-bottom:14px;max-width:680px;line-height:1.55}
.splitrow{display:flex;align-items:center;gap:10px;padding:8px 0;border-bottom:1px solid var(--line);flex-wrap:wrap}
.splitrow .cn{font-size:12.5px;color:var(--ink-2);min-width:230px;flex:1}
.splitrow .rs{display:flex;gap:5px;flex-wrap:wrap}

/* ---- root causes view ---- */
.rcwrap{padding:26px 24px;max-width:1120px;margin:0 auto}
.rchead{margin:0 0 26px}
.rchead .eyebrow{margin-bottom:12px}
.rchead .big{font-size:14px;line-height:1.62;color:var(--ink-3);max-width:820px;margin-top:14px}
.rchead .big b{color:var(--ink-2)}
.mstat{display:flex;gap:0;border:1px solid var(--line);border-radius:10px;overflow:hidden;
  background:var(--surface);width:fit-content;box-shadow:var(--shadow)}
.mstat .ms{padding:12px 20px;border-right:1px solid var(--line);display:flex;flex-direction:column;gap:2px}
.mstat .ms:last-child{border-right:none}
.mstat .ms .v{font-family:var(--mono);font-size:22px;letter-spacing:-.02em;line-height:1;color:var(--accent)}
.mstat .ms .k{font-family:var(--mono);font-size:10px;letter-spacing:.05em;text-transform:uppercase;color:var(--ink-4)}
.tier{margin-bottom:30px}
.tier h2{font-size:15px;margin-bottom:3px}
.tier .tiersub{color:var(--ink-3);font-size:12.5px;line-height:1.5;margin:0 0 14px;max-width:760px}
.mgrid{display:grid;gap:13px;grid-template-columns:repeat(auto-fill,minmax(340px,1fr))}
.mcard{border:1px solid var(--line);border-radius:11px;background:var(--surface);box-shadow:var(--shadow);
  display:flex;flex-direction:column;overflow:hidden}
.mcard .hd{padding:14px 15px 11px;display:flex;gap:11px;align-items:flex-start}
.mid{flex:none;width:30px;height:30px;border-radius:8px;background:var(--accent);color:var(--accent-ink);
  font-family:var(--mono);font-weight:700;font-size:14px;display:flex;align-items:center;justify-content:center}
.mcard h3{font-size:13.5px;line-height:1.34;margin-top:2px}
.mcard .band{display:flex;height:6px;background:var(--surface-2)}
.mcard .band i{display:block}
.mcard .rem{margin:11px 15px 13px;font-size:12.5px;line-height:1.5;color:var(--ink-2);
  background:var(--accent-wash);border-left:2px solid var(--accent);border-radius:6px;padding:9px 11px}
.mcard .rem b{font-family:var(--mono);font-size:9.5px;letter-spacing:.07em;text-transform:uppercase;
  color:var(--accent);display:block;margin-bottom:3px;font-weight:600}
.mcard .ft{margin-top:auto;display:flex;align-items:center;gap:10px;padding:9px 15px;border-top:1px solid var(--line);
  background:var(--surface-2);font-family:var(--mono);font-size:11px;color:var(--ink-3)}
.mcard .ft .go{margin-left:auto;color:var(--accent);font-weight:560;font-size:11.5px}
.mcard .ft .go:hover{text-decoration:underline}
/* old->new diff */
.diff{margin:32px 0 8px}
.diff h2{font-size:14px;margin-bottom:4px}
.diff .sub{color:var(--ink-3);font-size:12.5px;margin-bottom:14px;max-width:720px;line-height:1.55}
.diffrow{display:grid;grid-template-columns:280px 22px 1fr;align-items:center;gap:8px;padding:8px 0;
  border-bottom:1px solid var(--line)}
.diffrow .old{font-size:12.5px;color:var(--ink-2)}
.diffrow .old.fan{font-weight:560}
.diffrow .ar{font-family:var(--mono);color:var(--ink-4);text-align:center}
.diffrow .new{display:flex;gap:5px;flex-wrap:wrap}
.mchip{font-family:var(--mono);font-size:10.5px;font-weight:600;padding:2px 7px;border-radius:5px;
  background:var(--accent-wash);color:var(--accent);border:1px solid var(--accent-line)}
.fantag{font-family:var(--mono);font-size:9px;letter-spacing:.05em;text-transform:uppercase;
  color:var(--high);background:var(--high-wash);padding:1px 6px;border-radius:10px;margin-left:6px}

/* ---- remediations view ---- */
.remwrap{padding:26px 24px;max-width:1180px;margin:0 auto}
.remwrap .eyebrow{margin-bottom:12px}
.gitnote{border:1px solid var(--line);border-left:3px solid var(--med);background:var(--med-wash);
  border-radius:8px;padding:12px 15px;margin:16px 0 22px;font-size:12.5px;line-height:1.6;color:var(--ink-2)}
.gitnote code{font-family:var(--mono);font-size:11.5px;background:var(--surface);padding:1px 5px;border-radius:4px}
.remtable{overflow-x:auto;border:1px solid var(--line);border-radius:10px;background:var(--surface)}
table.rem{width:100%;border-collapse:collapse;min-width:900px;font-size:12.5px}
table.rem thead th{position:sticky;top:0;background:var(--ground);font-family:var(--mono);font-size:10px;
  letter-spacing:.06em;text-transform:uppercase;color:var(--ink-4);font-weight:500;text-align:left;
  padding:9px 11px;border-bottom:1px solid var(--line-2);white-space:nowrap}
table.rem tbody tr{border-bottom:1px solid var(--line)}
table.rem tbody tr:last-child{border-bottom:none}
table.rem td{padding:10px 11px;vertical-align:top}
td.sha{font-family:var(--mono);font-size:11.5px;color:var(--ink-3);white-space:nowrap;width:190px}
td.sha .subj{color:var(--ink-2);font-family:var(--sans);font-size:11.5px;line-height:1.35;margin-top:3px;
  white-space:normal;overflow-wrap:anywhere;max-width:180px}
.bkt{font-family:var(--mono);font-size:10px;letter-spacing:.05em;text-transform:uppercase;font-weight:600;
  padding:2px 8px;border-radius:20px;white-space:nowrap}
.bkt.keep{background:var(--low-wash);color:var(--low)}
.bkt.rework-deeper{background:var(--med-wash);color:var(--med)}
.bkt.drop{background:var(--info-wash);color:var(--info)}
.fchip{display:inline-flex;align-items:center;gap:4px;font-family:var(--mono);font-size:10.5px;
  padding:1.5px 6px;border-radius:4px;background:var(--surface-2);border:1px solid var(--line);
  color:var(--ink-2);white-space:nowrap;cursor:pointer;margin:1px}
.fchip:hover{border-color:var(--accent-line)}
.fchip .sd{width:6px;height:6px;border-radius:2px;flex:none}
.fchip .pc{color:var(--accent);font-weight:600}
.fchip.spawn{background:var(--crit-wash);border-color:var(--crit)}
.fchip.spawn .u{color:var(--crit)}
.mtag{font-family:var(--mono);font-size:11px;font-weight:600;color:var(--accent)}
.flagdot{color:var(--high);font-size:11px}
.remrat{color:var(--ink-3);font-size:11.5px;line-height:1.45;max-width:340px}
.remsec{margin:32px 0 8px}
.remsec h2{font-size:14px;margin-bottom:4px}
.remsec .sub{color:var(--ink-3);font-size:12.5px;margin-bottom:14px;max-width:760px;line-height:1.55}
.nmcard{border:1px solid var(--crit);border-left-width:3px;border-radius:9px;background:var(--surface);
  padding:13px 15px;margin-bottom:11px}
.nmcard h3{font-family:var(--mono);font-size:13px;margin-bottom:4px}
.nmcard p{font-size:12.5px;color:var(--ink-2);line-height:1.5;margin:0}
.trove{display:grid;gap:6px;grid-template-columns:repeat(auto-fill,minmax(300px,1fr))}
.trow{display:flex;align-items:baseline;gap:9px;padding:7px 11px;border:1px solid var(--line);border-radius:7px;
  background:var(--surface);font-size:12px}
.trow .br{font-family:var(--mono);font-size:11px;color:var(--ink-2);flex:1;overflow:hidden;text-overflow:ellipsis}
.trow .mt{font-family:var(--mono);font-weight:700;color:var(--accent);flex:none}

/* ---- paths view ---- */
.pathshell{display:grid;grid-template-columns:250px minmax(0,1fr);align-items:start}
@media (max-width:820px){.pathshell{grid-template-columns:1fr}}
.eplist{border-right:1px solid var(--line);background:var(--surface);padding:14px 10px 40px;
  position:sticky;top:0;max-height:calc(100vh - 56px);overflow-y:auto}
@media (max-width:820px){.eplist{position:static;max-height:none;border-right:none;border-bottom:1px solid var(--line)}}
.epgroup{font-family:var(--mono);font-size:9.5px;letter-spacing:.08em;text-transform:uppercase;
  color:var(--ink-4);margin:12px 8px 5px}
.epbtn{display:flex;align-items:center;gap:8px;width:100%;text-align:left;padding:6px 9px;border-radius:6px;
  font-family:var(--mono);font-size:12px;color:var(--ink-2)}
.epbtn:hover{background:var(--surface-2)}
.epbtn[aria-pressed="true"]{background:var(--accent-wash);color:var(--accent);font-weight:560}
.epbtn .cov{width:6px;height:6px;border-radius:50%;flex:none}
.epbtn .cov.y{background:var(--low)}
.epbtn .cov.n{background:var(--crit)}
.epbtn .nm{flex:1;overflow:hidden;text-overflow:ellipsis}
.epbtn .fc{font-size:10px;color:var(--ink-4)}
.pathmain{padding:20px 24px 60px;min-width:0}
.pathhero h2{font-size:19px;font-family:var(--mono);letter-spacing:-.01em}
.pathhero .loc{font-family:var(--mono);font-size:11.5px;color:var(--ink-3);margin-top:3px}
.badges{display:flex;gap:7px;flex-wrap:wrap;margin:12px 0 6px}
.badge{font-family:var(--mono);font-size:10.5px;padding:2.5px 9px;border-radius:20px;border:1px solid var(--line);
  color:var(--ink-3);background:var(--surface-2)}
.badge.warn{background:var(--crit-wash);color:var(--crit);border-color:transparent}
.badge.ok{background:var(--low-wash);color:var(--low);border-color:transparent}
.badge.unlock{background:var(--med-wash);color:var(--med);border-color:transparent}

.spine{display:flex;align-items:stretch;gap:0;margin:18px 0 22px;border:1px solid var(--line);border-radius:8px;
  overflow:hidden;background:var(--surface)}
.spine .ph{flex:1;padding:9px 6px;text-align:center;border-right:1px solid var(--line);position:relative}
.spine .ph:last-child{border-right:none}
.spine .ph .nm{font-family:var(--mono);font-size:9.5px;letter-spacing:.03em;text-transform:uppercase;color:var(--ink-4)}
.spine .ph.on{background:var(--accent-wash)}
.spine .ph.on .nm{color:var(--accent);font-weight:600}
.spine .ph.reach{background:var(--accent);}
.spine .ph.reach .nm{color:var(--accent-ink)}

.pcols{display:grid;grid-template-columns:1fr 1fr;gap:18px;margin-bottom:20px}
@media (max-width:680px){.pcols{grid-template-columns:1fr}}
.pbox h4{font-family:var(--mono);font-size:10px;letter-spacing:.08em;text-transform:uppercase;color:var(--ink-4);
  margin:0 0 8px}
.slotlist{display:flex;flex-direction:column;gap:3px}
.slot{font-family:var(--mono);font-size:11px;padding:3px 8px;border-radius:5px;background:var(--surface-2);
  color:var(--ink-2);border-left:2px solid var(--rc,var(--line-2))}
.seamrow{display:flex;flex-wrap:wrap;gap:6px}

.trace{border:1px solid var(--line);border-radius:8px;overflow:hidden;margin-top:6px}
.trace summary{padding:9px 13px;background:var(--surface-2);font-family:var(--mono);font-size:11.5px;
  color:var(--ink-2);cursor:pointer;user-select:none}
.trace .steps{max-height:340px;overflow-y:auto;padding:6px 0}
.tstep{display:grid;grid-template-columns:78px 66px 1fr;gap:10px;padding:2.5px 13px;font-family:var(--mono);
  font-size:11px;align-items:baseline}
.tstep:hover{background:var(--surface-2)}
.tstep .ph{color:var(--accent);font-size:9.5px;text-transform:uppercase;letter-spacing:.04em}
.tstep .kd{color:var(--ink-4);font-size:10px}
.tstep .dt{color:var(--ink-2);word-break:break-all}
.tstep.revert .dt{color:var(--crit)}
.tstep.write .dt{color:var(--high)}
.pfind{margin-top:20px}
.pfind h4{font-family:var(--mono);font-size:10px;letter-spacing:.08em;text-transform:uppercase;color:var(--ink-4);margin:0 0 8px}
.pfrow{display:flex;align-items:center;gap:9px;padding:6px 0;border-bottom:1px solid var(--line);cursor:pointer}
.pfrow:hover{background:var(--surface-2)}
.pfrow .u{font-family:var(--mono);font-size:11px;color:var(--ink-3);white-space:nowrap}
.pfrow .t{font-size:12.5px;flex:1;min-width:0}

/* ---- mechanism view ---- */
.mech{max-width:900px;margin:0 auto;padding:26px 24px 80px}
.mech h2{font-size:20px;margin:34px 0 8px;letter-spacing:-.015em}
.mech h2:first-child{margin-top:6px}
.mech .kicker{font-family:var(--mono);font-size:10.5px;letter-spacing:.1em;text-transform:uppercase;color:var(--accent);margin-bottom:14px}
.mech p{font-size:14px;line-height:1.68;color:var(--ink-2);margin:0 0 14px;max-width:70ch}
.mech p b{color:var(--ink);font-weight:600}
.mech .fig{margin:20px 0 8px;border:1px solid var(--line);border-radius:12px;background:var(--surface);
  padding:20px;box-shadow:var(--shadow);overflow-x:auto}
.mech .fig svg{display:block;width:100%;height:auto;min-width:520px}
.mech figcaption{font-size:12px;color:var(--ink-3);margin-top:12px;line-height:1.55;font-style:italic}
.mech .eq{font-family:var(--mono);font-size:13.5px;background:var(--surface-2);padding:13px 16px;border-radius:8px;
  color:var(--ink);margin:6px 0 16px;overflow-x:auto;border-left:3px solid var(--accent)}
.mech .callout{border-left:3px solid var(--high);background:var(--high-wash);padding:12px 15px;border-radius:8px;
  margin:16px 0;font-size:13px;line-height:1.6;color:var(--ink-2)}
.mech .callout b{color:var(--high)}
.mech .method{border:1px dashed var(--line-2);border-radius:10px;padding:16px 18px;margin:18px 0;background:var(--surface)}
.mech .method h4{font-family:var(--mono);font-size:10.5px;letter-spacing:.08em;text-transform:uppercase;color:var(--ink-4);margin:0 0 9px}
.mech .method ol{margin:0;padding-left:20px}
.mech .method li{font-size:13px;line-height:1.6;color:var(--ink-2);margin-bottom:7px}
.mech .method code{font-family:var(--mono);font-size:12px;background:var(--surface-2);padding:1px 5px;border-radius:4px}
/* svg element helpers (theme-aware via currentColor / vars) */
.svg-ink{fill:var(--ink)} .svg-ink2{fill:var(--ink-2)} .svg-ink3{fill:var(--ink-3)} .svg-ink4{fill:var(--ink-4)}
.svg-box{fill:var(--surface);stroke:var(--line-2)} .svg-box2{fill:var(--surface-2);stroke:var(--line)}
.svg-acc{fill:var(--accent)} .svg-accw{fill:var(--accent-wash);stroke:var(--accent-line)}
.svg-stroke{stroke:var(--line-2);fill:none} .svg-astroke{stroke:var(--accent);fill:none}
.svg-lbl{font-family:var(--mono);font-size:11px;fill:var(--ink-2)}
.svg-lbl-s{font-family:var(--mono);font-size:9.5px;fill:var(--ink-4)}
.svg-lbl-b{font-family:var(--sans);font-size:12.5px;font-weight:600;fill:var(--ink)}
.svg-crit{fill:var(--crit)} .svg-critw{fill:var(--crit-wash);stroke:var(--crit)}
.svg-medw{fill:var(--med-wash);stroke:var(--med)} .svg-med{fill:var(--med)}
.svg-tmono{font-family:var(--mono)} .svg-tsans{font-family:var(--sans)}
"""


ARROW = ('<defs><marker id="ar" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" '
         'markerHeight="7" orient="auto-start-reverse"><path d="M0 0 L10 5 L0 10 z" '
         'class="svg-ink4" stroke="none"/></marker>'
         '<marker id="ara" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" '
         'markerHeight="7" orient="auto-start-reverse"><path d="M0 0 L10 5 L0 10 z" '
         'class="svg-acc" stroke="none"/></marker></defs>')

# --- Figure 1: sealed value loop -------------------------------------------
FIG_LOOP = f'''<svg viewBox="0 0 720 330" role="img" aria-label="Sealed value loop">{ARROW}
<rect x="255" y="30" width="210" height="270" rx="12" class="svg-box2" stroke-dasharray="5 4"/>
<text x="360" y="52" text-anchor="middle" class="svg-lbl-s">REAL VALUE BOUNDARY · only USDC held by Perp is real</text>
<!-- inflows -->
<g>
<rect x="20" y="70" width="150" height="34" rx="7" class="svg-box"/><text x="95" y="91" text-anchor="middle" class="svg-lbl">trader margin</text>
<rect x="20" y="128" width="150" height="34" rx="7" class="svg-box"/><text x="95" y="149" text-anchor="middle" class="svg-lbl">util + swap fees</text>
<rect x="20" y="186" width="150" height="34" rx="7" class="svg-box"/><text x="95" y="207" text-anchor="middle" class="svg-lbl">donations</text>
</g>
<line x1="172" y1="87"  x2="252" y2="120" class="svg-stroke" marker-end="url(#ar)"/>
<line x1="172" y1="145" x2="252" y2="140" class="svg-stroke" marker-end="url(#ar)"/>
<line x1="172" y1="203" x2="252" y2="160" class="svg-stroke" marker-end="url(#ar)"/>
<!-- perp vault -->
<rect x="278" y="110" width="164" height="70" rx="10" class="svg-accw"/>
<text x="360" y="140" text-anchor="middle" class="svg-lbl-b">Perp vault</text>
<text x="360" y="160" text-anchor="middle" class="svg-lbl-s">holds the USDC · sole counterparty</text>
<!-- virtual pool -->
<rect x="288" y="212" width="144" height="66" rx="10" class="svg-box"/>
<text x="360" y="236" text-anchor="middle" class="svg-lbl">V4 PoolManager</text>
<text x="360" y="253" text-anchor="middle" class="svg-lbl-s">2 AccountingToken</text>
<text x="360" y="267" text-anchor="middle" class="svg-lbl-s">clones · fee tier 0</text>
<line x1="345" y1="182" x2="345" y2="210" class="svg-astroke" marker-end="url(#ara)"/>
<line x1="375" y1="210" x2="375" y2="184" class="svg-astroke" marker-end="url(#ara)"/>
<text x="470" y="248" class="svg-lbl-s">swap nets through</text>
<text x="470" y="262" class="svg-lbl-s">unlockCallback</text>
<!-- outflows -->
<rect x="548" y="99"  width="150" height="34" rx="7" class="svg-box"/><text x="623" y="120" text-anchor="middle" class="svg-lbl">position payouts</text>
<rect x="548" y="157" width="150" height="34" rx="7" class="svg-box"/><text x="623" y="178" text-anchor="middle" class="svg-lbl">liquidation fees</text>
<line x1="444" y1="135" x2="546" y2="116" class="svg-stroke" marker-end="url(#ar)"/>
<line x1="444" y1="155" x2="546" y2="174" class="svg-stroke" marker-end="url(#ar)"/>
</svg>'''

# --- Figure 2: mark composition + funding tether ---------------------------
FIG_MARK = f'''<svg viewBox="0 0 720 340" role="img" aria-label="Mark price and funding">{ARROW}
<text x="20" y="28" class="svg-lbl-s">MARK PRICE — a blend the AMM dominates</text>
<rect x="20"  y="44" width="150" height="40" rx="8" class="svg-box"/><text x="95" y="63" text-anchor="middle" class="svg-lbl">P_amm</text><text x="95" y="77" text-anchor="middle" class="svg-lbl-s">spot pool price</text>
<rect x="20"  y="98" width="150" height="40" rx="8" class="svg-box"/><text x="95" y="117" text-anchor="middle" class="svg-lbl">emaAmm</text><text x="95" y="131" text-anchor="middle" class="svg-lbl-s">smoothed pool</text>
<rect x="20"  y="152" width="150" height="40" rx="8" class="svg-box"/><text x="95" y="171" text-anchor="middle" class="svg-lbl">index − emaIndex</text><text x="95" y="185" text-anchor="middle" class="svg-lbl-s">oracle residual</text>
<rect x="300" y="92" width="150" height="56" rx="10" class="svg-accw"/><text x="375" y="116" text-anchor="middle" class="svg-lbl-b">mark price</text><text x="375" y="135" text-anchor="middle" class="svg-lbl-s">½·each term</text>
<line x1="172" y1="64"  x2="298" y2="108" class="svg-astroke" marker-end="url(#ara)"/>
<line x1="172" y1="118" x2="298" y2="120" class="svg-astroke" marker-end="url(#ara)"/>
<line x1="172" y1="172" x2="298" y2="132" class="svg-astroke" marker-end="url(#ara)"/>
<text x="207" y="60" class="svg-lbl-s">½</text><text x="207" y="114" class="svg-lbl-s">½</text><text x="207" y="168" class="svg-lbl-s">½</text>
<!-- funding tether -->
<text x="20" y="240" class="svg-lbl-s">FUNDING — the tether that drags mark toward index</text>
<rect x="20"  y="256" width="168" height="48" rx="8" class="svg-box"/><text x="104" y="277" text-anchor="middle" class="svg-lbl">emaAmm − emaIndex</text><text x="104" y="292" text-anchor="middle" class="svg-lbl-s">price gap</text>
<rect x="248" y="256" width="150" height="48" rx="8" class="svg-medw"/><text x="323" y="277" text-anchor="middle" class="svg-med svg-tmono" font-weight="600" font-size="11">funding/day</text><text x="323" y="292" text-anchor="middle" class="svg-lbl-s">USD per perp</text>
<rect x="458" y="256" width="240" height="48" rx="8" class="svg-box"/><text x="578" y="277" text-anchor="middle" class="svg-lbl">longs ⇄ shorts settle each touch</text><text x="578" y="292" text-anchor="middle" class="svg-lbl-s">incentive nudges P_amm back</text>
<line x1="190" y1="280" x2="246" y2="280" class="svg-stroke" marker-end="url(#ar)"/>
<line x1="400" y1="280" x2="456" y2="280" class="svg-stroke" marker-end="url(#ar)"/>
<path d="M578 254 C 578 220, 375 200, 375 150" class="svg-astroke" stroke-dasharray="4 3" marker-end="url(#ara)"/>
</svg>'''

# --- Figure 3: health waterfall --------------------------------------------
FIG_LIQ = f'''<svg viewBox="0 0 720 210" role="img" aria-label="Position health waterfall">{ARROW}
<line x1="30" y1="150" x2="690" y2="150" class="svg-stroke"/>
<text x="30" y="176" class="svg-lbl-s">margin ratio  ▸  healthier</text><text x="690" y="176" text-anchor="end" class="svg-lbl-s">underwater  ▸</text>
<rect x="40"  y="60" width="180" height="66" rx="9" class="svg-box2"/><text x="130" y="88" text-anchor="middle" class="svg-lbl-b">healthy</text><text x="130" y="107" text-anchor="middle" class="svg-lbl-s">holder controls position</text>
<rect x="248" y="60" width="196" height="66" rx="9" class="svg-medw"/><text x="346" y="82" text-anchor="middle" class="svg-med svg-tsans" font-weight="600" font-size="12">below liqMarginRatio</text><text x="346" y="101" text-anchor="middle" class="svg-lbl-s">anyone may liquidate for a fee</text>
<rect x="472" y="60" width="210" height="66" rx="9" class="svg-critw"/><text x="577" y="82" text-anchor="middle" class="svg-crit svg-tsans" font-weight="600" font-size="12">below backstopMarginRatio</text><text x="577" y="101" text-anchor="middle" class="svg-lbl-s">backstop takes it; residual loss</text>
<line x1="222" y1="93" x2="246" y2="93" class="svg-stroke" marker-end="url(#ar)"/>
<line x1="446" y1="93" x2="470" y2="93" class="svg-stroke" marker-end="url(#ar)"/>
<circle cx="130" cy="150" r="4" class="svg-ink4"/><circle cx="346" cy="150" r="4" class="svg-med"/><circle cx="577" cy="150" r="4" class="svg-crit"/>
</svg>'''


def mech_html() -> str:
    return f'''
<div class="mech">
  <div class="kicker">How Perp City actually works</div>
  <h2>One sealed loop per market</h2>
  <p>Each market is a closed system in which the <b>Perp contract is the sole counterparty</b>
  to every trader. The only real value in the system is the USDC the Perp holds. The Uniswap V4
  pool is a pricing instrument, not a treasury: it is seeded with two non-transferable
  <code>AccountingToken</code> clones minted to the PoolManager, and its fee tier is hardcoded to
  zero so no value ever accrues inside the swap — every fee is charged outside it, against the
  real USDC balance. Swaps net through <code>unlockCallback</code> and change only the virtual
  reserves, i.e. the price. Solvency therefore reduces to one statement: the Perp's USDC must
  always cover the margin it owes plus the fee fund.</p>
  <figure class="fig">{FIG_LOOP}
    <figcaption>Value only ever enters and leaves across the dashed boundary. Inside it, the
    pool moves price, not money — which is why the whole audit surface collapses onto the
    accounting between the vault and the positions it backs.</figcaption>
  </figure>

  <h2>Mark tracks the AMM; funding is the tether to the index</h2>
  <p>The mark price is a blend in which the pool dominates. Written out, the three half-weighted
  terms are:</p>
  <div class="eq">mark = ½·P_amm + ½·emaAmm + ½·(index − emaIndex)</div>
  <p>The index <b>level</b> cancels in steady state — only its <b>deviation from its own EMA</b>
  survives — so mark is deliberately anchored to the pool, not slaved to the oracle. That is not
  a defect: it is the design. The mechanism that keeps mark honest to the index is <b>funding</b>,
  paid every time the market is touched. When the pool drifts above the index, funding turns
  positive, longs pay shorts, and the incentive pushes the pool back down. Mark tracking the AMM
  while funding does the tethering is the intended division of labor.</p>
  <figure class="fig">{FIG_MARK}
    <figcaption>Top: mark is a pool-dominated blend. Bottom: the funding loop is the corrective
    force — the dashed line is the incentive feeding back into the pool price.</figcaption>
  </figure>
  <div class="callout"><b>Where this bites.</b> <code>IFunding</code> documents the rate as bounded
  at <code>1e18</code> (“100%”), but no call site clamps the module's output. The adversarial
  harness reaches <code>fundingPerDay = 3.23e18</code> from a three-call sequence — the tether can
  pull far harder than the interface promises. This is the accrual-region seam the audit findings
  cluster around.</div>

  <h2>Health, liquidation, and the backstop</h2>
  <p>A position lives in one of three bands. While its margin ratio is healthy the holder is in
  control. Once it falls below <code>liqMarginRatio</code>, anyone may liquidate it for a fee;
  if it deteriorates past <code>backstopMarginRatio</code> before that happens, the backstop
  assumes it and any shortfall becomes socialized bad debt. Almost every high-severity finding
  lives in the accounting of these two transitions — which is exactly the <b>solvency region</b>
  the execution map flags as the densest and highest-leverage place to intervene.</p>
  <figure class="fig">{FIG_LIQ}
    <figcaption>The two thresholds are where value can leak: a liquidation that ignores
    settlement cost, or a backstop that mis-socializes, breaks the sealed-loop invariant above.</figcaption>
  </figure>

  <div class="method">
    <h4>How these execution paths were derived</h4>
    <p style="margin:0 0 10px">You asked to be explicit about process — the Solidity equivalent of
    dumping and reading the assembly:</p>
    <ol>
      <li><b>Static structure from the typed AST.</b> <code>forge build --build-info</code> emits
      the full AST with a <code>referencedDeclaration</code> on each call site, resolving ~92% of
      calls to their exact target. A document-order walk of every external entry point records the
      storage slots it reads and writes, the module seams it calls, whether it crosses the V4
      unlock, its reverts and events, and a phase-tagged step sequence. → <code>paths.json</code></li>
      <li><b>Dynamic ground truth from call arenas.</b> <code>forge test -vvvv --json</code> gives a
      structured call arena per test; decoding each node by 4-byte selector yields the paths that
      actually run, including re-entry through <code>unlockCallback</code> that a static walk cannot
      show. → <code>traces.json</code></li>
      <li><b>Regions from state, not from prose.</b> Storage slots are bucketed into regions by
      ownership and crossed with the temporal phase spine — with no reference to any finding text —
      so the resulting grouping can be diffed against the hand-drawn clusters. → <code>regions.json</code></li>
    </ol>
  </div>
</div>'''


JS = r"""
const D = window.__DATA__;
const SEV = ['Critical','High','Medium','Low','Info'];
const SEVVAR = {Critical:'crit',High:'high',Medium:'med',Low:'low',Info:'info'};
const FACETS = [
  ['severity','Severity'], ['mechanism','Root mechanism (revised)'], ['region','Execution region'],
  ['repro','PoC reproduced'], ['seam_class','Module seam'], ['scope','Scope'],
  ['baseline_applicability','At baseline'], ['nature','Nature'],
  ['round','Round'], ['client_status','Client status'], ['feature','Feature'], ['cluster','Cluster (audit)'],
];
// Categorical region palette — fixed hues that read on both themes; wash/line derived by alpha.
const RCOLOR = {
  'tick-funding':'#7C5CBF','accrual':'#159AA6','capacity':'#4A78B0','positions':'#2E8B57',
  'solvency':'#C0392B','fees':'#B08415','margin-gate':'#C06A1A','amm-settlement':'#1487A6',
  'admin-config':'#7A8695','':'#8A94A2',
};
const RNAME = {}; // key -> display name, filled from D.regions.rows
const rcStyle = k => { const c = RCOLOR[k]||RCOLOR['']; return `--rc:${c};--rc-wash:${c}22;--rc-line:${c}66`; };
// slot -> region, mirroring regions.py ownership prefixes (for colouring path slot chips).
const RPREFIX = [
  [['tickInfo.','s.ticks[].cuml','tickLower.','tickUpper.'],'tick-funding'],
  [['s.cumls','s.emas','s.rates'],'accrual'],
  [['s.oi','s.cap'],'capacity'],
  [['s.positions','s.takers','s.makers','s.ticks','nextPosId'],'positions'],
  [['s.solvencyState','solvency.'],'solvency'],
  [['s.feeFund','protocolFee'],'fees'],
  [['executableAt','abdicated','timelock','modules','isInitialized','name_','symbol_','tokenUri_','perps'],'admin-config'],
];
const regionOfSlot = s => { for (const [ps,k] of RPREFIX) for (const p of ps) if (s.startsWith(p)) return k; return ''; };
const rchip = k => `<span class="rchip" style="${rcStyle(k)}"><span class="rdot"></span>${esc(RNAME[k]||k)}</span>`;
const PRESETS = [
  ['work',    'Real work list',        f => !f.duplicate_of && f.scope !== 'beacon-internal' && f.baseline_applicability !== 'remediation-introduced'],
  ['ch',      'Criticals & Highs',     f => !f.duplicate_of && (f.severity === 'Critical' || f.severity === 'High')],
  ['repro',   'Reproduced by PoC',     f => f.repro === 'reproduced'],
  ['seam',    'Module-seam findings',  f => (f.seam_class || '').startsWith('seam-')],
  ['remed',   'Remediation-introduced',f => f.baseline_applicability === 'remediation-introduced'],
  ['dupes',   'Duplicate restatements',f => !!f.duplicate_of],
  ['all',     'Everything (203)',      () => true],
];

let state = { preset:'work', sel:{}, q:'', sort:'severity', dir:1, view:'findings', open:null };
const $ = s => document.querySelector(s);
const esc = s => String(s == null ? '' : s).replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));

function presetFn(){ return (PRESETS.find(p => p[0] === state.preset) || PRESETS.find(p => p[0] === 'all'))[2]; }

// Rows passing the preset + search, before facet selection (used for facet counts).
function base(){
  const fn = presetFn(), q = state.q.trim().toLowerCase();
  return D.findings.filter(f => {
    if (!fn(f)) return false;
    if (!q) return true;
    return (f.uid+' '+f.title+' '+f.one_line+' '+f.notes+' '+f.location+' '+f.cluster+' '+f.feature)
      .toLowerCase().includes(q);
  });
}
function passes(f, skip){
  for (const [k] of FACETS){
    if (k === skip) continue;
    const on = state.sel[k];
    if (on && on.size && !on.has(f[k] || '—')) return false;
  }
  return true;
}
function rows(){ return base().filter(f => passes(f, null)); }

function sorted(rs){
  const k = state.sort, d = state.dir;
  const rank = f => SEV.indexOf(f.severity);
  return rs.slice().sort((a,b) => {
    let c;
    if (k === 'severity') c = rank(a) - rank(b) || a.uid.localeCompare(b.uid);
    else c = String(a[k]||'').localeCompare(String(b[k]||'')) || rank(a) - rank(b);
    return c * d;
  });
}

function sevBar(rs, el){
  const c = {}; rs.forEach(f => c[f.severity] = (c[f.severity]||0)+1);
  const t = rs.length || 1;
  el.innerHTML = SEV.map(s => c[s] ? `<i style="width:${c[s]/t*100}%;background:var(--${SEVVAR[s]})" title="${c[s]} ${s}"></i>` : '').join('');
  return c;
}

function renderRail(){
  const b = base();
  let h = '';
  h += '<div class="presets">' + PRESETS.map(([id,label,fn]) => {
    const n = D.findings.filter(fn).length;
    return `<button class="preset" data-preset="${id}" aria-pressed="${state.preset===id}">
      ${esc(label)} <span class="ct num" style="float:right">${n}</span></button>`;
  }).join('') + '</div>';

  for (const [key,label] of FACETS){
    const counts = {};
    b.filter(f => passes(f, key)).forEach(f => { const v = f[key] || '—'; counts[v] = (counts[v]||0)+1; });
    let keys = Object.keys(counts);
    if (!keys.length) continue;
    if (key === 'severity') keys.sort((x,y) => SEV.indexOf(x) - SEV.indexOf(y));
    else keys.sort((x,y) => counts[y] - counts[x] || x.localeCompare(y));
    const on = state.sel[key] || new Set();
    h += `<div class="facet"><h3>${esc(label)}</h3>` + keys.map(v =>
      `<button class="opt" data-facet="${esc(key)}" data-val="${esc(v)}" aria-pressed="${on.has(v)}">
        ${key==='severity' ? `<span class="dot" style="background:var(--${SEVVAR[v]||'info'})"></span>` : ''}
        <span class="lbl">${esc(v)}</span><span class="ct">${counts[v]}</span></button>`).join('') + '</div>';
  }
  h += '<button class="clearbtn" data-clear="1">Clear filters</button>';
  $('#rail').innerHTML = h;
}

function renderTable(){
  const rs = sorted(rows());
  $('#count').innerHTML = `<b>${rs.length}</b> of ${D.findings.length} findings`;
  const c = sevBar(rs, $('#sevbar'));
  $('#sevkey').innerHTML = SEV.filter(s => c[s]).map(s =>
    `<span><i class="dot" style="background:var(--${SEVVAR[s]})"></i>${c[s]} ${s}</span>`).join('');

  if (!rs.length){ $('#tbody').innerHTML = `<tr><td colspan="6" class="empty">No findings match these filters.</td></tr>`; return; }
  $('#tbody').innerHTML = rs.map(f => `
    <tr data-uid="${esc(f.uid)}" aria-selected="${state.open===f.uid}" style="--sv:var(--${SEVVAR[f.severity]});--sv-wash:var(--${SEVVAR[f.severity]}-wash)">
      <td class="uid">${esc(f.uid)}</td>
      <td><span class="sev">${esc(f.severity)}</span></td>
      <td class="ttl"><div class="t">${esc(f.title)}</div><div class="o">${esc(f.one_line)}</div>
        ${f.repro === 'reproduced' ? `<span class="tag repro">PoC ✓</span>` : ''}
        ${f.duplicate_of ? `<span class="tag dup">dup of ${esc(f.duplicate_of)}</span>` : ''}</td>
      <td class="meta">${esc(f.cluster||'—')}</td>
      <td class="meta">${esc(f.seam_class||'—')}</td>
      <td class="meta">${esc(f.baseline_applicability||'—')}</td>
    </tr>`).join('');
}

function openDrawer(uid){
  const f = D.findings.find(x => x.uid === uid); if (!f) return;
  state.open = uid;
  const mdef = (D.rootcauses.defs || []).find(m => m.id === f.mech_id);
  $('#drawer').innerHTML = `
    <button class="close" data-close="1" aria-label="Close">×</button>
    <div class="duid">${esc(f.uid)} · ${esc(f.round)} · <span class="sev" style="--sv:var(--${SEVVAR[f.severity]});--sv-wash:var(--${SEVVAR[f.severity]}-wash)">${esc(f.severity)}</span></div>
    <h2>${esc(f.title)}</h2>
    <p class="lead">${esc(f.one_line)}</p>
    <dl class="kv">
      <dt>Root mechanism</dt><dd>${esc(f.mechanism||'—')}</dd>
      <dt>Region</dt><dd>${esc(RNAME[f.region]||f.region||'—')}</dd>
      <dt>Cluster (audit)</dt><dd>${esc(f.cluster||'—')}</dd>
      <dt>Feature</dt><dd>${esc(f.feature||'—')}</dd>
      <dt>Scope</dt><dd>${esc(f.scope||'—')}</dd>
      <dt>Nature</dt><dd>${esc(f.nature||'—')}</dd>
      <dt>At baseline</dt><dd>${esc(f.baseline_applicability||'—')}</dd>
      <dt>Client status</dt><dd>${esc(f.client_status||'—')}</dd>
      ${f.duplicate_of ? `<dt>Duplicate of</dt><dd>${esc(f.duplicate_of)}</dd>` : ''}
    </dl>
    ${f.repro === 'reproduced' ? `<div class="repro"><b>Reproduced by PoC ✓</b>
      <span class="tn">${esc(f.repro_test)}</span>
      ${f.repro_evidence ? `<div style="margin-top:6px">${esc(f.repro_evidence)}</div>` : ''}</div>` : ''}
    ${mdef ? `<h3 class="sec">Single structural fix for mechanism ${esc(mdef.id)}</h3><div class="notes">${esc(mdef.remediation_hint)}</div>` : ''}
    ${f.location ? `<h3 class="sec">Location</h3><p class="path">${esc(f.location)}</p>` : ''}
    ${f.notes ? `<h3 class="sec">Classification notes</h3><div class="notes">${esc(f.notes)}</div>` : ''}
    <h3 class="sec">Source</h3><p class="path">${esc(f.md_path)}</p>`;
  $('#drawer').classList.add('on'); $('#scrim').classList.add('on');
  renderTable();
}
function closeDrawer(){ state.open=null; $('#drawer').classList.remove('on'); $('#scrim').classList.remove('on'); renderTable(); }

const VIEWS = ['findings','rootcauses','remediations','regions','paths','mechanism'];
let pathsBuilt = false, regionsBuilt = false, rootcausesBuilt = false, remediationsBuilt = false;
function setView(v){
  state.view = v;
  VIEWS.forEach(name => { const el = $('#'+name+'View'); if (el) el.hidden = name !== v; });
  const isFindingsLike = (v === 'findings');
  $('#rail').closest('.shell').style.display = isFindingsLike ? '' : 'none';
  const fn = $('#funnel'); if (fn) fn.style.display = isFindingsLike ? '' : 'none';
  if (v === 'rootcauses' && !rootcausesBuilt){ renderRootcauses(); rootcausesBuilt = true; }
  if (v === 'remediations' && !remediationsBuilt){ renderRemediations(); remediationsBuilt = true; }
  if (v === 'regions' && !regionsBuilt){ renderRegions(); regionsBuilt = true; }
  if (v === 'paths' && !pathsBuilt){ renderPaths(); pathsBuilt = true; }
  document.querySelectorAll('.viewtabs button').forEach(b =>
    b.setAttribute('aria-selected', String(b.dataset.view === v)));
}

function renderRemediations(){
  const R = D.remediations;
  if (!R || !R.commits || !R.commits.length){ $('#remediationsView').innerHTML =
    '<div class="remwrap"><p class="rlede">No commit_map.json data embedded.</p></div>'; return; }
  const BW = {keep:0, 'rework-deeper':0, drop:0};
  R.commits.forEach(c => BW[c.bucket]++);
  const spawnedN = R.commits.filter(c => c.spawned.length).length;

  const fchip = (t, spawn) => `<span class="fchip ${spawn?'spawn':''}" data-uid="${esc(t.uid)}" title="${esc(t.title)}">
    <span class="sd" style="background:var(--${SEVVAR[t.severity]||'info'})"></span>
    <span class="u">${esc(t.uid)}</span>${t.mech?`<span class="mt">${esc(t.mech)}</span>`:''}${t.repro==='reproduced'?'<span class="pc">✓</span>':''}</span>`;

  const rows = R.commits.map(c => `<tr>
    <td class="sha">${esc(c.sha)}<div class="subj">${esc(c.subject)}</div></td>
    <td>${c.addressed.length ? c.addressed.map(t=>fchip(t,false)).join('') : '<span class="svg-lbl-s">—</span>'}</td>
    <td><span class="mtag">${esc(c.mech)}</span></td>
    <td><span class="bkt ${esc(c.bucket)}">${esc(c.bucket)}</span>${c.decentralization_flag?' <span class="flagdot" title="'+esc(c.decentralization_note)+'">⚑ trust</span>':''}</td>
    <td>${c.spawned.length ? c.spawned.map(t=>fchip(t,true)).join('') : '<span class="svg-lbl-s">—</span>'}</td>
    <td class="remrat">${esc(c.rationale)}</td>
  </tr>`).join('');

  const nm = (R.unmerged.never_merged_criticals || []).map(b => `<div class="nmcard">
    <h3>${esc(b.branch||b.name||'')}</h3><p>${esc(b.rationale||b.note||b.fixes||'')}</p></div>`).join('');
  const trove = (R.unmerged.fix_star_scan || []).map(f => `<div class="trow">
    <span class="mt">${esc(f.likely_mech||f.mech||'?')}</span><span class="br">${esc(f.branch)}</span></div>`).join('');

  $('#remediationsView').innerHTML = `<div class="remwrap">
    <div class="eyebrow">What the 24 remediation commits did — and what to keep</div>
    <div class="mstat">
      <div class="ms"><span class="v num" style="color:var(--low)">${BW.keep}</span><span class="k">keep as-is</span></div>
      <div class="ms"><span class="v num" style="color:var(--med)">${BW['rework-deeper']}</span><span class="k">rework deeper</span></div>
      <div class="ms"><span class="v num" style="color:var(--info)">${BW.drop}</span><span class="k">drop</span></div>
      <div class="ms"><span class="v num" style="color:var(--crit)">${spawnedN}</span><span class="k">spawned new findings</span></div>
    </div>
    <div class="gitnote">${esc(R.git.note||'')} Rollback baseline <code>${esc(R.git.rollback||'')}</code>; final state <code>${esc(R.git.final||'')}</code>. The unmerged branches below branch off the <b>final</b> state and were never merged into it — so their fixes are absent from production and would need re-applying onto the rework.</div>
    <div class="remtable"><table class="rem"><thead><tr>
      <th>Commit</th><th>Findings addressed</th><th>Mech</th><th>Verdict</th><th>Findings spawned</th><th>Why</th>
    </tr></thead><tbody>${rows}</tbody></table></div>
    <div class="remsec"><h2>Never-merged fixes for still-open findings</h2>
      <p class="sub">Both branch off the final state (${esc(R.git.final||'')}) and fix findings open at baseline; neither ever landed.</p>${nm}</div>
    <div class="remsec"><h2>The unmerged <code>fix/*</code> remediation trove — ${(R.unmerged.fix_star_scan||[]).length} branches</h2>
      <p class="sub">A later remediation pass, never merged, that covers mechanisms the shipped code never touched. Mine these before writing fixes from scratch.</p>
      <div class="trove">${trove}</div></div>
  </div>`;
}

function renderRootcauses(){
  const rc = D.rootcauses;
  if (!rc || !rc.clusters || !rc.clusters.length){ $('#rootcausesView').innerHTML =
    '<div class="rcwrap"><p class="rlede">No reclustered.json data embedded.</p></div>'; return; }
  const memFindings = ids => D.findings.filter(f => ids.includes(f.uid));
  const W = {Critical:8,High:4,Medium:2,Low:1,Info:0};

  const enriched = rc.clusters.map(m => {
    const fs = memFindings(m.member_uids);
    const c = {}; fs.forEach(f => c[f.severity] = (c[f.severity]||0)+1);
    return {m, fs, c, weight: fs.reduce((n,f)=>n+W[f.severity],0), hasCH: fs.some(f=>f.severity==='Critical'||f.severity==='High')};
  }).sort((a,b) => b.weight - a.weight || b.fs.length - a.fs.length);

  const card = ({m,fs,c}) => {
    const t = fs.length || 1;
    const band = SEV.map(s => c[s] ? `<i style="width:${c[s]/t*100}%;background:var(--${SEVVAR[s]})"></i>` : '').join('');
    const sig = SEV.filter(s => c[s]).map(s => `${c[s]}${s[0]}`).join(' ');
    return `<div class="mcard">
      <div class="hd"><div class="mid">${esc(m.id)}</div><h3>${esc(m.label)}</h3></div>
      <div class="band">${band}</div>
      <div class="rem"><b>Single structural fix</b>${esc(m.remediation)}</div>
      <div class="ft"><span>${fs.length} findings</span><span>${sig}</span>
        <button class="go" data-mech-find="${esc(m.id)}">filter →</button></div>
    </div>`;
  };
  const spine = enriched.filter(e => e.hasCH);
  const tail = enriched.filter(e => !e.hasCH);
  const survived = rc.old_to_new.filter(o => o.new_mechs.length === 1).length;

  const tierBlock = (title, sub, items) => items.length
    ? `<div class="tier"><h2>${title}</h2><p class="tiersub">${sub}</p><div class="mgrid">${items.map(card).join('')}</div></div>` : '';

  const cardsHtml =
    tierBlock('Structural spine', `${spine.length} mechanisms that carry every Critical and High. Each row is one fix that retires the whole group — this is the rework queue.`, spine) +
    tierBlock('Configuration, trust surface &amp; long tail', `${tail.length} mechanisms holding Medium/Low/Info only: config edges, accounting widths, metadata, events, deployment. Small independent fixes or drops, several shaped by the decentralization filter.`, tail);

  const diff = rc.old_to_new.map(o => {
    const fan = o.new_mechs.length >= 3;
    return `<div class="diffrow">
      <div class="old ${fan?'fan':''}">${esc(o.old_cluster)}${fan?'<span class="fantag">fans out</span>':''}</div>
      <div class="ar">→</div>
      <div class="new">${o.new_mechs.map(x => `<span class="mchip">${esc(x)}</span>`).join('')}</div>
    </div>`;
  }).join('');

  $('#rootcausesView').innerHTML = `<div class="rcwrap">
    <div class="rchead">
      <div class="eyebrow">Revised taxonomy — keyed by root cause, not symptom</div>
      <div class="mstat">
        <div class="ms"><span class="v num">${rc.clusters.length}</span><span class="k">root mechanisms</span></div>
        <div class="ms"><span class="v num">${spine.length}</span><span class="k">carry the C/H risk</span></div>
        <div class="ms"><span class="v num">${survived}/${rc.old_to_new.length}</span><span class="k">audit clusters survived intact</span></div>
      </div>
      <p class="big">${esc(rc.headline)}</p>
    </div>
    ${cardsHtml}
    <div class="diff"><h2>How the ${rc.old_to_new.length} audit clusters map onto the ${rc.clusters.length} root mechanisms</h2>
      <p class="sub">Only ${survived} old clusters survived intact. The two heaviest fanned across five
      mechanisms each — the concrete evidence that the audit taxonomy grouped by symptom, so one
      "cluster fix" never mapped to one code change.</p>${diff}</div>
  </div>`;
}

// findings in the work-list whose execution region == a given key
function regionFindings(key){
  return D.findings.filter(f => f.region === key && !f.duplicate_of && f.scope !== 'beacon-internal');
}

function renderRegions(){
  D.regions.rows.forEach(r => RNAME[r.key] = r.name);
  const S = D.regions.summary;
  const rows = D.regions.rows.slice().sort((a,b) =>
    (SEV_W(b.severity_mix) - SEV_W(a.severity_mix)) || b.n_findings - a.n_findings);

  let h = `<div class="regionwrap">
    <p class="rlede">The execution model splits into <b>${D.regions.rows.length} regions</b>, derived
    only from which storage a path touches and in which phase — <b>never from the finding text</b>.
    That independence is the point: it lets us diff this grouping against the hand-drawn clusters.
    Of ${S.in_scope_findings} in-scope findings, ${S.mapped_findings} map onto a region
    (${S.unmapped_findings} unmapped). Cards are ordered by concentrated severity.</p>
    <div class="rgrid">`;

  for (const r of rows){
    const m = r.severity_mix, t = r.n_findings || 1;
    const band = SEV.map(s => m[s] ? `<i style="width:${m[s]/t*100}%;background:var(--${SEVVAR[s]})"></i>` : '').join('');
    const sig = SEV.filter(s => m[s]).map(s => `${m[s]} ${s}`).join(' · ') || 'no mapped findings';
    const choke = (r.owns_slots||[]).length;
    h += `<div class="rcard" style="${rcStyle(r.key)}">
      <div class="hd">
        <div class="top">${rchip(r.key)}<span class="who">${r.n_entry_points} entry pts · trading ${esc(r.trading_coverage||'—')}</span></div>
        <h3>${esc(r.name)}</h3>
      </div>
      <div class="hd" style="padding-top:0"><p class="bl">${esc(r.blurb)}</p></div>
      <div class="band">${band}</div>
      <div class="ft">
        <div class="stat"><span class="n">${r.n_findings}</span><span class="l">findings</span></div>
        <div class="stat"><span class="n">${choke}</span><span class="l">owned slots</span></div>
        <div class="flags">
          ${r.mandatory_prefix ? '<span class="pill mand">mandatory prefix</span>' : ''}
        </div>
      </div>
      <div class="hd" style="padding:8px 16px 0"><span class="who" style="text-align:left">${sig}</span></div>
      ${r.n_findings ? `<button class="findlink" data-region-find="${esc(r.key)}">Filter ${r.n_findings} findings in this region →</button>` : '<div style="height:12px"></div>'}
    </div>`;
  }
  h += `</div>`;

  // collapse leaderboard
  const cmax = Math.max(...D.regions.collapse.map(c => c.severity_weight), 1);
  h += `<div class="collapse"><h2>Collapse candidates — one change, many findings</h2>
    <p class="sub">A region scores here when it is a mandatory prefix of the trading paths or owns a
    high-blast choke slot, and carries enough findings that a single structural change at its
    checkpoint plausibly neutralizes several at once. Bar = concentrated severity weight.</p>`;
  for (const c of D.regions.collapse){
    const why = c.mandatory_prefix ? 'mandatory prefix of trading paths' : `choke slot, blast radius ${c.max_choke_blast}`;
    h += `<div class="crow">
      <div><div class="lbl">${rchip(c.region)}</div><div class="why">${esc(why)} · leverage ${c.leverage}</div></div>
      <div class="meter" style="${rcStyle(c.region)}"><i style="width:${c.severity_weight/cmax*100}%"></i></div>
      <div class="val">${c.n_findings} finds</div>
    </div>`;
  }
  h += `</div>`;

  // taxonomy tension
  const split = Object.entries(D.regions.split).sort((a,b) =>
    Object.values(b[1]).reduce((x,y)=>x+y,0) - Object.values(a[1]).reduce((x,y)=>x+y,0));
  h += `<div class="split"><h2>Taxonomy tension — ${split.length} hand-clusters span multiple regions</h2>
    <p class="sub">Each row is a hand-drawn cluster whose findings scatter across more than one
    execution region. This is the concrete signal that the current clusters group by finding
    similarity rather than by code locus — so a single "cluster fix" doesn't map to a single change.</p>`;
  for (const [cl, rc] of split){
    const chips = Object.entries(rc).sort((a,b)=>b[1]-a[1])
      .map(([k,n]) => `<span class="rchip" style="${rcStyle(k)}"><span class="rdot"></span>${esc(RNAME[k]||k)} ×${n}</span>`).join('');
    h += `<div class="splitrow"><span class="cn">${esc(cl)}</span><span class="rs">${chips}</span></div>`;
  }
  h += `</div></div>`;
  $('#regionsView').innerHTML = h;
}
function SEV_W(mix){ return (mix.Critical||0)*8+(mix.High||0)*4+(mix.Medium||0)*2+(mix.Low||0); }

function renderPaths(){
  D.regions.rows.forEach(r => RNAME[r.key] = r.name);
  const eps = D.entry_points;
  const groups = {};
  eps.forEach(e => { (groups[e.contract] = groups[e.contract] || []).push(e); });
  const cov = D.coverage;
  let list = `<div class="epgroup" style="margin-top:2px">${cov.tested}/${cov.total} entry points covered by tests</div>`;
  for (const [c, arr] of Object.entries(groups)){
    list += `<div class="epgroup">${esc(c)}</div>`;
    for (const e of arr){
      list += `<button class="epbtn" data-ep="${esc(e.name)}" aria-pressed="false">
        <span class="cov ${e.tested?'y':'n'}" title="${e.tested?'tested':'no test coverage'}"></span>
        <span class="nm">${esc(e.name)}</span></button>`;
    }
  }
  $('#eplist').innerHTML = list;
  // open the first mutating unlock-crossing entry point by default
  const first = eps.find(e => e.crosses_unlock) || eps[0];
  selectEp(first.name);
}

function selectEp(name){
  const e = D.entry_points.find(x => x.name === name); if (!e) return;
  document.querySelectorAll('.epbtn').forEach(b => b.setAttribute('aria-pressed', String(b.dataset.ep === name)));
  const phasesPresent = new Set(e.steps.map(s => s.p).filter(Boolean));
  if (e.writes.length) phasesPresent.add('state-write');
  const reachIdx = D.regions.spine.indexOf(e.spine_reach);
  const spine = D.regions.spine.map((p,i) => {
    const on = phasesPresent.has(p), reach = (i === reachIdx);
    return `<div class="ph ${reach?'reach':(on?'on':'')}"><div class="nm">${esc(p)}</div></div>`;
  }).join('');

  const slotChip = (s, kind) => `<div class="slot" style="--rc:${RCOLOR[regionOfSlot(s)]||'var(--line-2)'}">${esc(s)}</div>`;
  const reads = e.reads.length ? e.reads.map(s => slotChip(s)).join('') : '<span class="svg-lbl-s">— none —</span>';
  const writes = e.writes.length ? e.writes.map(s => slotChip(s)).join('') : '<span class="svg-lbl-s">— none —</span>';
  const seams = e.seams.length ? e.seams.map(s => rchip(regionOfSlot(s) || seamRegion(s))).join('') : '<span class="svg-lbl-s">— none —</span>';

  const steps = e.steps.map(s => `<div class="tstep ${s.k==='revert'?'revert':(s.k==='write'||s.k==='mutate'?'write':'')}">
    <span class="ph">${esc(s.p||'')}</span><span class="kd">${esc(s.k)}</span><span class="dt">${esc(s.d)}</span></div>`).join('');

  const finds = [];
  new Set(e.regions).forEach(k => regionFindings(k).forEach(f => finds.push(f)));
  finds.sort((a,b) => SEV.indexOf(a.severity) - SEV.indexOf(b.severity));
  const seen = new Set();
  const findRows = finds.filter(f => !seen.has(f.uid) && seen.add(f.uid)).slice(0,40).map(f =>
    `<div class="pfrow" data-uid="${esc(f.uid)}"><span class="sev" style="--sv:var(--${SEVVAR[f.severity]});--sv-wash:var(--${SEVVAR[f.severity]}-wash)">${esc(f.severity)}</span>
     <span class="u">${esc(f.uid)}</span><span class="t">${esc(f.title)}</span></div>`).join('');

  $('#pathmain').innerHTML = `
    <div class="pathhero">
      <h2>${esc(e.contract)}.${esc(e.name)}</h2>
      <div class="loc">${esc(e.file)}:${e.line} · ${esc(e.mutability)}</div>
      <div class="badges">
        <span class="badge ${e.tested?'ok':'warn'}">${e.tested?'tested':'no test coverage'}</span>
        ${e.crosses_unlock?'<span class="badge unlock">crosses V4 unlock</span>':''}
        <span class="badge">reaches: ${esc(e.spine_reach||'—')}</span>
        ${e.regions.map(rchip).join('')}
      </div>
    </div>
    <div class="spine">${spine}</div>
    <div class="pcols">
      <div class="pbox"><h4>State read (${e.reads.length})</h4><div class="slotlist">${reads}</div></div>
      <div class="pbox"><h4>State written (${e.writes.length})</h4><div class="slotlist">${writes}</div></div>
    </div>
    <div class="pbox" style="margin-bottom:18px"><h4>Module seams called (${e.seams.length})</h4><div class="seamrow">${seams}</div></div>
    <div class="pfind"><h4>Findings in the regions this path traverses (${findRows?new Set(finds.map(f=>f.uid)).size:0})</h4>${findRows||'<span class="svg-lbl-s">none mapped</span>'}</div>
    <details class="trace" ${e.steps.length<30?'open':''}><summary>Execution trace — ${e.steps.length} significant steps (AST document order)</summary>
      <div class="steps">${steps}</div></details>`;
}
function seamRegion(s){
  if (s.includes('funding')||s.includes('beacon')) return 'accrual';
  if (s.includes('fees')) return 'fees';
  if (s.includes('marginRatios')) return 'margin-gate';
  if (s.includes('priceImpact')||s.includes('pricing')) return 'amm-settlement';
  return '';
}

document.addEventListener('click', e => {
  const t = e.target.closest('[data-preset],[data-facet],[data-clear],[data-view],[data-cluster],[data-close],[data-sort],[data-ep],[data-region-find],[data-mech-find],[data-uid]');
  if (!t) return;
  if (t.dataset.ep){ selectEp(t.dataset.ep); return; }
  if (t.dataset.regionFind){
    state.preset='work'; state.sel={region:new Set([t.dataset.regionFind])};
    setView('findings'); renderRail(); renderTable(); window.scrollTo({top:0,behavior:'smooth'}); return;
  }
  if (t.dataset.mechFind){
    const id = t.dataset.mechFind;
    const label = (D.findings.find(f => f.mech_id === id) || {}).mechanism || '';
    state.preset='all'; state.sel={mechanism:new Set([label])};
    setView('findings'); renderRail(); renderTable(); window.scrollTo({top:0,behavior:'smooth'}); return;
  }
  if (t.dataset.preset){ state.preset = t.dataset.preset; state.sel = {}; renderRail(); renderTable(); }
  else if (t.dataset.facet){
    const k = t.dataset.facet, v = t.dataset.val;
    state.sel[k] = state.sel[k] || new Set();
    state.sel[k].has(v) ? state.sel[k].delete(v) : state.sel[k].add(v);
    renderRail(); renderTable();
  }
  else if (t.dataset.clear){ state.sel = {}; state.q=''; $('#q').value=''; renderRail(); renderTable(); }
  else if (t.dataset.view){ setView(t.dataset.view); }
  else if (t.dataset.close){ closeDrawer(); }
  else if (t.dataset.sort){
    const k = t.dataset.sort;
    if (state.sort === k) state.dir *= -1; else { state.sort = k; state.dir = 1; }
    document.querySelectorAll('th[data-sort] .ar').forEach(a => a.textContent='');
    t.querySelector('.ar').textContent = state.dir > 0 ? ' ↑' : ' ↓';
    renderTable();
  }
  else if (t.dataset.uid){ t.dataset.uid === state.open ? closeDrawer() : openDrawer(t.dataset.uid); }
});
$('#scrim').addEventListener('click', closeDrawer);
document.addEventListener('keydown', e => { if (e.key === 'Escape') closeDrawer(); });
$('#q').addEventListener('input', e => { state.q = e.target.value; renderRail(); renderTable(); });

D.regions.rows.forEach(r => RNAME[r.key] = r.name);
renderRail(); renderTable(); setView('findings');
"""


def main() -> None:
    payload = build_payload()
    total = len(payload["findings"])
    uniq = sum(1 for f in payload["findings"] if not f["duplicate_of"])
    work = sum(
        1
        for f in payload["findings"]
        if not f["duplicate_of"]
        and f["scope"] != "beacon-internal"
        and f["baseline_applicability"] != "remediation-introduced"
    )
    beacon = sum(1 for f in payload["findings"] if not f["duplicate_of"] and f["scope"] == "beacon-internal")
    remed = sum(
        1
        for f in payload["findings"]
        if not f["duplicate_of"]
        and f["scope"] != "beacon-internal"
        and f["baseline_applicability"] == "remediation-introduced"
    )

    funnel = [
        ("Raw findings", total, ""),
        ("Duplicates", f"−{total - uniq}", "drop"),
        ("Beacon-internal", f"−{beacon}", "drop"),
        ("Remediation-only", f"−{remed}", "drop"),
        ("Real work list", work, "term"),
    ]
    funnel_html = "".join(
        f'<div class="fstep {cls}"><div class="v">{v}</div><div class="k">{k}</div></div>'
        for k, v, cls in funnel
    )

    cols = [
        ("uid", "Finding"), ("severity", "Severity"), ("title", "What it says"),
        ("cluster", "Root-cause cluster"), ("seam_class", "Module seam"),
        ("baseline_applicability", "At baseline"),
    ]
    thead = "".join(f'<th data-sort="{k}">{lbl}<span class="ar"></span></th>' for k, lbl in cols)

    mech = mech_html()

    html = f"""<title>Perp City — Audit Atlas</title>
<style>{CSS}</style>

<header class="masthead">
  <h1>Perp City audit atlas</h1>
  <span class="sub">203 findings → 24 root mechanisms · 9 regions · 25/25 C+H reproduced · baseline <code>4bbe554</code></span>
  <span class="spacer"></span>
  <div class="viewtabs" role="tablist">
    <button data-view="findings" role="tab" aria-selected="true">Findings</button>
    <button data-view="rootcauses" role="tab" aria-selected="false">Root causes</button>
    <button data-view="remediations" role="tab" aria-selected="false">Remediations</button>
    <button data-view="regions" role="tab" aria-selected="false">Regions</button>
    <button data-view="paths" role="tab" aria-selected="false">Paths</button>
    <button data-view="mechanism" role="tab" aria-selected="false">Economic model</button>
  </div>
</header>

<div class="funnel" id="funnel">{funnel_html}</div>

<div class="shell">
  <aside class="rail" id="rail"></aside>
  <main class="main">
    <div id="findingsView">
      <div class="statusbar">
        <input id="q" class="searchbox" style="max-width:230px;margin:0" placeholder="Search findings…" aria-label="Search findings">
        <span class="count" id="count"></span>
        <div class="sevbar" id="sevbar"></div>
        <div class="sevkey" id="sevkey"></div>
      </div>
      <div class="tablewrap">
        <table><thead><tr>{thead}</tr></thead><tbody id="tbody"></tbody></table>
      </div>
    </div>
  </main>
</div>

<div id="rootcausesView" hidden></div>
<div id="remediationsView" hidden></div>
<div id="regionsView" hidden></div>
<div id="pathsView" hidden>
  <div class="pathshell">
    <aside class="eplist" id="eplist"></aside>
    <main class="pathmain" id="pathmain"></main>
  </div>
</div>
<div id="mechanismView" hidden>{mech}</div>

<div class="scrim" id="scrim"></div>
<aside class="drawer" id="drawer" aria-label="Finding detail"></aside>

<script>window.__DATA__ = {json.dumps(payload, separators=(",", ":"), ensure_ascii=False)};</script>
<script>{JS}</script>
"""

    out = ANALYSIS / "dashboard.html"
    out.write_text(html, encoding="utf-8")
    print(f"wrote {out.relative_to(REPO)}  {len(html)/1024:.0f} KB")
    print(f"  {total} findings, {uniq} unique, {work} in scope, {len(payload['clusters'])} clusters")
    print(f"  {len(payload['entry_points'])} entry points, {len(payload['regions']['rows'])} regions, "
          f"{len(payload['regions']['collapse'])} collapse candidates")


if __name__ == "__main__":
    main()
