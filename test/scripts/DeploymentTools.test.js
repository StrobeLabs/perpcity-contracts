"use strict";

const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { test } = require("node:test");

const ROOT = path.resolve(__dirname, "../..");
const FACTORY = "0x" + "1".repeat(40);
const IMPLEMENTATION = "0x" + "2".repeat(40);

function fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "perpcity-scripts-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  for (const file of [
    "justfile",
    "scripts/bash/run-script.sh",
    "scripts/javascript/check-storage-layout.js",
    "scripts/storage-layout/Perp.json",
  ]) {
    const target = path.join(root, file);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.copyFileSync(path.join(ROOT, file), target);
  }
  const bin = path.join(root, "bin");
  fs.mkdirSync(bin);
  fs.writeFileSync(
    path.join(bin, "forge"),
    `#!/usr/bin/env node
const fs = require("node:fs");
const args = process.argv.slice(2);
if (args[0] === "script") {
  console.log(JSON.stringify(args));
} else if (args[0] === "inspect") {
  fs.writeFileSync("inspect-args.json", JSON.stringify(args));
  process.stdout.write(fs.readFileSync("current-layout.json", "utf8"));
} else {
  process.exit(1);
}
`,
    { mode: 0o755 },
  );
  const env = {
    ...process.env,
    PATH: bin + path.delimiter + process.env.PATH,
    ARBITRUM_POOL_MANAGER: FACTORY,
    ARBITRUM_USDC: IMPLEMENTATION,
    ARBITRUM_SEPOLIA_POOL_MANAGER: IMPLEMENTATION,
    ARBITRUM_SEPOLIA_USDC: FACTORY,
  };
  return { root, env };
}

test("deployment recipes preserve arguments and simulate unless explicitly broadcasting", (t) => {
  const { root, env } = fixture(t);
  const proxies = `[${FACTORY}, ${IMPLEMENTATION}]`;
  const cases = [
    ["deploy", [], "DeployProtocol.s.sol:DeployProtocol", []],
    ["deploy-market", [], "DeployPerpProxy.s.sol:DeployPerpProxy", []],
    ["deploy-implementation", [], "DeployPerpImplementation.s.sol:DeployPerpImplementation", ["--ffi"]],
    [
      "set-implementation", [FACTORY, IMPLEMENTATION], "SetPerpImplementation.s.sol:SetPerpImplementation",
      ["--sig", "run(address,address)", FACTORY, IMPLEMENTATION],
    ],
    [
      "upgrade-market", [proxies, IMPLEMENTATION, "0x1234"], "UpgradePerpProxy.s.sol:UpgradePerpProxy",
      ["--sig", "run(address[],address,bytes)", proxies, IMPLEMENTATION, "0x1234"],
    ],
  ];
  // This must stay one literal argument, including shell metacharacters and whitespace.
  const wallet = "wallet with spaces; $(touch should-not-exist)";
  for (const chain of ["arbitrum", "arbitrum-sepolia"]) {
    for (const [recipe, inputs, script, extra] of cases) {
      for (const flags of [[], ["--broadcast", "--verify"]]) {
        const result = spawnSync(
          "just", [recipe, chain, ...inputs, "--account", wallet, ...flags],
          { cwd: root, env, encoding: "utf8" },
        );
        assert.equal(result.status, 0, result.stderr);
        assert.deepEqual(JSON.parse(result.stdout), [
          "script", `scripts/solidity/${script}`, "--rpc-url", chain, "-vv",
          "--remappings", "deploy-config/=cache/deploy-config/", ...extra, "--account", wallet, ...flags,
        ]);
        const config = fs.readFileSync(path.join(root, "cache/deploy-config/ExternalAddresses.sol"), "utf8");
        assert.ok(config.includes(`IPoolManager(${chain === "arbitrum" ? FACTORY : IMPLEMENTATION})`));
        assert.ok(config.includes(`address constant USDC = ${chain === "arbitrum" ? IMPLEMENTATION : FACTORY};`));
        assert.equal(fs.existsSync(path.join(root, "should-not-exist")), false);
      }
    }
  }
});

test("deployment rejects unsupported chains and missing, zero, or malformed addresses", (t) => {
  const { root, env } = fixture(t);
  for (const [chain, vars] of [
    ["ethereum", {}],
    ["arbitrum", { ARBITRUM_POOL_MANAGER: "" }],
    ["arbitrum", { ARBITRUM_USDC: "0x" + "0".repeat(40) }],
    ["arbitrum-sepolia", { ARBITRUM_SEPOLIA_USDC: "invalid" }],
  ]) {
    const result = spawnSync("just", ["deploy", chain], {
      cwd: root, env: { ...env, ...vars }, encoding: "utf8",
    });
    assert.notEqual(result.status, 0);
    assert.equal(result.stdout, "");
    assert.equal(fs.existsSync(path.join(root, "cache/deploy-config/ExternalAddresses.sol")), false);
  }
});

