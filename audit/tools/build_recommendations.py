#!/usr/bin/env python3
"""Generate the clean Findings-Recommendations artifact.

A single-scroll, verdict-first page: every remediation commit (and the two never-merged fixes) as a
card tagged keep / rework / add / revert / drop, grouped by a position's lifecycle, with the findings
it addressed and spawned. Recommendations are framed from the CURRENT repo state (main); the rollback
to 4bbe554 was only an analysis device. The deep prose lives in recommendations.md — this is the
scannable decision surface.
"""

from __future__ import annotations

import json
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ANALYSIS = REPO / "audit" / "analysis"

# Verdict vocabulary and colour role.
VERDICTS = {
    "keep":   ("Keep", "keep"),
    "add":    ("Add", "add"),
    "rework": ("Rework — deeper", "rework"),
    "revert": ("Revert comment + implement", "revert"),
    "drop":   ("Drop", "drop"),
}

# stage, id, subject, mech, verdict, status, addressed[], spawned[], flag(bool), rec
ENTRIES = [
 ("Open & adjust — the margin gate",
  ("c069743", "h-06 fix", "B", "rework", "in main", ["rd1-H-06"], ["rd3-C-01"], False,
   "Key the margin tier on the <b>exposure delta</b>, not the sign of <code>marginDelta</code>; read ratios live from the module; revert the persisted <code>initMarginRatio</code>; check fully-settled equity. Apply the same to the maker→taker conversion path."),
 ),
 ("Funding & accrual",
  ("08e2efb", "h-03 fix", "J", "rework", "in main", ["rd1-H-03"], [], False,
   "Replace the threaded <code>newEmas</code> arg (7 call sites) with one <code>checkpoint()</code> seam that writes <code>s.emas</code> at the pre-swap price."),
  ("89699b5", "m-05 fix", "J", "rework", "in main", ["rd1-M-05", "rd1-M-15"], ["rd3-M-12"], False,
   "Keep checkpoint-before-module-swap, but make the checkpoint tolerate a dead outgoing beacon (<code>try/catch</code> + last-known) so a broken oracle can't brick migration."),
 ),
 ("Liquidation, conversion & the tick engine",
  ("47ca72b", "h-07 fix", "H", "rework", "in main", ["rd1-H-07"], ["rd2-H-06"], False,
   "The conversion branch must settle <b>total</b> equity (mark-valued residual <code>amount0</code> + funding + fees) and route insolvency through <code>accountBadDebt</code> — never revert on negative fee-margin. Enforce <code>MIN_OPENING_MARGIN</code> on the converted taker."),
  ("d04fdd6", "h-02 fix — best fix in the set", "F", "keep", "in main", ["rd2-C-01"], [], False,
   "Keep — correct root fix of the tick-replay boundary; closes a Critical (reproduced). Carry its regression tests. Note: mislabeled “h-02”, actually fixes rd2-C-01."),
 ),
 ("Never-merged fixes for still-open findings",
  ("C-02-fix · 979fdb3", "c-02 fix", "F", "add", "never merged", ["rd2-C-02"], [], False,
   "Add the residual-perp-in-health-denominator change, and <b>complete</b> mechanism F — force maker→taker conversion + <code>updateOpenInterest</code> on a material residual (it only did the health half)."),
  ("h-05-fix · 1190e11", "h-05 fix", "C", "add", "never merged", ["rd2-H-05"], [], False,
   "Add — one line, correct: haircut against <code>totalMargin + badDebt</code>. Add the post-bad-debt conservation invariant (the solvency harness already checks this shape)."),
 ),
 ("Fees",
  ("6e07e2f", "internal fee accounting", "E", "rework", "in main", ["rd1-H-04"], ["rd3-M-10", "rd3-L-13", "rd3-I-17"], False,
   "Keep the internal per-segment LP-fee accrual direction (the broken post-swap <code>donate()</code> is gone); reuse the swap's own per-step amounts instead of a second bitmap re-derivation that spawned three findings."),
  ("3924ed2", "m-16 fix", "E", "keep", "in main", ["rd1-M-16"], [], False,
   "Keep the pre-action-mark basis for the liq fee. Its lines are rewritten by 5756aa1 — port the principle, not the raw hunk."),
  ("5756aa1", "m-08 fix", "E · L", "rework", "in main", ["rd1-M-08", "rd1-M-16"], ["rd3-M-05", "rd2-I-18"], False,
   "Fold <b>all</b> mandatory settlement costs (liq fee + close swap fees) into eligibility <b>uniformly across liquidate and backstop</b> — the shipped fix did liquidate only, and the asymmetry spawned two findings."),
  ("88ac7f1", "l-08 fix", "E", "keep", "in main", ["rd1-L-08"], [], False,
   "Keep — removes the <code>isHealthy</code> downward bias (<code>posVal + 1</code>). Carry its fuzz harness."),
 ),
 ("Oracle / config / misc",
  ("ee618bd", "l-12 fix", "G", "rework", "in main", ["rd1-L-12"], [], False,
   "One <code>readIndex()</code> seam that validates the index against the AMM/consumer price domain and downcasts once, failing safe — not a bare checked cast that turns a bad index into a DoS."),
  ("5c5af96", "m-06 fix", "A", "rework", "in main", ["rd1-M-06"], ["rd3-I-22"], False,
   "Keep the post-action health-improved invariant; compare <b>exactly</b> (cross-multiply) instead of E6-flooring, which rejected atom-scale liquidations."),
  ("9b362ad", "l-01 fix", "M", "rework", "in main", ["rd2-L-01"], [], False,
   "Widen <code>badDebt</code> to <code>uint256</code> + checked wide arithmetic; keep the checked <code>+=</code> as the interim (the ceiling is unreachable)."),
  ("6ba93db", "m-12 fix", "T", "keep", "in main", ["rd1-M-12"], [], False,
   "Keep — a <code>beforeInitialize</code> hook restricts pool init to the factory; anti-grief and the factory stays permissionless."),
  ("c603d7d", "l-03 fix", "S", "rework", "in main", ["rd1-L-03"], [], False,
   "Pass per-chain PoolManager/USDC as <b>constructor immutables</b>, not relocated compile-time constants (also the no-admin-setter, decentralization-aligned target)."),
 ),
 ("Keep, events & the drops",
  ("9319f9c", "agentic CI workflow", "—", "keep", "in main", [], [], False,
   "Keep — CI tooling, zero contract surface."),
  ("7d79225", "owner + amount deltas in events", "R", "rework", "in main", [], [], False,
   "Fold into mechanism R's single-emit-site refactor (emit once, after state finalized). ABI-breaking — coordinate with event consumers."),
  ("4993a1a", "m-11 fix", "N", "revert", "in main", ["rd1-M-11"], [], False,
   "Comments-only, ratifies liquidation-can-revert. Drop the comment; implement N — <code>try/catch</code> + escrow the owner payout for an unblockable, permissionless liquidation."),
  ("1d3cc6c", "timelock comment", "P", "revert", "in main", ["rd1-L-05"], [], True,
   "Ratifies a zero-delay timelock (same-block risk-critical admin swaps). Drop the comment; implement P — nonzero minimum delay + expiry window + owner-epoch scoping."),
  ("a20db7d", "l-09 fix", "K", "revert", "in main", ["rd1-L-09"], [], False,
   "Comment accepting liquidator-reward haircut. Drop it; implement K — exempt liquidator-reward payouts from the socialization waterfall."),
  ("e33e801", "sFullMulDiv docs", "E", "drop", "in main", ["rd1-L-07"], [], False,
   "NatSpec declaring round-toward-zero intentional. Accepted/informational — drop, but verify no value-leaking rounding depends on the direction."),
  ("3f25c9b", "library split", "—", "drop", "in main", [], [], False,
   "Pure code motion for EIP-170 bytecode size. The rework restructures this code — re-solve size after, don't carry this split forward."),
 ),
]

