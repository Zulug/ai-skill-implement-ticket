---
name: implement-ticket
description: Implement a ticket, task, or bug completely and leave it ready for human review. Plans the work, settles every open decision with the user, has feature-review implement and review it, loops implementer fixes and reviews until no unconditional or conditional fix remains, asks the user how to proceed when fixes stop making progress, and hands over the changes, decisions, and unfixed findings. Use when the user asks to implement, fix, or complete a ticket, task, or bug end to end, or invokes implement-ticket.
---

# Implement ticket

Take a ticket to an uncommitted change that is ready for human review. Every implementation pass and every review runs through the feature-review skill. This skill adds the planning, the round loop, and the handover. feature-review's `models.yaml` decides which provider and model implement and review, so never name or assume one; say "the implementer" and "the reviewers". There are two exceptions: the data-sharing question in section 2, which names the providers read from `models.yaml`, and the failure block in section 3, which names the provider and model that stopped.

## Ground rules

- Never commit, check in, stash, shelve, push, or switch branches. Preserve unrelated uncommitted changes.
- From the brief onward, the coordinator only routes the work. Reserve, launch, and wait for rounds, use the round scripts to classify findings, send corrections, ask the user, and hand over. Never read code, build, test, or run commands other than the round scripts.
- Keep one active Feature Review run. Reattach to the active run when its outcome is unknown.
- Never run commands the workspace's instruction files reserve for the user, such as commands that change accounts, spend currency, or consume entitlements. List them in the handover instead.
- Keep a JSON ticket ledger outside the workspace so it survives context compaction and a new session. Save the brief, the decisions and answers, the `round-state.json` path, the selected Feature Review directory, the launch arguments of each reserved run by run ID before its launch, each round's transcript and `RoundId`, each handled `EventId`, the implementer's report, the classified findings, dismissed issue keys, the corrections, pending corrections, and any `Paused` entry.

## Resume in a new session

`/implement-ticket resume <ticket ledger>` continues a ticket in a new session, for example after the coordinator's own usage ran out. This invocation is the user's "resume". Do not wait for a second one. A new session started any other way never launches a paused ticket on its own.

1. Read the ticket ledger: the brief, decisions, answers, `round-state.json` path, Feature Review directory, handled `EventId`s, pending corrections, dismissals, and any `Paused` entry. Do not plan again or ask the approved questions again.
2. Read the round state with `Update-TicketRound.ps1 -Ledger '<round-state.json>'`.
3. Continue from the last handled event. The invocation's "resume" carries through these steps. Before any launch, stop and ask the user if the reset time in `NextAction` has not passed yet. Take the first case that applies:
   - If the round state has an `Event` whose `EventId` the ticket ledger has not handled, recover its compact result with the recovery command in section 3 and handle it. If it is `paused`, or `failed` with `Recoverable: resume`, record it, show the failure block for information, and go on to the resume case below without waiting.
   - If it has no `Event` and the run was claimed, check it at once with the recovery command, `-WaitSeconds 0`, and without `-OutcomeOnly`. If that returns a `paused` event, or `failed` with `Recoverable: resume`, it was already on disk: handle it as in the first case and resume. Otherwise reattach with the recovery command and the same run ID.
   - If it has no `Event` and no claim, launch the reserved run with the launch arguments saved for that run ID. If none are saved, use the last `History` entry: for `paused`, launch with `-ResumeFrom '<that entry's Transcript>'`; for `failed`, launch with the arguments saved for that failed run ID. Do not call `-Advance`; the run is already reserved.
   - If the round state's `Event` is `paused`, resume as section 3 says under "Resume". If it is `failed` with `Recoverable: resume`, relaunch it as "Paused or failed" in section 3 says.
   - If the ticket ledger has a `Paused` entry between rounds, reserve and launch the next round as usual.
   - Otherwise go on as section 3 says for that event, using the saved corrections.

   This carried "resume" covers only the state found at the start, including an event the first check finds on disk. If a run launched in this session pauses or fails, wait for the user.

