#!/usr/bin/env python3
"""Consolidated mechanism-first implementation plan.

Joins the deterministic evidence pack (plan_input.json — findings, PoC reproductions, region /
choke-point facts, retired commits, unmerged branches) with the workflow-authored narrative
(plan_sections.json — root cause, structural change, per-finding FIX/ACCEPT + how). One
comprehensive single-scroll page (and implementation-plan.json), ordered by severity weight within
four tiers. Splittable into presentable pieces later.
"""

from __future__ import annotations

import json
import re
from pathlib import Path


def render_fix(text: str) -> str:
    """Render 'The one change', turning a (1)…(2)… or (a)…(b)… enumeration into an <ol>."""
    m = re.search(r"\((\d+|[a-z])\)\s", text)
    if not m:
        return f'<div class="fix"><span class="lbl">Solution</span><p>{text}</p></div>'
    digit = m.group(1).isdigit()
    parts = re.split(r"\s*\((\d+)\)\s+" if digit else r"\s*\(([a-z])\)\s+", text)
    lead, items = parts[0].strip(), parts[2::2]
    lead_html = f"<p class='fixlead'>{lead}</p>" if lead else ""
    lis = "".join(f"<li>{it.strip()}</li>" for it in items)
    ol = f'<ol{"" if digit else " type=a"}>{lis}</ol>'
    return f'<div class="fix"><span class="lbl">Solution</span>{lead_html}{ol}</div>'

REPO = Path(__file__).resolve().parents[2]
ANALYSIS = REPO / "audit" / "analysis"

TIERS = [
    ("Structural spine", "Carries every Critical and High — this is the rework.",
     ["A", "B", "C", "D", "E", "F", "G", "H", "J", "K", "L", "Y"]),
    ("Accounting & safety hardening", "Correctness and liveness backstops.", ["M", "I", "N"]),
    ("Config & trust surface", "Where the decentralization filter bites — prefer mechanical over trusted.",
     ["O", "P", "S", "T"]),
    ("Surface & informational", "Mostly small fixes or documented accepts.", ["Q", "R", "V", "W", "X"]),
]
SEV = ["Critical", "High", "Medium", "Low", "Info"]
SEVVAR = {"Critical": "crit", "High": "high", "Medium": "med", "Low": "low", "Info": "info"}
W = {"Critical": 8, "High": 4, "Medium": 2, "Low": 1, "Info": 0}

# Descriptive names and curated order, filled in as we review each mechanism. The letter stays
# as a stable handle. Named/ordered mechanisms lead; the rest trail by severity weight.
NAMES = {
    "A": "Manipulation-resistant risk pricing",
    "Y": "Beacon-anchored price-impact band",
}
ORDER = ["A", "Y"]


