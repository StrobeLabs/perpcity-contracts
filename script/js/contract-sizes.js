"use strict";

const fs = require("node:fs");
const path = require("node:path");

function byteLength(bytecode) {
  // Link placeholders occupy the same 40 characters as the addresses that replace them.
  return bytecode.replace(/^0x/, "").length / 2;
}

function checkLimit(name, kind, size, limit, eip) {
  if (size <= limit) return;
  console.error(`${name} ${kind} is ${size} bytes and exceeds the ${eip} limit of ${limit} bytes`);
  process.exitCode = 1;
}

const artifactDir = process.argv[2];
const sizes = [];
for (const file of fs.globSync("*.sol/*.json", { cwd: artifactDir })) {
  const artifact = JSON.parse(fs.readFileSync(path.join(artifactDir, file), "utf8"));
  const initcode = byteLength(artifact.bytecode?.object ?? "");
  if (initcode === 0) continue;

  const [[source, name]] = Object.entries(artifact.metadata.settings.compilationTarget);
  if (!source.startsWith("src/")) continue;

  const isLibrary = artifact.ast.nodes.some((node) => node.name === name && node.contractKind === "library");
  // Library methods with Solidity-specific types may have selectors but no JSON ABI entries.
  if (isLibrary && Object.keys(artifact.methodIdentifiers).length === 0) continue;

  sizes.push({ Contract: name, "Runtime (B)": byteLength(artifact.deployedBytecode.object), "Initcode (B)": initcode });
}

if (sizes.length === 0) {
  console.error("No deployable contracts or libraries found under src/");
  process.exit(1);
}

sizes.sort((a, b) => b["Runtime (B)"] - a["Runtime (B)"] || a.Contract.localeCompare(b.Contract));
console.table(sizes);

for (const { Contract: name, "Runtime (B)": runtime, "Initcode (B)": initcode } of sizes) {
  checkLimit(name, "runtime", runtime, 24_576, "EIP-170");
  checkLimit(name, "initcode", initcode, 49_152, "EIP-3860");
}
