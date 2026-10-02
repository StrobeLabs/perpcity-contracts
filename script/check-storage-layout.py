#!/usr/bin/env python3
"""Conservatively compare Perp against a saved forge storage-layout JSON.

The reference must describe the implementation currently deployed behind the proxy.
The default snapshot describes the first UUPS version, not legacy direct deployments.
This check covers compiler-managed storage; manually assigned Solady/OZ namespaces
and changes to the meaning of existing fields still require review.
"""
import json
import subprocess
import sys


def shape(layout, type_id):
    info = layout["types"][type_id]
    result = {key: info[key] for key in ("encoding", "label", "numberOfBytes")}
    for key in ("key", "value", "base"):
        if key in info:
            result[key] = shape(layout, info[key])
    if "members" in info:
        result["members"] = [field(layout, member) for member in info["members"]]
    return result


def field(layout, entry):
    return {
        "label": entry["label"],
        "slot": entry["slot"],
        "offset": entry["offset"],
        "type": shape(layout, entry["type"]),
    }


def main():
    with open(sys.argv[1], encoding="utf-8") as source:
        reference = json.load(source)
    command = ["forge", "inspect", "src/Perp.sol:Perp", "storage-layout", "--json"]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode and "storage layout missing from artifact" in result.stderr:
        # Existing caches can predate the storageLayout compiler output setting.
        result = subprocess.run(
            command + ["--force", "--skip", "test/**", "--skip", "script/**"],
            capture_output=True, text=True,
        )
    if result.returncode:
        raise ValueError(result.stderr.strip())
    target = json.loads(result.stdout)
    expected = [field(reference, entry) for entry in reference["storage"]]
    actual = [field(target, entry) for entry in target["storage"]]
    if not expected or actual[:len(expected)] != expected:
        raise ValueError("incompatible Perp storage layout; existing fields must retain their slots and types")
    # Hex output is decoded by Foundry's vm.ffi.
    print("0x01")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
