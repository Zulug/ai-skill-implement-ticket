# implement-ticket

Takes a ticket to an uncommitted change that is ready for human review. It plans the work, settles decisions with the user, and has the feature-review skill implement and review the change until no finding needs fixing.

## Requirements

- **Speed, cost, and quality.** Optimize for all three.
- **Provider agnostic.** Work with Claude Code and Codex at minimum. Never name or assume a provider or model in the flow. The data-sharing question and the failure block are the only exceptions.
- **Terminal result.** Resume on the terminal result when the host supports notifications. On Codex Desktop, wait on the owning process handle in one bounded call per window. Polling for progress grows the session's context and cache.
- **Release and debug modes.** Release solves the task and drops traces. Debug runs exactly the same instructions as release and adds traces. Release is the default. The user chooses debug.
- **Installed skills only.** Every run uses the installed copies of implement-ticket and feature-review, found by skill name. A test runner sets up the environment so the copies under test are installed where the agent runs.
- **Encapsulation.** implement-ticket uses feature-review only through the feature-review skill. It never runs feature-review's scripts or reads its run files. The flow below leaves out feature-review's internals. Its README describes them.

## Marks

- **[ID]** Implementation detail. Needed for the flow to work, but not part of what the flow does. Agents can change it.
- **[D]** Debug only. Release skips it. Removing it never changes the outcome.

## Flow

### [1] Main session

* input: ticket (Jira key or link, or plain text), or `resume <ticket ledger>`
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
* resume in a new session (`/implement-ticket resume <ticket ledger>`), for example after the coordinator's own usage ran out:
   * read the ticket ledger: brief, decisions, answers, round-state path, Feature Review directory, handled event IDs, pending corrections, dismissals, and any pause
   * [ID] read the round state with [2] `Update-TicketRound.ps1 -Ledger`
   * this invocation is the user's "resume", so it does not wait for a second one. It carries through a recovered event: a recovered `paused` event, or `failed` with `Recoverable: resume`, shows the failure block for information and resumes. It stops and asks if the reset time has not passed yet or the workspace changed. A new session started any other way never launches a paused ticket. A later pause or failure waits for the user.
   * continue from the last handled event, in this order: handle an unhandled terminal event, check a claimed run at once and treat a pause or resumable failure already on disk like an unhandled event, otherwise reattach to it, launch an unclaimed reservation with the launch arguments saved for its run ID (or `-ResumeFrom` the paused run in `History`, or the arguments of the failed run in `History`) without another `-Advance`, resume a paused or resumable failed event, or start the next round after a pause between rounds
* pause: when the user says "pause"
   * during a round: [ID] run `Invoke-TicketRound.ps1 -Pause`, which waits for the launcher to create the run and asks Feature Review to stop before its next phase. When the request is delivered, record the pause, tell the user the round stops before its next phase and running steps finish first, without naming a phase, and keep waiting for the terminal event.
      * the round ends paused → the normal paused flow
      * the round ends with findings or an implementer blocker → the request came too late for this round; say so in one line and handle the result as usual. The pause stays as a pause between rounds only if another round is needed, and that round launches only on "resume". Otherwise the ticket goes to handover.
      * if the run already ended or never started, do not record a pause. If the launcher has not created the run yet, check the state and pause again once it runs.
   * between rounds: do not launch the next round
   * record `Paused` with the reason, time, and phase when known in the ticket ledger. Tell the user once per ticket that the prompt cache will have expired on resume, so the resume costs more.
* resume: only on the user's command: "resume", "continue" while a run is paused, or `/implement-ticket resume <ticket ledger>`. Never automatic.
   * paused run: [ID] while the paused event is still active, reserve the next run with [2] `Update-TicketRound.ps1 -Advance <paused event ID>`, save `-ResumeFrom <paused transcript>` as its launch arguments, and launch it. Feature Review keeps the brief, corrections, and finished steps. [ID] The helper checks that the transcript and each earlier segment it resumes from end with a pause before it claims the run. The launcher validates the rest.
   * paused between rounds: reserve and launch the next round as usual
* on the Feature Review result:
   * paused or failed → give one failure block and wait for the user:
      * `Stopped:` the step, provider and model, reason, and reset time
      * `Saved:` the finished steps and the ticket ledger path
      * `Next:` from `Recoverable` and `NextAction`: say "resume" after the reset time, say "retry" now, or start fresh because of the cause, after the user fixes it
   * if `Problems` says the workspace changed since a pause, ask the user before going on, for direct and recovered results. Record the answer in the ticket ledger.
   * failed with `Recoverable: resume` → explain the reset time. On "resume", relaunch as for a retry. A failed run has no paused transcript.
   * failed, then the user says "retry" or "start fresh" → [ID] reserve the next run with [2] `Update-TicketRound.ps1 -Advance <failed event ID>`, save the failed run's launch arguments under the new run ID, and relaunch with them
   * a reviewer dropped out → one progress line names each absent reviewer and its reset time. The round goes on while at least two reviewers work. Otherwise Feature Review pauses the round.
   * implementer blocked → ask the user, save the answers, and run the next round with the answers in corrections. For a missing permission, retry after the user grants it in the host or provider settings and confirms.
   * use `Get-RoundFindings.ps1` to route Feature Review's outcomes into `Fix`, `FixIfEvidenceFound`, and `NotFixed`. Resolved issues leave the open lists. `Discarded` contains resolved issues whose implementer evidence result was `not_found`.
   * if triage is missing or unusable, keep the last usable triage as the handover reference. Use the unmerged findings and carry forward open fixes and conditional fixes from the ledger as pending verification.
   * show issues with every vote, each assessment's reviewer and verdict, and any suspected false-positive flags in progress. The flags leave the outcomes in effect.
   * record user dismissals by issue key in the ticket ledger. Leave them out of corrections and report them under `NotFixed` with reason `dismissed_by_user`.
