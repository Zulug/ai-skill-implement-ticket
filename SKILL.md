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

   Missing permissions:
   If the sandbox or a permission rule blocks a command the plan needs, stop. Examples are a restore, build, or test that needs network access, writes outside the workspace, or a local socket. Return status blocked with one question that names the command, the error, and the permission it needs. Do not work around the denial.
   ```

## 3. Round loop

Read the Feature Review skill for workspace, launch, monitoring, and evidence requirements. Run each round to completion in one PowerShell process. Handle its compact result in the main session before reserving another round.

Run `pwsh -NoProfile -File '<skill dir>/scripts/Get-FeatureReviewDirectory.ps1' -PreferInstalled`. This selects the installed Feature Review skill when available and supports a sibling development checkout. Read and use the selected copy throughout the ticket. Use the installed launcher for dogfooding.

### Reserve a round

Save the path of a separate `round-state.json` next to the ticket ledger. Reuse that path after reconnecting and on every round. Save the approved brief and launch arguments before launch. Reserve the first run after plan approval.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -Start -Workspace '<root>' -FeatureReviewDirectory '<feature-review dir>'
```

Use the returned run ID, workspace, and absolute evidence root. The ledger also keeps the Feature Review directory and terminal event. Only the call that creates a reservation returns `Action: launch`.

### Launch the round

Use the reservation returned with `Action: launch`. Submit the launch command once in a host task or shell. Save any returned handle in the ticket ledger with its run. A foreground launch returns the result when it exits.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Invoke-TicketRound.ps1' \
  -Ledger '<round-state.json>' -RunId '<run ID>' -Launch -Feature '<approved brief>'
```

For a fix round, add `-ContinueFrom '<latest implementer transcript>' -Corrections '<corrections>'`. Use the transcript of the latest implementation or continuation. A review-only run has no implementer. Pass multiline arguments through the host's argument API or quote them as literal values for its shell.

The helper claims launch under the ledger lock, runs the existing Feature Review launcher, records the terminal event, and emits one compact JSON line. A claim survives a crash or disconnect. Use the saved launch arguments again only if the host confirms the launch task was never submitted and there is no claim or launch evidence.

### Wait for the compact result

On Codex Desktop, launch with `exec_command` and a short initial yield. If it returns a session ID, use `write_stdin` with that ID, empty `chars`, and `yield_time_ms: 55000`. Give the enclosing tool call enough time to return the full wait, such as 60 seconds. If the wait returns a live session, make the next bounded wait on the same handle. Routine monitoring takes one tool call per wait window. Read logs for failures or when intervention is needed.

On hosts with terminal notifications, use those when available. In Claude Code, use the recovery command below as the only Monitor command. Set `-WaitSeconds` within the Monitor deadline. Monitor receives one JSON line for a terminal event, a blocker, or an unconfirmed launch. Attach to the same run ID if the Monitor wait expires.

If the process handle is lost or the owner exits without a result, recover the active run ID using `Update-TicketRound.ps1` with only `-Ledger`. Use the same ledger and run ID in the recovery command. Use `-WaitSeconds 0` for an immediate check.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Invoke-TicketRound.ps1' \
  -Ledger '<round-state.json>' -RunId '<run ID>' -WaitSeconds 55 -OutcomeOnly
```

Handle the helper's compact JSON when the run reaches a terminal event or a blocker. It includes the run and event IDs, terminal status, transcript and evidence paths, problems, missing outputs, implementer details including questions, and both `Fix` and `NotFixed` with source IDs, votes, and assessments. Keep the raw launcher log, prompts, and provider output in the evidence root. The launcher log is at `<evidence root>/<run ID>.coordination/launcher.log`. Feature Review creates `<evidence root>/<run ID>/` for the transcript, terminal event, and step evidence.

A saved event or `terminal.json` can recover the same compact result. The ledger accepts repeated events for the active run and ignores stale events. Key saved findings and progress by `EventId` so repeated delivery can finish handling without duplicating them.

If the wait expires after a claim and there is no launch record or launcher exit record, the helper returns `launch_unconfirmed` with the claim time and exact paths. The launch may still be starting. Inspect the original host task, ledger, launch record, and launcher log. Keep the reservation and attach to the same run. Use the confirmed-never-submitted path only for an unclaimed reservation with positive confirmation.