## 1. Understand the ticket

1. Read the ticket. For a Jira key or link, read the issue and its comments with the Atlassian tools. Otherwise use the user's text.
2. Resolve the workspace root as feature-review's "Run in the current project" step 1 describes.
3. Read the workspace's instruction files (`AGENTS.md` and any provider-specific files) and the task-specific guidance they point to. They constrain the plan.

## 2. Plan and settle decisions

1. Explore the code and write a short implementation plan: what changes where, and how it will be verified.
2. Resolve and read the Feature Review skill for workspace, launch, monitoring, and evidence requirements. Run `pwsh -NoProfile -File '<skill dir>/scripts/Get-FeatureReviewDirectory.ps1' -PreferInstalled`. This selects the installed Feature Review skill when available and supports a sibling development checkout. Use the selected copy throughout the ticket. Use the installed launcher for dogfooding.
3. List each check in the plan with its exact command and who runs it. The implementer runs every check its sandbox allows. The implementer runs checks that need host access when the user grants full access. Otherwise list those checks in the handover under **Checks for you to run**.
4. List every decision the ticket, the code, and the instruction files do not settle, such as behavior, scope, error handling, user-visible text, or new error codes. Ask the user about each one, with the recommended option first. Settle small gaps yourself and record them as assumptions in the plan.
5. Show the plan, decisions, and assumptions, and ask for everything round 1 needs in the same message. Read `models.yaml` in the selected Feature Review directory and name each distinct provider it uses. Ask:
   - whether the plan, decisions, and assumptions are approved
   - whether the brief, the workspace source, diffs, and test output may be sent to those providers
   - whether to grant the implementer full access for the rounds to run the listed host checks

   Wait for the answers. Do not start round 1 before them. Save them in the ticket ledger. When the user grants full access, set `FEATURE_REVIEW_IMPLEMENTER_PERMISSIONS=full-access` in the launch environment of every round.
6. Write the **brief**. Reuse it unchanged in every round.

   ```text
   Ticket:
   <ticket text, or the Jira summary, description, and relevant comments>

   Approved plan:
   <plan>

   Decisions made by the user (deliberate behavior, not defects):
   <decisions and approved assumptions>

   Checks:
   The implementer runs: <commands>
   The user runs these checks. Do not run them: <commands, or none>

   Missing permissions:
   If the sandbox or a permission rule blocks a command the plan needs, stop. Examples are a restore, build, or test that needs network access, writes outside the workspace, or a local socket. Return status blocked with one question that names the command, the error, and the permission it needs. Do not work around the denial.
   ```

## 3. Round loop

Run each round to completion in one PowerShell process. Handle its compact result before reserving another round.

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

For a fix round or an answered implementer blocker, add `-ContinueFrom '<latest implementer transcript>' -Corrections '<corrections>'`. Use the transcript of the latest implementation or continuation and pass the same brief as `-Feature`. A review-only run has no implementer. Pass multiline arguments through the host's argument API or quote them as literal values for its shell.

The helper claims launch under the ledger lock, runs the existing Feature Review launcher, records the terminal event, and emits one compact JSON line. A claim survives a crash or disconnect. Use the saved launch arguments again only if the host confirms the launch task was never submitted and there is no claim or launch evidence.

### Wait for the compact result

On Codex Desktop, launch with `exec_command` and a short initial yield. If it returns a session ID, use `write_stdin` with that ID, empty `chars`, and `yield_time_ms: 55000`. Give the enclosing tool call enough time to return the full wait, such as 60 seconds. If the wait returns a live session, make the next bounded wait on the same handle. Routine monitoring takes one tool call per wait window. Read logs for failures or when intervention is needed.

On hosts with terminal notifications, use those when available. In Claude Code, use the recovery command below as the only Monitor command. Set `-WaitSeconds` within the Monitor deadline. Monitor receives one JSON line for a terminal event, a blocker, or an unconfirmed launch. Attach to the same run ID if the Monitor wait expires.

