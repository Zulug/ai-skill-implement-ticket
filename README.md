# implement-ticket

Takes a ticket to an uncommitted change that is ready for human review. It plans the work, settles decisions with the user, and has the feature-review skill implement and review the change until no finding needs fixing.

## Requirements

- **Speed, cost, and quality.** Optimize for all three.
- **Provider agnostic.** Work with Claude Code and Codex at minimum. Never name or assume a provider or model in the flow.
- **Event-based.** Sessions never poll subsessions or scripts. They end their turn and are resumed by an event. Polling grows the session's context and cache.
- **Release and debug modes.** Release solves the task and drops traces. Debug runs exactly the same instructions as release and adds traces. Release is the default. The user chooses debug.
- **Installed skills only.** Every run uses the installed copies of implement-ticket and feature-review, found by skill name. A test runner sets up the environment so the copies under test are installed where the agent runs.
- **Encapsulation.** implement-ticket uses feature-review only through the feature-review skill. It never runs feature-review's scripts or reads its run files. The flow below leaves out feature-review's internals. Its README describes them.

## Marks

- **[ID]** Implementation detail. Needed for the flow to work, but not part of what the flow does. Agents can change it.
- **[D]** Debug only. Release skips it. Removing it never changes the outcome.

## Flow

### [1] Coordinator - main session

* input: ticket (Jira key or link, or plain text)
* output: uncommitted change ready for human review, plus a handover
* initial flow:
   * read the ticket (Jira through the Atlassian tools), find the workspace root
   * explore the code and write a short plan
   * collect decisions from the user, recommended option first; settle small gaps as assumptions
   * wait for the user to approve the plan
   * write the **brief**: ticket, approved plan, user decisions, dismissed findings (none yet)
   * [ID] reserve run 1 with [3] `Update-TicketRound.ps1 -Start`
   * start the [2] worker with the brief and run ID, only with [4] `Send-SessionMessage.ps1`; never as a subagent or in another way
   * if [4] fails, the run failed: record it with [3] and report the error
   * [ID] save the worker session ID with [3]
   * end the turn; the worker's result wakes the session:
      * host with a monitor tool: [5] `Wait-TicketResult.ps1` in the monitor prints a line when the result file is complete
      * otherwise: the worker resumes the session with [4]
   * never inspect or test the workspace while a run is active
* on the worker's result:
   * [ID] record it with [3] `Update-TicketRound.ps1 -Complete`; ignore a stale result
   * failed → stop and report the cause
   * implementer blocked → ask the user, add the answers to the brief or corrections, run the next round
   * [D] show every finding in detail; release shows one progress line
   * `Fix` = findings with priority P0–P2 that the user has not dismissed
* if `Fix` is not empty:
   * review the findings with your own judgment; ask the user when one looks wrong or needs a decision
   * after round 3, ask the user: one more round, or hand over with the findings listed as open
   * write the corrections
   * [ID] reserve the next run with [3] `Update-TicketRound.ps1 -Advance <event ID>`
   * resume the same [2] worker with the corrections and the open findings
* if `Fix` is empty, hand over:
   * changes, decisions and assumptions, open findings with each reviewer's vote, checks for the user to run
   * [D] round history, fixed findings, timelines, and token usage

### [2] Worker - command-line session

A separate provider CLI session that [1] starts and resumes with [4], with the same provider as [1]. Loads only the feature-review skill. The round message tells it how to return the result.

* input: workspace, run ID, and the brief (round 1) or corrections and open findings (later rounds)
* output: feature-review's result in `result-<run ID>.json`, delivered to [1]
* flow:
   * run the feature-review skill with the run ID: implement the brief, or continue with the corrections
   * wait for feature-review's terminal event as a session without a notification tool: its process ends with its turn, and Feature Review resumes it with its own session ID
   * send no messages before the result
   * on a blocked command, an unwritable folder, or a failed step: return `failed` with the cause; never work around it or move evidence or ledger files
   * write the result file; without a monitor tool in [1], also resume [1] with [4]
   * end the turn; the next round's message resumes it

### [3] [ID] Update-TicketRound.ps1 - pwsh script (round ledger)

* [ID] keeps `round-state.json` under a lock: one active run at a time
* [ID] `-Start` reserves the first run ID; `-Advance <run ID>` reserves the next one after a result
* [ID] the next run continues from the last run that did not fail; after a failure only with `-AfterFailure`
* [ID] saves the worker session ID
* [ID] `-Complete` records the active run's result and marks others stale

### [4] [ID] Send-SessionMessage.ps1 - pwsh script

* [ID] starts or resumes a provider CLI session with a message in its own process
* [ID] returns the session ID at once; never waits for the session's turn
* [ID] uses the calling session's provider unless told otherwise; `-Identify` prints the calling session's provider and ID
* [ID] `-WorkerLedger` passes the worker's permissions as command-line flags for that process only

### [5] [ID] Wait-TicketResult.ps1 - pwsh script

* [ID] waits until `result-<run ID>.json` exists and parses, then prints one JSON line with the file and its status
* [ID] runs in the coordinator's monitor tool, so the session sleeps until the result

## Records

All records live in `$HOME/.implement-ticket/<ticket>/`. If it is not writable, the coordinator stops and tells the user.

| Record | Mark | Why |
|---|---|---|
| `round-state.json` | [ID] | Run ID, continuation run, worker session, result status. Reattach after a disconnect without a second launch. |
| `round-<run ID>.txt` | [ID] | The round message passed to [4]. |
| `result-<run ID>.json` | [ID] | The worker's result. [5] waits for it, or [4] passes it to [1]. |
| `worker.jsonl` | [D] | The worker session's output. |
| Ticket ledger: brief, decisions, dismissed and open findings, corrections | Flow | User-driven state that survives context compaction. |
| Ticket ledger: per-round findings, timings, token counts | [D] | Recoverable from feature-review's run records. Writing them costs output tokens. |

## Worker permissions

The user's own settings stay unchanged. [4] with `-WorkerLedger` grants the worker process, and only it:

* Claude: running `pwsh -NoProfile -File` commands through Bash, the feature-review skill, and reading and writing the ledger folder. The PowerShell tool is off, because it refuses any nested `pwsh` process. Everything else is denied, because the worker cannot ask for approval. The worker gets its session ID with [4] `-Identify`, since reading environment variables needs approval.
* Codex: write access to the ledger folder and `$HOME/.feature-review` inside the sandbox the user's configuration selects.

## Status

The code matches this README. [HANDOVER.md](HANDOVER.md) has the test runs and the next steps.

Verified with real Claude Code sessions:

- [4] starts a Claude worker with its permissions, and the worker gets its session ID with `-Identify`.
- A worker that hits a block writes a `failed` result, and [5] in Monitor wakes the coordinator.
- Feature Review resumes a Claude worker's command-line session with the terminal event.

Known failure:

- Feature Review resumes the worker as a plain `claude --print --resume`, without the permissions [4] passed. The resumed worker cannot read the report or write its result, and the coordinator waits until its monitor expires.

Not yet verified with real sessions:

- Whether every command a Claude worker needs fits the `pwsh -NoProfile -File` rule.
- A Codex worker under a sandbox. feature-review's launcher starts provider CLIs that write their own state, which a sandbox blocks. Running the worker with full access, or allowing the scripts with a Codex rule, is the user's decision.
- On hosts without a monitor tool, the worker resuming the coordinator through `codex exec resume` while the Desktop app has the coordinator session open.
- A worker that cannot write its result file ends its turn without waking the coordinator. Nothing reports that stall yet.
