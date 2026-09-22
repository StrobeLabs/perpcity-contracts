#!/usr/bin/env python3
"""Summarize Echidna's exported source-map line coverage (not branch/proof coverage)."""

import argparse
import json
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", nargs="?", default="cache/echidna/coverage/coverage_hits.json")
    parser.add_argument("--missing", action="store_true", help="Print uncovered mapped source lines")
    parser.add_argument("--require-executed", action="append", default=[], metavar="SOURCE")
    parser.add_argument("--source-root", help="Override the project prefix used in exported source paths")
    args = parser.parse_args()
    reports = json.loads(Path(args.report).read_text())
    # External/symlinked dependencies can make Echidna relativize paths against / instead of the project.
    # Anchor to the market source so dependency src/ directories never enter the denominator.
    prefixes = [name[:-len("src/Perp.sol")] for name in reports
                if name == "src/Perp.sol" or name.endswith("/src/Perp.sol")]
    if args.source_root is not None:
        prefix = args.source_root.rstrip("/") + "/"
    elif len(prefixes) == 1:
        prefix = prefixes[0]
    else:
        parser.error("cannot identify the project source prefix; supply --source-root")
    sources = {name[len(prefix):]: lines for name, lines in reports.items()
               if name.startswith(prefix + "src/") and lines}
    if not sources:
        parser.error("report contains no mapped src/ lines")
    hit_total = line_total = 0
    print("| Source | Hit / mapped lines | Coverage |")
    print("| --- | ---: | ---: |")
    for name, lines in sorted(sources.items()):
        hits = sum(count > 0 for count in lines.values())
        hit_total += hits
        line_total += len(lines)
        print(f"| {name} | {hits} / {len(lines)} | {100 * hits / len(lines):.1f}% |")
    coverage = 100 * hit_total / line_total
    print(f"| **All src/** | **{hit_total} / {line_total}** | **{coverage:.1f}%** |")
    print("\nDenominator: every src/ line in Echidna's source map, including zero-hit files.")
    print("This measures reached source lines; it does not establish branch coverage or correctness.")
    if args.missing:
        for name, lines in sorted(sources.items()):
            missing = sorted(int(line) for line, count in lines.items() if count == 0)
            if missing:
                print(f"\n{name}: {', '.join(map(str, missing))}")
    for name in args.require_executed:
        if not any(count > 0 for count in sources.get(name, {}).values()):
            parser.exit(1, f"ERROR: no source coverage for required contract {name}\n")


if __name__ == "__main__":
    main()
