---
name: implement-ticket
description: Implement a ticket, task, or bug completely and leave it ready for human review. Plans the work, settles every open decision with the user, has archon-review implement and review it, loops implementer fixes and reviews until no finding the reviewers' median vote rates P0–P2 remains, asks the user how to proceed when fixes stop making progress, and hands over the changes, decisions, and unfixed findings. Use when the user asks to implement, fix, or complete a ticket, task, or bug end to end, or invokes implement-ticket.
---

# Implement ticket

Take a ticket to an uncommitted change that is ready for human review. Every implementation pass and every review runs through the archon-review skill. This skill adds only the planning, the fix rule, the round loop, and the handover. archon-review's `models.yaml` decides which provider and model implement and review, so never name or assume one; say "the implementer" and "the reviewers".

## Ground rules

- Never commit, check in, stash, shelve, push, or switch branches. Preserve unrelated uncommitted changes.
- Code changes come from the implementer, through archon-review.
- Run one Archon run at a time. Reattach to the active run when its outcome is unknown.
- Never run commands the workspace's instruction files reserve for the user, such as commands that change accounts, spend currency, or consume entitlements. List them in the handover instead.
- Keep a ledger of the brief, each round's transcript and corrections, and the findings not fixed, as JSON in a scratchpad or temporary directory outside the workspace, so it survives context compaction.

## 1. Understand the ticket

1. Read the ticket. For a Jira key or link, read the issue and its comments with the Atlassian tools. Otherwise use the user's text.
2. Resolve the workspace root as archon-review's "Run in the current project" step 1 describes.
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

Read the archon-review skill and follow its "Run in the current project" steps for every run: workspace, monitoring, one active run, and the transcript path. Do not give its per-run protocol to the user; this skill's handover replaces it.

`<archon-review dir>` is archon-review's base directory, the sibling `archon-review` folder of this skill's base directory (`<skill dir>`). Quote values as archon-review describes.

### Reserve and launch a round

If the installed Archon has no `Watch-ArchonRun.ps1`, keep the launcher commands below and omit `-RunId` and `-EvidenceRoot`. Use the ticket ledger to track the launcher session and transcript. Skip the round-state commands and use the findings report after the launcher exits.

Save the path of a separate `round-state.json` next to the ticket ledger. Reuse that path on every round and after reconnecting. Save the brief and launch arguments in the ticket ledger. Reserve the first run before submitting the launcher command:

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -Start -Workspace '<root>'
```

This returns `Action`, `RunId`, `Workspace`, `EvidenceRoot`, and `Event`. Submit a launcher command only when `Action` is `launch`. Use the returned `RunId` and absolute `EvidenceRoot`. Save the host's task or shell session ID with the run in the ticket ledger when available. Keep the launcher output for diagnosing startup failures.

- **Round 1** implements and reviews:

  ```bash
  pwsh -NoProfile -File '<archon-review dir>/Invoke-ArchonReview.ps1' \
    -Workspace '<root>' -Feature '<brief>' -RunId '<run ID>' -EvidenceRoot '<evidence root>'
  ```

- **Later rounds** have the same implementer session apply the corrections, then review:

  ```bash
  pwsh -NoProfile -File '<archon-review dir>/Invoke-ArchonReview.ps1' \
    -Workspace '<root>' -ContinueFrom '<latest implementer transcript>' -Corrections '<corrections>' \
    -Feature '<brief>' -RunId '<run ID>' -EvidenceRoot '<evidence root>'
  ```

  The latest implementer transcript is the transcript of the latest run that implemented or continued; a review-only run has no implementer.

### Wait for the outcome

Use the host's same-chat notification mechanism if it is available. In Claude Code, submit the launcher as a separate background task and use Monitor for the watcher command. Use the longest supported monitor deadline and reattach to the same run if it expires. Configure only the watcher as the notification source. See [Watch a run](../archon-review/SKILL.md#watch-a-run) for host limits.

```bash
pwsh -NoProfile -File '<archon-review dir>/scripts/Watch-ArchonRun.ps1' \
  -RunId '<run ID>' -EvidenceRoot '<evidence root>'
```

On Codex Desktop, use a bounded watcher with `-TimeoutSeconds 55` when the tool can wait that long. Collect its result in the same tool invocation when possible. A quiet timeout calls for another wait on the same ID. You can also wait for the existing launcher and use status to recover the terminal event. Use the same installed copy for the whole ticket.

For on-demand progress or missed events, run:

```bash
pwsh -NoProfile -File '<archon-review dir>/scripts/Get-ArchonRunStatus.ps1' \
  -RunId '<run ID>' -EvidenceRoot '<evidence root>'
