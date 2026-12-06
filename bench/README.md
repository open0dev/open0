<!-- SPDX-License-Identifier: Apache-2.0 -->
# Open0 benchmark

How much does reading a Mac's controls as text save, compared with screenshots? This folder answers that with the
same model, the same tasks and the same Mac in two modes:

- **screenshots**: the 0.5 tool set. `elements`, `read_text`, `wait_for`, `press` and `set_value` are taken away.
- **elements**: everything, with the instructions that say to start from `elements`.

Each run is a fresh `claude -p` with only Open0's tools. A script, not the model, decides whether the task passed.
The plan is in [docs/AI-NEXT.md](../docs/AI-NEXT.md).

## The tasks

Ten everyday tasks in [tasks.json](tasks.json), across native apps (TextEdit, System Settings, Finder, Notes,
Calendar, Preview, Numbers, Mail), a web page in Safari and an Electron app (Visual Studio Code). The fixtures they use
are in [fixtures/](fixtures); `make-pdf.py` writes `report.pdf`.

## Setting up

Run it as **a separate macOS user** made for the benchmark, so nothing personal is ever on screen:

1. Make a standard user, sign in, and install Open0 and Visual Studio Code. Sign in to Claude Code (`claude`).
2. In Open0 › Settings › AI, turn on AI access and control, and choose Always Allow for Claude the first time.
3. Give Open0 Screen Recording and Accessibility in System Settings.
4. For the Mail task, add an account with no server and a message with the subject "Bench question". Without it the
   task fails in both modes.
5. Close every app, so each task starts from the same place.

## Running

```bash
python3 bench/run.py --runs 5
```

Options: `--model`, `--modes elements`, `--tasks textedit-replace finder-move`, `--relay <path to open0-host>`.
It asks before it starts, because it uses the mouse and keyboard.

Results go to `bench/results/<date>/`: `runs.jsonl` (one line per run: task, mode, pass, tokens, seconds, tool
calls, screenshots) and `summary.md` (medians). The model's replies aren't kept. Input tokens count cached ones too.

## Fairness

- Runs interleave modes, so a slow moment hurts both.
- Both modes get the same system prompt. The screenshot mode also gets one sentence saying the new tools aren't
  available. Open0's own instructions mention `elements` in both modes.
- What we publish is the measured median, whatever it is, with the raw `runs.jsonl` and this script.
