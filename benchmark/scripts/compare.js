#!/usr/bin/env node
// Compares the current benchmark/results against a fresh `just benchmark` run: for each function, the average of
// every gas value in its table, before vs after. Writes benchmark/scripts/comparisons/<before>-vs-<after>.md
// (git-ignored), named after the commits each run is stamped with. Usage: just benchmark-compare
"use strict";

const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "..", "..");
const RESULTS_DIR = path.join(ROOT, "benchmark", "results");
const COMPARISONS_DIR = path.join(__dirname, "comparisons");
const FILES = ["maker.md", "taker.md"];

const before = read();

// On failure, restore the previous results so the tracked files are not left half-written.
const run = spawnSync("just", ["benchmark"], { cwd: ROOT, stdio: "inherit" });
if (run.status !== 0) {
  for (const file of FILES) fs.writeFileSync(path.join(RESULTS_DIR, file), before.get(file));
  console.error("Benchmarks failed; restored the previous results.");
  process.exit(run.status ?? 1);
}

const after = read();
const [beforeCommit, afterCommit] = [commit(before), commit(after)];
const [beforeGas, afterGas] = [parse(before), parse(after)];

const lines = [
  `# Gas: \`${beforeCommit}\` vs \`${afterCommit}\``,
  "",
  "Avg is the mean of every gas value (1st and 2nd call, all scenarios) in the function's table. Diff = before - after;",
  "positive means less gas.",
  "",
  `| Function | \`${beforeCommit}\` (avg) | \`${afterCommit}\` (avg) | Diff | Improvement |`,
  "| :------- | ---: | ---: | ---: | ---: |",
];
for (const fn of new Set([...afterGas.keys(), ...beforeGas.keys()])) {
  const old = beforeGas.get(fn);
  const now = afterGas.get(fn);
  const diff = old !== undefined && now !== undefined ? old - now : undefined;
  const pct = diff === undefined ? "-" : `${signed((diff / old) * 100, 2)}%`;
  lines.push(`| \`${fn}\` | ${gas(old)} | ${gas(now)} | ${diff === undefined ? "-" : signed(diff)} | ${pct} |`);
}

const output = path.join(COMPARISONS_DIR, `${beforeCommit}-vs-${afterCommit}.md`);
fs.mkdirSync(COMPARISONS_DIR, { recursive: true });
fs.writeFileSync(output, `${lines.join("\n")}\n`);
console.log(`\n${lines.join("\n")}\n\nWrote ${path.relative(ROOT, output)}`);

function read() {
  const files = new Map();
  for (const file of FILES) {
    const source = path.join(RESULTS_DIR, file);
    if (!fs.existsSync(source)) {
      console.error(`Missing ${path.relative(ROOT, source)}; run \`just benchmark\` once first.`);
      process.exit(1);
    }
    files.set(file, fs.readFileSync(source, "utf8"));
  }
  return files;
}

// The commit stamped in the results headers; "unknown" for results generated before stamping.
function commit(files) {
  const commits = new Set();
  for (const text of files.values()) commits.add(text.match(/at commit `([^`]+)`/)?.[1] ?? "unknown");
  return [...commits].join("+");
}

// Maps each function to the average of every gas value in its table, in file order.
function parse(files) {
  const values = new Map();
  for (const text of files.values()) {
    let fn;
    for (const line of text.split("\n")) {
      const heading = line.match(/^## `(\w+)`/);
      if (heading) {
        fn = heading[1];
        values.set(fn, []);
        continue;
      }
      // Trim cells so column-aligned (formatted) tables parse too.
      const cells = line
        .trim()
        .split("|")
        .slice(1, -1)
        .map((cell) => cell.trim());
      if (fn && cells.length === 3 && /^[\d,]+$/.test(cells[1]) && /^[\d,]+$/.test(cells[2])) {
        values.get(fn).push(number(cells[1]), number(cells[2]));
      }
    }
  }
  const averages = new Map();
  for (const [fn, gasValues] of values) {
    averages.set(fn, Math.round(gasValues.reduce((sum, value) => sum + value, 0) / gasValues.length));
  }
  return averages;
}

function number(text) {
  return Number(text.replaceAll(",", ""));
}

function gas(value) {
  return value === undefined ? "-" : value.toLocaleString("en-US");
}

function signed(value, decimals = 0) {
  const text = Math.abs(value).toLocaleString("en-US", {
    minimumFractionDigits: decimals,
    maximumFractionDigits: decimals,
  });
  return value > 0 ? `+${text}` : value < 0 ? `-${text}` : text;
}
