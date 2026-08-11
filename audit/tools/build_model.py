#!/usr/bin/env python3
"""Generate the standalone economic-model artifact, split out of the atlas.

Reuses the atlas builder's mechanism SVG figures + prose (mech_html) and CSS tokens so the two
artifacts stay visually consistent, but ships as its own page/URL.
"""

from __future__ import annotations

import importlib.util
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ANALYSIS = REPO / "audit" / "analysis"

spec = importlib.util.spec_from_file_location("bd", Path(__file__).parent / "build_dashboard.py")
bd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bd)


def main() -> None:
    html = f"""<title>Perp City — Economic Model</title>
<style>{bd.CSS}</style>
<header class="masthead">
  <h1>Perp City economic model</h1>
  <span class="sub">How the mechanism works — the sealed loop, mark &amp; funding, and the liquidation waterfall</span>
</header>
{bd.mech_html()}
"""
    out = ANALYSIS / "model.html"
    out.write_text(html, encoding="utf-8")
    print(f"wrote {out.relative_to(REPO)}  {len(html)/1024:.0f} KB")


if __name__ == "__main__":
    main()
