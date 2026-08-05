"""
Plot comparative price impact curves across liquidity distributions.

Generates two figures:
  1. price_impact_comparison.png  — 4 symmetric distributions
  2. price_impact_asymmetric.png  — 3 asymmetric/discontinuous + Normal baseline

Usage:
    forge test --match-contract PriceImpactSimulation -vv
    python3 script/plot_price_impact.py
    open out/price_impact_comparison.png out/price_impact_asymmetric.png
"""

import csv
from pathlib import Path

import matplotlib.pyplot as plt
import matplotlib.ticker as mticker
import numpy as np

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "out"

# ---------------------------------------------------------------------------
# Distribution groups
# ---------------------------------------------------------------------------

SYMMETRIC = ["normal", "uniform", "concentrated", "bimodal"]
ASYMMETRIC = ["normal", "beta_bearish", "gapped", "one_sided"]  # normal as baseline

ALL_DISTS = list(dict.fromkeys(SYMMETRIC + ASYMMETRIC))  # deduplicated, order preserved

COLORS = {
    "normal": "#2563eb",           # blue
    "uniform": "#16a34a",          # green
    "concentrated": "#dc2626",     # red
    "bimodal": "#9333ea",          # purple
    "beta_bearish": "#f59e0b",     # amber
    "gapped": "#06b6d4",            # cyan
    "one_sided": "#ec4899",        # pink
}

LABELS = {
    "normal": "Normal (quadratic)",
    "uniform": "Uniform",
    "concentrated": "Concentrated (quartic)",
    "bimodal": "Bimodal",
    "beta_bearish": "Beta(3,5) Bearish",
    "gapped": "Gapped Normal",
    "one_sided": "One-Sided (5:1 skew)",
}

# ---------------------------------------------------------------------------
# 1. Load all data
# ---------------------------------------------------------------------------

def load_impact(dist_name):
    path = OUT / f"price_impact_{dist_name}.csv"
    if not path.exists():
        return None
    longs_size, longs_bps = [], []
    shorts_size, shorts_bps = [], []
    with open(path) as f:
        for row in csv.DictReader(f):
            size_usd = int(row["trade_size_usdc"]) / 1e6
            bps = int(row["impact_bps"])
            if row["direction"] == "long":
                longs_size.append(size_usd)
                longs_bps.append(bps)
            else:
                shorts_size.append(size_usd)
                shorts_bps.append(-bps)
    return {"long_size": longs_size, "long_bps": longs_bps,
            "short_size": shorts_size, "short_bps": shorts_bps}


def load_liquidity(dist_name):
    path = OUT / f"liquidity_{dist_name}.csv"
    if not path.exists():
        return None
    tick_lowers, tick_uppers, liquidities = [], [], []
    with open(path) as f:
        for row in csv.DictReader(f):
            tick_lowers.append(int(row["tick_lower"]))
            tick_uppers.append(int(row["tick_upper"]))
            liquidities.append(int(row["liquidity"]))

    all_ticks = set()
    for tl, tu in zip(tick_lowers, tick_uppers):
        for t in range(tl, tu, 30):
            all_ticks.add(t)
    sorted_ticks = sorted(all_ticks)

    agg_liq = []
    for t in sorted_ticks:
        total = sum(liq for tl, tu, liq in zip(tick_lowers, tick_uppers, liquidities)
                    if tl <= t < tu)
        agg_liq.append(total)

    tick_prices = [1.0001 ** t for t in sorted_ticks]

    kernel_size = 5
    if len(agg_liq) > kernel_size:
        smooth = np.convolve(agg_liq, np.ones(kernel_size) / kernel_size, mode="same")
    else:
        smooth = np.array(agg_liq, dtype=float)

    return {"prices": tick_prices, "liquidity": smooth, "raw": agg_liq}


impact_data = {}
liquidity_data = {}

