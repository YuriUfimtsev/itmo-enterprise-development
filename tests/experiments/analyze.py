"""Recompute the CSV reports from k6 points, PodMetrics and fault logs."""
import argparse
from collections import Counter, defaultdict
import csv
from datetime import datetime, timezone
import gzip
import json
from pathlib import Path
from statistics import mean

FLOWS = ("visit", "lookup", "signup")
COMPONENTS = ("gateway", "auth-service", "member-service", "rateplan-service",
              "sports-pg", "kafka-dual-role", "ingress-nginx-controller")


def write_csv(path, rows):
    if rows:
        with path.open("w", newline="", encoding="utf-8") as file:
            writer = csv.DictWriter(file, fieldnames=list(rows[0]), lineterminator="\n")
            writer.writeheader()
            writer.writerows(rows)


def millis(iso):
    return int(datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp() * 1000)


def quantity(s, factors):
    for suffix, scale in factors.items():
        if s.endswith(suffix):
            return float(s[:-len(suffix)]) * scale
    return float(s)


def resources(folder, begin, end):
    # A cached PodMetrics sample can be returned by several consecutive polls.
    pods = defaultdict(dict)
    for line in (folder / "metrics.jsonl").read_text().splitlines():
        stamp, window, pod, usage = json.loads(line)
        if not begin <= millis(stamp) < end:
            continue
        cpu = sum(quantity(c["cpu"], {"n": 1e-9, "u": 1e-6, "m": .001}) for c in usage)
        ram = sum(quantity(c["memory"], {"Ki": 1024, "Mi": 1024**2, "Gi": 1024**3}) for c in usage)
        pods[pod][stamp] = (cpu * 1000, ram / 1024**2)
    result = []
    for component in COMPONENTS:
        samples = [v for k, v in pods.items() if k.startswith(component + "-")]
        expected = 3 if component in ("sports-pg", "kafka-dual-role") else 2
        if len(samples) != expected:
            raise ValueError(f"{folder.name}: {component} has {len(samples)} pods, expected {expected}")
        cpu, ram = (sum(mean(x[i] for x in v.values()) for v in samples) for i in [0, 1])
        result.append(dict(run=folder.name, component=component, pods=len(samples),
                           samples=sum(map(len, samples)), cpu_m=round(cpu, 2), ram_mib=round(ram, 2)))
    return result


def percentile(sorted_values, p):
    index = (len(sorted_values) - 1) * p
    lo = int(index)
    delta = sorted_values[min(lo + 1, len(sorted_values) - 1)] - sorted_values[lo]
    return round(sorted_values[lo] + (index - lo) * delta, 3)


def analyze(folder):
    config = json.loads((folder / "run.json").read_text())
    seconds = config["seconds"]
    begin = config["start_ms"] + config["warmup"] * 1000
    end = begin + seconds * 1000
    events = []
    if config["faults"]:
        log = (folder / "faults.log").read_text(encoding="utf-8")
        events = [millis(line.split()[0]) for line in log.splitlines() if "отказ: " in line]
        if (len(events) != config["faults"] or not all(begin <= t < end for t in events)
                or "сценарий завершён" not in log):
            raise ValueError(f"Check fault timing and recovery in {folder}")
    durations, codes, checks, endpoints = [], Counter(), Counter(), Counter()
    timeline = [Counter() for _ in range(seconds)]
    with gzip.open(folder / "points.csv.gz", "rt", encoding="utf-8") as points:
        for row in csv.DictReader(points):
            metric = row["metric_name"]
            if metric in ("data_errors", "control_failed", "unknown_results", "dropped_iterations"):
                checks[metric] += int(float(row["metric_value"]))
            if metric == "dropped_iterations" and begin <= int(row["timestamp"]) < end:
                checks["dropped_window"] += int(float(row["metric_value"]))
            if metric not in ("http_req_duration", "scenario_success") or row["scenario"] != "club":
                continue
            t = int(row["timestamp"])
            if not begin <= t < end:
                continue
            if metric == "http_req_duration":
                durations.append(float(row["metric_value"]))
                codes[row["status"]] += 1
                endpoints[row["name"], row["status"]] += 1
            else:
                flow = row["extra_tags"].removeprefix("flow=")
                if flow not in FLOWS:
                    raise ValueError(f"Unknown flow {flow}")
                second = timeline[(t - begin) // 1000]
                second[flow] += 1
                second[flow + "_ok"] += int(float(row["metric_value"]))
    durations.sort()
    totals = sum(timeline, Counter())
    count = sum(totals[f] for f in FLOWS)
    ok = sum(totals[f + "_ok"] for f in FLOWS)
    result = dict(run=folder.name, rate=config["rate"], seconds=seconds,
                  start_utc=datetime.fromtimestamp(begin / 1000, timezone.utc).isoformat(),
                  faults=len(events), faults_per_hour=round(len(events) * 3600 / seconds, 2),
                  scenarios=count, success=ok, availability=round(ok / count, 6),
                  requests=len(durations), rps=round(len(durations) / seconds, 3),
                  failed_http=len(durations) - codes["200"],
                  http_availability=round(codes["200"] / len(durations), 6),
                  mean_ms=round(mean(durations), 3),
                  p50_ms=percentile(durations, .50), p95_ms=percentile(durations, .95),
                  p99_ms=percentile(durations, .99), k6_exit=config["k6_exit"])
    for key in ["data_errors", "control_failed", "unknown_results", "dropped_iterations", "dropped_window"]:
        result[key] = checks[key]
    keys = [key for flow in FLOWS for key in (flow, flow + "_ok")]
    result.update({k: totals[k] for k in keys})
    result["statuses"] = " ".join(f"{k}={v}" for k, v in sorted(codes.items()))
    rows = [dict(run=folder.name, second=i, **{k: c[k] for k in keys}) for i, c in enumerate(timeline)]
    by_endpoint = [dict(run=folder.name, endpoint=name, status=status, requests=n)
                   for (name, status), n in sorted(endpoints.items())]
    return result, rows, begin, end, by_endpoint


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("source", type=Path, help="Directory containing run folders")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    performance, availability, components, timeline = [], [], [], []
    endpoints = []
    for file in sorted(args.source.glob("*/run.json")):
        folder = file.parent
        if not folder.name.startswith(("perf-", "avail-")):
            continue
        record, rows, begin, end, by_endpoint = analyze(folder)
        endpoints.extend(by_endpoint)
        if folder.name.startswith("perf-"):
            usage = resources(folder, begin, end)
            for key in ["cpu_m", "ram_mib"]:
                record[key] = round(sum(item[key] for item in usage), 2)
            components.extend(usage)
            performance.append(record)
        else:
            availability.append(record)
            timeline.extend(rows)
        print(record)
    if not performance and not availability:
        parser.error("No completed perf-* or avail-* experiments in the specified folder")
    performance.sort(key=lambda r: r["rate"])
    availability.sort(key=lambda r: r["faults"])
    write_csv(args.output / "performance.csv", performance)
    write_csv(args.output / "resources.csv", components)
    write_csv(args.output / "availability.csv", availability)
    write_csv(args.output / "timeline.csv", timeline)
    write_csv(args.output / "endpoints.csv", endpoints)


if __name__ == "__main__":
    main()
