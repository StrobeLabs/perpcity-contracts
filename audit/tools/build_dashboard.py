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


def build_payload() -> dict:
    findings = json.loads((ANALYSIS / "findings.json").read_text(encoding="utf-8"))
    clusters = json.loads((ANALYSIS / "clusters.json").read_text(encoding="utf-8"))

    rows = []
    for f in findings:
        row = {k: f.get(k, "") for k in KEEP}
        # Trim the longest free-text field; the full body is one click away on disk.
        if len(row["notes"]) > 600:
            row["notes"] = row["notes"][:600].rstrip() + "…"
        rows.append(row)

    used = {f.get("cluster", "") for f in findings}
    cl = [c for c in clusters if c["label"] in used]
    return {"findings": rows, "clusters": cl}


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
"""


JS = r"""
const D = window.__DATA__;
const SEV = ['Critical','High','Medium','Low','Info'];
const SEVVAR = {Critical:'crit',High:'high',Medium:'med',Low:'low',Info:'info'};
const FACETS = [
  ['severity','Severity'], ['seam_class','Module seam'], ['scope','Scope'],
  ['baseline_applicability','At baseline'], ['nature','Nature'],
  ['round','Round'], ['client_status','Client status'], ['feature','Feature'], ['cluster','Cluster'],
];
const PRESETS = [
  ['work',    'Real work list',        f => !f.duplicate_of && f.scope !== 'beacon-internal' && f.baseline_applicability !== 'remediation-introduced'],
  ['ch',      'Criticals & Highs',     f => !f.duplicate_of && (f.severity === 'Critical' || f.severity === 'High')],
  ['seam',    'Module-seam findings',  f => (f.seam_class || '').startsWith('seam-')],
  ['remed',   'Remediation-introduced',f => f.baseline_applicability === 'remediation-introduced'],
  ['dupes',   'Duplicate restatements',f => !!f.duplicate_of],
  ['all',     'Everything (203)',      () => true],
];

let state = { preset:'work', sel:{}, q:'', sort:'severity', dir:1, view:'findings', open:null };
const $ = s => document.querySelector(s);
const esc = s => String(s == null ? '' : s).replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));

