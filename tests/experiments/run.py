"""Run one experiment on the local sports kind cluster. Python 3.9+, stdlib."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess as sp
import time

ROOT = Path(__file__).resolve().parents[2]
NS = "sports-club"
CONTEXT = "kind-sports"


def kubectl(*args):
    return sp.check_output(["kubectl", "--context", CONTEXT, "-n", NS, *args],
                           encoding="utf-8", timeout=15)


def sample(stream):
    for ns in [NS, "ingress-nginx"]:
        path = f"/apis/metrics.k8s.io/v1beta1/namespaces/{ns}/pods"
        data = json.loads(kubectl("get", "--raw", path))
        for pod in data["items"]:
            stream.write(json.dumps([pod["timestamp"], pod["window"], pod["metadata"]["name"],
                                     [c["usage"] for c in pod["containers"]]]) + "\n")
    stream.flush()


def inject(out, args):
    # The existing injector verifies recovery before every subsequent pause.
    bash = os.environ.get("GIT_BASH", r"C:\Program Files\Git\bin\bash.exe" if os.name == "nt" else "bash")
    cmd = [bash, "tests/faults/failures.sh", "--target", "rateplan-service",
           "--kind", "pause", "--count", str(args.faults), "--duration", "5", "--interval", "10"]
    env = dict(os.environ, NAMESPACE=NS, BASE_URL="http://localhost:8080", FAULT_CONTEXT=CONTEXT)
    with (out / "faults.log").open("wb") as log:
        return sp.Popen(cmd, stdout=log, stderr=sp.STDOUT, env=env)


def run(args):
    if sp.check_output(["kubectl", "config", "current-context"], text=True).strip() != CONTEXT:
        raise SystemExit("Expected kubectl context kind-sports")
    out = ROOT / "build" / "experiments" / args.name
    out.mkdir(parents=True, exist_ok=False)
    duration = args.seconds + args.warmup
    mode = "fault" if args.faults else "baseline"
    cmd = ["docker", "run", "--rm", "-i", "-v", f"{out}:/out",
           "-e", "BASE_URL=http://host.docker.internal:8080", "-e", "TRACE_START=1",
           "-e", "K6_CSV_TIME_FORMAT=unix_milli", "-e", f"RATE={args.rate}",
           "-e", f"DURATION={duration}s", "-e", f"VUS={args.vus}", "-e", f"MODE={mode}",
           "grafana/k6:1.0.0", "run", "-q", "--out", "csv=/out/points.csv.gz",
           "--system-tags", "scenario,status,name", "-"]
    print(f"{args.name}: {args.rate}/s, {duration}s, {mode}", flush=True)
    with (ROOT / "tests/load/load.js").open("rb") as src, \
            (out / "k6.log").open("wb") as log, (out / "metrics.jsonl").open("w") as metrics:
        sample(metrics)
        load = sp.Popen(cmd, stdin=src, stdout=log, stderr=log)
        start = None
        fault = None
        while load.poll() is None:
            if start is None:
                marker = re.search(rb"club_start=(\d+)", (out / "k6.log").read_bytes())
                if marker:
                    start = int(marker[1])
                    print("club_start", start, flush=True)
            if start and args.faults and fault is None and time.time() >= start / 1000 + args.warmup:
                fault = inject(out, args)
            try:
                sample(metrics)
            except sp.SubprocessError as exc:
                print("Missing sample:", exc)
            time.sleep(4 if start else 1)
        if fault and fault.wait() != 0:
            raise SystemExit("Check faults.log and tests/faults/state before continuing")
        if not start or load.returncode not in (0, 99):
            raise SystemExit(f"Run failed, see {out}/k6.log")
    info = dict(vars(args), start_ms=start, k6_exit=load.returncode)
    (out / "run.json").write_text(json.dumps(info, indent=2))
    print(info, flush=True)


if __name__ == "__main__":
    os.chdir(ROOT)
    parser = argparse.ArgumentParser()
    parser.add_argument("name")
    parser.add_argument("rate", type=int)
    parser.add_argument("--warmup", type=int, default=15)
    parser.add_argument("--seconds", type=int, default=60)
    parser.add_argument("--vus", type=int, default=60)
    parser.add_argument("--faults", type=int, default=0)
    args = parser.parse_args()
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", args.name):
        parser.error("Use a new run name with lowercase letters, digits and hyphens")
    if min(args.seconds, args.rate, args.vus) <= 0 or args.warmup < 0:
        parser.error("Use positive rate, duration and VUs, and non-negative warmup")
    if args.faults not in (0, 1, 2) or args.seconds < 90 * args.faults:
        parser.error("Allow at least 90 seconds per pause, up to two pauses")
    run(args)