The helper returns `launch_failed` if evidence setup fails or the launcher exits before publishing `launch.json`. For an early launcher exit, inspect the original host task, the saved launcher exit record and log, and the expected launch record path. Report the cause and exact paths. An exit record alone cannot be used to reserve a retry.

After repairing a durably recorded evidence-root preflight or coordination-directory setup failure, reserve a fresh run in the same round ledger. Save the failed ID, outcome, and evidence paths in the ticket ledger first. The command accepts only setup failures recorded before the launcher call. It also archives the old ID and evidence paths in the round ledger and keeps the workspace, evidence root, and selected Feature Review directory. Launch with the saved arguments only when the command returns `Action: launch`. Repeated or stale retry commands cannot reserve another run. Keep an unconfirmed or running launch attach-only.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -RetryLaunch '<failed run ID>'
```

### Handle the outcome

`Fix` lists the findings whose `Priority` is P0–P2. That priority is the median of the reviewers' votes: the finder's proposed priority and each peer's verdict, with disputes and requests for evidence ranked below P3. `NotFixed` lists the rest with a `Reason`: `peer_disputed`, `peer_needs_evidence`, `low_priority` (the median is P3), or `not_cross_checked`.

Save both finding lists and the transcript in the ledger. Present every cross-checked finding in progress, including confirmed findings below the fix threshold, disputes, and requests for evidence. Include the location, evidence, impact, proposed fix, disposition, and all source IDs and votes. Group genuine duplicates by the underlying issue and retain each source's assessment and classification. Show available unassessed findings with their reason. Present the findings as progress separately from any questions that need a user decision.

1. **Failure or lost evidence.** Stop if the event is `failed`, the helper returns `launch_failed` or `missing_evidence`, or the report shows incomplete review evidence. Mark any available findings from that round as partial. Give the failure message, relevant problems, missing steps or files, and exact paths to inspect. Use the terminal event and launcher log if the report is unavailable. Give the next action the evidence supports.
2. **Blocked implementer.** If `Implementer.Status` is `blocked`, give its summary, exact transcript path, and questions for the user. Save the answers and reserve the retry as described below. If the implementer is missing a permission, ask the user to grant it in the host or provider settings. Retry after the user confirms. Never change those settings yourself. For round 1, add the answers to the brief. For a later round, continue from the blocked run and add the answers to the corrections.
3. **Done?** If `Fix` is empty, leave the loop.
4. **Check each `Fix` finding against the code.** Fix genuine duplicates together and keep their original votes in the ledger. If you are convinced a finding is wrong although the reviewers agree, ask the user whether to fix or dismiss it. Add a dismissed finding to the brief's dismissed list and to the ledger with the reason `dismissed_by_user`. If a fix needs a decision the brief does not settle, ask the user and add the answer to the brief's decisions.
5. **Round cap.** After round 3, if `Fix` is not empty, stop. Show the user the remaining findings and ask whether to run another round or hand over with them listed as not fixed.
6. **Corrections.** Save the corrections in the ticket ledger before launch. For each issue to fix, give its location, evidence, impact, proposed fix, and any answers from the user.

After saving the next round's brief or corrections, use the handled terminal `EventId` to reserve the next run. Repeated or stale events cannot reserve another run. The new reservation keeps the saved evidence root.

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

For an authorized comparison, identify the installed and development implement-ticket revisions and any working tree changes. Keep the same installed Feature Review launcher, equivalent briefs, equivalent starting states, and the same host settings. Label each run by its actual coordination path and note any fallback or reattach. Record the UTC time before launch and when the main session has the usable round result. Keep these timing points and any user wait intervals in the ticket ledger. Report elapsed wall time for each run with the same boundaries, including provider wait. Use the transcript's workflow start and end times to show the intervals before and after the pipeline when those records exist. The round state's `ReservedAt`, `LaunchClaimedAt`, and `TerminalReceivedAt` help explain delays within the development workflow.

For Desktop, report model calls, wall time, uncached and cached input, cache writes, output, and estimated cost before, during, and after the pipeline. Count each bounded wait return and record any extra monitoring calls. Use per-request usage or deltas from cumulative counters when reusing a session. Mark unavailable counters as unreported. For every Feature Review round, report provider model calls and costs by provider. Use the saved transcript report and request-level logs. Preserve notes about shared or cumulative usage and label recorded and estimated costs.
