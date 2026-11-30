---
name: implement-ticket
description: Implement a ticket, task, or bug completely and leave it ready for human review. Plans the work, settles every open decision with the user, has feature-review implement and review it, loops implementer fixes and reviews until no finding the reviewers' median vote rates P0–P2 remains, asks the user how to proceed when fixes stop making progress, and hands over the changes, decisions, and unfixed findings. Use when the user asks to implement, fix, or complete a ticket, task, or bug end to end, or invokes implement-ticket.
---

# Implement ticket

Take a ticket to an uncommitted change that is ready for human review. Every implementation pass and every review runs through the feature-review skill. This skill adds only the planning, the fix rule, the round loop, and the handover. feature-review's `models.yaml` decides which provider and model implement and review, so never name or assume one; say "the implementer" and "the reviewers".

## Ground rules

- Never commit, check in, stash, shelve, push, or switch branches. Preserve unrelated uncommitted changes.
- Code changes come from the implementer, through feature-review.
- Keep one active Feature Review run. Reattach to the active run when its outcome is unknown.
- Never run commands the workspace's instruction files reserve for the user, such as commands that change accounts, spend currency, or consume entitlements. List them in the handover instead.
- Keep a JSON ticket ledger outside the workspace so it survives context compaction. Save the brief, each round's launch arguments and transcript, the full classified findings, and the corrections.

## 1. Understand the ticket

1. Read the ticket. For a Jira key or link, read the issue and its comments with the Atlassian tools. Otherwise use the user's text.
2. Resolve the workspace root as feature-review's "Run in the current project" step 1 describes.
3. Read the workspace's instruction files (`AGENTS.md` and any provider-specific files) and the task-specific guidance they point to. They constrain the plan.

## 2. Plan and settle decisions

1. Explore the code and write a short implementation plan: what changes where, and how it will be verified.
2. List every decision the ticket, the code, and the instruction files do not settle, such as behavior, scope, error handling, user-visible text, or new error codes. Ask the user about each one, with the recommended option first. Settle small gaps yourself and record them as assumptions in the plan.
3. Show the plan, decisions, and assumptions, and wait for the user's approval. Do not start round 1 before it.
4. Write the **brief**, which every round reuses unchanged except for the dismissed-findings list:

   ```text
   Ticket:
   <ticket text, or the Jira summary, description, and relevant comments>

   Approved plan:
   <plan>

   Decisions made by the user (deliberate behavior, not defects):
   <decisions and approved assumptions>

   Findings the user dismissed (do not raise again):
   <none yet>
   ```

## 3. Round loop

Read the Feature Review skill for workspace, launch, monitoring, and evidence requirements. The coordinator owns the brief, user decisions, fix rule, round cap, and handover.

Run `pwsh -NoProfile -File '<skill dir>/scripts/Get-FeatureReviewDirectory.ps1' -PreferInstalled`. This selects the installed Feature Review skill when available and supports a sibling development checkout. Read and use the selected copy throughout the ticket. Use the installed launcher for dogfooding.

### Reserve a round

Save the path of a separate `round-state.json` next to the ticket ledger. Reuse that path after reconnecting and on every round. Save the approved brief and launch arguments before dispatch. Reserve the first run after plan approval.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -Start -Workspace '<root>' -FeatureReviewDirectory '<feature-review dir>'
```

Use the returned run ID, workspace, and absolute evidence root. The ledger also keeps the Feature Review directory, subagent session ID, and terminal event. Only the call that creates a reservation returns `Action: launch`.

### Dispatch to the round worker

Use a dedicated host subagent by default when the current host exposes tools to start a subagent and collect its result. On a host without those capabilities, the coordinator runs the same PowerShell commands directly. Use the tools the host actually exposes. When the host supports another turn in the same subagent session, send later rounds to that session. If the host confirms delegation was unavailable before dispatch, the coordinator can take launch ownership through the confirmed-never-submitted path.

Give the worker the workspace, approved brief, absolute skill and ledger paths, selected Feature Review directory, run ID, evidence root, and saved launch arguments. Give it one of these instructions:

- **First dispatch.** Use the reservation returned with `Action: launch`. Submit the launch command once in a separate host task or shell. Keep its handle when the host returns one. If the host only supports a foreground wait, collect that shell's result and then attach for the terminal outcome.
- **Attach only.** Wait for or recover the existing outcome. Use this after a timeout, lost response, or disconnect.
- **Confirmed never submitted.** If the host confirms the original launch task was never submitted and there is no `LaunchClaimedAt` or launch evidence, use the saved reservation and launch arguments. Give launch ownership to one worker. An `awaiting_launch` status alone is insufficient.

Save the host subagent session ID as soon as the host returns it. Reusing the session needs no new write. If the host gives a replacement session for the active run, pass the old ID with `-PreviousSessionId`. Save any host task or shell handle in the ticket ledger with its run.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -SessionRunId '<run ID>' -SubagentSessionId '<host subagent ID>'
```

