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
   * list each check with its command and who runs it. The implementer runs checks within its sandbox and any host checks the user grants full access for. Put the remaining host checks in the handover.
   * collect decisions from the user, recommended option first. Settle small gaps as assumptions.
   * in one message, ask the user to approve the plan, to allow sending the brief, source, diffs, and test output to the named providers in feature-review's `models.yaml`, and to grant the implementer full access for any listed host checks
   * wait for the answers
   * write the **brief** with the ticket, approved plan, checks and who runs them, and user decisions. Reuse it unchanged across rounds. If the sandbox or a permission rule blocks a command the plan needs, the implementer stops and returns blocked with a question that names the command and the missing permission.
   * from the brief onward, the coordinator only routes the work. It uses the round scripts and reads round evidence as needed. It never reads code, builds, or runs checks.
   * [ID] reserve run 1 with [2] `Update-TicketRound.ps1 -Start`
   * [ID] start `Invoke-TicketRound.ps1 -Launch` once with the brief and run ID. It runs the Feature Review launcher, records the terminal event, and returns one compact JSON result with the run ID and evidence paths.
   * wait for that result. On Codex Desktop, make one 55-second wait on the existing process handle per window. After a timeout, wait on the same handle. Recover by ledger and run ID if the handle is lost. Read detailed logs for failures or when intervention is needed.
* on the Feature Review result:
   * failed → stop and report the cause
   * implementer blocked → ask the user, save the answers, and run the next round with the answers in corrections. For a missing permission, retry after the user grants it in the host or provider settings and confirms.
   * use `Get-RoundFindings.ps1` to route Feature Review's outcomes into `Fix`, `FixIfEvidenceFound`, and `NotFixed`. Resolved issues leave the open lists. `Discarded` contains resolved issues whose implementer evidence result was `not_found`.
   * if triage is missing or unusable, keep the last usable triage as the handover reference. Use the unmerged findings and carry forward open fixes and conditional fixes from the ledger as pending verification.
   * show issues with every vote, each assessment's reviewer and verdict, and any suspected false-positive flags in progress. The flags leave the outcomes in effect.
   * record user dismissals by issue key in the ticket ledger. Leave them out of corrections and report them under `NotFixed` with reason `dismissed_by_user`.
* if either fix list or the pending verification list has issues after user dismissals:
   * after round 3, ask whether to run another round or hand over with the remaining issues open
   * write the corrections, including issues pending verification. Identify issues by key and source IDs. For conditional fixes, include the votes, each evidence check, and both proposed resolutions.
   * [ID] reserve the next run with [2] `Update-TicketRound.ps1 -Advance <event ID>`
   * launch and wait for the next round with the same brief, the new run ID, and the corrections. Feature Review carries the earlier open issues and checks the fixes.
* when both fix lists and the pending verification list are empty or the user chooses handover:
   * use the implementer's summaries, assumptions, and questions, the triage output, and user decisions
   * list open issues from the last usable triage with every vote, each assessment's reviewer and verdict, and the disposition reason. Include suspected false-positive flags.
   * list discarded issues with the implementer's evidence and triage's note. Use the latest triage-confirmed disposition by key. Keep discards superseded by a reopening in the ledger for debug history.
   * if the final round returned unmerged findings, label the earlier open issues and discards as the last triage-confirmed state, unverified against the final round. Show the unmerged findings and any pending actionable issues from intervening unmerged rounds separately as unreconciled. Earlier `NotFixed` entries appear in the handover and do not trigger another round.
   * list the checks for the user to run, including host checks the implementer lacked access to run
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
* [D] prints Markdown tables of runs (numbered in start order), steps (`<run> · <step>`, with effort and requests), the coordinating session, and totals. Implementation comes first, followed by reviews, cross-checks, and triage. Reviews and cross-checks each sort by reviewer letter. The tables show recorded or estimated costs from feature-review's `prices.json`. `-Json` also gives each step's cost basis.
* [D] reads files only, so it costs no model tokens

## Records

| Record | Mark | Why |
|---|---|---|
| `round-state.json` | [ID] | Run IDs and terminal event. Reattach after a disconnect without a second launch. Its `History` lists finished runs for the debug report [D]. |
| Ticket ledger: brief, decisions, data and access answers, dismissed issue keys and findings, launch arguments, transcripts, implementer reports, triage availability, classified findings, discarded issues, issues pending verification, corrections | Flow | Round results and user decisions that survive context compaction. |
| Ticket ledger: per-round timings and token counts | [D] | Recoverable from feature-review's run records. Writing them costs output tokens. |

## Verification

Run `pwsh -NoProfile -File scripts/Test-TicketRound.ps1` for local tests. The tests cover vote routing and step order for a reviewer set larger than the default, triaged and unmerged findings, conditional fixes, triage cost, terminal result delivery, startup and review failures, and reattaching to a process after timed and interrupted waits. See the [Desktop monitoring verification report](docs/desktop-monitoring-verification.md) for the two-arm Avalonia benchmark, the historical Jellyfin baseline, and the local Desktop wait check.

## Status

The code does not match this README yet:

- `Get-FeatureReviewDirectory.ps1` also accepts a Feature Review checkout beside implement-ticket.
- `Invoke-TicketRound.ps1` and `Get-RoundFindings.ps1` run feature-review's launcher, watcher, status, and report scripts directly.
- `Get-TicketDebugReport.ps1` runs feature-review's report script and reads its `prices.json`, each run's `terminal.json` and transcript, step output, and Codex session rollouts directly.
- There is no release or debug mode.