for dist in ALL_DISTS:
    d = load_impact(dist)
    if d:
        impact_data[dist] = d
        print(f"  Loaded {dist}: {len(d['long_size'])} long + {len(d['short_size'])} short")
    ld = load_liquidity(dist)
    if ld:
        liquidity_data[dist] = ld
        print(f"  Loaded {dist} liquidity: {len(ld['prices'])} ticks")

if not impact_data:
    print("No data found. Run: forge test --match-contract PriceImpactSimulation -vv")
    raise SystemExit(1)

# ---------------------------------------------------------------------------
# 2. Shared plot helpers
# ---------------------------------------------------------------------------

plt.rcParams.update({
    "font.family": "sans-serif",
    "font.size": 11,
    "axes.linewidth": 0.8,
    "grid.linewidth": 0.4,
    "grid.alpha": 0.5,
})

GRAY = "#94a3b8"


def format_liq_yaxis(ax, distributions):
    """Set Y-axis tick labels with appropriate SI suffix."""
    global_max = 0
    for dist in distributions:
        if dist in liquidity_data:
            m = max(liquidity_data[dist]["raw"]) if liquidity_data[dist]["raw"] else 0
            global_max = max(global_max, m)
    if global_max >= 1e15:
        ax.yaxis.set_major_formatter(mticker.FuncFormatter(lambda y, _: f"{y/1e15:.1f}P"))
    elif global_max >= 1e12:
        ax.yaxis.set_major_formatter(mticker.FuncFormatter(lambda y, _: f"{y/1e12:.1f}T"))
    elif global_max >= 1e9:
        ax.yaxis.set_major_formatter(mticker.FuncFormatter(lambda y, _: f"{y/1e9:.1f}B"))
    elif global_max >= 1e6:
        ax.yaxis.set_major_formatter(mticker.FuncFormatter(lambda y, _: f"{y/1e6:.1f}M"))
    else:
        ax.yaxis.set_major_formatter(mticker.FuncFormatter(lambda y, _: f"{y/1e3:.0f}K"))


