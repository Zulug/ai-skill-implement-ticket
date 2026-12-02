# Handover: script-started worker

## Goal

Every round runs in a worker that `scripts/Send-SessionMessage.ps1` starts as a separate provider CLI session. No host starts the worker as a subagent or in any other way, so Claude Code and Codex follow the same rules. The coordinator never polls. It ends its turn, and an event wakes it.

## Why

The run on 2026-12-01 (Codex Desktop, reviewer resumption ticket, about $22) spent about $7.84 in the coordinator and worker sessions. Three causes came from the host subagent:

- The coordinator polled the worker with `wait_agent` 106 times. 68 of the waits timed out.
- `spawn_agent` forked the coordinator's whole context into the worker.
- The worker sent 34 progress messages, and each one woke the coordinator.

In Claude Code a background subagent cannot wait on Monitor. It hands back `running` as soon as it ends its turn.

## What this branch changes

- `SKILL.md`: the worker starts and resumes only with `Send-SessionMessage.ps1 -WorkerLedger`. If the script fails, the run fails. The coordinator waits with a monitor tool on `Wait-TicketResult.ps1`, or the worker resumes it. The round message tells the worker how to wait, how to get its session ID, which commands it may run, and to fail with the cause instead of working around a block. The ledger lives in `$HOME/.implement-ticket/<ticket>/`. The coordinator does not inspect or test the workspace during a run.
- `scripts/Send-SessionMessage.ps1`: uses the calling session's provider by default. `-Identify` prints the calling session. `-WorkerLedger` passes the worker's permissions as flags for its process only. Windows arguments are quoted, so rules with spaces stay one argument. A leftover input file no longer fails the script.
- `scripts/Wait-TicketResult.ps1`: new. Waits until the result file exists and parses, then prints one JSON line.
- `scripts/Test-TicketRound.ps1`: fixtures for provider detection, `-Identify`, the worker flags and quoting, and the result wait.
- `README.md` and `AGENTS.md`: the flow, records, worker permissions, and status.

Checks: every changed script parses, `Test-TicketRound.ps1` passes, and `git diff --check` is clean.

## Test runs on 2026-12-02

Fixture ticket WAKE-1 ("add `count_words`") in a scratch git repo. This Claude Code session acted as the coordinator with a copy of this branch. The installed skills were not changed. Ledger: `$HOME/.implement-ticket/WAKE-1/`.

1. Probes with a small model. A `claude --print` worker under the user's settings was denied `pwsh` and the ledger write. With per-process flags it could do both, and `CLAUDE_CODE_SESSION_ID` held its own session ID.
2. Run `34fbb687`: failed in 29 s ($0.38). The worker used the PowerShell tool, which refuses any nested `pwsh` whatever the allow rules say. Reading environment variables needed approval. The worker wrote a `failed` result, and Monitor woke the coordinator. Fixed: the PowerShell tool is off for the worker, and the worker uses `-Identify`.
3. Run `6fedbeb2`: the worker launched Feature Review and ended its turn ($0.31). Feature Review resumed the worker at the terminal event, one minute later. The resumed process had none of the worker's flags (`ReviewRun.ps1` runs a plain `claude --print --resume`). It could not read the report or write the result. Its final message is only in `$HOME/.feature-review/runs/6fedbeb2-…notify.log`. The coordinator's monitor expired after 30 minutes. The implementer also returned `implementer_blocked`, because its Codex sandbox could not start the Windows `python` alias.

Why permissions came up only now: earlier workers ran inside the host session. Claude Code subagents inherited the session's auto mode. Codex Desktop workers asked for escalation, which the user or the app's auto-review granted. A separate CLI process starts in its default mode with no one to approve.

## How far from working

Claude Code, about two changes and one test round:

1. The worker waits in its own turn. It runs Feature Review's watcher through Bash and runs it again after each command timeout, instead of ending its turn and waiting for a resume. The same process keeps its flags and writes the result. Cost: one worker request per watcher timeout.
2. The coordinator's wait also reports a worker that exits without a result. `Send-SessionMessage.ps1` returns the worker's process ID, and `Wait-TicketResult.ps1` prints `failed` when that process ends with no result file.
3. One fixture round in a Python environment the implementer's sandbox can use.

Codex, not tested:

- A Codex worker's sandbox blocks the provider CLIs that Feature Review's launcher starts. They write their own state under the user's home folder. The options are full access for the worker process, or a Codex rule that runs `pwsh -NoProfile -File` outside the sandbox. This is the user's decision.
- Without a monitor tool, the worker resumes the coordinator with `codex exec resume`. That is unverified while the Desktop app has the thread open.

## Alternative: merge the coordinator and the worker

The coordinator runs the feature-review skill itself, starts the run, arms the host's wake, and ends its turn. Every command keeps the host session's permission mode, and only one wake is needed. Claude Code wakes through Monitor, the path Feature Review documents. The Codex wake through `-NotifySession` on a Desktop thread is unverified. The fallback is one blocking watcher command per timeout. This removes the worker, `Send-SessionMessage.ps1`, `Wait-TicketResult.ps1`, and the permission flags.

## Open decisions

- Keep the script-started worker and make the two Claude changes above, or merge the coordinator and the worker.
- For a Codex worker: full access for its process, or a Codex rule for `pwsh -NoProfile -File`.

## Leftovers

- `$HOME/.implement-ticket/WAKE-1/`: run `6fedbeb2` is still reserved with no result.
- `$HOME/.feature-review/runs/6fedbeb2-…`: evidence of the second run. The first run started no Feature Review run.
- The scratch fixture repo with the implementer's uncommitted edits is in the session's temporary folder.