SEVVAR = {"Critical": "crit", "High": "high", "Medium": "med", "Low": "low", "Info": "info"}


def build() -> str:
    findings = {f["uid"]: f for f in json.loads((ANALYSIS / "findings.json").read_text())}
    repro = json.loads((ANALYSIS / "repro_results.json").read_text()) if (ANALYSIS / "repro_results.json").exists() else {}

    def chip(uid, spawn=False):
        f = findings.get(uid, {})
        sv = f.get("severity", "Info")
        rp = "✓" if (repro.get(uid, {}) or {}).get("outcome") == "reproduced" else ""
        cls = "fchip spawn" if spawn else "fchip"
        return (f'<span class="{cls}"><span class="sd" style="background:var(--{SEVVAR.get(sv,"info")})"></span>'
                f'{uid}{f"<span class=pc>{rp}</span>" if rp else ""}</span>')

    # verdict tally
    tally = {}
    for stage in ENTRIES:
        for e in stage[1:]:
            tally[e[3]] = tally.get(e[3], 0) + 1

    stat = "".join(
        f'<div class="ms"><span class="v num vb-{VERDICTS[k][1]}">{tally.get(k,0)}</span>'
        f'<span class="k">{VERDICTS[k][0].split(" —")[0].lower()}</span></div>'
        for k in ["keep", "rework", "add", "revert", "drop"] if tally.get(k)
    )

    sections = []
    for stage in ENTRIES:
        title, entries = stage[0], stage[1:]
        cards = []
        for (cid, subj, mech, verdict, status, addressed, spawned, flag, rec) in entries:
            vlabel, vrole = VERDICTS[verdict]
            addr = "".join(chip(u) for u in addressed) or ""
            spwn = "".join(chip(u, True) for u in spawned)
            meta = []
            if addr:
                meta.append(f'<span class="ml">fixes</span>{addr}')
            if spwn:
                meta.append(f'<span class="ml">spawned</span>{spwn}')
            metarow = f'<div class="cmeta">{"".join(meta)}</div>' if meta else ""
            cards.append(f'''<div class="rc vc-{vrole}">
  <div class="rc-hd">
    <span class="verdict v-{vrole}">{vlabel}</span>
    <span class="mchip">{mech}</span>
    {'<span class="flag" title="reduces a trusted surface">⚑ trust</span>' if flag else ''}
    <span class="status">{status}</span>
  </div>
  <div class="rc-id"><code>{cid}</code> <span class="subj">{subj}</span></div>
  {metarow}
  <p class="rec">{rec}</p>
</div>''')
        sections.append(f'<section class="stage"><h2>{title}</h2><div class="cards">{"".join(cards)}</div></section>')

    return f"""<title>Perp City — Findings Recommendations</title>
<style>{CSS}</style>
<header class="masthead">
  <h1>Perp City — findings recommendations</h1>
  <p class="lede">Every remediation commit, judged from the <b>current repo state</b> (<code>main</code>).
  The rollback to the pre-audit commit <code>4bbe554</code> was only an analysis device — a way to see
  what each change did and why. Verdicts are actions <i>on main</i>: <b>keep</b> it, <b>rework</b> it into
  the mechanism's structural change, <b>add</b> a never-merged fix, <b>revert</b> a comment and implement
  the real fix, or <b>drop</b> it.</p>
  <div class="mstat">{stat}</div>
</header>
<main class="wrap">{"".join(sections)}</main>
<footer class="foot">Deep per-commit walkthrough (context, code, why) in <code>audit/analysis/recommendations.md</code>.
Mechanisms A–X and the finding explorer live in the Audit Atlas; the mechanism itself in the Economic Model artifact.</footer>
"""


