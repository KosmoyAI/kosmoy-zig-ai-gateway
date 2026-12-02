#!/usr/bin/env python3
"""Regenerate a Markdown table from valid schema-v2 mock runs; never rank proxies."""
import argparse
import json
from pathlib import Path


def render(paths: list[Path]) -> str:
    rust_exception = False
    lines = ["# Closed-loop benchmark results", "",
             "Whole-response latency, not fixed-rate tail latency or percentiles of gateway overhead.",
             "RPS and latency are medians of per-round values; ranges show individual rounds.", "",
             "| File / column | Rounds | RPS median (min–max) | p50 ms | p95 ms | p99 ms (min–max) |",
             "| --- | ---: | ---: | ---: | ---: | ---: |"]
    for path in paths:
        run = json.loads(path.read_text())
        if run.get("schema_version") != 2 or run.get("valid") is not True:
            raise ValueError(f"{path}: missing or invalid benchmark evidence")
        if run["settings"]["KOSMOY_BENCH_UPSTREAM"] != "mock":
            raise ValueError("only mock results are suitable for this public report")
        if run["load_generator"] != "compose service wrk":
            raise ValueError("public bundle requires the containerized load generator")
        if "litellm-rust" in run["columns"]:
            if not run.get("compatibility_exceptions", {}).get("litellm-rust"):
                raise ValueError("Rust buffered result must disclose its compatibility exception")
            rust_exception = True
        for name, column in run["columns"].items():
            summary, rounds = column["summary"], column["rounds"]
            rates = [r["requests_per_second"] for r in rounds]
            tails = [r["latency_ms"]["p99"] for r in rounds]
            latency = summary["latency_ms"]
            lines.append(f"| {path.name} / {name} | {len(rounds)} | "
                         f"{summary['requests_per_second']:.2f} ({min(rates):.2f}–{max(rates):.2f}) | "
                         f"{latency['p50']:.3f} | {latency['p95']:.3f} | "
                         f"{latency['p99']:.3f} ({min(tails):.3f}–{max(tails):.3f}) |")
    if rust_exception:
        lines += ["", "**Official LiteLLM Rust compatibility exception:** buffered responses may omit object/id metadata; content, model and token usage are checked. Streaming is unsupported at the pinned revision. These figures do not establish OpenAI protocol compatibility."]
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path, nargs="+")
    args = parser.parse_args()
    print(render(args.results), end="")