If the process handle is lost or the owner exits without a result, recover the active run ID using `Update-TicketRound.ps1` with only `-Ledger`. Use the same ledger and run ID in the recovery command. Use `-WaitSeconds 0` for an immediate check.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Invoke-TicketRound.ps1' \
  -Ledger '<round-state.json>' -RunId '<run ID>' -WaitSeconds 55 -OutcomeOnly
```

Handle the helper's compact JSON when the run reaches a terminal event or a blocker. It includes the run and event IDs, terminal status, transcript and evidence paths, problems, missing outputs, implementer details including questions, `Reviewers`, `SavedSteps`, and the `Fix`, `FixIfEvidenceFound`, `NotFixed`, and `Discarded` lists. Paused and failed events add `Reason`, `Recoverable`, and `NextAction`. A paused event adds `NextPhase`. Keep the raw launcher log, prompts, and provider output in the evidence root. The launcher log is at `<evidence root>/<run ID>.coordination/launcher.log`. Feature Review creates `<evidence root>/<run ID>/` for the transcript, terminal event, and step evidence.

A saved event or `terminal.json` can recover the same compact result. The ledger accepts repeated events for the active run and ignores stale events. Key saved findings and progress by `EventId` so repeated delivery can finish handling without duplicating them.

If the wait expires after a claim and there is no launch record or launcher exit record, the helper returns `launch_unconfirmed` with the claim time and exact paths. The launch may still be starting. Inspect the original host task, ledger, launch record, and launcher log. Keep the reservation and attach to the same run. Use the confirmed-never-submitted path only for an unclaimed reservation with positive confirmation.

The helper returns `launch_failed` if evidence setup fails or the launcher exits before publishing `launch.json`. For an early launcher exit, inspect the original host task, the saved launcher exit record and log, and the expected launch record path. Report the cause and exact paths. An exit record alone cannot be used to reserve a retry.

After repairing a durably recorded evidence-root preflight or coordination-directory setup failure, reserve a fresh run in the same round ledger. Save the failed ID, outcome, and evidence paths in the ticket ledger first. The command accepts only setup failures recorded before the launcher call. It also archives the old ID and evidence paths in the round ledger and keeps the workspace, evidence root, and selected Feature Review directory. Launch with the saved arguments only when the command returns `Action: launch`. Repeated or stale retry commands cannot reserve another run. Keep an unconfirmed or running launch attach-only.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -RetryLaunch '<failed run ID>'
```

### Pause

When the user says "pause" during a round, run the pause once and keep waiting for the terminal event with the recovery command.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Invoke-TicketRound.ps1' \
  -Ledger '<round-state.json>' -RunId '<run ID>' -Pause