The worker's job is to launch when authorized, wait, and return the compact result below. It leaves code changes to Feature Review. It leaves user questions, triage decisions, and further reservations to the coordinator.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Invoke-TicketRound.ps1' \
  -Ledger '<round-state.json>' -RunId '<run ID>' -Launch -Feature '<approved brief>'
```

For a fix round, add `-ContinueFrom '<latest implementer transcript>' -Corrections '<corrections>'`. Use the transcript of the latest implementation or continuation. A review-only run has no implementer. Pass multiline arguments through the host's argument API or quote them as literal values for its shell.

The helper claims launch under the ledger lock before calling the existing Feature Review launcher. The claim survives a crash or disconnect. A claimed reservation stays attach-only, including when the launcher failed before creating its run directory. Feature Review also rejects a duplicate run ID in the same evidence root.

### Wait and return the compact result

The worker waits for a Feature Review terminal event or an early launcher exit using the same ledger and run ID. With a bounded tool wait, choose a `-WaitSeconds` value that fits the host's deadline, such as 55 seconds on Codex Desktop when the tool can wait that long. Omit it for an immediate status check.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Invoke-TicketRound.ps1' \
  -Ledger '<round-state.json>' -RunId '<run ID>' -WaitSeconds 55
```

In Claude Code, use the attach command above as the only Monitor command. Add `-OutcomeOnly` and set `-WaitSeconds` within the Monitor deadline. Monitor receives one compact JSON line for a terminal event, a blocker, or an unconfirmed launch. Routine progress and timeouts on unclaimed reservations produce no line. Reattach to the same run after the wait expires.

Return the helper's compact JSON to the coordinator when the run reaches a terminal event or a blocker. It includes the run and event IDs, terminal status, transcript and evidence paths, problems, missing outputs, implementer details including questions, and both `Fix` and `NotFixed` with source IDs, votes, and assessments. Keep the raw launcher log, prompts, and provider output in the evidence root. The launcher log is at `<evidence root>/<run ID>.coordination/launcher.log`. Feature Review creates `<evidence root>/<run ID>/` for the transcript, terminal event, and step evidence.

While the launcher is active, repeat attach on the same ID after a bounded wait. Feature Review's `Get-ReviewRunStatus.ps1` with the saved run ID and evidence root gives on-demand step progress.

On reconnect, call `Update-TicketRound.ps1` with only `-Ledger`. Use the saved subagent ID to collect its result or ask it to attach to the same run if the host supports that. If the agent or its result is unavailable, the coordinator runs the attach command directly. A saved event or `terminal.json` can recover the same compact result. The ledger accepts repeated events for the active run and ignores stale events. Key saved findings and progress by `EventId` so repeated delivery can finish handling without duplicating them.

If the wait expires after a claim and there is no launch record or launcher exit record, the helper returns `launch_unconfirmed` with the claim time and exact paths. The launch may still be starting. Inspect the original host task, ledger, launch record, and launcher log. Keep the reservation and attach to the same run. Use the confirmed-never-submitted path only for an unclaimed reservation with positive confirmation.

The helper returns `launch_failed` if evidence setup fails or the launcher exits before publishing `launch.json`. For an early launcher exit, inspect the original host task, the saved launcher exit record and log, and the expected launch record path. Report the cause and exact paths. An exit record alone cannot be used to reserve a retry.

