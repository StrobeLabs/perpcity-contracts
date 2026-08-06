#!/usr/bin/env python3
"""Extract execution paths for every external entry point, from the solc AST.

Method (static half). Foundry emits the full compact AST via `forge build --build-info`.
We walk each entry point's body in source order, resolve internal and library calls through
`referencedDeclaration`, and record an ordered step list: storage reads and writes, module
calls, external calls, the V4 unlock boundary, reverts and emits.

This gives every path that CAN execute. `trace_paths.py` covers the paths that DO execute,
and `reconcile_paths.py` diffs the two.

Output: audit/analysis/paths.json
"""

from __future__ import annotations

import glob
import json
import os
import re
import subprocess
import sys
from collections import OrderedDict
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ANALYSIS = REPO / "audit" / "analysis"
MAX_DEPTH = 8

# Contracts whose external surface we treat as entry points.
ENTRY_CONTRACTS = {"Perp", "PerpFactory", "PerpGuardHook", "AccountingToken",
                   "ProtocolFeeManager", "ModuleRegistry"}

MODULE_MEMBERS = {"pricing", "fees", "funding", "marginRatios", "priceImpact", "beacon"}

PHASE_RULES = [
    ("v4-unlock",   lambda n: n in {"unlock"}),
    ("v4-call",     lambda n: n in {"swap", "modifyLiquidity", "donate", "settle", "take",
                                    "sync", "mint", "burn", "initialize", "getSlot0"}),
    ("payout",      lambda n: n in {"safeTransfer", "safeTransferFrom", "transferMargin",
                                    "socializeLoss"}),
    ("accrue",      lambda n: n in {"accrue", "refreshRatesAndEmas", "touch", "calcEmas"}),
]


def load_ast() -> tuple[dict, dict]:
    """Return (sources_by_path, source_id_to_path) from the largest build-info file."""
    files = sorted(glob.glob(str(REPO / "out/build-info/*.json")), key=os.path.getsize)
    if not files:
        sys.exit("no build-info; run: forge build --build-info")
    data = json.loads(Path(files[-1]).read_text(encoding="utf-8"))
    return data["output"]["sources"], data.get("source_id_to_path", {})


def walk(node, fn):
    """Depth-first over every dict node in the AST."""
    if isinstance(node, dict):
        fn(node)
        for v in node.values():
            walk(v, fn)
    elif isinstance(node, list):
        for v in node:
            walk(v, fn)


def index_declarations(sources: dict) -> tuple[dict, dict, dict]:
    """Map AST node id -> FunctionDefinition, VariableDeclaration, and owning file."""
    funcs, vars_, owner = {}, {}, {}
    for path, entry in sources.items():
        ast = entry.get("ast")
        if not ast:
            continue

        def capture(n, _path=path):
            t = n.get("nodeType")
            if t == "FunctionDefinition" and "id" in n:
                funcs[n["id"]] = n
                owner[n["id"]] = _path
            elif t == "VariableDeclaration" and "id" in n:
                vars_[n["id"]] = n
                owner[n["id"]] = _path

        walk(ast, capture)
    return funcs, vars_, owner


def line_of(src_span: str, id_to_path: dict, line_index: dict) -> tuple[str, int]:
    """Convert a solc `offset:length:fileIndex` span to (path, 1-based line)."""
    try:
        off, _len, fid = (int(x) for x in src_span.split(":"))
    except (ValueError, AttributeError):
        return ("?", 0)
    path = id_to_path.get(str(fid)) or id_to_path.get(fid) or "?"
    offsets = line_index.get(path)
    if offsets is None:
        full = REPO / path
        if full.exists():
            text = full.read_text(encoding="utf-8", errors="replace")
            offsets = [0]
            for i, ch in enumerate(text):
                if ch == "\n":
                    offsets.append(i + 1)
        else:
            offsets = []
        line_index[path] = offsets
    if not offsets:
        return (path, 0)
    lo, hi = 0, len(offsets) - 1
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if offsets[mid] <= off:
            lo = mid
        else:
            hi = mid - 1
    return (path, lo + 1)


def root_identifier(node):
    """Follow a MemberAccess / IndexAccess chain down to its base Identifier node."""
    cur = node
    seen = 0
    while isinstance(cur, dict) and seen < 24:
        t = cur.get("nodeType")
        if t == "Identifier":
            return cur
        if t in ("MemberAccess", "IndexAccess", "IndexRangeAccess"):
            cur = cur.get("expression") or cur.get("baseExpression")
        else:
            return None
        seen += 1
    return None


