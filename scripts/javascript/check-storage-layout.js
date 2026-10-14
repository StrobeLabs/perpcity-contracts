#!/usr/bin/env node
// Checks that src/Perp.sol:Perp's storage layout only appends to scripts/storage-layout/Perp.json (or the path given
// as the first argument), the layout of the deployed implementation. Run before upgrading markets; refresh the
// snapshot after deploying an implementation. Types are compared by shape because type ids embed AST ids.
// Prints 0x01 on success (read by vm.ffi); exits 1 with the first mismatch otherwise.
// Usage: node scripts/javascript/check-storage-layout.js [snapshot.json]
"use strict";

const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "../..");
const snapshotPath = process.argv[2] ?? path.join(ROOT, "scripts", "storage-layout", "Perp.json");

function inspect() {
  const args = ["inspect", "src/Perp.sol:Perp", "storage-layout", "--json", "--skip", "test/**", "--skip", "scripts/**"];
  const result = spawnSync("forge", args, { cwd: ROOT, encoding: "utf8" });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(result.stderr.trim() || "forge inspect failed");
  return JSON.parse(result.stdout);
}

function shape(layout, typeId) {
  const info = layout.types[typeId];
  if (!info) throw new Error(`unknown type ${typeId}`);
  const out = { encoding: info.encoding, label: info.label, numberOfBytes: info.numberOfBytes };
  for (const key of ["key", "value", "base"]) if (info[key]) out[key] = shape(layout, info[key]);
  if (info.members) out.members = info.members.map((member) => field(layout, member));
  return out;
}

function field(layout, entry) {
  return { label: entry.label, slot: entry.slot, offset: entry.offset, type: shape(layout, entry.type) };
}

// First diverging path, or null. Arrays compare as prefixes: snapshot entries must persist; appended ones are fine.
function difference(expected, actual, where) {
  if (actual === undefined) return `${where}: present in the snapshot, missing now`;
  if (typeof expected !== "object" || expected === null) {
    if (expected === actual) return null;
    return `${where}: snapshot ${JSON.stringify(expected)}, current ${JSON.stringify(actual)}`;
  }
  if (Array.isArray(expected)) {
    for (let i = 0; i < expected.length; i++) {
      const found = difference(expected[i], actual[i], `${where}[${i}]`);
      if (found) return found;
    }
    return null;
  }
  for (const key of Object.keys(expected)) {
    const found = difference(expected[key], actual[key], `${where}.${key}`);
    if (found) return found;
  }
  return null;
}

try {
  const reference = JSON.parse(fs.readFileSync(snapshotPath, "utf8"));
  const current = inspect();
  const expected = reference.storage.map((entry) => field(reference, entry));
  const actual = current.storage.map((entry) => field(current, entry));
  if (expected.length === 0) throw new Error(`empty snapshot: ${path.relative(ROOT, snapshotPath)}`);
  for (let i = 0; i < expected.length; i++) {
    const found = difference(expected[i], actual[i], `${expected[i].label} (storage[${i}])`);
    if (found) {
      throw new Error(
        `incompatible Perp storage layout: ${found}\n` +
          "existing fields must keep their slots, offsets, and types; add new fields after the last one",
      );
    }
  }
  process.stdout.write("0x01\n");
} catch (error) {
  console.error(error.message);
  process.exit(1);
}