* if either fix list or the pending verification list has issues after user dismissals:
   * after round 3, ask whether to run another round or hand over with the remaining issues open
   * write the corrections, including issues pending verification. Identify issues by key and source IDs. Qualify earlier source IDs with the round ID, the first run of a paused and resumed round. For conditional fixes, include the votes, each evidence check, and both proposed resolutions.
   * [ID] reserve the next run with [2] `Update-TicketRound.ps1 -Advance <event ID>`
   * launch and wait for the next round with the same brief, the new run ID, and the corrections. Feature Review carries the earlier open issues and checks the fixes.
* when both fix lists and the pending verification list are empty or the user chooses handover:
   * use the implementer's summaries, assumptions, and questions, the triage output, and user decisions
   * list open issues from the last usable triage with the present votes, each present assessment's reviewer and verdict, and the disposition reason. Mark the reviewers that were absent. Include suspected false-positive flags.
   * list discarded issues with the implementer's evidence and triage's note. Use the latest triage-confirmed disposition by key. Keep discards superseded by a reopening in the ledger for debug history.
   * if the final round returned unmerged findings, label the earlier open issues and discards as the last triage-confirmed state, unverified against the final round. Show the unmerged findings and any pending actionable issues from intervening unmerged rounds separately as unreconciled. Earlier `NotFixed` entries appear in the handover and do not trigger another round.
   * list the checks for the user to run, including host checks the implementer lacked access to run
   * [D] round history, fixed findings, timelines, and token usage. [3] `Get-TicketDebugReport.ps1` prints the timing, token, and cost tables.

### [2] [ID] Update-TicketRound.ps1 - pwsh script (round ledger)

* [ID] keeps `round-state.json` under a lock: one active run at a time
* [ID] `-Start` reserves the first run ID; `-Advance <event ID>` reserves the next one after any terminal event, including paused and failed ones
* [ID] accepts the active run's terminal event (`findings_ready`, `implementer_blocked`, `failed`, or `paused`) and ignores stale ones
* [D] keeps each finished run in `History` for the debug report, with the reason and next phase of paused and failed runs

### [3] [D] Get-TicketDebugReport.ps1 - pwsh script (debug report)

* [D] input: the round ledger, optional earlier run IDs, and the coordinating session's transcript (Codex rollout or Claude Code session)
* [D] reads each run's Feature Review report, and the coordinating session's effort, requests, turns, tokens, and subsessions
* [D] reads each step's effort from the run transcript, and counts its model requests from the step's Claude output or the Codex session rollout under `~/.codex/sessions`
* [D] shows paused and failed runs with their reason, resumed runs with the run they resume, and the absent reviewers of each run with their step and reset time. A resumed run counts only the steps it ran.
* [D] prints Markdown tables of runs (numbered in start order), steps (`<run> · <step>`, with effort and requests), the coordinating session, and totals. Implementation comes first, followed by reviews, cross-checks, and triage. Reviews and cross-checks each sort by reviewer letter. The tables show recorded or estimated costs from feature-review's `prices.json`. `-Json` also gives each step's cost basis.
* [D] reads files only, so it costs no model tokens

## Records

| Record | Mark | Why |
|---|---|---|
| `round-state.json` | [ID] | Run IDs and terminal event. Reattach after a disconnect without a second launch. Its `History` lists finished runs for the debug report [D], with the reason and next phase of paused and failed runs. |
| Ticket ledger: brief, decisions, data and access answers, round-state path, Feature Review directory, handled event IDs, round IDs, workspace-change answers, dismissed issue keys and findings, launch arguments by run ID, transcripts, implementer reports, triage availability, classified findings, absent reviewers, discarded issues, issues pending verification, corrections, pending corrections | Flow | Round results and user decisions that survive context compaction and let a new session resume the ticket. |
| Ticket ledger: `Paused` with reason, time, and phase when known | Flow | Tells a new session that the ticket waits for the user's "resume". `/implement-ticket resume <ticket ledger>` is that command. |
| Ticket ledger: per-round timings and token counts | [D] | Recoverable from feature-review's run records. Writing them costs output tokens. |

## Verification

Run `pwsh -NoProfile -File scripts/Test-TicketRound.ps1` for local tests. The tests cover vote routing and step order for a reviewer set larger than the default, triaged and unmerged findings, conditional fixes, triage cost, terminal result delivery, startup and review failures, a failed run advanced for a retry, pause then resume with the same findings as a round without a pause, a usage-limit pause on the implementer, three reviewers with one absent, fewer than two reviewers left, a resume rebuilt from the round ledger alone, a pause sent before the run directory exists, a resume from a missing or completed transcript that leaves the reservation unclaimed, a stranded resume or retry reservation that a second `-Advance` cannot replace, a pause found on disk for a claimed run with no recorded event, a missing earlier segment of a round paused twice, a carried issue cited by the round ID of a resumed round, and reattaching to a process after timed and interrupted waits. See the [Desktop monitoring verification report](docs/desktop-monitoring-verification.md) for the two-arm Avalonia benchmark, the historical Jellyfin baseline, and the local Desktop wait check.

## Status

The code does not match this README yet:

- `Get-FeatureReviewDirectory.ps1` also accepts a Feature Review checkout beside implement-ticket.
- `Invoke-TicketRound.ps1` and `Get-RoundFindings.ps1` run feature-review's launcher, watcher, status, pause, and report scripts directly.
- `Get-TicketDebugReport.ps1` runs feature-review's report script and reads its `prices.json`, each run's `terminal.json` and transcript, step output, and Codex session rollouts directly.
- There is no release or debug mode.
