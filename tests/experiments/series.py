"""Repeat the measurements on kind-sports and restore the HPA settings."""
import argparse
from contextlib import contextmanager
import json
import subprocess as sp
import sys
import time

from run import CONTEXT, ROOT, kubectl


@contextmanager
def fixed_replicas():
    original = {}
    try:
        for name in ("gateway", "member-service"):
            spec = json.loads(kubectl("get", "hpa", name, "-o", "json"))["spec"]
            if spec["minReplicas"] != 2:
                raise RuntimeError(f"Unexpected minReplicas for {name}")
            original[name] = spec["maxReplicas"]
            kubectl("patch", "hpa", name, "--type=merge", "-p", '{"spec":{"maxReplicas":2}}')
        for _ in range(60):
            apps = json.loads(kubectl("get", "deploy", "member-service", "gateway", "-o", "json"))
            if all(a["spec"]["replicas"] == a["status"].get("replicas") ==
                   a["status"].get("readyReplicas") == 2 for a in apps["items"]):
                break
            time.sleep(2)
        else:
            raise RuntimeError("Timed out waiting for two ready replicas")
        yield
    finally:
        for name, maximum in original.items():
            patch = json.dumps({"spec": {"maxReplicas": maximum}})
            kubectl("patch", "hpa", name, "--type=merge", "-p", patch)


def measure(tag, rate, seconds, faults=0):
    for attempt in range(1, 5):
        name = f"{tag}-{attempt}"
        folder = ROOT / "build/experiments" / name
        if folder.exists():
            raise SystemExit(f"Archive {folder} before repeating the series.")
        result = sp.run([sys.executable, str(ROOT / "tests/experiments/run.py"), name, str(rate),
                         "--seconds", str(seconds), "--faults", str(faults)])
        if result.returncode == 0:
            return
        # Retry only unsuccessful preparation, never replace a measured result.
        if not (folder / "k6.log").is_file():
            break
        log = (folder / "k6.log").read_bytes()
        if b"club_start=" in log or b"script exception" not in log:
            break
    raise SystemExit(f"Interrupted at {name}. Inspect {folder} before retrying.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("series", choices=["performance", "availability", "all"])
    args = parser.parse_args()
    if sp.check_output(["kubectl", "config", "current-context"], text=True).strip() != CONTEXT:
        parser.error("Select kind-sports first")
    with fixed_replicas():
        if args.series in ("performance", "all"):
            for rate in (10, 40, 100):
                for repeat in ("a", "b"):
                    measure(f"perf-{rate}-{repeat}", rate, 60)
        if args.series in ("availability", "all"):
            for count in (0, 1, 2):
                measure(f"avail-{count}", 10, 180, count)