```

Right after a launch, it waits until the launcher creates the run, so the request is delivered. It prints one JSON line with `Result`:

- `requested` or `already_requested`: record `Paused` with the reason and the UTC time. Tell the user the round stops before its next phase, and steps already running finish first. Do not name or guess a phase. Give the prompt-cache notice below. Keep waiting for the terminal event.
  - If the round ends `paused`, handle it as "Paused or failed" in "Handle the outcome" says.
  - If the round ends `findings_ready` or `implementer_blocked` instead, the request came too late to stop this round. Say so in one line. Handle the result as usual. For `implementer_blocked`, ask the implementer's questions as "Blocked implementer" says. For `findings_ready`, run the "Done?" check. Keep `Paused` with phase `between_rounds` only if another round is needed, and launch it only on "resume". Otherwise clear `Paused` and hand over.
- `not_launched`: the reserved run was not launched. Do not launch it. Record `Paused`.
- `ended` or `stale`: the run already finished. Handle its result. Do not record `Paused`.
- `launch_failed`: the launch failed before the run started. Handle it with the recovery command. Do not record `Paused`.
- `not_started`: the launcher did not create the run within the wait, so nothing was paused. Do not record `Paused`. Tell the user. Check the state with the recovery command with `-WaitSeconds 0` and without `-OutcomeOnly`. When `State` is `running`, run the pause again.

Between rounds, do not launch the next round, and record `Paused` with phase `between_rounds`. Each `Paused` entry in the ticket ledger has the reason and the UTC time, and the phase when it is known. Once per ticket, tell the user that the prompt cache will have expired on resume, so the resume costs more.

### Resume

Resume only when the user says "resume", or "continue" while a run is paused, or invokes `/implement-ticket resume <ticket ledger>`. Never resume on your own, even after the reset time.

- **Paused run.** While the paused event is the round state's `Event`, reserve the next run with `Update-TicketRound.ps1 -Advance '<paused event ID>'`. If the round state already has an unclaimed reservation after the paused run in `History`, skip `-Advance` and launch that run with the `-ResumeFrom` saved for its run ID. Save its launch arguments in the ticket ledger by the new run ID: `-ResumeFrom '<paused transcript>'`. Launch it with `-ResumeFrom` instead of `-Feature`. Feature Review keeps the brief, the corrections, and the finished steps. If the helper says it cannot resume from the transcript, the reservation stays unclaimed. Restore the paused transcript and launch again.

  ```bash
  pwsh -NoProfile -File '<skill dir>/scripts/Invoke-TicketRound.ps1' \
    -Ledger '<round-state.json>' -RunId '<run ID>' -Launch -ResumeFrom '<paused transcript>'
  ```
- **Paused between rounds.** Reserve and launch the next round as usual, with the saved corrections or the implementer's answers.

Remove `Paused` from the ticket ledger when the resume is launched.

### Handle the outcome

`Get-RoundFindings.ps1` routes Feature Review's outcomes. `Fix` contains `fix` issues. `FixIfEvidenceFound` contains `fix_if_evidence_found` issues. `NotFixed` contains `not_fixed` issues with a reason: `low_priority`, `peer_disputed`, `peer_needs_evidence`, or `not_cross_checked`. The reasons `peer_disputed` and `peer_needs_evidence` mean the median vote is a dispute or a request for evidence, respectively. Resolved issues leave the open lists. `Discarded` contains resolved issues whose implementer evidence result was `not_found`.

Save the lists, implementer report, transcript, and `RoundId` in the ledger. If `Problems` says the workspace changed since a pause, or could not be verified, show it and ask the user whether to go on with the round before you handle its findings. Record the answer in the ticket ledger. This applies to direct and recovered results. Record whether each review round had usable triage. Apply recorded user dismissals before reporting progress. Present the reported issues with their location, evidence, impact, proposed fix, disposition, and source IDs. List every entry in `Votes`; an `absent` vote or verdict comes from a reviewer that dropped out. For each peer assessment in `Assessments`, give its `Reviewer` and `Verdict`. Show carried issues as pending verification. Include any `SuspectedFalsePositive` flag with its reason and evidence. The flag leaves the issue's outcome in effect. Show available unassessed findings with their reason.

1. **Paused or failed.** On a `paused` or `failed` event, give the failure block below and wait for the user. The one exception is the event a `/implement-ticket resume` session finds at its start; see "Resume in a new session". Record `Paused` for a paused event. Save the event, the block, and the launch arguments of the run in the ticket ledger.

   ```text
   Stopped: <Reason.Step> · <Reason.Provider> <Reason.Model> · <Reason.Class and Message> · resets <Reason.ResetsAt as local time>
   Saved: <SavedSteps, or none> · ticket ledger <path>
   Next: <one line from Recoverable and NextAction>
   ```

   Leave out the parts the event does not give. Build `Next` from `Recoverable`:
   - `resume`: say "resume" after <reset time>. Without a reset time, say "resume" when usage is available. For a user pause, say "resume" when ready.
   - `retry`: say "retry" now.
   - `fresh`: start fresh because <the cause from `NextAction` or `Message`>, after you fix <what the user must fix>.

   On "resume" for a `paused` event, resume as described above. A `failed` event with `Recoverable: resume` has no paused transcript, so never use `-ResumeFrom` for it. Explain the reset time from `NextAction`. When the user says "resume" after it, reserve the next run with `-Advance '<failed event ID>'` and launch it with the failed run's saved launch arguments. On "retry" for `Recoverable: retry`, or "start fresh" for `Recoverable: fresh` after the user fixed the cause, reserve and launch the same way. Right after `-Advance`, save the failed run's launch arguments in the ticket ledger under the new run ID, before the launch.
2. **Lost evidence.** Stop if the helper returns `launch_failed` or `missing_evidence`, or the report has missing review outputs. Mark any available findings from that round as partial. Give the failure message, relevant problems, missing steps or files, and exact paths to inspect. Use the terminal event and launcher log if the report is unavailable. Give the next action the evidence supports. If `Problems` says Feature Review returned unmerged findings because triage was missing or unusable, report the problem and use those findings. Keep the last usable triage in the ledger as the reference for the handover. Carry forward the previous review round's open `Fix` and `FixIfEvidenceFound` entries, including any issues it carried forward. Keep them pending verification by `Key` and save them in the ledger. Use the next usable triage result to replace the pending list.
3. **Dropped reviewer.** For each `Reviewers` entry with `Status: absent`, give one progress line: "Reviewer <Letter> was absent from <Step>; usage resets <Reason.ResetsAt as local time, or unknown>." The round goes on. Keep the absent reviewers with the round's findings in the ticket ledger.
4. **Blocked implementer.** If `Implementer.Status` is `blocked`, give its summary, exact transcript path, and questions for the user. Save the answers and reserve the retry as described below. While `Paused` is recorded, reserve it only on "resume". If the implementer is missing a permission, ask the user to grant it in the host or provider settings. Retry after the user confirms. Never change those settings yourself. Continue from the blocked run and include the answers in corrections.
5. **User decisions.** Ask the user about decisions the reported issues need. Record dismissed issues by `Key` in the ticket ledger. Leave them out of corrections and report them from then on under `NotFixed` with reason `dismissed_by_user`. Keep their reported details and votes in the ledger for the handover.
6. **Done?** Leave the loop when both fix lists and the pending verification list are empty after user dismissals. A conditional issue stops counting once triage marks it resolved.
7. **Round cap.** After round 3, if either fix list or the pending verification list has issues, show the user what remains and ask whether to run another round or hand over with those issues open.
8. **Corrections.** Include any user answers. For each `Fix` issue, include `Key`, `SourceIds`, location, evidence, impact, and proposed fix. For each `FixIfEvidenceFound` issue, include `Outcome`, `Key`, `SourceIds`, `Votes`, and every `EvidenceChecks` entry, including `EvidenceToCheck`, `IfFound`, `IfNotFound`, and `Priority`. Include carried issues with the same fields and mark them pending verification. Qualify earlier local source IDs with the `RoundId` of the round that reported them. After a pause and resume, `RoundId` is the round's first run, not the resumed run's `RunId`.

Save the corrections in the ticket ledger before launch as pending corrections. Use the handled terminal `EventId` to reserve the next run. Repeated or stale events cannot reserve another run. The new reservation keeps the saved evidence root.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -Advance '<event ID>'
```

