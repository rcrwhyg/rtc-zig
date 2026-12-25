#!/usr/bin/env python3
"""Check the project's RFC baseline against the RFC Editor metadata.

The default mode is read-only and uses the network. `--offline` performs only
local schema and documentation coverage checks, so normal repository builds
never depend on external services.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import pathlib
import re
import sys
import time
import urllib.error
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "doc" / "rfc" / "status.json"
DOCS = ROOT / "doc" / "rfc"
USER_AGENT = "rtc-zig-rfc-status/1.0"


def load_manifest() -> dict:
    data = json.loads(MANIFEST.read_text(encoding="utf-8"))
    if data.get("schema") != 1:
        raise ValueError("unsupported schema")
    migrations = data.get("migrations", [])
    current = data.get("current", [])
    if not migrations or not current:
        raise ValueError("manifest needs migrations and current RFCs")
    seen: set[int] = set()
    for row in migrations:
        baseline = row.get("baseline")
        target = row.get("current")
        if not isinstance(baseline, int) or not isinstance(target, int):
            raise ValueError("migration numbers must be integers")
        if baseline <= 0 or target <= 0 or baseline == target:
            raise ValueError("migration baseline/current must be distinct positive RFCs")
        if baseline in seen or target in seen:
            raise ValueError("duplicate RFC in manifest")
        seen.add(baseline)
        seen.add(target)
    if len(current) != len(set(current)) or any(not isinstance(n, int) or n <= 0 for n in current):
        raise ValueError("current list must contain unique positive RFC numbers")
    return data


def check_local_docs(data: dict) -> None:
    docs = "\n".join(path.read_text(encoding="utf-8") for path in DOCS.glob("*.md"))
    numbers = set(data["current"])
    for row in data["migrations"]:
        numbers.add(row["baseline"])
        numbers.add(row["current"])
    missing = sorted(n for n in numbers if f"rfc{n}" not in docs.lower())
    if missing:
        raise ValueError("RFC numbers missing from doc/rfc markdown: " + ", ".join(map(str, missing)))


def fetch_metadata(number: int) -> dict:
    url = f"https://www.rfc-editor.org/rfc/rfc{number}.json"
    last_error: Exception | None = None
    for attempt in range(3):
        request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                return json.load(response)
        except (OSError, urllib.error.URLError) as exc:
            last_error = exc
            if attempt < 2:
                time.sleep(1 + attempt)
    raise RuntimeError(f"RFC {number}: {last_error}")


def rfc_numbers(value: object) -> set[int]:
    if isinstance(value, str):
        items = [value]
    elif isinstance(value, list):
        items = value
    else:
        return set()
    result: set[int] = set()
    for item in items:
        if isinstance(item, str):
            result.update(int(x) for x in re.findall(r"\d+", item))
    return result


def successor_graph(metadata: dict[int, dict]) -> dict[int, set[int]]:
    return {number: rfc_numbers(row.get("obsoleted_by", [])) for number, row in metadata.items()}


def reaches(
    graph: dict[int, set[int]],
    start: int,
    target: int,
    cache: dict[int, set[int]],
) -> bool:
    if start == target:
        return True
    if start in cache:
        return target in cache[start]
    pending = [start]
    seen: set[int] = set()
    while pending:
        number = pending.pop()
        if number in seen:
            continue
        seen.add(number)
        for successor in graph.get(number, set()):
            if successor == target:
                cache[start] = seen
                return True
            pending.append(successor)
    cache[start] = seen
    return False


def check_online(data: dict) -> None:
    numbers = set(data["current"])
    for row in data["migrations"]:
        numbers.add(row["baseline"])
        numbers.add(row["current"])
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        metadata = dict(zip(sorted(numbers), pool.map(fetch_metadata, sorted(numbers))))

    # Follow every obsoletion edge, including intermediate RFCs such as
    # RFC 8422 between RFC 4492 and RFC 9846.
    frontier = {row["baseline"] for row in data["migrations"]}
    visited: set[int] = set()
    while frontier:
        next_frontier: set[int] = set()
        for number in frontier:
            if number in visited:
                continue
            visited.add(number)
            if number not in metadata:
                metadata[number] = fetch_metadata(number)
            next_frontier.update(rfc_numbers(metadata[number].get("obsoleted_by", [])))
        frontier = next_frontier - visited

    graph = successor_graph(metadata)
    reachability_cache: dict[int, set[int]] = {}
    failures: list[str] = []

    for row in data["migrations"]:
        baseline = row["baseline"]
        target = row["current"]
        if not reaches(graph, baseline, target, reachability_cache):
            failures.append(f"RFC {baseline} no longer reaches RFC {target} through obsoleted_by")
        if graph.get(target):
            failures.append(f"migration target RFC {target} was obsoleted by {sorted(graph[target])}")

    for number in data["current"]:
        successors = graph.get(number, set())
        if successors:
            failures.append(f"current RFC {number} was obsoleted by {sorted(successors)}")

    if failures:
        raise ValueError("\n".join(failures))
    print(
        f"RFC status OK: {len(data['migrations'])} migrations and "
        f"{len(data['current'])} current standards match RFC Editor metadata"
    )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--offline", action="store_true", help="skip RFC Editor network checks")
    args = parser.parse_args()
    try:
        data = load_manifest()
        check_local_docs(data)
        if args.offline:
            print("RFC status offline checks OK")
        else:
            check_online(data)
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError, urllib.error.URLError) as exc:
        print(f"RFC status check failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
