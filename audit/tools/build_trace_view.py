#!/usr/bin/env python3
"""Render path_phases.json as a visual execution-trace explorer.

A matrix (entry points x 8 lifecycle phases) drives a horizontal phase pipeline:
each selected action walks its denoised execution trace through Guard -> Accrue ->
Price -> Swap -> OI -> Settle -> Gate -> Transfer, with the mechanisms hardening
each phase (colored by validation status) and the real seams/state-writes/reverts.
"""
import json
from pathlib import Path

A = Path(__file__).resolve().parent.parent / "analysis"
data = json.loads((A / "path_phases.json").read_text())
CG = json.loads((A / "call_graph.json").read_text())

MECH_NAME = {
    "A": "Manipulation-resistant pricing", "Y": "Price-impact band", "B": "Initial-margin gate",
    "C": "Solvency-ledger consistency", "D": "Executable capacity", "E": "Fee basis",
    "F": "Tick / dust accounting", "G": "Beacon liveness & domain", "I": "AMM-spot integrity",
    "J": "Checkpointed accrual", "K": "Fee-loss waterfall", "L": "Cost-inclusive valuation",
    "N": "Unblockable payout", "Z": "Funding-magnitude clamp", "H": "Maker→taker conversion",
    "M": "Type-boundary arithmetic", "R": "Event fidelity", "V": "NFT self-transfer", "W": "Swap-path work",
}
# mechanism status comes from validation.json (verified -> ok, poc -> wip, else todo) — never hand-maintained
_val = json.loads((A / "validation.json").read_text()) if (A / "validation.json").exists() else {"mechanisms": {}}
STATUS = {m: ("ok" if v.get("status") == "verified" else "wip" if v.get("status") == "poc" else "todo")
          for m, v in _val.get("mechanisms", {}).items()}
GROUPS = [
    ("Taker", ["openTaker", "adjustTaker", "liquidateTaker", "backstopTaker"]),
    ("Maker", ["openMaker", "adjustMaker", "liquidateMaker", "backstopMaker"]),
    ("Value flow", ["donate", "collectCreatorFees", "collectProtocolFees"]),
    ("Admin / config", ["setBeacon", "setFeesModule", "setFundingModule", "setMarginRatiosModule",
                        "registerModule", "revoke", "abdicate", "setName", "initialize"]),
]
KIND_TAG = {  # step.kind/detail -> compact glyph + class
    "module-read": ("mod", "seam"), "write": ("wr", "wr"), "mutate": ("wr", "wr"),
    "delete": ("del", "wr"), "revert": ("rv", "rv"), "emit": ("ev", "ev"),
    "v4-call": ("swap", "sw"), "v4-unlock": ("v4", "sw"), "payout": ("pay", "pay"),
}

PAYLOAD = json.dumps({"phases": data["phases"], "entries": data["entries"],
                      "mechName": MECH_NAME, "status": STATUS,
                      "groups": [{"label": g, "names": n} for g, n in GROUPS],
                      "kindTag": KIND_TAG, "graph": CG})

