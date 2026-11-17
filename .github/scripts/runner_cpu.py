"""Record effective Linux CPU availability and export CI worker budgets."""

import argparse
import json
import math
import os
from pathlib import Path, PurePosixPath


def read_quota_limits(root: Path, membership: str) -> list[dict]:
    """Include the process cgroup and every visible parent, including the root."""
    paths = {root / "cpu.max"}
    for line in membership.splitlines():
        if not line.startswith("0::"):
            continue
        relative = PurePosixPath(line.split("::", 1)[1]).parts[1:]
        # A cgroup namespace can hide ancestors; never traverse outside its mount.
        if ".." in relative:
            continue
        current = root.joinpath(*relative)
        while current != root:
            paths.add(current / "cpu.max")
            current = current.parent
    limits = []
    for path in sorted(paths):
        if not path.exists():
            continue
        raw = path.read_text().strip()
        amount, period = raw.split()
        if amount != "max":
            limits.append(
                {"path": str(path), "raw": raw, "cpus": int(amount) / int(period)}
            )
    # Preserve support for runners using the legacy CPU controller.
    legacy = root / "cpu" / "cpu.cfs_quota_us"
    if not (root / "cpu.max").exists() and legacy.exists():
        amount = int(legacy.read_text())
        if amount > 0:
            period = int((legacy.parent / "cpu.cfs_period_us").read_text())
            limits.append(
                {"path": str(legacy), "raw": str(amount), "cpus": amount / period}
            )
    return limits


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--expected", type=int, required=True)
    parser.add_argument("--github-env", action="store_true")
    args = parser.parse_args()
    affinity = sorted(os.sched_getaffinity(0))
    root = Path("/sys/fs/cgroup")
    membership = Path("/proc/self/cgroup").read_text()
    limits = read_quota_limits(root, membership)
    quota = min((limit["cpus"] for limit in limits), default=None)
    usable = (
        min(len(affinity), math.ceil(quota)) if quota is not None else len(affinity)
    )
    print(
        json.dumps(
            {
                "online_cpus": os.cpu_count(),
                "affinity_cpus": affinity,
                "cgroup_membership": membership.strip(),
                "cgroup_cpu_limits": limits,
                "quota_cpus": quota,
                "usable_cpus": usable,
                "expected_cpus": args.expected,
            },
            sort_keys=True,
        )
    )
    if (
        args.expected < 1
        or usable != args.expected
        or (quota is not None and quota < args.expected)
    ):
        raise SystemExit("Runner CPU allocation does not match its requested profile")
    if args.github_env:
        with Path(os.environ["GITHUB_ENV"]).open("a") as stream:
            for name in [
                "CI_CPU_COUNT",
                "CI_JEST_WORKERS",
                "CI_BUILD_CPUS",
                "CARGO_BUILD_JOBS",
                "RUST_TEST_THREADS",
                "RAYON_NUM_THREADS",
                "UV_THREADPOOL_SIZE",
                "GOMAXPROCS",
                "FORGE_THREADS",
            ]:
                stream.write(f"{name}={usable}\n")


if __name__ == "__main__":
    main()