function presetFn(){ return (PRESETS.find(p => p[0] === state.preset) || PRESETS[5])[2]; }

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
        ${f.duplicate_of ? `<span class="tag dup">dup of ${esc(f.duplicate_of)}</span>` : ''}</td>
      <td class="meta">${esc(f.cluster||'—')}</td>
      <td class="meta">${esc(f.seam_class||'—')}</td>
      <td class="meta">${esc(f.baseline_applicability||'—')}</td>
    </tr>`).join('');
}

function renderClusters(){
  const inWork = D.findings.filter(PRESETS[0][2]);
  const cards = D.clusters.map(cl => {
    const mem = inWork.filter(f => f.cluster === cl.label);
    return {cl, mem};
  }).filter(x => x.mem.length).sort((a,b) => b.mem.length - a.mem.length);

  $('#clusters').innerHTML = cards.map(({cl,mem}) => {
    const c = {}; mem.forEach(f => c[f.severity] = (c[f.severity]||0)+1);
    const t = mem.length;
    const mix = SEV.map(s => c[s] ? `<i style="width:${c[s]/t*100}%;background:var(--${SEVVAR[s]})" title="${c[s]} ${s}"></i>` : '').join('');
    const sig = SEV.filter(s => c[s]).map(s => `${c[s]} ${s}`).join(' · ');
    return `<div class="card">
      <h3>${esc(cl.label)}</h3>
      <div class="n">${t} in-scope · ${sig}</div>
      <div class="mix">${mix}</div>
      <p>${esc(cl.description)}</p>
      <div class="fix"><b>Structural change</b>${esc(cl.architectural_change)}</div>
      <button class="open" data-cluster="${esc(cl.label)}">Show ${t} findings →</button>
    </div>`;
  }).join('');
}

function openDrawer(uid){
  const f = D.findings.find(x => x.uid === uid); if (!f) return;
  state.open = uid;
  const cl = D.clusters.find(c => c.label === f.cluster);
  $('#drawer').innerHTML = `
    <button class="close" data-close="1" aria-label="Close">×</button>
    <div class="duid">${esc(f.uid)} · ${esc(f.round)} · <span class="sev" style="--sv:var(--${SEVVAR[f.severity]});--sv-wash:var(--${SEVVAR[f.severity]}-wash)">${esc(f.severity)}</span></div>
    <h2>${esc(f.title)}</h2>
    <p class="lead">${esc(f.one_line)}</p>
    <dl class="kv">
      <dt>Cluster</dt><dd>${esc(f.cluster||'—')}</dd>
      <dt>Feature</dt><dd>${esc(f.feature||'—')}</dd>
      <dt>Seam</dt><dd>${esc(f.seam_class||'—')}</dd>
      <dt>Scope</dt><dd>${esc(f.scope||'—')}</dd>
      <dt>Nature</dt><dd>${esc(f.nature||'—')}</dd>
      <dt>At baseline</dt><dd>${esc(f.baseline_applicability||'—')}</dd>
      <dt>Category</dt><dd>${esc(f.category||'—')}</dd>
      <dt>Client status</dt><dd>${esc(f.client_status||'—')}</dd>
      <dt>Confidence</dt><dd>${esc(f.confidence||'—')}</dd>
      ${f.duplicate_of ? `<dt>Duplicate of</dt><dd>${esc(f.duplicate_of)}</dd>` : ''}
    </dl>
    ${f.location ? `<h3 class="sec">Location</h3><p class="path">${esc(f.location)}</p>` : ''}
    ${f.notes ? `<h3 class="sec">Classification notes</h3><div class="notes">${esc(f.notes)}</div>` : ''}
    ${cl ? `<h3 class="sec">Structural change for this cluster</h3><div class="notes">${esc(cl.architectural_change)}</div>` : ''}
    <h3 class="sec">Source</h3><p class="path">${esc(f.md_path)}</p>`;
  $('#drawer').classList.add('on'); $('#scrim').classList.add('on');
  renderTable();
}
function closeDrawer(){ state.open=null; $('#drawer').classList.remove('on'); $('#scrim').classList.remove('on'); renderTable(); }

function setView(v){
  state.view = v;
  $('#findingsView').hidden = v !== 'findings';
  $('#clustersView').hidden = v !== 'clusters';
  document.querySelectorAll('.viewtabs button').forEach(b =>
    b.setAttribute('aria-selected', String(b.dataset.view === v)));
}

document.addEventListener('click', e => {
  const t = e.target.closest('[data-preset],[data-facet],[data-clear],[data-view],[data-cluster],[data-close],[data-sort],tr[data-uid]');
  if (!t) return;
  if (t.dataset.preset){ state.preset = t.dataset.preset; state.sel = {}; renderRail(); renderTable(); }
  else if (t.dataset.facet){
    const k = t.dataset.facet, v = t.dataset.val;
    state.sel[k] = state.sel[k] || new Set();
    state.sel[k].has(v) ? state.sel[k].delete(v) : state.sel[k].add(v);
    renderRail(); renderTable();
  }
  else if (t.dataset.clear){ state.sel = {}; state.q=''; $('#q').value=''; renderRail(); renderTable(); }
  else if (t.dataset.view){ setView(t.dataset.view); }
  else if (t.dataset.cluster){
    state.preset='work'; state.sel={cluster:new Set([t.dataset.cluster])};
    setView('findings'); renderRail(); renderTable(); window.scrollTo({top:0,behavior:'smooth'});
  }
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

renderRail(); renderTable(); renderClusters(); setView('findings');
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

    html = f"""<title>Perp City — Audit Findings</title>
<style>{CSS}</style>

<header class="masthead">
  <h1>Perp City audit findings</h1>
  <span class="sub">3 Guardian rounds against pre-audit baseline <code>4bbe554</code></span>
  <span class="spacer"></span>
  <div class="viewtabs" role="tablist">
    <button data-view="findings" role="tab" aria-selected="true">Findings</button>
    <button data-view="clusters" role="tab" aria-selected="false">Clusters</button>
  </div>
</header>

<div class="funnel">{funnel_html}</div>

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
    <div id="clustersView" hidden><div class="clusters" id="clusters"></div></div>
  </main>
</div>

<div class="scrim" id="scrim"></div>
<aside class="drawer" id="drawer" aria-label="Finding detail"></aside>

<script>window.__DATA__ = {json.dumps(payload, separators=(",", ":"), ensure_ascii=False)};</script>
<script>{JS}</script>
"""

    out = ANALYSIS / "dashboard.html"
    out.write_text(html, encoding="utf-8")
    print(f"wrote {out.relative_to(REPO)}  {len(html)/1024:.0f} KB")
    print(f"  {total} findings, {uniq} unique, {work} in scope, {len(payload['clusters'])} clusters")


if __name__ == "__main__":
    main()