## 4. Handover

Use the implementer's report and triage output to give the user what matters now:

- **Changes.** Use the implementer's `Summary` from each round to describe the final behavior. Include the checks the implementer reported running and any limits it reported.
- **Decisions.** Include the user's decisions and the implementer's `Assumptions` and `Questions` that still apply.
- **Issues found and not fixed.** Use the last usable triage and the ledger's user dismissals. Give each issue's location, a short description, and its disposition and reason. List the present entries in `Votes` and give the `Reviewer` and `Verdict` for every present entry in `Assessments`. Mark the reviewers that were absent, from `absent` votes and verdicts and the round's absent reviewers, instead of listing those votes. Include any `SuspectedFalsePositive` reason and evidence for the reported issues.
- **Discarded issues.** Use the latest triage-confirmed disposition for each `Key`. Read the ledger in round order through the last usable triage. Keep the latest `Discarded` entry until later triage reports the key open again. Keep superseded discards in the ledger for debug history. For each remaining discard, give the issue's key, location, the implementer's evidence, and triage's note.
- **Checks for you to run.** List the exact commands reserved for the user in the plan, including host checks the implementer lacked access to run. Include the target environment and, where applicable, the account, expected state change, and how to verify it.

If the final review returned unmerged findings, present the open issues and remaining discards from the ledger as the **last triage-confirmed state**. Label those dispositions unverified against the final round, including open `NotFixed` issues with their votes and reasons. The carried `NotFixed` entries do not count toward another round. Show the final unmerged findings and any carried actionable issues from intervening unmerged rounds separately, and say reconciliation is pending. Apply user dismissals throughout. If no round had usable triage, say so and show the unreconciled findings.

