#!/usr/bin/env python3
"""Normalize the Guardian Audits Notion board exports into a single dataset.

Reads audit/rd{1,2,3}.zip (doubly-nested Notion exports), unpacks them to
audit/rounds/rd{1,2,3}/, and emits audit/analysis/findings.{csv,json} keyed by
a round-qualified uid.

Idempotent: re-running wipes and rebuilds audit/rounds/ and the analysis dataset.
"""

from __future__ import annotations

import csv
import io
import json
import shutil
import sys
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
AUDIT = REPO / "audit"
ROUNDS_DIR = AUDIT / "rounds"
ANALYSIS_DIR = AUDIT / "analysis"

ROUNDS = ("rd1", "rd2", "rd3")
EXPECTED_COUNTS = {"rd1": 46, "rd2": 62, "rd3": 95}

# Notion exports property names verbatim, including the leading punctuation.
COL_ID = "ID"
COL_NAME = "'Name"
COL_CRIT = "*Criticality"

SEVERITY_ORDER = {"Critical": 0, "High": 1, "Medium": 2, "Low": 3, "Info": 4}

OUT_FIELDS = [
    "uid",
    "round",
    "id",
    "title",
    "severity",
    "severity_rank",
    "category",
    "client_status",
    "guardian_status",
    "researcher",
    "assister",
    "location",
    "poc",
    "remediation_link",
    "client_response",
    "parent_finding",
    "md_path",
    "notion_id",
]


def clean(value: str | None) -> str:
    """Collapse embedded newlines (Location cells are multi-line) and trim."""
    if not value:
        return ""
    return " ; ".join(part.strip() for part in value.splitlines() if part.strip()).strip()


def unpack_round(round_name: str) -> Path:
    """Unpack the nested zip for one round into audit/rounds/<round>/ and return it."""
    outer_path = AUDIT / f"{round_name}.zip"
    if not outer_path.exists():
        sys.exit(f"missing archive: {outer_path}")

    dest = ROUNDS_DIR / round_name
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)

    with zipfile.ZipFile(outer_path) as outer:
        inner_names = [n for n in outer.namelist() if n.endswith(".zip")]
        if len(inner_names) != 1:
            sys.exit(f"{round_name}: expected exactly 1 nested zip, got {len(inner_names)}")
        with zipfile.ZipFile(io.BytesIO(outer.read(inner_names[0]))) as inner:
            inner.extractall(dest)
    return dest


def parse_md_frontmatter(text: str) -> dict[str, str]:
    """Notion md bodies open with unfenced `Key: Value` lines under an `# <ID>` H1.

    Stops at the first bold/heading section marker, which is where prose begins.
    """
    fields: dict[str, str] = {}
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith("#"):
            continue
        if stripped.startswith("**") or stripped.startswith("###"):
            break
        if ":" in stripped:
            key, _, value = stripped.partition(":")
            fields[key.strip()] = value.strip()
        else:
            break
    return fields


def collect_md_files(round_dir: Path) -> list[tuple[Path, str, str, str]]:
    """Return (path, finding_id, notion_id, title) for every finding markdown file."""
    out = []
    for path in sorted(round_dir.rglob("*.md")):
        stem = path.stem  # "<ID> <notion-id>"
        finding_id, _, notion_id = stem.rpartition(" ")
        title = parse_md_frontmatter(path.read_text(encoding="utf-8")).get(COL_NAME, "")
        out.append((path, finding_id.strip(), notion_id.strip(), title.strip()))
    return out


def load_csv_rows(round_dir: Path) -> list[dict[str, str]]:
    """Read the round's findings CSV, ignoring the byte-identical `_all.csv` twin."""
    candidates = [
        p for p in round_dir.rglob("*.csv") if not p.name.endswith("_all.csv")
    ]
    if len(candidates) != 1:
        sys.exit(f"{round_dir.name}: expected 1 base CSV, found {len(candidates)}")
    with candidates[0].open(encoding="utf-8-sig", newline="") as fh:
        return list(csv.DictReader(fh))


