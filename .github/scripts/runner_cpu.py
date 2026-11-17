"""Record effective Linux CPU availability and export CI worker budgets."""

import argparse
import json
import math
import os
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--expected", type=int, required=True)
parser.add_argument("--github-env", action="store_true")
args = parser.parse_args()
affinity = sorted(os.sched_getaffinity(0))
quota_path = Path("/sys/fs/cgroup/cpu.max")
quota = None
quota_raw = quota_path.read_text().strip() if quota_path.exists() else None
if quota_raw:
    amount, period = quota_raw.split()
    if amount != "max":
        quota = int(amount) / int(period)
else:
    legacy = Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us")
    if legacy.exists() and int(legacy.read_text()) > 0:
        quota = int(legacy.read_text()) / int(
            Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text()
        )
usable = min(len(affinity), math.ceil(quota)) if quota is not None else len(affinity)
print(
    json.dumps(
        {
            "online_cpus": os.cpu_count(),
            "affinity_cpus": affinity,
            "cgroup_cpu_max": quota_raw,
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