def access_path(node) -> str:
    """Render `s.positions[x].margin` style access chains as a dotted string."""
    parts = []
    cur = node
    seen = 0
    while isinstance(cur, dict) and seen < 24:
        t = cur.get("nodeType")
        if t == "MemberAccess":
            parts.append(cur.get("memberName", "?"))
            cur = cur.get("expression")
        elif t in ("IndexAccess", "IndexRangeAccess"):
            parts.append("[]")
            cur = cur.get("baseExpression")
        elif t == "Identifier":
            parts.append(cur.get("name", "?"))
            break
        else:
            break
        seen += 1
    return ".".join(reversed(parts)).replace(".[].", "[].")


def is_storage(node, vars_: dict) -> bool:
    """True when an access chain is rooted at a state var or a `storage` pointer."""
    root = root_identifier(node)
    if not root:
        return False
    decl = vars_.get(root.get("referencedDeclaration"))
    if not decl:
        return False
    return bool(decl.get("stateVariable")) or decl.get("storageLocation") == "storage"


def callee_name(call: dict) -> tuple[str, str | None]:
    """Return (display name, referenced declaration id) for a FunctionCall."""
    e = call.get("expression", {}) or {}
    t = e.get("nodeType")
    if t == "Identifier":
        return e.get("name", "?"), e.get("referencedDeclaration")
    if t == "MemberAccess":
        base = access_path(e.get("expression") or {})
        name = e.get("memberName", "?")
        return (f"{base}.{name}" if base else name), e.get("referencedDeclaration")
    if t in ("ElementaryTypeNameExpression", "NewExpression"):
        return "<cast/new>", None
    return "<call>", e.get("referencedDeclaration")


def classify(name: str, short: str) -> str:
    for phase, pred in PHASE_RULES:
        if pred(short):
            return phase
    if any(f"modules.{m}" in name for m in MODULE_MEMBERS) or name.startswith("env.modules"):
        return "module-read"
    return "call"


class PathExtractor:
    def __init__(self, sources, id_to_path, funcs, vars_, owner):
        self.sources, self.id_to_path = sources, id_to_path
        self.funcs, self.vars, self.owner = funcs, vars_, owner
        self.line_index: dict = {}

    def loc(self, node):
        return line_of(node.get("src", ""), self.id_to_path, self.line_index)

    def extract(self, fdef: dict) -> dict:
        steps: list[dict] = []
        summary = {
            "state_reads": OrderedDict(), "state_writes": OrderedDict(),
            "module_calls": OrderedDict(), "external_calls": OrderedDict(),
            "internal_calls": OrderedDict(), "reverts": OrderedDict(),
            "events": OrderedDict(), "crosses_unlock": False,
        }
        self._body(fdef, steps, summary, depth=0, stack=set())
        for k in ("state_reads", "state_writes", "module_calls", "external_calls",
                  "internal_calls", "reverts", "events"):
            summary[k] = list(summary[k])
        summary["steps"] = steps
        return summary

    def _emit(self, steps, summary, phase, kind, detail, node, depth):
        path, line = self.loc(node)
        steps.append({
            "seq": len(steps), "depth": depth, "phase": phase, "kind": kind,
            "detail": detail, "file": path, "line": line,
        })

    def _body(self, fdef, steps, summary, depth, stack):
        body = fdef.get("body")
        if not body or depth > MAX_DEPTH:
            return
        # Walking the subtree in document order approximates execution order well enough
        # for path *structure*; branch conditions are out of scope for a static walk.
        self._node(body, steps, summary, depth, stack)

    def _node(self, node, steps, summary, depth, stack):
        if isinstance(node, list):
            for n in node:
                self._node(n, steps, summary, depth, stack)
            return
        if not isinstance(node, dict):
            return
        t = node.get("nodeType")

        if t == "Assignment":
            lhs = node.get("leftHandSide") or {}
            if is_storage(lhs, self.vars):
                ap = access_path(lhs)
                summary["state_writes"][ap] = True
                self._emit(steps, summary, "state-write", "write", ap, node, depth)
            self._node(node.get("rightHandSide"), steps, summary, depth, stack)
            return

        if t in ("UnaryOperation",) and node.get("operator") in ("++", "--", "delete"):
            sub = node.get("subExpression") or {}
            if is_storage(sub, self.vars):
                ap = access_path(sub)
                summary["state_writes"][ap] = True
                self._emit(steps, summary, "state-write",
                           "delete" if node.get("operator") == "delete" else "mutate",
                           ap, node, depth)
            return

        if t == "MemberAccess" and is_storage(node, self.vars):
            ap = access_path(node)
            if ap not in summary["state_writes"]:
                summary["state_reads"][ap] = True

        if t == "EmitStatement":
            ev = node.get("eventCall", {}).get("expression", {}).get("memberName") \
                 or node.get("eventCall", {}).get("expression", {}).get("name") or "?"
            summary["events"][ev] = True
            self._emit(steps, summary, "emit", "emit", ev, node, depth)
            return

        if t == "RevertStatement":
            err = node.get("errorCall", {}).get("expression", {}).get("name", "?")
            summary["reverts"][err] = True
            self._emit(steps, summary, "validate", "revert", err, node, depth)
            return

        if t == "FunctionCall":
            name, ref = callee_name(node)
            short = name.split(".")[-1]
            kind = node.get("kind")

            if kind == "structConstructorCall" or (
                node.get("expression", {}).get("nodeType") == "ElementaryTypeNameExpression"
            ):
                for a in node.get("arguments", []) or []:
                    self._node(a, steps, summary, depth, stack)
                return

            if short in ("require", "assert"):
                summary["reverts"][short] = True
                self._emit(steps, summary, "validate", short, name, node, depth)
                for a in node.get("arguments", []) or []:
                    self._node(a, steps, summary, depth, stack)
                return

            phase = classify(name, short)
            target = self.funcs.get(ref)
            internal = bool(target) and target.get("visibility") in ("internal", "private")

            if phase == "module-read":
                summary["module_calls"][name] = True
            if short == "unlock":
                summary["crosses_unlock"] = True

            if internal:
                summary["internal_calls"][name] = True
            elif not target:
                summary["external_calls"][name] = True

            self._emit(steps, summary, phase,
                       "internal" if internal else ("external" if not target else "call"),
                       name, node, depth)

            for a in node.get("arguments", []) or []:
                self._node(a, steps, summary, depth, stack)

            if target and ref not in stack and depth < MAX_DEPTH:
                self._body(target, steps, summary, depth + 1, stack | {ref})
            return

        for key in ("statements", "body", "trueBody", "falseBody", "expression",
                    "initialValue", "arguments", "subExpression", "leftExpression",
                    "rightExpression", "condition", "loopExpression", "initializationExpression",
                    "declarations", "components", "baseExpression", "indexExpression",
                    "eventCall", "errorCall", "value", "leftHandSide", "rightHandSide"):
            if key in node:
                self._node(node[key], steps, summary, depth, stack)