def plot_figure(distributions, title_suffix, filename, *, baseline=None, symlog_y=False):
    """
    Generate a 2-panel figure for a set of distributions.

    If `baseline` is set, that distribution is drawn in gray with thinner lines.
    """
    fig, (ax1, ax2) = plt.subplots(
        2, 1, figsize=(12, 10),
        gridspec_kw={"height_ratios": [3, 2], "hspace": 0.30},
    )

    # -- Top panel: Price impact -----------------------------------------------
    for dist in distributions:
        if dist not in impact_data:
            continue
        d = impact_data[dist]
        is_baseline = (dist == baseline)
        color = GRAY if is_baseline else COLORS[dist]
        lw = 1.5 if is_baseline else 2
        alpha_short = 0.4 if is_baseline else 0.7
        label = LABELS[dist]

        ax1.plot(d["long_size"], d["long_bps"], color=color, linewidth=lw,
                 marker="o", markersize=3.5, label=f"{label} (long)")
        ax1.plot(d["short_size"], d["short_bps"], color=color, linewidth=lw,
                 marker="s", markersize=3, linestyle="--", alpha=alpha_short,
                 label=f"{label} (short)")

    # TWAP limits
    ax1.axhline(y=1000, color=GRAY, linestyle="--", linewidth=1, alpha=0.7)
    ax1.axhline(y=-1000, color=GRAY, linestyle="--", linewidth=1, alpha=0.7)

    available = [d for d in distributions if d in impact_data]
    if available:
        all_max_x = max(
            max(impact_data[d]["long_size"][-1] if impact_data[d]["long_size"] else 0,
                impact_data[d]["short_size"][-1] if impact_data[d]["short_size"] else 0)
            for d in available
        )
        ax1.text(all_max_x * 0.5, 1020, "TWAP limit (+10%)",
                 fontsize=9, color=GRAY, va="bottom")
        ax1.text(all_max_x * 0.5, -1020, "TWAP limit (-10%)",
                 fontsize=9, color=GRAY, va="top")

    ax1.axhline(y=0, color="black", linewidth=0.5, alpha=0.3)
    ax1.set_xscale("log")
    ax1.set_xlabel("Trade Size (USDC)", fontsize=12)
    ax1.set_ylabel("Price Impact (basis points)", fontsize=12)
    ax1.set_title(
        f"AMM Perp: Price Impact — {title_suffix}\n"
        "50 makers, $500K total capital",
        fontsize=14, fontweight="bold", pad=12,
    )
    ax1.legend(loc="upper left", fontsize=8.5, framealpha=0.9, ncol=2)
    ax1.grid(True, which="both", axis="both")
    ax1.xaxis.set_major_formatter(mticker.FuncFormatter(
        lambda x, _: f"${x:,.0f}" if x >= 1 else f"${x:.2f}"
    ))
    if symlog_y:
        ax1.set_yscale("symlog", linthresh=100)
        ax1.yaxis.set_major_formatter(mticker.FuncFormatter(
            lambda y, _: f"{y:+,.0f}" if y != 0 else "0"
        ))
    else:
        ax1.yaxis.set_major_formatter(mticker.FuncFormatter(
            lambda y, _: f"{y:+.0f}" if y != 0 else "0"
        ))

    # -- Bottom panel: Liquidity profiles --------------------------------------
    for dist in distributions:
        if dist not in liquidity_data:
            continue
        ld = liquidity_data[dist]
        is_baseline = (dist == baseline)
        color = GRAY if is_baseline else COLORS[dist]
        lw = 1.0 if is_baseline else 1.5
        alpha_fill = 0.08 if is_baseline else 0.15

        ax2.fill_between(ld["prices"], ld["liquidity"], alpha=alpha_fill, color=color)
        ax2.plot(ld["prices"], ld["liquidity"], color=color, linewidth=lw,
                 alpha=0.9, label=LABELS[dist])

    ax2.axvline(x=1.0, color="black", linestyle="--", linewidth=1, alpha=0.5)
    ax2.text(1.002, ax2.get_ylim()[1] * 0.85 if ax2.get_ylim()[1] > 0 else 1,
             "Mark Price", fontsize=9, color="black", alpha=0.6, rotation=90, va="top")

    ax2.set_xlabel("Price (USDC per perp)", fontsize=12)
    ax2.set_ylabel("Aggregate Liquidity", fontsize=12)
    ax2.set_title(f"Liquidity Profiles — {title_suffix}", fontsize=13, pad=8)
    ax2.legend(loc="upper right", fontsize=9, framealpha=0.9)
    ax2.grid(True, axis="both")
    format_liq_yaxis(ax2, distributions)

    all_prices = []
    for dist in distributions:
        if dist in liquidity_data:
            all_prices.extend(liquidity_data[dist]["prices"])
    if all_prices:
        pmin, pmax = min(all_prices), max(all_prices)
        margin = (pmax - pmin) * 0.05
        ax2.set_xlim(pmin - margin, pmax + margin)

    fig.subplots_adjust(left=0.10, right=0.95, top=0.93, bottom=0.08)
    plt.savefig(OUT / f"{filename}.png", dpi=300, bbox_inches="tight", facecolor="white")
    plt.savefig(OUT / f"{filename}.pdf", bbox_inches="tight", facecolor="white")
    plt.close(fig)
    print(f"Saved: {OUT / f'{filename}.png'}")


# ---------------------------------------------------------------------------
# 3. Generate figures
# ---------------------------------------------------------------------------

# Figure 1: Symmetric distributions
sym_available = [d for d in SYMMETRIC if d in impact_data]
if sym_available:
    plot_figure(sym_available, "Symmetric Distributions", "price_impact_comparison")

# Figure 2: Asymmetric / discontinuous (with normal as gray baseline)
asym_available = [d for d in ASYMMETRIC if d in impact_data]
if len(asym_available) > 1:  # need at least baseline + 1 new
    plot_figure(asym_available, "Asymmetric & Discontinuous", "price_impact_asymmetric",
                baseline="normal", symlog_y=True)