```

On reconnect, call `Update-TicketRound.ps1` with only `-Ledger` to recover the current run and any saved event. Resume handling a saved event or reattach with the saved ID and evidence root. If status is `awaiting_launch`, check the original launcher session or its error output. If you can confirm the reserved launch was never submitted, use that reservation's ID and saved arguments. If the outcome is uncertain, keep the reservation and report the blocker. A watcher timeout or disconnect alone gives no reason to launch again.

### Handle the outcome

Pass the watcher's JSON line or the status result's `Event` as one JSON argument to the ledger. Save the returned `Event.Transcript` with the round. If `Action` is `none`, the event belongs to another run. Use the current ledger state. If `Action` is `handle`, inspect the saved event. A repeat can resume unfinished handling of the current event.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -ReceiveEvent "$event_json"
```

Classify findings using the event's transcript or the exact transcript from the legacy launcher:

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Get-RoundFindings.ps1' -Transcript '<transcript>' -Workspace '<root>'
```

`Fix` lists the findings whose `Priority` is P0–P2. That priority is the median of the reviewers' votes: the finder's proposed priority and each peer's verdict, with disputes and requests for evidence ranked below P3. `NotFixed` lists the rest with a `Reason`: `peer_disputed`, `peer_needs_evidence`, `low_priority` (the median is P3), or `not_cross_checked`.

Then:

1. **Failure or lost evidence.** If the event is `failed`, the run failed, or `Problems` or `MissingReviewOutputs` show missing review or cross-check outputs, stop and tell the user. Give the failure message and exact evidence path. If the report cannot open, use the event and launcher output.
2. **Blocked implementer.** If `Implementer.Status` is `blocked`, ask the user its `Questions`. Save the answers and reserve the retry as described below. For round 1, add the answers to the brief. For a later round, continue from the blocked run and add the answers to the corrections.
3. **Record** every `NotFixed` finding in the ledger with its round.
4. **Done?** If `Fix` is empty, leave the loop.
5. **Check each `Fix` finding against the code.** Merge duplicates that reviewers raised separately; with more than two reviewers, a peer's rationale names its own matching finding. If you are convinced a finding is wrong although the reviewers agree, ask the user whether to fix or dismiss it. Add a dismissed finding to the brief's dismissed list and to the ledger with the reason `dismissed_by_user`. If a fix needs a decision the brief does not settle, ask the user and add the answer to the brief's decisions.
6. **Round cap.** After round 3, if `Fix` is not empty, stop. Show the user the remaining findings and ask whether to run another round or hand over with them listed as not fixed.
7. **Corrections.** Otherwise present the cross-checked findings that need fixes to the user before starting the next round. Write and save the corrections in the ticket ledger. For each finding, give its location, the problem (evidence and impact), and the proposed fix, plus any answers from the user. Leave out findings that are not to be fixed.

After saving the next round's brief or corrections, use the handled terminal `EventId` to reserve the next run. Only the call that reserves the new ID returns `Action` as `launch`. Repeated or stale events cannot reserve another run. For a legacy launcher, use the saved transcript and track the next launch in the ticket ledger.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -Advance '<event ID>'
```

## 4. Re-check the findings not fixed

1. Merge duplicates across rounds.
2. Drop findings that were obviously fixed: a later round fixed the same issue as a `Fix` finding, or a later implementer summary says it addressed it.
3. Read the final code for each remaining finding. Drop those that no longer apply, and update the locations of the rest to the final code.

## 5. Handover

Give the user only what matters now that the implementation is done:

- **Changes.** What the change does and why, grouped by behavior and described as the final state. Build it from the implementer's summaries and the final code. Add one line on the checks that ran and any that could not, when that limits what was verified.
- **Decisions.** The user's decisions, the implementer's assumptions that still hold in the final code, and the implementer's open questions for the human reviewer.
- **Issues found and not fixed.** Each finding that survived section 4: location, the issue in one sentence, each reviewer's vote, and why it was not fixed (the median was a dispute, a request for evidence, or P3, it was not cross-checked, or the user dismissed it).
- **Checks for you to run.** Only when there are any: commands the instruction files reserve for the user, each with the exact command, target account and environment, the expected state change, and how to verify it.

End with one line saying the changes are uncommitted and ready to check in. Leave out the round history, findings fixed along the way, the file list, timelines, budgets, and transcripts.