def build_round(round_name: str) -> list[dict[str, str]]:
    round_dir = unpack_round(round_name)
    rows = load_csv_rows(round_dir)
    md_files = collect_md_files(round_dir)

    if len(rows) != EXPECTED_COUNTS[round_name]:
        sys.exit(
            f"{round_name}: CSV has {len(rows)} rows, expected {EXPECTED_COUNTS[round_name]}"
        )
    if len(md_files) != len(rows):
        sys.exit(
            f"{round_name}: {len(md_files)} md files vs {len(rows)} CSV rows — parity broken"
        )

    # Index md files by finding id. Duplicate ids (rd3 has two distinct M-02
    # findings) get suffixed a/b, ordered by title so csv/md agree deterministically.
    by_id: dict[str, list[tuple[Path, str, str, str]]] = {}
    for entry in md_files:
        by_id.setdefault(entry[1], []).append(entry)

    records = []
    used: set[Path] = set()
    for row in rows:
        finding_id = clean(row.get(COL_ID))
        title = clean(row.get(COL_NAME))
        candidates = by_id.get(finding_id, [])
        if not candidates:
            sys.exit(f"{round_name}: no markdown file for id {finding_id!r}")

        if len(candidates) == 1:
            match = candidates[0]
            uid = f"{round_name}-{finding_id}"
        else:
            # Disambiguate on title first; fall back to first unused file.
            titled = [c for c in candidates if c[3] == title and c[0] not in used]
            pool = titled or [c for c in candidates if c[0] not in used]
            if not pool:
                sys.exit(f"{round_name}: ran out of md files for duplicate id {finding_id!r}")
            match = pool[0]
            rank = sorted(candidates, key=lambda c: c[3]).index(match)
            uid = f"{round_name}-{finding_id}{chr(ord('a') + rank)}"
        used.add(match[0])

        severity = clean(row.get(COL_CRIT))
        records.append(
            {
                "uid": uid,
                "round": round_name,
                "id": finding_id,
                "title": title,
                "severity": severity,
                "severity_rank": SEVERITY_ORDER.get(severity, 9),
                "category": clean(row.get("Category")),
                "client_status": clean(row.get("Client Status")),
                "guardian_status": clean(row.get("Guardian Status")),
                "researcher": clean(row.get("Researcher")),
                "assister": clean(row.get("Assister")),
                "location": clean(row.get("Location")),
                "poc": clean(row.get("PoC")),
                "remediation_link": clean(row.get("Remediation Link")),
                "client_response": clean(row.get("Report Client Response")),
                "parent_finding": clean(row.get("Parent Finding")),
                "md_path": str(match[0].relative_to(REPO)),
                "notion_id": match[2],
            }
        )

    if len(used) != len(md_files):
        sys.exit(f"{round_name}: {len(md_files) - len(used)} md files never matched a CSV row")
    return records


def main() -> None:
    ROUNDS_DIR.mkdir(parents=True, exist_ok=True)
    ANALYSIS_DIR.mkdir(parents=True, exist_ok=True)

    records: list[dict[str, str]] = []
    for round_name in ROUNDS:
        round_records = build_round(round_name)
        records.extend(round_records)
        print(f"{round_name}: {len(round_records)} findings")

    total_expected = sum(EXPECTED_COUNTS.values())
    if len(records) != total_expected:
        sys.exit(f"total {len(records)} findings, expected {total_expected}")

    uids = [r["uid"] for r in records]
    if len(set(uids)) != len(uids):
        dupes = sorted({u for u in uids if uids.count(u) > 1})
        sys.exit(f"duplicate uids: {dupes}")

    records.sort(key=lambda r: (r["severity_rank"], r["round"], r["id"]))

    csv_out = ANALYSIS_DIR / "findings.csv"
    with csv_out.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.DictWriter(fh, fieldnames=OUT_FIELDS)
        writer.writeheader()
        writer.writerows(records)

    json_out = ANALYSIS_DIR / "findings.json"
    json_out.write_text(json.dumps(records, indent=2, ensure_ascii=False), encoding="utf-8")

    print(f"\ntotal: {len(records)} findings -> {csv_out.relative_to(REPO)}, {json_out.relative_to(REPO)}")
    by_sev: dict[str, int] = {}
    for r in records:
        by_sev[r["severity"]] = by_sev.get(r["severity"], 0) + 1
    print("by severity:", {k: by_sev[k] for k in sorted(by_sev, key=lambda s: SEVERITY_ORDER.get(s, 9))})


if __name__ == "__main__":
    main()