def build() -> str:
    pi = {m["id"]: m for m in json.loads((ANALYSIS / "plan_input.json").read_text())}
    secs = {s["id"]: s for s in json.loads((ANALYSIS / "plan_sections.json").read_text())}
    findings = {f["uid"]: f for f in json.loads((ANALYSIS / "findings.json").read_text())}

    # consolidated JSON (join)
    consolidated = []
    tot_fix = tot_acc = tot_repro = 0
    for mid, m in pi.items():
        sec = secs.get(mid, {})
        dh = {x["uid"]: x for x in sec.get("members", [])}
        members = []
        for mem in m["members"]:
            d = dh.get(mem["uid"], {})
            members.append({**mem, "disposition": d.get("disposition", "FIX"), "how": d.get("how", "")})
        consolidated.append({
            "id": mid, "label": m["label"], "weight": m["weight"],
            "root_cause": sec.get("root_cause", ""), "structural_change": sec.get("structural_change", ""),
            "evidence_note": sec.get("evidence_note", ""), "regions": m["regions"],
            "commits_retired": m["commits_retired"], "unmerged_branches": m["unmerged_branches"],
            "members": members,
        })
    (ANALYSIS / "implementation-plan.json").write_text(json.dumps(consolidated, indent=1))

    by_id = {c["id"]: c for c in consolidated}

    def chip(mem):
        rp = "<span class=pc>✓</span>" if mem.get("reproduced") else ""
        return (f'<span class="fchip"><span class="sd" style="background:var(--{SEVVAR.get(mem["severity"],"info")})"></span>'
                f'{mem["uid"]}{rp}</span>')

    tiers_html = []
    num = 0
    for tname, tsub, ids in TIERS:
        mechs = [by_id[i] for i in ids if i in by_id]
        mechs.sort(key=lambda c: (ORDER.index(c["id"]) if c["id"] in ORDER else 999, -c["weight"]))
        cards = []
        for c in mechs:
            num += 1
            mem = c["members"]
            mix = {s: sum(1 for x in mem if x["severity"] == s) for s in SEV}
            fix = sum(1 for x in mem if x["disposition"] == "FIX")
            acc = len(mem) - fix
            reproN = sum(1 for x in mem if x.get("reproduced"))
            band = "".join(f'<i style="width:{mix[s]/max(1,len(mem))*100}%;background:var(--{SEVVAR[s]})"></i>'
                           for s in SEV if mix[s])
            rows = "".join(
                f'<tr class="d-{x["disposition"].lower()}"><td class="fu">{chip(x)}<span class="rnd">{x["round"]}</span></td>'
                f'<td><span class="disp {x["disposition"].lower()}">{x["disposition"]}</span></td>'
                f'<td class="how">{x["how"]}</td></tr>'
                for x in sorted(mem, key=lambda z: SEV.index(z["severity"]))
            )
            retired = "".join(f'<span class="gc">{r}</span>' for r in c["commits_retired"]) or '<span class="none">none</span>'
            branches = "".join(f'<span class="gc br">{b}</span>' for b in c["unmerged_branches"]) or '<span class="none">none</span>'
            reg = " · ".join(c["regions"])
            cards.append(f'''<section class="mech" id="mech-{c['id']}">
  <div class="m-hd">
    <div class="mid">{num}</div>
    <div class="m-title"><h3>{NAMES.get(c['id'], c['label'])} <span class="mtag">{c['id']}</span></h3>
      <div class="m-sub">{len(mem)} findings · <b class="fx">{fix} fix</b>{f' · <b class="ac">{acc} accept</b>' if acc else ''} · {reproN} reproduced</div>
    </div>
    <div class="band">{band}</div>
  </div>
  <div class="m-body">
    <p class="root"><span class="lbl">Issue</span>{c['root_cause']}</p>
    {render_fix(c['structural_change'])}
    <div class="prov"><span class="pl">retires</span>{retired}<span class="pl">mine</span>{branches}<span class="pl">regions</span><span class="rg">{reg}</span></div>
    <table class="ft"><thead><tr><th>Finding</th><th>Disp.</th><th>How</th></tr></thead><tbody>{rows}</tbody></table>
  </div>
</section>''')
        tiers_html.append(f'<div class="tier"><h2>{tname}</h2><p class="tiersub">{tsub}</p>{"".join(cards)}</div>')
        tot_fix += sum(1 for c in mechs for x in c["members"] if x["disposition"] == "FIX")
        tot_acc += sum(1 for c in mechs for x in c["members"] if x["disposition"] == "ACCEPT")
        tot_repro += sum(1 for c in mechs for x in c["members"] if x.get("reproduced"))

    return f"""<title>Perp City — Implementation Plan</title>
<style>{CSS}</style>
<header class="masthead">
  <h1>Perp City — mechanism implementation plan</h1>
  <p class="lede">The 123 in-scope findings reduce to <b>24 root-cause mechanisms</b>. Each has one
  issue and one solution; the findings under it are the same bug seen from different angles. Every
  finding is a conscious decision — <b>FIX</b> (closed by the solution) or <b>ACCEPT</b> (rejected for
  a stated reason). Framed from the current repo state; ordered by severity weight within four tiers.</p>
  <div class="mstat">
    <div class="ms"><span class="v num">24</span><span class="k">mechanisms</span></div>
    <div class="ms"><span class="v num" style="color:var(--low)">{tot_fix}</span><span class="k">findings to fix</span></div>
    <div class="ms"><span class="v num" style="color:var(--info)">{tot_acc}</span><span class="k">accepted (won't fix)</span></div>
    <div class="ms"><span class="v num" style="color:var(--accent)">{tot_repro}</span><span class="k">reproduced by PoC</span></div>
  </div>
</header>
<main class="wrap">{"".join(tiers_html)}</main>
<footer class="foot">Evidence: reproductions from <code>audit/harness/repro/</code> (25/25 C+H), execution regions from the AST/trace path map.
Companion artifacts — Audit Atlas (findings), Findings Recommendations (per-commit), Economic Model.</footer>
"""