End with one line saying the changes are uncommitted and ready to check in. Leave out the round history, findings fixed along the way, the file list, timelines, budgets, and transcripts.

## Run debug info

Give detailed evidence separately when asked. Use the ticket ledger to report all findings by round, including those fixed, with their original IDs, votes, and disposition. Give the run IDs, transcripts, and exact paths to evidence for failures or blockers.

For an authorized comparison, record the installed and development implement-ticket revisions and any working tree changes during planning. Keep the same installed Feature Review launcher, equivalent briefs, equivalent starting states, and the same host settings. Label each run by its actual coordination path and note any fallback or reattach. Record the UTC time before launch and when the main session has the usable round result. Keep these timing points and any user wait intervals in the ticket ledger. Report elapsed wall time for each run with the same boundaries, including provider wait. Use the transcript's workflow start and end times to show the intervals before and after the pipeline when those records exist. The round state's `ReservedAt`, `LaunchClaimedAt`, and `TerminalReceivedAt` help explain delays within the development workflow.

For timing, tokens, and cost, run the debug report. It only reads files, so it costs no model tokens:

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Get-TicketDebugReport.ps1' \
  -Ledger '<round-state.json>' -HostSession '<coordinating session transcript>'
```

It reads the round ledger, each run's Feature Review report, and the coordinating session's transcript. It prints Markdown tables for the runs, their steps (including triage), and the coordinating session, with model, effort, requests, turns, active time, tokens, and cost, then the totals. Runs are numbered in start order, and each step is labeled `<run> · <step>`. Show the tables as printed. The runs table shows paused runs with their reason, resumed runs with the run they resume, and absent reviewers. Add only what the files cannot show, such as user wait intervals, pauses between rounds, and reattaches from the ticket ledger. Do not recompute the figures. Add `-Json` for the raw data.

- **Coordinating session transcript.** On Codex, the `rollout-*-<thread ID>.jsonl` file under `~/.codex/sessions/<year>/<month>/<day>/` for the day the ticket started. The report adds the Codex subsessions that name it as their parent, such as approval reviews. In Claude Code, `~/.claude/projects/<project path with each / replaced by ->/<session ID>.jsonl`, and the report adds its subagent transcripts. Without `-HostSession`, the report covers only the Feature Review runs.
- **Older ledgers.** A round ledger written before it kept a run history lists only the last run. Pass the earlier run IDs with `-RunId`. The ticket ledger has them.
- **Costs.** Recorded provider costs where the provider records them, and estimates from Feature Review's `prices.json` otherwise. A Codex session on a ChatGPT plan bills the plan, so its figure is the equivalent API cost. The report names unpriced models.