CSS = """
:root{
  --ground:#FBFBFC; --surface:#FFFFFF; --surface-2:#F4F6F8; --ink:#12161C; --ink-2:#3D4754;
  --ink-3:#5A6472; --ink-4:#8A94A2; --line:#E7EAEE; --line-2:#D3D9E0;
  --accent:#0E7C86; --accent-wash:#E4F2F3; --accent-line:#9CCBCF;
  --crit:#A81E12; --high:#C1571A; --med:#9A7015; --low:#3F7A4B; --info:#6B7280;
  --crit-wash:#F9E7E5; --high-wash:#FBEDE2; --med-wash:#F7F0DE; --low-wash:#E7F1EA; --info-wash:#EEF0F3;
  --shadow:0 1px 2px rgba(18,22,28,.05),0 6px 20px rgba(18,22,28,.05);
  --mono:ui-monospace,"SF Mono",SFMono-Regular,Menlo,Consolas,monospace;
  --sans:ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,Arial,sans-serif;
}
@media (prefers-color-scheme:dark){:root{
  --ground:#0C1014; --surface:#141A21; --surface-2:#1A222B; --ink:#E6EAF0; --ink-2:#C3CCD7;
  --ink-3:#8B97A6; --ink-4:#69747F; --line:#232C36; --line-2:#2F3A46;
  --accent:#3DBFC9; --accent-wash:#123039; --accent-line:#2A6E77;
  --crit:#F2685C; --high:#F0904A; --med:#D9B14A; --low:#68C489; --info:#9AA5B1;
  --crit-wash:#2E1614; --high-wash:#2C1D12; --med-wash:#28220F; --low-wash:#12261A; --info-wash:#1B2027;
  --shadow:0 1px 2px rgba(0,0,0,.5),0 8px 26px rgba(0,0,0,.4);
}}
:root[data-theme="dark"]{
  --ground:#0C1014; --surface:#141A21; --surface-2:#1A222B; --ink:#E6EAF0; --ink-2:#C3CCD7;
  --ink-3:#8B97A6; --ink-4:#69747F; --line:#232C36; --line-2:#2F3A46;
  --accent:#3DBFC9; --accent-wash:#123039; --accent-line:#2A6E77;
  --crit:#F2685C; --high:#F0904A; --med:#D9B14A; --low:#68C489; --info:#9AA5B1;
  --crit-wash:#2E1614; --high-wash:#2C1D12; --med-wash:#28220F; --low-wash:#12261A; --info-wash:#1B2027;
}
:root[data-theme="light"]{
  --ground:#FBFBFC; --surface:#FFFFFF; --surface-2:#F4F6F8; --ink:#12161C; --ink-2:#3D4754;
  --ink-3:#5A6472; --ink-4:#8A94A2; --line:#E7EAEE; --line-2:#D3D9E0;
  --accent:#0E7C86; --accent-wash:#E4F2F3; --accent-line:#9CCBCF;
  --crit:#A81E12; --high:#C1571A; --med:#9A7015; --low:#3F7A4B; --info:#6B7280;
  --crit-wash:#F9E7E5; --high-wash:#FBEDE2; --med-wash:#F7F0DE; --low-wash:#E7F1EA; --info-wash:#EEF0F3;
}
*{box-sizing:border-box}
body{margin:0;background:var(--ground);color:var(--ink);font-family:var(--sans);font-size:14px;
  line-height:1.5;-webkit-font-smoothing:antialiased}
h1,h2{margin:0;font-weight:640;letter-spacing:-.012em;text-wrap:balance}
code{font-family:var(--mono);font-size:.88em;background:var(--surface-2);padding:1px 5px;border-radius:4px}
.num{font-family:var(--mono);font-variant-numeric:tabular-nums}
.masthead{border-bottom:1px solid var(--line);background:var(--surface);padding:30px 26px 22px}
.masthead h1{font-size:22px}
.masthead .lede{max-width:78ch;color:var(--ink-2);font-size:13.5px;line-height:1.62;margin:12px 0 18px}
.masthead .lede b{color:var(--ink)}
.mstat{display:flex;gap:0;border:1px solid var(--line);border-radius:10px;overflow:hidden;
  width:fit-content;background:var(--surface);box-shadow:var(--shadow)}
.mstat .ms{padding:11px 20px;border-right:1px solid var(--line);display:flex;flex-direction:column;gap:2px}
.mstat .ms:last-child{border-right:none}
.mstat .ms .v{font-size:22px;letter-spacing:-.02em;line-height:1}
.mstat .ms .k{font-family:var(--mono);font-size:10px;letter-spacing:.05em;text-transform:uppercase;color:var(--ink-4)}
.vb-keep{color:var(--low)} .vb-rework{color:var(--med)} .vb-add{color:var(--accent)}
.vb-revert{color:var(--high)} .vb-drop{color:var(--info)}
.wrap{max-width:1080px;margin:0 auto;padding:26px 24px 20px}
.stage{margin-bottom:30px}
.stage h2{font-size:15px;color:var(--ink-2);margin-bottom:13px;padding-bottom:7px;border-bottom:1px solid var(--line)}
.cards{display:grid;gap:12px;grid-template-columns:repeat(auto-fill,minmax(420px,1fr))}
@media (max-width:520px){.cards{grid-template-columns:1fr}}
.rc{border:1px solid var(--line);border-left:3px solid var(--vcol,var(--line-2));border-radius:9px;
  background:var(--surface);padding:13px 15px;box-shadow:var(--shadow);display:flex;flex-direction:column;gap:7px}
.vc-keep{--vcol:var(--low)} .vc-rework{--vcol:var(--med)} .vc-add{--vcol:var(--accent)}
.vc-revert{--vcol:var(--high)} .vc-drop{--vcol:var(--info)}
.rc-hd{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
.verdict{font-family:var(--mono);font-size:10px;letter-spacing:.05em;text-transform:uppercase;font-weight:700;
  padding:2.5px 8px;border-radius:20px}
.v-keep{background:var(--low-wash);color:var(--low)} .v-rework{background:var(--med-wash);color:var(--med)}
.v-add{background:var(--accent-wash);color:var(--accent)} .v-revert{background:var(--high-wash);color:var(--high)}
.v-drop{background:var(--info-wash);color:var(--info)}
.mchip{font-family:var(--mono);font-size:11px;font-weight:700;color:var(--accent);background:var(--accent-wash);
  border:1px solid var(--accent-line);border-radius:5px;padding:1px 7px}
.flag{font-family:var(--mono);font-size:10px;color:var(--high);background:var(--high-wash);
  padding:1.5px 7px;border-radius:20px}
.status{margin-left:auto;font-family:var(--mono);font-size:10.5px;color:var(--ink-4);white-space:nowrap}
.rc-id{font-family:var(--mono);font-size:12.5px;color:var(--ink-3)}
.rc-id .subj{color:var(--ink-2);font-family:var(--sans);font-size:12.5px;margin-left:6px}
.cmeta{display:flex;align-items:center;gap:5px;flex-wrap:wrap;font-size:11px}
.cmeta .ml{font-family:var(--mono);font-size:9.5px;letter-spacing:.05em;text-transform:uppercase;color:var(--ink-4);margin-right:2px}
.fchip{display:inline-flex;align-items:center;gap:4px;font-family:var(--mono);font-size:10.5px;padding:1.5px 6px;
  border-radius:4px;background:var(--surface-2);border:1px solid var(--line);color:var(--ink-2)}
.fchip .sd{width:6px;height:6px;border-radius:2px;flex:none}
.fchip .pc{color:var(--accent);font-weight:700}
.fchip.spawn{background:var(--crit-wash);border-color:var(--crit);color:var(--crit)}
.rec{margin:0;font-size:12.8px;line-height:1.55;color:var(--ink-2)}
.rec b{color:var(--ink)}
.foot{max-width:1080px;margin:0 auto;padding:18px 24px 50px;color:var(--ink-4);font-size:11.5px;line-height:1.6;
  border-top:1px solid var(--line)}
"""


def main() -> None:
    html = build()
    out = ANALYSIS / "recommendations.html"
    out.write_text(html, encoding="utf-8")
    n = sum(len(s) - 1 for s in ENTRIES)
    print(f"wrote {out.relative_to(REPO)}  {len(html)/1024:.0f} KB  ({n} recommendations)")


if __name__ == "__main__":
    main()