CSS = """
:root{--ground:#FBFBFC;--surface:#FFFFFF;--surface-2:#F4F6F8;--ink:#12161C;--ink-2:#3D4754;--ink-3:#5A6472;
--ink-4:#8A94A2;--line:#E7EAEE;--line-2:#D3D9E0;--accent:#0E7C86;--accent-wash:#E4F2F3;--accent-line:#9CCBCF;
--crit:#A81E12;--high:#C1571A;--med:#9A7015;--low:#3F7A4B;--info:#6B7280;
--crit-wash:#F9E7E5;--high-wash:#FBEDE2;--med-wash:#F7F0DE;--low-wash:#E7F1EA;--info-wash:#EEF0F3;
--shadow:0 1px 2px rgba(18,22,28,.05),0 6px 20px rgba(18,22,28,.05);
--mono:ui-monospace,"SF Mono",SFMono-Regular,Menlo,Consolas,monospace;--sans:ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,Arial,sans-serif;}
@media (prefers-color-scheme:dark){:root{--ground:#0C1014;--surface:#141A21;--surface-2:#1A222B;--ink:#E6EAF0;
--ink-2:#C3CCD7;--ink-3:#8B97A6;--ink-4:#69747F;--line:#232C36;--line-2:#2F3A46;--accent:#3DBFC9;
--accent-wash:#123039;--accent-line:#2A6E77;--crit:#F2685C;--high:#F0904A;--med:#D9B14A;--low:#68C489;--info:#9AA5B1;
--crit-wash:#2E1614;--high-wash:#2C1D12;--med-wash:#28220F;--low-wash:#12261A;--info-wash:#1B2027;
--shadow:0 1px 2px rgba(0,0,0,.5),0 8px 26px rgba(0,0,0,.4);}}
:root[data-theme="dark"]{--ground:#0C1014;--surface:#141A21;--surface-2:#1A222B;--ink:#E6EAF0;--ink-2:#C3CCD7;
--ink-3:#8B97A6;--ink-4:#69747F;--line:#232C36;--line-2:#2F3A46;--accent:#3DBFC9;--accent-wash:#123039;--accent-line:#2A6E77;
--crit:#F2685C;--high:#F0904A;--med:#D9B14A;--low:#68C489;--info:#9AA5B1;--crit-wash:#2E1614;--high-wash:#2C1D12;
--med-wash:#28220F;--low-wash:#12261A;--info-wash:#1B2027;}
:root[data-theme="light"]{--ground:#FBFBFC;--surface:#FFFFFF;--surface-2:#F4F6F8;--ink:#12161C;--ink-2:#3D4754;
--ink-3:#5A6472;--ink-4:#8A94A2;--line:#E7EAEE;--line-2:#D3D9E0;--accent:#0E7C86;--accent-wash:#E4F2F3;--accent-line:#9CCBCF;
--crit:#A81E12;--high:#C1571A;--med:#9A7015;--low:#3F7A4B;--info:#6B7280;--crit-wash:#F9E7E5;--high-wash:#FBEDE2;
--med-wash:#F7F0DE;--low-wash:#E7F1EA;--info-wash:#EEF0F3;}
*{box-sizing:border-box}
body{margin:0;background:var(--ground);color:var(--ink);font-family:var(--sans);font-size:14px;line-height:1.5;-webkit-font-smoothing:antialiased}
h1,h2,h3{margin:0;font-weight:640;letter-spacing:-.012em;text-wrap:balance}
code{font-family:var(--mono);font-size:.86em;background:var(--surface-2);padding:1px 5px;border-radius:4px}
.num{font-family:var(--mono);font-variant-numeric:tabular-nums}
.masthead{border-bottom:1px solid var(--line);background:var(--surface);padding:30px 26px 22px}
.masthead h1{font-size:22px}
.masthead .lede{max-width:80ch;color:var(--ink-2);font-size:13.5px;line-height:1.62;margin:12px 0 18px}
.masthead .lede b{color:var(--ink)}
.mstat{display:flex;border:1px solid var(--line);border-radius:10px;overflow:hidden;width:fit-content;background:var(--surface);box-shadow:var(--shadow)}
.mstat .ms{padding:11px 22px;border-right:1px solid var(--line);display:flex;flex-direction:column;gap:2px}
.mstat .ms:last-child{border-right:none}
.mstat .ms .v{font-size:23px;letter-spacing:-.02em;line-height:1}
.mstat .ms .k{font-family:var(--mono);font-size:10px;letter-spacing:.05em;text-transform:uppercase;color:var(--ink-4)}
.wrap{max-width:1000px;margin:0 auto;padding:24px 24px 10px}
.tier{margin-bottom:20px}
.tier>h2{font-size:16px;margin:24px 0 2px}
.tier>.tiersub{color:var(--ink-3);font-size:12.5px;margin:0 0 14px}
.mech{border:1px solid var(--line);border-radius:12px;background:var(--surface);box-shadow:var(--shadow);margin-bottom:14px;overflow:hidden}
.m-hd{display:flex;align-items:center;gap:13px;padding:14px 16px 12px}
.mid{flex:none;width:34px;height:34px;border-radius:9px;background:var(--accent);color:#fff;font-family:var(--mono);
font-weight:700;font-size:16px;display:flex;align-items:center;justify-content:center}
:root[data-theme="dark"] .mid,@media (prefers-color-scheme:dark){.mid{color:#07222A}}
.m-title{flex:1;min-width:0}
.m-title h3{font-size:14.5px;line-height:1.3}
.mtag{font-family:var(--mono);font-size:10.5px;font-weight:600;color:var(--ink-4);background:var(--surface-2);
border:1px solid var(--line);border-radius:5px;padding:0 6px;vertical-align:middle;margin-left:2px}
.m-sub{font-family:var(--mono);font-size:11px;color:var(--ink-4);margin-top:3px}
.m-sub .fx{color:var(--low)}.m-sub .ac{color:var(--info)}
.band{width:130px;flex:none;display:flex;height:6px;border-radius:3px;overflow:hidden;background:var(--surface-2)}
.band i{display:block}
.m-body{padding:0 16px 15px}
.m-body p{margin:0 0 9px;font-size:12.8px;line-height:1.55;color:var(--ink-2)}
.m-body .lbl{font-family:var(--mono);font-size:9.5px;letter-spacing:.07em;text-transform:uppercase;color:var(--ink-4);display:block;margin-bottom:2px}
.m-body .fix{background:var(--accent-wash);border-left:2px solid var(--accent);border-radius:6px;padding:10px 13px}
.m-body .fix .lbl{color:var(--accent)}
.m-body .fix p{margin:0}
.fix .fixlead{margin:0 0 8px!important;color:var(--ink-2)}
.fix ol{margin:0;padding-left:20px;display:flex;flex-direction:column;gap:7px}
.fix li{font-size:12.8px;line-height:1.5;color:var(--ink-2)}
.fix li::marker{color:var(--accent);font-family:var(--mono);font-size:11px}
.prov{display:flex;align-items:center;gap:6px;flex-wrap:wrap;margin:2px 0 12px;font-size:11px}
.prov .pl{font-family:var(--mono);font-size:9px;letter-spacing:.06em;text-transform:uppercase;color:var(--ink-4);margin-left:8px}
.prov .pl:first-child{margin-left:0}
.gc{font-family:var(--mono);font-size:10px;background:var(--surface-2);border:1px solid var(--line);border-radius:4px;padding:1px 6px;color:var(--ink-3)}
.gc.br{border-color:var(--accent-line);color:var(--accent)}
.prov .none{color:var(--ink-4);font-style:italic}
.prov .rg{color:var(--ink-3);font-family:var(--mono);font-size:10px}
table.ft{width:100%;border-collapse:collapse;font-size:12px;margin-top:4px}
table.ft th{text-align:left;font-family:var(--mono);font-size:9.5px;letter-spacing:.05em;text-transform:uppercase;
color:var(--ink-4);font-weight:500;padding:5px 8px;border-bottom:1px solid var(--line-2)}
table.ft td{padding:6px 8px;vertical-align:top;border-bottom:1px solid var(--line)}
table.ft tr:last-child td{border-bottom:none}
td.fu{white-space:nowrap}
.rnd{font-family:var(--mono);font-size:9px;color:var(--ink-4);margin-left:5px}
.fchip{display:inline-flex;align-items:center;gap:4px;font-family:var(--mono);font-size:10.5px}
.fchip .sd{width:7px;height:7px;border-radius:2px;flex:none}
.fchip .pc{color:var(--accent);font-weight:700}
.disp{font-family:var(--mono);font-size:9px;font-weight:700;letter-spacing:.05em;padding:2px 7px;border-radius:20px}
.disp.fix{background:var(--low-wash);color:var(--low)}
.disp.accept{background:var(--info-wash);color:var(--info)}
td.how{color:var(--ink-2);line-height:1.45}
tr.d-accept td.how{color:var(--ink-3);font-style:italic}
.foot{max-width:1000px;margin:0 auto;padding:18px 24px 50px;color:var(--ink-4);font-size:11.5px;line-height:1.6;border-top:1px solid var(--line)}
"""


def main() -> None:
    html = build()
    out = ANALYSIS / "implementation-plan.html"
    out.write_text(html, encoding="utf-8")
    print(f"wrote {out.relative_to(REPO)}  {len(html)/1024:.0f} KB")


if __name__ == "__main__":
    main()