test("relocated storage checker accepts append-only layouts and rejects moved fields", (t) => {
  const { root, env } = fixture(t);
  const original = JSON.parse(fs.readFileSync(path.join(root, "scripts/storage-layout/Perp.json"), "utf8"));
  for (const kind of ["identical", "append", "move"]) {
    const current = structuredClone(original);
    if (kind === "append") {
      current.storage.push({ ...current.storage.at(-1), label: "newField", slot: "999" });
    } else if (kind === "move") {
      current.storage[0].slot = "999";
    }
    fs.writeFileSync(path.join(root, "current-layout.json"), JSON.stringify(current));
    const result = spawnSync(
      process.execPath, [path.join(root, "scripts/javascript/check-storage-layout.js")],
      { cwd: os.tmpdir(), env, encoding: "utf8" },
    );
    assert.equal(result.status, kind === "move" ? 1 : 0, result.stderr);
    assert.equal(result.stdout, kind === "move" ? "" : "0x01\n");
    if (kind === "move") assert.match(result.stderr, /incompatible Perp storage layout/);
    const args = JSON.parse(fs.readFileSync(path.join(root, "inspect-args.json"), "utf8"));
    assert.ok(args.includes("scripts/**"));
  }
});

test("snapshot refresh preserves the deployed layout if inspection fails", (t) => {
  const { root, env } = fixture(t);
  const snapshot = path.join(root, "scripts/storage-layout/Perp.json");
  const original = fs.readFileSync(snapshot, "utf8");
  // The forge stub fails because current-layout.json does not exist.
  let result = spawnSync("just", ["storage-layout-snapshot"], { cwd: root, env, encoding: "utf8" });
  assert.notEqual(result.status, 0);
  assert.equal(fs.readFileSync(snapshot, "utf8"), original);

  const current = JSON.parse(original);
  current.storage.push({ ...current.storage.at(-1), label: "newField", slot: "999" });
  fs.writeFileSync(path.join(root, "current-layout.json"), JSON.stringify(current));
  result = spawnSync("just", ["storage-layout-snapshot"], { cwd: root, env, encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(JSON.parse(fs.readFileSync(snapshot, "utf8")), current);
  assert.deepEqual(fs.readdirSync(path.dirname(snapshot)), ["Perp.json"]);
});

test("broadcaster selection honors ETH_FROM, MNEMONIC, and the test fallback in isolated processes", (t) => {
  const { root, env } = fixture(t);
  const solidity = path.join(root, "scripts/solidity");
  fs.mkdirSync(solidity);
  fs.copyFileSync(path.join(ROOT, "scripts/solidity/BaseScript.sol"), path.join(solidity, "BaseScript.sol"));
  fs.writeFileSync(path.join(solidity, "BroadcasterProbe.s.sol"), `
// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;
import {BaseScript} from "./BaseScript.sol";
contract BroadcasterProbe is BaseScript {}
`);
  fs.writeFileSync(path.join(root, "foundry.toml"), `
[profile.default]
solc_version = "0.8.30"
script = "scripts/solidity"
remappings = ["forge-std/=${ROOT}/lib/forge-std/src/"]
`);
  env.PATH = process.env.PATH;
  env.FOUNDRY_PROFILE = "default";
  delete env.ETH_FROM;
  delete env.MNEMONIC;
  const mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
  for (const [variables, expected] of [
    [{ ETH_FROM: FACTORY, MNEMONIC: "invalid mnemonic" }, FACTORY],
    [{ ETH_FROM: "0x" + "0".repeat(40), MNEMONIC: mnemonic }, "0x9858effd232b4033e47d90003d41ec34ecaeda94"],
    [{ MNEMONIC: mnemonic }, "0x9858effd232b4033e47d90003d41ec34ecaeda94"],
    [{}, "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"],
  ]) {
    const result = spawnSync(
      "forge", ["script", "scripts/solidity/BroadcasterProbe.s.sol", "--sig", "broadcaster()", "--json"],
      { cwd: root, env: { ...env, ...variables }, encoding: "utf8" },
    );
    assert.equal(result.status, 0, result.stderr);
    const output = JSON.parse(result.stdout);
    assert.equal(output.success, true);
    assert.equal(output.returns["0"].value.toLowerCase(), expected);
  }
});
