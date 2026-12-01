---
name: implement-ticket
description: Implement a ticket, task, or bug completely and leave it ready for human review. Plans the work, settles every open decision with the user, has a worker run the feature-review skill to implement and review it, loops fixes and reviews until no finding the reviewers' median vote rates P0–P2 remains, asks the user how to proceed when fixes stop making progress, and hands over the changes, decisions, and unfixed findings. Use when the user asks to implement, fix, or complete a ticket, task, or bug end to end, or invokes implement-ticket.
---

# Implement ticket

Take a ticket to an uncommitted change that is ready for human review. Two actors run it:

- **The coordinator** (this session) plans, settles decisions with the user, picks the findings to fix, and hands over.
- **The worker** runs the feature-review skill for each round and returns its result. It loads only that skill.

The coordinator never runs feature-review's scripts or reads its run files. It uses only the result the worker returns. Never name or assume a provider or model; say "the implementer" and "the reviewers".

## Ground rules

- Never commit, check in, stash, shelve, push, or switch branches. Preserve unrelated uncommitted changes.
- Code changes come from the implementer, through feature-review.
- Keep one active Feature Review run. Reattach to the active run when its outcome is unknown.
- Never poll the worker or a script. Start the work, end the turn, and continue when the result arrives.
- Never run commands the workspace's instruction files reserve for the user, such as commands that change accounts, spend currency, or consume entitlements. List them in the handover instead.
- Keep a JSON ticket ledger and the round ledger in a folder outside the workspace, such as `$HOME/.implement-ticket/<ticket>/`, so they survive context compaction. The ticket ledger holds the brief, decisions, dismissed and open findings, corrections, and the worker session.

## Modes

Release is the default. Debug runs exactly the same steps and adds traces: ask the worker for feature-review's debug mode, save each round's full findings, timings, and token counts in the ticket ledger, and show every finding in detail as progress. Use debug only when the user asks for it.

## 1. Understand the ticket

1. Read the ticket. For a Jira key or link, read the issue and its comments with the Atlassian tools. Otherwise use the user's text.
2. Find the workspace root: the Plastic workspace root containing `.plastic`, or the git repository's top level.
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

### Reserve the run

Reserve run 1 after plan approval:

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' -Ledger '<round-state.json>' -Start -Workspace '<root>'
```

It returns `RunId` and `ContinueFrom`. Only the call that creates a reservation returns `Action: launch`. Calling it with only `-Ledger` reads the current state.

### Send the round to the worker

Write the round message:

```text
Use the feature-review skill in <release|debug> mode. Return its result for a calling agent.
Workspace: <root>
Run ID: <RunId>

<Round 1:>
Implement this brief:
<brief>

<Later rounds:>
Continue from run <ContinueFrom> with these corrections:
<corrections>
The original brief, which the reviewers check the changes against:
<brief>
Open findings from earlier runs to re-check:
<open findings, or none>

<Return instruction for the host, below.>
```

Deliver it in the way the host supports:

- **Host with subagents that report back (Claude Code):** start the worker as a background subagent with the round message, and end the return instruction with "End your turn with the result as your final message." Send later rounds to the same subagent.
- **Host without them (Codex):** start the worker as its own session, then end the turn:

  ```bash
  pwsh -NoProfile -File '<skill dir>/scripts/Send-SessionMessage.ps1' -Provider codex \
    -Workspace '<root>' -MessageFile '<round message file>' -Log '<ledger folder>/worker.jsonl'
  ```

  The return instruction is: "Write the result to `<ledger folder>/result-<RunId>.json`. Then run `pwsh -NoProfile -File '<skill dir>/scripts/Send-SessionMessage.ps1' -Provider codex -Session '<coordinator session>' -Workspace '<root>' -MessageFile '<ledger folder>/result-<RunId>.json'` and end your turn." The coordinator session is `$CODEX_THREAD_ID`. Send later rounds with the same command and `-Session '<worker session>'`. The new session uses the user's Codex configuration, which must let it run `pwsh` and the provider CLIs.

Save the worker session ID once it is known: the subagent ID, or the `SessionId` the command returns. Pass `-PreviousSessionId` when a new worker replaces the saved one.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -SessionRunId '<RunId>' -SubagentSessionId '<worker session>'
```

If the result is lost, such as after a disconnect, ask the saved worker to attach to the same run ID. If the worker is gone, start a new one with the same round message. feature-review attaches to a run ID that already started instead of starting another.

### Handle the result

Record the result first. Ignore it if the action is `stale`.

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' \
  -Ledger '<round-state.json>' -Complete '<RunId>' -Status '<result Status>'
```

1. **Failed.** Stop. Give the user the `Message` and `Problems`, and ask how to proceed. Reserve another run only after their decision, with `-AfterFailure`.
2. **Implementer blocked.** Give its summary and ask the user its questions. Add the answers to the corrections, and run the next round.
3. **Progress.** In release, give one line: the round and the number of findings by priority. Present questions that need a user decision separately.
4. **Fix list.** The findings whose `Priority` is P0–P2, except those the user dismissed. Save the other findings and the `EarlierFindings` that are still open as the open findings.
5. **Done?** If the fix list is empty, go to the handover.
6. **Review the fix list** with your own judgment. When a finding looks wrong or needs a decision the brief does not settle, ask the user. Add a dismissed finding to the brief's dismissed list, and add a decision to the brief's decisions.
7. **Round cap.** After round 3, if the fix list is not empty, ask the user whether to run another round or hand over with those findings listed as open.
8. **Corrections.** For each finding to fix, give its location, evidence, impact, proposed fix, and any answers from the user. Save them in the ticket ledger.

Then reserve the next run and send it to the same worker:

```bash
pwsh -NoProfile -File '<skill dir>/scripts/Update-TicketRound.ps1' -Ledger '<round-state.json>' -Advance '<RunId>'
```

## 4. Handover

Give the user only what matters now that the implementation is done:

- **Changes.** What the change does and why, grouped by behavior and described as the final state. Build it from the implementer's summaries and the final code. Add one line on the checks that ran and any that could not, when that limits what was verified.
- **Decisions.** The user's decisions, the implementer's assumptions that still hold, and the implementer's open questions for the human reviewer.
- **Open findings.** Each open finding from the last result: location, the issue in one sentence, each reviewer's vote, and why it was not fixed (a dispute, a request for evidence, P3, not cross-checked, the round cap, or the user dismissed it).
- **Checks for you to run.** Only when there are any: commands the instruction files reserve for the user, each with the exact command, target account and environment, the expected state change, and how to verify it.

Leave out the round history, findings fixed along the way, the file list, timelines, budgets, and transcripts.

## Debug info

Only in debug mode, or when the user asks: report all findings by round from the ticket ledger, including those fixed, with their IDs, votes, and disposition. Give the run IDs, the UTC times of each dispatch and result, and the coordinator and worker token counts where the host reports them. Mark unavailable counters as unreported. Ask the worker for feature-review's debug protocol of a run for its timeline and provider usage.