def storage_layout(contract: str) -> dict:
    try:
        out = subprocess.run(
            ["forge", "inspect", contract, "storageLayout", "--json"],
            cwd=REPO, capture_output=True, text=True, timeout=180,
        )
        return json.loads(out.stdout) if out.returncode == 0 and out.stdout.strip() else {}
    except Exception:
        return {}


def main() -> None:
    sources, id_to_path = load_ast()
    funcs, vars_, owner = index_declarations(sources)
    ex = PathExtractor(sources, id_to_path, funcs, vars_, owner)

    entry_points = []
    for path, entry in sources.items():
        if not path.startswith("src/"):
            continue
        ast = entry.get("ast")
        if not ast:
            continue
        for contract in ast.get("nodes", []):
            if contract.get("nodeType") != "ContractDefinition":
                continue
            cname = contract.get("name")
            if cname not in ENTRY_CONTRACTS:
                continue
            for member in contract.get("nodes", []):
                if member.get("nodeType") != "FunctionDefinition":
                    continue
                if member.get("visibility") not in ("external", "public"):
                    continue
                if member.get("stateMutability") in ("view", "pure"):
                    continue
                if member.get("kind") == "constructor":
                    continue
                name = member.get("name") or member.get("kind")
                res = ex.extract(member)
                fpath, line = ex.loc(member)
                entry_points.append({
                    "contract": cname, "name": name,
                    "file": fpath, "line": line,
                    "mutability": member.get("stateMutability"),
                    **res,
                })

    entry_points.sort(key=lambda e: (e["contract"], e["name"]))
    payload = {
        "entry_points": entry_points,
        "storage_layout": {c: storage_layout(c) for c in ("Perp", "AccountingToken")},
        "method": {
            "static_source": "solc AST via forge build --build-info",
            "max_inline_depth": MAX_DEPTH,
            "caveat": "Document-order walk gives path STRUCTURE, not path CONDITIONS. "
                      "Branch reachability is not modelled; see trace_paths.py for paths "
                      "actually executed.",
        },
    }
    ANALYSIS.mkdir(parents=True, exist_ok=True)
    out = ANALYSIS / "paths.json"
    out.write_text(json.dumps(payload, indent=1), encoding="utf-8")

    print(f"wrote {out.relative_to(REPO)}  ({out.stat().st_size/1024:.0f} KB)")
    print(f"  {len(entry_points)} state-changing entry points")
    for e in entry_points:
        flag = " [unlock]" if e["crosses_unlock"] else ""
        print(f"    {e['contract']}.{e['name']:<24} steps={len(e['steps']):>4} "
              f"reads={len(e['state_reads']):>3} writes={len(e['state_writes']):>3} "
              f"modules={len(e['module_calls'])}{flag}")


if __name__ == "__main__":
    main()
