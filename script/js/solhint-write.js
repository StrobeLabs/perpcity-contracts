#!/usr/bin/env node
"use strict";

const { spawnSync } = require("node:child_process");

const solhint = require.resolve("solhint/solhint.js");
const files = process.argv.slice(2);

function run(args) {
  const result = spawnSync(process.execPath, [solhint, ...args], { stdio: "inherit" });
  if (result.error) console.error(result.error.message);
  return result.status ?? 2;
}

const fixStatus = run(["--fix", "--noPrompt", ...files]);

// Solhint exits 1 even when every reported error was fixed. Recheck the written files to determine success.
if (fixStatus !== 1) process.exit(fixStatus);
process.exit(run(files));
