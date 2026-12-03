# implement-ticket

Takes a ticket to an uncommitted change that is ready for human review. It plans the work, settles decisions with the user, and has the feature-review skill implement and review the change until no finding needs fixing.

## Requirements

- **Speed, cost, and quality.** Optimize for all three.
- **Provider agnostic.** Work with Claude Code and Codex at minimum. Never name or assume a provider or model in the flow.
- **Terminal result.** Resume on the terminal result when the host supports notifications. On Codex Desktop, wait on the owning process handle in one bounded call per window. Polling for progress grows the session's context and cache.
- **Release and debug modes.** Release solves the task and drops traces. Debug runs exactly the same instructions as release and adds traces. Release is the default. The user chooses debug.
- **Installed skills only.** Every run uses the installed copies of implement-ticket and feature-review, found by skill name. A test runner sets up the environment so the copies under test are installed where the agent runs.
- **Encapsulation.** implement-ticket uses feature-review only through the feature-review skill. It never runs feature-review's scripts or reads its run files. The flow below leaves out feature-review's internals. Its README describes them.

## Marks

- **[ID]** Implementation detail. Needed for the flow to work, but not part of what the flow does. Agents can change it.
- **[D]** Debug only. Release skips it. Removing it never changes the outcome.

## Flow

### [1] Main session

* input: ticket (Jira key or link, or plain text)
* output: uncommitted change ready for human review, plus a handover
* initial flow:
   * read the ticket (Jira through the Atlassian tools), find the workspace root
   * explore the code and write a short plan
   * list each check with its command and who runs it: the implementer runs every check its sandbox allows; the main session runs checks that need host access, such as simulators, devices, local sockets, network access, or writes outside the workspace
   * collect decisions from the user, recommended option first; settle small gaps as assumptions
   * in one message, ask the user to approve the plan, to allow sending the brief, source, diffs, and test output to the providers in feature-review's `models.yaml` (named), and, for each implementer check that needs host access, to grant the implementer full access or move the check to the main session
   * wait for the answers
   * preflight the main-session checks: run the cheapest form of each once and request any escalation now
   * write the **brief**: ticket, approved plan, checks and who runs them, user decisions, dismissed findings (none yet), open findings already triaged (none yet), fixes made in the last round (none yet), and the fail-fast rule. If the sandbox or a permission rule blocks a command the plan needs, the implementer stops and returns blocked with a question that names the command and the missing permission. It does not work around the denial.
   * [ID] reserve run 1 with [2] `Update-TicketRound.ps1 -Start`
   * [ID] start `Invoke-TicketRound.ps1 -Launch` once with the brief and run ID. It runs the Feature Review launcher, records the terminal event, and returns one compact JSON result with the run ID and evidence paths.
   * while the round runs, only wait. The main session does not build, test, or inspect the change.
   * wait for that result. On Codex Desktop, make one 55-second wait on the existing process handle per window. After a timeout, wait on the same handle. Recover by ledger and run ID if the handle is lost. Read detailed logs for failures or when intervention is needed.
* on the Feature Review result:
   * failed → stop and report the cause
   * implementer blocked → ask the user, add the answers to the brief or corrections, run the next round. For a missing permission, the user grants it in the host or provider settings and confirms before the retry. The main session never changes those settings.
   * [D] show every finding in detail; release shows one progress line
   * `Fix` = findings with priority P0–P2 that the user has not dismissed
* if `Fix` is not empty:
   * review the findings with your own judgment; ask the user when one looks wrong or needs a decision
   * after round 3, ask the user: one more round, or hand over with the findings listed as open
   * write the corrections
   * update the brief's lists: open findings already triaged (`low_priority`, `peer_disputed`, `peer_needs_evidence`, merged across rounds), and the fixes sent in this round's corrections. Reviewers skip the first list unless a finding got worse or has new evidence, and check each fix in the second.
   * [ID] reserve the next run with [2] `Update-TicketRound.ps1 -Advance <event ID>`
   * launch and wait for the next round with the new run ID, corrections, and open findings
* if `Fix` is empty, run the main-session checks once against the final change. A failure caused by the change becomes a `Fix` finding and starts another round.
* then hand over:
   * changes, decisions and assumptions, open findings with each reviewer's vote, checks for the user to run
   * [D] round history, fixed findings, timelines, and token usage. [3] `Get-TicketDebugReport.ps1` prints the timing, token, and cost tables.

### [2] [ID] Update-TicketRound.ps1 - pwsh script (round ledger)

* [ID] keeps `round-state.json` under a lock: one active run at a time
* [ID] `-Start` reserves the first run ID; `-Advance <event ID>` reserves the next one
* [ID] accepts the active run's terminal event and ignores stale ones
* [D] keeps each finished run in `History` for the debug report

### [3] [D] Get-TicketDebugReport.ps1 - pwsh script (debug report)

* [D] input: the round ledger, optional earlier run IDs, and the coordinating session's transcript (Codex rollout or Claude Code session)
* [D] reads each run's Feature Review report, and the coordinating session's effort, requests, turns, tokens, and subsessions
* [D] reads each step's effort from the run transcript, and counts its model requests from the step's Claude output or the Codex session rollout under `~/.codex/sessions`
* [D] prints Markdown tables of runs (numbered in start order), steps (`<run> · <step>`, with effort and requests), the coordinating session, and totals, with recorded or estimated costs from feature-review's `prices.json`. `-Json` also gives each step's cost basis
* [D] reads files only, so it costs no model tokens

## Records

| Record | Mark | Why |
|---|---|---|
| `round-state.json` | [ID] | Run IDs and terminal event. Reattach after a disconnect without a second launch. Its `History` lists finished runs for the debug report [D]. |
| Ticket ledger: brief, decisions, data and access answers, dismissed and open findings, fixes per round, corrections, main-session check results | Flow | User-driven state that survives context compaction. |
| Ticket ledger: per-round findings, timings, token counts | [D] | Recoverable from feature-review's run records. Writing them costs output tokens. |

## Verification

Run `pwsh -NoProfile -File scripts/Test-TicketRound.ps1` for local tests. The tests cover terminal result delivery, startup and review failures, and reattaching to a process after timed and interrupted waits. See the [Desktop monitoring verification report](docs/desktop-monitoring-verification.md) for the two-arm Avalonia benchmark, the historical Jellyfin baseline, and the local Desktop wait check.

## Status

The code does not match this README yet:

- `Get-FeatureReviewDirectory.ps1` also accepts a Feature Review checkout beside implement-ticket.
- `Invoke-TicketRound.ps1` and `Get-RoundFindings.ps1` run feature-review's launcher, watcher, status, and report scripts directly.
- `Get-TicketDebugReport.ps1` runs feature-review's report script and reads its `prices.json`, each run's `terminal.json` and transcript, step output, and Codex session rollouts directly.
- `Get-RoundFindings.ps1` computes the median priority. feature-review should report it.
- The main session merges duplicates and re-checks earlier findings against the final code. feature-review should do both.
- There is no release or debug mode.
