#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Runs the Open0 benchmark: the same tasks, the same model, screenshot-only vs elements-first.

Each run is a fresh `claude -p` with only Open0's tools. A script, not the model, decides whether a task passed.
Raw results go to bench/results/<date>/runs.jsonl and a summary to summary.md. See bench/README.md.
"""
import argparse
import datetime
import json
import os
import pathlib
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
NEW_TOOLS = ["elements", "read_text", "wait_for", "press", "set_value"]
MODES = {
    # The 0.5 tool set: the new tools are taken away and the model is told so.
    "screenshots": {
        "disallow": [f"mcp__open0__{t}" for t in NEW_TOOLS],
        "append": "Open0's elements, read_text, wait_for, press and set_value tools are not available in this run. "
                  "Use screenshots and coordinates.",
    },
    "elements": {"disallow": [], "append": ""},
}
SYSTEM = ("You are being benchmarked on a Mac set up for it. Do the task with Open0's tools only, without asking "
          "questions. When you are done, reply with the answer if the task asks for one, then stop.")


def sh(command, **kw):
    return subprocess.run(command, shell=True, capture_output=True, text=True, **kw)


def fresh_fixtures():
    """A new copy of the fixtures for every run, so no run sees another's leftovers."""
    folder = pathlib.Path(tempfile.mkdtemp(prefix="open0-bench-"))
    shutil.copytree(HERE / "fixtures", folder, dirs_exist_ok=True)
    shutil.rmtree(pathlib.Path.home() / "Desktop" / "bench-out", ignore_errors=True)
    return folder


def fill(text, fixtures):
    tomorrow = (datetime.date.today() + datetime.timedelta(days=1)).isoformat()
    return text.replace("{fixtures}", str(fixtures)).replace("{tomorrow}", tomorrow)


def dry_run(task, mode, model, relay, max_turns):
    """What a run would do, without starting claude or touching the Mac: the command and the check's verdict
    on untouched fixtures, which should be a fail for every task that changes something."""
    fixtures = fresh_fixtures()
    m = MODES[mode]
    args = ["claude", "-p", fill(task["prompt"], fixtures), "--model", model, "--mcp-config", "{fixtures}/mcp.json",
            "--allowedTools", "mcp__open0__*", "--max-turns", str(max_turns)]
    if m["disallow"]:
        args += ["--disallowedTools", *m["disallow"]]
    check = sh(fill(task.get("check", "true"), fixtures), cwd=HERE.parent)
    shutil.rmtree(fixtures, ignore_errors=True)
    shown = " ".join(json.dumps(a) if " " in a else a for a in args).replace(str(fixtures), "{fixtures}")
    print(f"{task['id']} ({mode}): {shown}")
    print(f"  check on untouched fixtures: {'pass' if check.returncode == 0 else 'fail'}"
          + (f", expects the reply to contain {task['expect']!r}" if task.get("expect") else ""))


def run_once(task, mode, model, relay, max_turns):
    fixtures = fresh_fixtures()
    config = {"mcpServers": {"open0": {"command": relay, "args": ["mcp"]}}}
    config_path = fixtures / "mcp.json"
    config_path.write_text(json.dumps(config))
    m = MODES[mode]
    args = ["claude", "-p", fill(task["prompt"], fixtures), "--output-format", "stream-json", "--verbose",
            "--model", model, "--mcp-config", str(config_path), "--strict-mcp-config",
            "--allowedTools", "mcp__open0__*", "--max-turns", str(max_turns),
            "--append-system-prompt", (SYSTEM + " " + m["append"]).strip()]
    if m["disallow"]:
        args += ["--disallowedTools", *m["disallow"]]

    started = time.time()
    proc = subprocess.run(args, capture_output=True, text=True, cwd=fixtures, timeout=900)
    wall = time.time() - started

    tools, result = {}, {}
    for line in proc.stdout.splitlines():
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if event.get("type") == "assistant":
            for block in event.get("message", {}).get("content", []):
                if block.get("type") == "tool_use":
                    name = block["name"].removeprefix("mcp__open0__")
                    tools[name] = tools.get(name, 0) + 1
        elif event.get("type") == "result":
            result = event

    reply = result.get("result", "") or ""
    passed = sh(fill(task.get("check", "true"), fixtures), cwd=HERE.parent).returncode == 0
    expect = task.get("expect")
    if "expect_command" in task:
        expect = sh(task["expect_command"]).stdout.strip()
    if expect:
        passed = passed and expect.lower() in reply.lower()

    usage = result.get("usage", {})
    shutil.rmtree(fixtures, ignore_errors=True)
    return {
        "task": task["id"], "mode": mode, "model": model, "passed": passed,
        "input_tokens": usage.get("input_tokens", 0) + usage.get("cache_creation_input_tokens", 0)
        + usage.get("cache_read_input_tokens", 0),
        "output_tokens": usage.get("output_tokens", 0),
        "cost_usd": result.get("total_cost_usd"),
        "wall_seconds": round(wall, 1), "turns": result.get("num_turns"),
        "tool_calls": sum(tools.values()), "screenshots": tools.get("screenshot", 0), "tools": tools,
        # Results get published: no paths or user names in them.
        "error": None if proc.returncode == 0 else proc.stderr[-500:].replace(str(pathlib.Path.home()), "~")
        .replace(str(fixtures), "{fixtures}"),
    }