HTML = """<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Perp City — Execution Trace</title>
<style>
:root{
  --ground:#f3f5f8; --surface:#ffffff; --raised:#fbfcfe; --line:#dde3ea; --line-2:#eef1f5;
  --ink:#182231; --ink-2:#48566a; --ink-3:#7a8798; --accent:#2f7fd6; --accent-2:#1f6ac0;
  --accent-soft:#e6f0fb; --ok:#2a9d4a; --warn:#b3830f; --todo:#9aa4b0; --up:#7c5cd6;
  --crit:#d23b3b; --high:#e06a2c; --med:#b3830f; --low:#3b7dd8;
  --mono:ui-monospace,"SF Mono","JetBrains Mono",Menlo,Consolas,monospace;
  --sans:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;
}
:root:not([data-theme="light"]){@media (prefers-color-scheme:dark){:root{}}}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]){
  --ground:#0c0f14; --surface:#141a22; --raised:#1a212b; --line:#28313d; --line-2:#1c232d;
  --ink:#e6edf3; --ink-2:#a7b4c2; --ink-3:#6c7b8b; --accent:#4d9fec; --accent-2:#6cb2f2;
  --accent-soft:#13243a; --ok:#3fb950; --warn:#d7a739; --todo:#6e7681; --up:#a371f7;
  --crit:#f85149; --high:#ff7b52; --med:#d7a739; --low:#58a6ff;
}}
:root[data-theme="dark"]{
  --ground:#0c0f14; --surface:#141a22; --raised:#1a212b; --line:#28313d; --line-2:#1c232d;
  --ink:#e6edf3; --ink-2:#a7b4c2; --ink-3:#6c7b8b; --accent:#4d9fec; --accent-2:#6cb2f2;
  --accent-soft:#13243a; --ok:#3fb950; --warn:#d7a739; --todo:#6e7681; --up:#a371f7;
  --crit:#f85149; --high:#ff7b52; --med:#d7a739; --low:#58a6ff;
}
*{box-sizing:border-box}
body{margin:0;background:var(--ground);color:var(--ink);font-family:var(--sans);
  font-size:14px;line-height:1.5;-webkit-font-smoothing:antialiased}
.wrap{max-width:1280px;margin:0 auto;padding:26px 22px 80px}
header{display:flex;flex-wrap:wrap;align-items:baseline;gap:12px 18px;margin-bottom:4px}
h1{font-size:22px;font-weight:680;letter-spacing:-.02em;margin:0;text-wrap:balance}
h1 .sub{color:var(--ink-3);font-weight:520}
.tag{font-family:var(--mono);font-size:11px;color:var(--ink-3);border:1px solid var(--line);
  border-radius:5px;padding:2px 7px}
.lede{color:var(--ink-2);max-width:70ch;margin:8px 0 22px;font-size:13.5px}
.themebtn{margin-left:auto;font-family:var(--mono);font-size:11.5px;color:var(--ink-2);
  background:var(--surface);border:1px solid var(--line);border-radius:6px;padding:5px 10px;cursor:pointer}
.themebtn:hover{border-color:var(--accent)}
h2{font-size:12px;font-weight:640;text-transform:uppercase;letter-spacing:.09em;color:var(--ink-3);
  margin:30px 0 12px}
/* ---- matrix ---- */
.matrix{overflow-x:auto;border:1px solid var(--line);border-radius:11px;background:var(--surface)}
table{border-collapse:collapse;width:100%;min-width:720px}
th,td{padding:0;text-align:center}
thead th{font-family:var(--mono);font-size:9.5px;font-weight:600;text-transform:uppercase;
  letter-spacing:.05em;color:var(--ink-3);padding:9px 4px 8px;border-bottom:1px solid var(--line);
  vertical-align:bottom}
thead th.pnum{color:var(--ink-2)}
tbody tr{border-bottom:1px solid var(--line-2)}
tbody tr:last-child{border-bottom:none}
.grp td{font-family:var(--mono);font-size:9.5px;letter-spacing:.09em;text-transform:uppercase;
  color:var(--ink-3);text-align:left;padding:11px 12px 4px;background:var(--raised)}
td.rowname{text-align:left;padding:0}
td.rowname button{width:100%;text-align:left;font-family:var(--mono);font-size:12px;color:var(--ink-2);
  background:none;border:none;padding:7px 12px;cursor:pointer;border-left:2px solid transparent}
tr.sel td.rowname button{color:var(--accent);border-left-color:var(--accent);font-weight:640}
td.rowname button:hover{color:var(--ink)}
.cell{width:34px;height:30px;position:relative}
.dot{width:11px;height:11px;border-radius:3px;margin:0 auto;display:block}
.dot.on{background:var(--todo)}
.dot.ok{background:var(--ok)} .dot.wip{background:var(--warn)}
tr.sel .cell .dot{outline:2px solid var(--accent);outline-offset:1px}
/* ---- pipeline ---- */
.pipehead{display:flex;flex-wrap:wrap;align-items:baseline;gap:10px 16px;margin:4px 0 14px}
.pipehead .nm{font-family:var(--mono);font-size:17px;font-weight:640;color:var(--ink);letter-spacing:-.01em}
.pipehead .meta{font-family:var(--mono);font-size:11.5px;color:var(--ink-3)}
.pipehead .meta b{color:var(--ink-2);font-weight:600}
.pipe{display:grid;grid-auto-flow:column;grid-auto-columns:minmax(184px,1fr);gap:0;
  overflow-x:auto;border:1px solid var(--line);border-radius:12px;background:var(--surface)}
.station{border-right:1px solid var(--line-2);padding:0;display:flex;flex-direction:column;min-width:184px}
.station:last-child{border-right:none}
.station.off{opacity:.42}
.st-head{padding:12px 13px 11px;border-bottom:1px solid var(--line-2);position:relative}
.st-head .pn{font-family:var(--mono);font-size:10px;color:var(--ink-3);letter-spacing:.04em}
.station.on .st-head .pn{color:var(--accent)}
.st-head .pl{font-size:13px;font-weight:620;letter-spacing:-.01em;margin-top:2px}
.st-head .pd{font-size:11px;color:var(--ink-3);margin-top:3px;line-height:1.35;min-height:29px}
.station.on .st-head{background:linear-gradient(180deg,var(--accent-soft),transparent)}
.flow{height:3px;background:var(--line);position:relative}
.station.on .flow{background:var(--accent)}
.mechs{display:flex;flex-wrap:wrap;gap:4px;padding:10px 12px 4px}
.mchip{font-family:var(--mono);font-size:10.5px;font-weight:600;border-radius:5px;padding:2px 6px;
  border:1px solid var(--line);color:var(--ink-2);cursor:default;display:inline-flex;gap:4px;align-items:center}
.mchip .sd{width:6px;height:6px;border-radius:50%;background:var(--todo)}
.mchip.ok .sd{background:var(--ok)} .mchip.wip .sd{background:var(--warn)}
.mchip.ok{border-color:color-mix(in oklab,var(--ok) 45%,var(--line))}
.mchip.wip{border-color:color-mix(in oklab,var(--warn) 45%,var(--line))}
.steps{padding:6px 12px 13px;display:flex;flex-direction:column;gap:0}
.step{display:flex;gap:7px;align-items:baseline;padding:3px 0;font-family:var(--mono);font-size:11px;
  border-top:1px solid var(--line-2)}
.step:first-child{border-top:none}
.k{flex:none;width:30px;font-size:9px;font-weight:700;letter-spacing:.02em;text-transform:uppercase;
  padding:1px 0;text-align:center;border-radius:3px;color:var(--ink-3);background:var(--line-2)}
.k.seam{color:var(--accent-2);background:var(--accent-soft)}
.k.rv{color:var(--crit)} .k.wr{color:var(--ink-2)} .k.ev{color:var(--ink-3)}
.k.sw{color:var(--high)} .k.pay{color:var(--ok)}
.d{color:var(--ink-2);word-break:break-word;line-height:1.4}
.d .ln{color:var(--ink-3);font-size:9.5px}
.empty{color:var(--ink-3);font-family:var(--mono);font-size:10.5px;padding:12px;text-align:center;font-style:italic}
/* ---- legends ---- */
.legend{display:flex;flex-wrap:wrap;gap:6px 16px;margin:14px 0 0;font-family:var(--mono);font-size:11px;color:var(--ink-3)}
.legend .li{display:inline-flex;gap:6px;align-items:center}
.legend .sw{width:10px;height:10px;border-radius:3px}
.gnode{width:11px;height:11px;border-radius:50%;border:2px solid var(--todo);background:var(--raised);display:inline-block}
/* ---- view toggle + call graph ---- */
.viewtoggle{display:inline-flex;gap:2px;background:var(--surface);border:1px solid var(--line);
  border-radius:8px;padding:3px;margin:2px 0 15px}
.viewtoggle button{font-family:var(--mono);font-size:12px;font-weight:560;color:var(--ink-3);
  background:none;border:none;border-radius:6px;padding:6px 16px;cursor:pointer}
.viewtoggle button[aria-selected="true"]{background:var(--accent-soft);color:var(--accent)}
.gstage{display:grid;grid-template-columns:minmax(0,1fr) 258px;gap:14px;align-items:start}
@media(max-width:820px){.gstage{grid-template-columns:1fr}}
.graphwrap{position:relative;border:1px solid var(--line);border-radius:12px;background:var(--surface);overflow-x:auto}
#cg{display:block;width:100%;height:auto;min-width:1060px}
.gnodeC.gentry{fill:var(--accent-soft)}
.ghalo{pointer-events:none;opacity:.15}
.ghalo.s-crit{fill:var(--crit)}.ghalo.s-high{fill:var(--high)}.ghalo.s-med{fill:var(--med)}.ghalo.s-low{fill:var(--low)}
.ghalo.s-hard{fill:var(--ok);opacity:.13}
.gcount{font-family:var(--mono);font-size:8.5px;font-weight:700;text-anchor:middle;pointer-events:none}
.s-crit{color:var(--crit);fill:var(--crit)}.s-high{color:var(--high);fill:var(--high)}.s-med{color:var(--med);fill:var(--med)}.s-low{color:var(--low);fill:var(--low)}
.s-hard{color:var(--ok);fill:var(--ok)}
.finds{display:flex;flex-direction:column;margin-top:2px}
.frow{display:flex;gap:6px;align-items:flex-start;padding:4px 0;border-top:1px solid var(--line-2);font-family:var(--mono);font-size:10.5px}
.frow:first-child{border-top:none}
.sdot{flex:none;width:7px;height:7px;border-radius:2px;margin-top:3px}
.sdot.s-crit{background:var(--crit)}.sdot.s-high{background:var(--high)}.sdot.s-med{background:var(--med)}.sdot.s-low{background:var(--low)}
.fuid{color:var(--ink-2);font-weight:600;flex:none}
.ftitle{color:var(--ink-3);line-height:1.35}
.fdisp{margin-left:auto;flex:none;font-family:var(--mono);font-size:9px;font-weight:700;white-space:nowrap;padding-left:6px}
.fdisp.d-fix{color:var(--ok)}.fdisp.d-accept{color:var(--ink-4)}.fdisp.d-open{color:var(--crit)}.fdisp.d-pending{color:var(--warn)}
.frow.fhard .fuid,.frow.fhard .ftitle{opacity:.62}
.dbar{display:inline-flex;height:5px;width:44px;border-radius:3px;overflow:hidden;background:var(--line-2);flex:none}
.dbar i{display:block;height:100%}
.dbar i.s-crit{background:var(--crit)}.dbar i.s-high{background:var(--high)}.dbar i.s-med{background:var(--med)}.dbar i.s-low{background:var(--low)}
.hsw{width:9px;height:9px;border-radius:50%;display:inline-block;opacity:.55}
.hsw.s-crit{background:var(--crit)}.hsw.s-high{background:var(--high)}.hsw.s-med{background:var(--med)}.hsw.s-low{background:var(--low)}.hsw.s-hard{background:var(--ok)}
.gcol-h{fill:var(--ink-3);font-family:var(--mono);font-size:10px;letter-spacing:.05em}
.gcol-sep{stroke:var(--line-2);stroke-width:1}
.gedge{fill:none;stroke:var(--line);stroke-width:1.1;opacity:.4;transition:stroke .1s,opacity .1s}
.gedge.lit{opacity:.6}
.gedge.up{stroke:var(--up);opacity:.92;stroke-width:1.7}
.gedge.down{stroke:var(--accent);opacity:.92;stroke-width:1.7}
.gnodeC{fill:var(--raised);stroke-width:2;cursor:pointer;transition:opacity .12s,fill .12s}
.gnodeC.dim{opacity:.16}
.gnodeC.up{fill:color-mix(in oklab,var(--up) 22%,var(--raised))}
.gnodeC.down{fill:color-mix(in oklab,var(--accent) 22%,var(--raised))}
.gnodeC.focus{fill:var(--accent);stroke:var(--accent)}
.glabel{fill:var(--ink-2);font-family:var(--mono);font-size:10px;dominant-baseline:middle;pointer-events:none;transition:opacity .12s}
.glabel.dim{opacity:.18}
.glabel.strong{fill:var(--ink);font-weight:600}
/* detail panel */
.gpanel{border:1px solid var(--line);border-radius:12px;background:var(--surface);padding:14px;
  font-size:12px;min-height:120px;max-height:calc(100vh - 32px);overflow-y:auto;position:sticky;top:12px}
.gpanel .ph{font-family:var(--mono);font-size:10px;text-transform:uppercase;letter-spacing:.08em;color:var(--ink-3)}
.gpanel .nm{font-family:var(--mono);font-size:15px;font-weight:640;color:var(--ink);margin:2px 0 2px;word-break:break-all}
.gpanel .st{font-family:var(--mono);font-size:11px;margin-bottom:9px}
.gpanel .lbl{font-family:var(--mono);font-size:9.5px;text-transform:uppercase;letter-spacing:.06em;color:var(--ink-3);margin:11px 0 5px}
.gpanel .hint{color:var(--ink-3);line-height:1.5}
.gpanel .unpin{margin-top:12px;font-family:var(--mono);font-size:11px;color:var(--accent);background:none;
  border:1px solid var(--line);border-radius:6px;padding:4px 9px;cursor:pointer;width:100%}
.pchips{display:flex;flex-wrap:wrap;gap:4px}
.pchip{font-family:var(--mono);font-size:10.5px;border:1px solid var(--line);border-radius:5px;padding:2px 6px;
  color:var(--ink-2);cursor:pointer;background:var(--raised)}
.pchip:hover{border-color:var(--accent);color:var(--accent)}
.pchip.up{border-color:color-mix(in oklab,var(--up) 45%,var(--line))}
.pchip.down{border-color:color-mix(in oklab,var(--accent) 45%,var(--line))}
.gtip{position:absolute;pointer-events:none;background:var(--raised);border:1px solid var(--line);
  border-radius:7px;padding:8px 10px;font-family:var(--mono);font-size:11px;color:var(--ink);
  box-shadow:0 8px 24px rgba(0,0,0,.22);max-width:240px;z-index:5}
.gtip .gt-nm{font-weight:640;color:var(--accent)}
.gtip .gt-r{color:var(--ink-3);margin-top:3px;line-height:1.4}
.foot{margin-top:34px;color:var(--ink-3);font-size:12px;border-top:1px solid var(--line);padding-top:14px;max-width:74ch}
</style></head><body><div class="wrap">
<header>
  <h1>Perp City — Execution Trace <span class="sub">/ position lifecycle</span></h1>
  <span class="tag" id="epcount"></span>
  <button class="themebtn" id="theme">◐ theme</button>
</header>
<p class="lede">Every position action runs the same eight-phase skeleton. Pick an entry point to walk its
denoised trace through the lifecycle — each phase shows the mechanisms that harden it (green verified,
amber in-progress, grey open) and the real seams, state writes, and reverts it executes.</p>
<h2>Entry points × lifecycle phases</h2>
<div class="matrix"><table id="mtx"></table></div>
<div class="legend">
  <span class="li"><span class="sw" style="background:var(--ok)"></span>phase fully hardened</span>
  <span class="li"><span class="sw" style="background:var(--warn)"></span>in progress</span>
  <span class="li"><span class="sw" style="background:var(--todo)"></span>touched, not yet hardened</span>
</div>
<h2 style="margin-top:34px">Trace — <span id="selname" style="color:var(--accent)">openTaker</span></h2>
<div class="viewtoggle" id="vtoggle">
  <button data-v="pipe" aria-selected="true">Pipeline</button>
  <button data-v="graph" aria-selected="false">Call graph</button>
</div>
<section id="pipeSection">
<div class="pipehead" id="phead"></div>
<div class="pipe" id="pipe"></div>
<div class="legend">
  <span class="li"><span class="k seam" style="width:auto;padding:1px 5px">mod</span>module seam</span>
  <span class="li"><span class="k sw" style="width:auto;padding:1px 5px">swap</span>AMM / V4</span>
  <span class="li"><span class="k wr" style="width:auto;padding:1px 5px">wr</span>state write</span>
  <span class="li"><span class="k rv" style="width:auto;padding:1px 5px">rv</span>revert / guard</span>
  <span class="li"><span class="k ev" style="width:auto;padding:1px 5px">ev</span>event</span>
  <span class="li"><span class="k pay" style="width:auto;padding:1px 5px">pay</span>payout</span>
</div>
</section>
<section id="graphSection" hidden>
<div class="pipehead" id="ghead"></div>
<div class="gstage">
  <div class="graphwrap"><svg id="cg" xmlns="http://www.w3.org/2000/svg" role="img"
    aria-label="call-flow graph"></svg><div class="gtip" id="gtip" hidden></div></div>
  <aside class="gpanel" id="gpanel"></aside>
</div>
<div class="legend">
  <span class="li"><span class="gnode" style="border-color:var(--ok)"></span>verified</span>
  <span class="li"><span class="gnode" style="border-color:var(--warn)"></span>in progress</span>
  <span class="li"><span class="gnode" style="border-color:var(--todo)"></span>open</span>
  <span class="li"><span class="hsw s-crit"></span><span class="hsw s-high"></span><span class="hsw s-med"></span><span class="hsw s-low"></span> halo = <b>open</b> findings (by severity)</span>
  <span class="li"><span class="hsw s-hard"></span> green halo / ✓ = hardened (fixed &amp; verified)</span>
  <span class="li">node size = fan-in · <b style="color:var(--accent)">click</b> = pin cone</span>
</div>
</section>
<p class="foot">Traces are extracted from the Solidity AST and bucketed into lifecycle phases by their
module seams, state-write targets, and revert names; internal-call and library-math plumbing is dropped.
Phase order is execution order. Mechanism hardening status reflects the flip-tested rework branches.</p>
</div>
<script id="data" type="application/json">__PAYLOAD__</script>
<script>
const D=JSON.parse(document.getElementById('data').textContent);
const EByName=Object.fromEntries(D.entries.map(e=>[e.name,e]));
const PH=D.phases, PN=Object.fromEntries(PH.map((p,i)=>[p.key,i+1]));
document.getElementById('epcount').textContent=D.entries.length+' entry points · '+PH.length+' phases';
// theme toggle
const tb=document.getElementById('theme');
tb.onclick=()=>{const r=document.documentElement;const cur=r.getAttribute('data-theme')||'auto';
  const nx=cur==='dark'?'light':cur==='light'?'auto':'dark';
  if(nx==='auto')r.removeAttribute('data-theme');else r.setAttribute('data-theme',nx);};
// matrix
function phaseStatus(e,pk){const ms=(e.phase_mechs[pk]||[]);if(!ms.length)return e.active.includes(pk)?'on':'';
  const st=ms.map(m=>D.status[m]||'todo');if(st.every(s=>s==='ok'))return'ok';
  if(st.some(s=>s==='ok'||s==='wip'))return'wip';return'on';}
function buildMatrix(){const t=document.getElementById('mtx');let h='<thead><tr><th></th>';
  PH.forEach((p,i)=>h+=`<th><div class="pnum">${i+1}</div>${p.label.split(' ')[0]}</th>`);
  h+='</tr></thead><tbody>';
  D.groups.forEach(g=>{h+=`<tr class="grp"><td colspan="${PH.length+1}">${g.label}</td></tr>`;
    g.names.forEach(nm=>{const e=EByName[nm];if(!e)return;
      const dg=(D.graph.danger&&D.graph.danger[nm]);
      const bar=dg&&dg.n?`<span class="dbar" title="${dg.n} findings across this flow">`+SEVK.map(k=>dg[k]?`<i class="s-${SEVC[k]}" style="flex:${dg[k]}"></i>`:'').join('')+`</span>`:'';
      h+=`<tr data-nm="${nm}"><td class="rowname"><button data-nm="${nm}"><span>${nm}</span>${bar}</button></td>`;
      PH.forEach(p=>{const s=phaseStatus(e,p.key);
        h+=`<td class="cell">${s?`<span class="dot ${s}"></span>`:''}</td>`;});
      h+='</tr>';});});
  h+='</tbody>';t.innerHTML=h;
  t.querySelectorAll('button[data-nm]').forEach(b=>b.onclick=()=>select(b.dataset.nm));}
// pipeline
function mechChip(m){const st=D.status[m]||'todo';return `<span class="mchip ${st==='ok'?'ok':st==='wip'?'wip':''}" title="${(D.mechName[m]||'').replace(/"/g,'')}"><span class="sd"></span>${m}</span>`;}
function stepRow(s){const kt=D.kindTag[s.kind]||D.kindTag[s.detail]||['·','wr'];
  let tag=kt[0],cls=kt[1];const d=(s.detail||'');
  if(/revert|too|exceed|unmet|insufficient|nosystem|zero/i.test(s.kind)&&s.kind==='revert'){tag='rv';cls='rv';}
  const dd=d.replace(/^env\\.modules\\./,'').replace(/^SafeTransferLib\\./,'').replace(/^s\\./,'');
  return `<div class="step"><span class="k ${cls}">${tag}</span><span class="d">${dd} <span class="ln">·${s.line}</span></span></div>`;}
function select(nm){const e=EByName[nm];if(!e)return;
  document.querySelectorAll('#mtx tr').forEach(r=>r.classList.toggle('sel',r.dataset.nm===nm));
  const mc=e.module_calls.length;
  document.getElementById('phead').innerHTML=
    `<span class="nm">${nm}</span><span class="meta"><b>${e.active.length}</b>/${PH.length} phases</span>`+
    `<span class="meta"><b>${e.reads}</b> reads · <b>${e.writes}</b> writes</span>`+
    `<span class="meta"><b>${mc}</b> module seams${e.crosses_unlock?' · crosses V4 unlock':''}</span>`;
  const pipe=document.getElementById('pipe');let h='';
  PH.forEach((p,i)=>{const on=e.active.includes(p.key);const steps=e.buckets[p.key]||[];
    const mechs=(e.phase_mechs[p.key]||[]);
    h+=`<div class="station ${on?'on':'off'}">
      <div class="st-head"><div class="pn">PHASE ${i+1}</div><div class="pl">${p.label}</div>
        <div class="pd">${p.desc}</div></div><div class="flow"></div>`;
    h+=mechs.length?`<div class="mechs">${mechs.map(mechChip).join('')}</div>`:'';
    h+= on?`<div class="steps">${steps.map(stepRow).join('')}</div>`
          :`<div class="empty">not traversed</div>`;
    h+='</div>';});
  pipe.innerHTML=h;
  document.getElementById('selname').textContent=nm;
  drawGraph(nm);}
// ---- call-flow graph (interactive) ----
const G=D.graph;
const PHLAB={action:'Action',accrue:'Accrue',price:'Price & mark',execute:'Swap / exec',capacity:'OI & cap',settle:'Settle',gate:'Gate',transfer:'Transfer'};
const GN=Object.fromEntries(G.nodes.map(n=>[n.id,n]));
const SEVC={Critical:'crit',High:'high',Medium:'med',Low:'low',Informational:'low',Info:'low'};
const SEVK=['Critical','High','Medium','Low'];
const OUT={},IN={};G.nodes.forEach(n=>{OUT[n.id]=[];IN[n.id]=[];});
G.edges.forEach(e=>{if(GN[e.s]&&GN[e.d]){OUT[e.s].push(e.d);IN[e.d].push(e.s);}});
const reachedBy={};G.nodes.forEach(n=>reachedBy[n.id]=[]);
Object.keys(G.reach).forEach(ep=>(G.reach[ep]||[]).forEach(id=>{if(reachedBy[id])reachedBy[id].push(ep);}));
function shortName(s){return s.length>15?s.slice(0,14)+'…':s;}
function cone(id,adj){const seen=new Set(),st=[id];while(st.length){const x=st.pop();
  (adj[x]||[]).forEach(y=>{if(!seen.has(y)){seen.add(y);st.push(y);}});}return seen;}
const GST={entry:'openTaker',focus:'openTaker',hover:null};const GPOS={};let GWRECT=null,HOVT=null;
function drawGraph(nm){
  GST.entry=nm;GST.focus=nm;GST.hover=null;
  const W=1280,CW=W/G.cols.length,TOP=46,ROWH=62;
  const maxRows=Math.max.apply(null,G.nodes.map(n=>n.rows));const Hsvg=TOP+maxRows*ROWH+22;
  G.nodes.forEach(n=>{const x=n.col*CW+30;const startY=TOP+(maxRows-n.rows)/2*ROWH;
    GPOS[n.id]={x,y:startY+(n.row+0.5)*ROWH};});
  let hd='',ed='',ha='',nd='';
  G.cols.forEach((c,i)=>{hd+=`<text class="gcol-h" x="${i*CW+30}" y="22">${i===0?'Action':(i+1)+' '+(PHLAB[c]||c)}</text>`;
    if(i>0)hd+=`<line class="gcol-sep" x1="${i*CW+4}" y1="30" x2="${i*CW+4}" y2="${Hsvg-6}"/>`;});
  G.edges.forEach(e=>{const a=GPOS[e.s],b=GPOS[e.d];if(!a||!b)return;const mx=(a.x+b.x)/2;
    ed+=`<path class="gedge" data-s="${e.s}" data-d="${e.d}" d="M${a.x} ${a.y} C ${mx} ${a.y}, ${mx} ${b.y}, ${b.x} ${b.y}"/>`;});
  G.nodes.forEach(n=>{const p=GPOS[n.id];
    const r=n.entry?7+Math.min(n.outdeg,14)*0.5:6+Math.min(n.fanin,10)*1.0;
    if(n.nf){ if(n.nopen){const hr=r+4+Math.min(n.nopen,18)*0.9;
        ha+=`<circle class="ghalo s-${SEVC[n.worstOpen]||'low'}" cx="${p.x}" cy="${p.y}" r="${hr.toFixed(1)}" data-id="${n.id}"/>`;}
      else{ha+=`<circle class="ghalo s-hard" cx="${p.x}" cy="${p.y}" r="${(r+3.5).toFixed(1)}" data-id="${n.id}"/>`;} }
    const stk=n.entry?'var(--accent)':n.status==='ok'?'var(--ok)':n.status==='wip'?'var(--warn)':'var(--todo)';
    nd+=`<circle class="gnodeC${n.entry?' gentry':''}" cx="${p.x}" cy="${p.y}" r="${r.toFixed(1)}" style="stroke:${stk}" data-id="${n.id}"/>`;
    nd+=`<text class="glabel" x="${(p.x+r+5).toFixed(1)}" y="${p.y}" data-id="${n.id}">${shortName(n.id)}</text>`;
    if(n.nopen)nd+=`<text class="gcount s-${SEVC[n.worstOpen]||'low'}" x="${(p.x).toFixed(1)}" y="${(p.y-r-3).toFixed(1)}">${n.nopen}</text>`;
    else if(n.nf)nd+=`<text class="gcount s-hard" x="${(p.x).toFixed(1)}" y="${(p.y-r-3).toFixed(1)}">✓</text>`;});
  const svg=document.getElementById('cg');svg.setAttribute('viewBox',`0 0 ${W} ${Hsvg}`);svg.innerHTML=hd+ed+ha+nd;
  const gw=document.querySelector('.graphwrap');GWRECT=gw.getBoundingClientRect();
  gw.onscroll=()=>{GWRECT=gw.getBoundingClientRect();};
  svg.querySelectorAll('.gnodeC').forEach(c=>{const id=c.getAttribute('data-id');
    c.addEventListener('mouseenter',ev=>{clearTimeout(HOVT);if(GST.hover!==id){GST.hover=id;updatePanel();}showTip(ev,id);});
    c.addEventListener('mousemove',moveTip);
    c.addEventListener('mouseleave',()=>{document.getElementById('gtip').hidden=true;
      HOVT=setTimeout(()=>{GST.hover=null;updatePanel();},90);});
    c.addEventListener('click',ev=>{ev.stopPropagation();clearTimeout(HOVT);GST.focus=(GST.focus===id?GST.entry:id);GST.hover=null;applyHL();});});
  svg.onclick=()=>{if(GST.focus!==GST.entry){GST.focus=GST.entry;applyHL();}};
  applyHL();
}
function applyHL(){
  const svg=document.getElementById('cg');if(!svg)return;
  const focus=GST.focus;const up=cone(focus,IN),down=cone(focus,OUT);
  const dg=(G.danger&&G.danger[focus]);
  const dgHtml=dg?`<span class="meta">open risk on flow · `+(dg.n?SEVK.map(k=>dg[k]?`<b class="s-${SEVC[k]}">${dg[k]} ${k[0]}</b>`:``).filter(Boolean).join(' '):`<b class="s-hard">all hardened</b>`)+` · <b>${dg.n}</b> open of ${dg.total} findings on ${1+down.size} nodes</span>`:'';
  document.getElementById('ghead').innerHTML=
    `<span class="nm">${focus}</span>`+
    `<span class="meta"><b style="color:var(--up)">${up.size}</b> upstream · <b style="color:var(--accent)">${down.size}</b> downstream</span>`+dgHtml;
  svg.querySelectorAll('.gnodeC').forEach(c=>{const id=c.getAttribute('data-id');
    const lbl=svg.querySelector('.glabel[data-id="'+id+'"]');
    c.classList.remove('dim','up','down','focus');lbl.classList.remove('dim','strong');
    if(id===focus){c.classList.add('focus');lbl.classList.add('strong');}
    else if(up.has(id)){c.classList.add('up');}
    else if(down.has(id)){c.classList.add('down');}
    else{c.classList.add('dim');lbl.classList.add('dim');}});
  svg.querySelectorAll('.gedge').forEach(p=>{const s=p.getAttribute('data-s'),d=p.getAttribute('data-d');
    p.classList.remove('lit','up','down');
    if(up.has(s)&&(up.has(d)||d===focus))p.classList.add('up');
    else if((s===focus||down.has(s))&&down.has(d))p.classList.add('down');});
  updatePanel();
}
function updatePanel(){
  const el=document.getElementById('gpanel');const id=GST.hover||GST.focus;const n=GN[id];
  if(!n){el.innerHTML='';return;}
  const calls=OUT[id]||[],callers=IN[id]||[];
  const chip=(arr,cls)=>arr.length?arr.map(x=>'<span class="pchip '+cls+'" data-focus="'+x+'">'+shortName(x)+'</span>').join(''):'<span class="hint">none</span>';
  if(n.entry){const rc=(G.reach[id]||[]).length;
    el.innerHTML='<div class="ph">Action · entry point</div><div class="nm">'+id+'</div>'+
      '<div class="st">'+n.outdeg+' direct calls · reaches '+rc+' functions end-to-end</div>'+
      '<div class="lbl">calls · '+calls.length+'</div><div class="pchips">'+chip(calls,'down')+'</div>'+
      '<div class="hint" style="margin-top:12px">Whole flow lit downstream. Click any node in it to pin that node&#39;s own cone.</div>';
    el.querySelectorAll('.pchip[data-focus]').forEach(c=>c.onclick=()=>{GST.focus=c.getAttribute('data-focus');GST.hover=null;applyHL();});
    return;}
  const stc=n.status==='ok'?'ok':n.status==='wip'?'warn':'todo';
  const stl=n.status==='ok'?'verified':n.status==='wip'?'in progress':'open';
  const mechs=(n.mech||[]).map(m=>m+' '+(D.mechName[m]||'')).join(' · ')||'—';
  const rb=reachedBy[id]||[];
  const eps=rb.length?rb.map(x=>'<span class="pchip" data-ep="'+x+'">'+x+'</span>').join(''):'<span class="hint">—</span>';
  el.innerHTML='<div class="ph">phase '+(n.col+1)+' · '+(PHLAB[n.phase]||n.phase)+'</div><div class="nm">'+id+'</div>'+
    '<div class="st">'+mechs+' <span style="color:var(--'+stc+')">● '+stl+'</span></div>'+
    '<div class="lbl">callers · '+callers.length+'</div><div class="pchips">'+chip(callers,'up')+'</div>'+
    '<div class="lbl">calls · '+calls.length+'</div><div class="pchips">'+chip(calls,'down')+'</div>'+
    '<div class="lbl">reached by '+rb.length+' actions</div><div class="pchips">'+eps+'</div>'+
    (n.findings&&n.findings.length?'<div class="lbl">findings here · '+n.nf+(n.nopen?' · <b class="s-'+(SEVC[n.worstOpen]||'low')+'">'+n.nopen+' open</b>':' · <b class="s-hard">all hardened</b>')+'</div><div class="finds">'+
      n.findings.map(f=>'<div class="frow'+(f.hard?' fhard':'')+'"><span class="sdot s-'+(f.hard?'hard':(SEVC[f.sev]||'low'))+'"></span><span class="fuid">'+f.uid+'</span> <span class="ftitle">'+f.title+'</span><span class="fdisp d-'+(f.disp||'')+'">'+(f.hard?(f.disp==='accept'?'accepted':'✓ fixed'):(f.disp==='open'?'open':f.disp==='pending'?'planned':f.disp))+'</span></div>').join('')+'</div>':'')+
    (GST.focus===id&&GST.focus!==GST.entry?'<button class="unpin" id="unpin">reset to '+GST.entry+'</button>':'');
  el.querySelectorAll('.pchip[data-focus]').forEach(c=>c.onclick=()=>{GST.focus=c.getAttribute('data-focus');GST.hover=null;applyHL();});
  el.querySelectorAll('.pchip[data-ep]').forEach(c=>c.onclick=()=>select(c.getAttribute('data-ep')));
  const un=document.getElementById('unpin');if(un)un.onclick=()=>{GST.focus=GST.entry;applyHL();};
}
function tipRect(){if(!GWRECT){const gw=document.querySelector('.graphwrap');if(gw)GWRECT=gw.getBoundingClientRect();}return GWRECT;}
function showTip(ev,id){const t=document.getElementById('gtip');t.textContent=id;t.hidden=false;moveTip(ev);}
function moveTip(ev){const t=document.getElementById('gtip');if(t.hidden)return;const w=tipRect();if(!w)return;
  t.style.left=Math.min(ev.clientX-w.left+12,w.width-130)+'px';t.style.top=(ev.clientY-w.top+10)+'px';}
window.addEventListener('resize',()=>{GWRECT=null;});
// view toggle
document.querySelectorAll('#vtoggle button').forEach(b=>b.onclick=()=>{
  const v=b.dataset.v;
  document.querySelectorAll('#vtoggle button').forEach(x=>x.setAttribute('aria-selected', x===b));
  document.getElementById('pipeSection').hidden = v!=='pipe';
  document.getElementById('graphSection').hidden = v!=='graph';});
buildMatrix();select('openTaker');
</script></body></html>"""

out = HTML.replace("__PAYLOAD__", PAYLOAD)
(A / "trace_view.html").write_text(out)
print("wrote trace_view.html —", len(out), "bytes")
