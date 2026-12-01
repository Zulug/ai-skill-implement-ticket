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
   * start the [2] worker with the brief and run ID
   * [ID] save the worker session ID with [3]
   * end the turn; the worker's result resumes the session
* on the worker's result:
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

### [2] Worker - subagent

Loads only the feature-review skill. The coordinator's dispatch message tells it how to return the result.

* input: workspace, run ID, and the brief (round 1) or corrections and open findings (later rounds)
* output: feature-review's result, delivered to [1]
* flow:
   * run the feature-review skill with the run ID: implement the brief, or continue with the corrections
   * return the result to [1] as an event: the subagent result where the host delivers it to the parent, otherwise by resuming the parent session
   * wait for the next round's message

### [3] [ID] Update-TicketRound.ps1 - pwsh script (round ledger)

* [ID] keeps `round-state.json` under a lock: one active run at a time
* [ID] `-Start` reserves the first run ID; `-Advance <event ID>` reserves the next one
* [ID] saves the worker session ID
* [ID] accepts the active run's terminal event and ignores stale ones

## Records

| Record | Mark | Why |
|---|---|---|
| `round-state.json` | [ID] | Run IDs, worker session, terminal event. Reattach after a disconnect without a second launch. |
| Ticket ledger: brief, decisions, dismissed and open findings, corrections | Flow | User-driven state that survives context compaction. |
| Ticket ledger: per-round findings, timings, token counts | [D] | Recoverable from feature-review's run records. Writing them costs output tokens. |

## Status

The code does not match this README yet:

- `Get-FeatureReviewDirectory.ps1` also accepts a Feature Review checkout beside implement-ticket.
- `Invoke-TicketRound.ps1` and `Get-RoundFindings.ps1` run feature-review's launcher, watcher, status, and report scripts directly.
- `Get-RoundFindings.ps1` computes the median priority. feature-review should report it.
- The coordinator merges duplicates and re-checks earlier findings against the final code. feature-review should do both.
- On Codex, the worker waits with repeated 55-second attaches, which is polling.
- There is no release or debug mode.