def summarize(runs):
    lines = ["| Task | Mode | Passed | Median input tokens | Median output tokens | Median seconds | Median tool calls | Median screenshots |",
             "|---|---|---|---|---|---|---|---|"]
    keys = sorted({(r["task"], r["mode"]) for r in runs})
    for task, mode in keys:
        rs = [r for r in runs if r["task"] == task and r["mode"] == mode]
        med = lambda k: statistics.median(r[k] for r in rs)
        lines.append(f"| {task} | {mode} | {sum(r['passed'] for r in rs)}/{len(rs)} | {med('input_tokens'):.0f} | "
                     f"{med('output_tokens'):.0f} | {med('wall_seconds'):.1f} | {med('tool_calls'):.0f} | {med('screenshots'):.0f} |")
    lines += ["", "| Mode | Passed | Median input tokens per task | Median seconds per task |", "|---|---|---|---|"]
    for mode in MODES:
        rs = [r for r in runs if r["mode"] == mode]
        if rs:
            lines.append(f"| {mode} | {sum(r['passed'] for r in rs)}/{len(rs)} | "
                         f"{statistics.median(r['input_tokens'] for r in rs):.0f} | "
                         f"{statistics.median(r['wall_seconds'] for r in rs):.1f} |")
    return "\n".join(lines) + "\n"


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", default="claude-sonnet-5-5")
    p.add_argument("--runs", type=int, default=5)
    p.add_argument("--modes", nargs="+", default=list(MODES), choices=list(MODES))
    p.add_argument("--tasks", nargs="*", help="Task ids. Default: all.")
    p.add_argument("--relay", default="/Applications/Open0.app/Contents/MacOS/open0-host")
    p.add_argument("--max-turns", type=int, default=60)
    p.add_argument("--yes", action="store_true", help="Don't ask before starting.")
    p.add_argument("--dry-run", action="store_true",
                   help="Show each run's command and check the fixtures, without starting claude or using the Mac.")
    a = p.parse_args()

    tasks = json.loads((HERE / "tasks.json").read_text())["tasks"]
    if a.tasks:
        tasks = [t for t in tasks if t["id"] in a.tasks]
    if not tasks:
        sys.exit("No such task. The ids are in bench/tasks.json.")
    if a.dry_run:
        for task in tasks:
            for mode in a.modes:
                dry_run(task, mode, a.model, a.relay, a.max_turns)
        return
    if not os.access(a.relay, os.X_OK):
        sys.exit(f"No Open0 relay at {a.relay}. Install Open0 or pass --relay.")
    print(f"{len(tasks)} tasks × {len(a.modes)} modes × {a.runs} runs with {a.model}, as {os.environ.get('USER')}.")
    print("This uses the mouse and keyboard of this Mac. Run it as a separate macOS user set up for the benchmark.")
    if not a.yes and input("Start? [y/N] ").strip().lower() != "y":
        return

    out = HERE / "results" / datetime.datetime.now().strftime("%Y-%m-%d-%H%M")
    out.mkdir(parents=True, exist_ok=True)
    runs = []
    with open(out / "runs.jsonl", "w") as f:
        for n in range(a.runs):
            for task in tasks:
                for mode in a.modes:   # interleaved, so a slow afternoon hurts both modes alike
                    r = run_once(task, mode, a.model, a.relay, a.max_turns)
                    r["run"] = n + 1
                    runs.append(r)
                    f.write(json.dumps(r) + "\n")
                    f.flush()
                    print(f"{task['id']:18} {mode:11} {'pass' if r['passed'] else 'FAIL'} "
                          f"{r['input_tokens']:>8} in {r['wall_seconds']:>6}s {r['tool_calls']:>3} calls")
    (out / "summary.md").write_text(summarize(runs))
    print(f"\nResults in {out}")


if __name__ == "__main__":
    main()