After repairing a durably recorded evidence-root preflight or coordination-directory setup failure, the coordinator can explicitly reserve a fresh run in the same round ledger. Save the failed ID, outcome, and evidence paths in the ticket ledger first. The command accepts only setup failures recorded before the launcher call. It also archives the old ID and evidence paths in the round ledger and keeps the workspace, evidence root, selected Feature Review directory, and worker session. Dispatch with the saved arguments only when the command returns `Action: launch`. Repeated or stale retry commands cannot reserve another run. Keep an unconfirmed or running launch attach-only.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -RetryLaunch '<failed run ID>'
```

### Handle the outcome

`Fix` lists the findings whose `Priority` is P0–P2. That priority is the median of the reviewers' votes: the finder's proposed priority and each peer's verdict, with disputes and requests for evidence ranked below P3. `NotFixed` lists the rest with a `Reason`: `peer_disputed`, `peer_needs_evidence`, `low_priority` (the median is P3), or `not_cross_checked`.

Save both finding lists and the transcript in the ledger. Present every cross-checked finding in progress, including confirmed findings below the fix threshold, disputes, and requests for evidence. Include the location, evidence, impact, proposed fix, disposition, and all source IDs and votes. Group genuine duplicates by the underlying issue and retain each source's assessment and classification. Show available unassessed findings with their reason. Present the findings as progress separately from any questions that need a user decision.

1. **Failure or lost evidence.** Stop if the event is `failed`, the helper returns `launch_failed` or `missing_evidence`, or the report shows incomplete review evidence. Mark any available findings from that round as partial. Give the failure message, relevant problems, missing steps or files, and exact paths to inspect. Use the terminal event and launcher log if the report is unavailable. Give the next action the evidence supports.
2. **Blocked implementer.** If `Implementer.Status` is `blocked`, give its summary, exact transcript path, and questions for the user. Save the answers and reserve the retry as described below. For round 1, add the answers to the brief. For a later round, continue from the blocked run and add the answers to the corrections.
3. **Done?** If `Fix` is empty, leave the loop.
4. **Check each `Fix` finding against the code.** Fix genuine duplicates together and keep their original votes in the ledger. If you are convinced a finding is wrong although the reviewers agree, ask the user whether to fix or dismiss it. Add a dismissed finding to the brief's dismissed list and to the ledger with the reason `dismissed_by_user`. If a fix needs a decision the brief does not settle, ask the user and add the answer to the brief's decisions.
5. **Round cap.** After round 3, if `Fix` is not empty, stop. Show the user the remaining findings and ask whether to run another round or hand over with them listed as not fixed.
6. **Corrections.** Save the corrections in the ticket ledger before dispatch. For each issue to fix, give its location, evidence, impact, proposed fix, and any answers from the user.

After saving the next round's brief or corrections, use the handled terminal `EventId` to reserve the next run. Repeated or stale events cannot reserve another run. The new reservation keeps the saved subagent session and evidence root.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -Advance '<event ID>'
```

## 4. Re-check the findings not fixed

1. Merge genuine duplicates across rounds and keep all source finding IDs and votes, labeled by round.
2. Drop findings that were obviously fixed: a later round fixed the same issue as a `Fix` finding, or a later implementer summary says it addressed it.
3. Read the final code for each remaining finding. Drop those that no longer apply, and update the locations of the rest to the final code.

## 5. Handover

Give the user only what matters now that the implementation is done:

- **Changes.** What the change does and why, grouped by behavior and described as the final state. Build it from the implementer's summaries and the final code. Add one line on the checks that ran and any that could not, when that limits what was verified.
- **Decisions.** The user's decisions, the implementer's assumptions that still hold in the final code, and the implementer's open questions for the human reviewer.
- **Issues found and not fixed.** Each finding that survived section 4: location, the issue in one sentence, each reviewer's vote, and why it was not fixed (the median was a dispute, a request for evidence, or P3, it was not cross-checked, or the user dismissed it).
- **Checks for you to run.** Only when there are any: commands the instruction files reserve for the user, each with the exact command, target account and environment, the expected state change, and how to verify it.

End with one line saying the changes are uncommitted and ready to check in. Leave out the round history, findings fixed along the way, the file list, timelines, budgets, and transcripts.

## Run debug info

Give detailed evidence separately when asked. Use the ticket ledger to report all findings by round, including those fixed, with their original IDs, votes, and disposition. Give the run IDs, transcripts, and exact paths to evidence for failures or blockers.

For an authorized comparison, identify the installed and development implement-ticket revisions and any working tree changes. Keep the same installed Feature Review launcher, equivalent briefs, equivalent starting states, and the same host settings. Label each run by its actual coordination path and note any fallback or reattach. Record the UTC time before dispatch and when the coordinator has the usable round result in both modes. Keep these timing points and any user wait intervals in the ticket ledger. Report elapsed wall time per mode with the same boundaries, including provider wait. Use the transcript's workflow start and end times to show the intervals before and after the pipeline when those records exist. The round state's `ReservedAt`, `LaunchClaimedAt`, and `TerminalReceivedAt` help explain delays within the development workflow.

Record coordinator and subagent token counts separately from the host counters when they exist. Use per-turn values or deltas from documented cumulative counters when reusing a session. Mark unavailable counters as unreported. Read Feature Review provider step timing and usage from `Get-ReviewRunReport.ps1` using each saved transcript. Report provider step usage separately from host coordination usage, and preserve the report's notes about shared or cumulative usage.
