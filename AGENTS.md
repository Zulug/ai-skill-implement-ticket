# Implement ticket

This repository contains the implement-ticket skill. It plans a ticket, uses feature-review to implement and review it, and hands over the uncommitted changes for human review.

- [SKILL.md](SKILL.md) defines the workflow run by the coordinating agent.
- [scripts/Get-RoundFindings.ps1](scripts/Get-RoundFindings.ps1) routes one round's findings into `Fix`, `FixIfEvidenceFound`, `NotFixed`, and `Discarded`.
- [scripts/Update-TicketRound.ps1](scripts/Update-TicketRound.ps1) reserves run IDs, records the active run's terminal event, and keeps finished runs in `History`.
- [scripts/Get-TicketDebugReport.ps1](scripts/Get-TicketDebugReport.ps1) prints the debug report: runs, steps with effort and requests, the coordinating session's usage, and costs. It reads files only.

## README

[README.md](README.md) holds the requirements and the flow. Reflect every change to this repository there. Agents can decide the details marked [ID] (implementation detail) and [D] (debug). The requirements and the rest of the flow change only at the user's request or by the user's decision.

## Dogfooding

Use the existing development checkout under `C:\Develop`, beside the Feature Review checkout. Keep both existing folder names. The resolver also supports new Feature Review checkouts beside implement-ticket.

Dogfooding runs use the existing installed checkouts under `C:\Users\User\.agents\skills`. Claude Code accesses them through the links in `C:\Users\User\.claude\skills`. Treat the installed copies as read-only. The user commits and pushes from the dev clones, then updates the installed copies with `git pull`.

## PowerShell compatibility

Keep scripts compatible with PowerShell 7.3 or later, the launcher's minimum. The coordinating session runs them in `pwsh`. `Get-RoundFindings.ps1` runs feature-review's `scripts/Get-ReviewRunReport.ps1` in the same process.

## Report contract with feature-review

`scripts/Get-RoundFindings.ps1` consumes JSON from feature-review's `scripts/Get-ReviewRunReport.ps1`. It runs the report with `-IncludeContinuation` and reads `RunId`, `RoundId`, `Completed`, `Transcript`, `Problems`, `MissingReviewOutputs`, `Implementer`, `Reviewers`, `Steps`, `Findings`, and `Resolved`. The whole `Implementer` object passes through unchanged. The round loop uses `Status` and `Questions`. The handover uses `Summary`, `Assumptions`, and `Questions`. `Implementer.EvidenceResults` contains `Key`, `Result` (`found` or `not_found`), and `Evidence`.

Each open finding carries `Key`, `SourceIds`, `Location`, `Evidence`, `Impact`, `ProposedFix`, `Priority`, `Votes`, `Assessments`, `Status`, `TriageNote`, `SuspectedFalsePositive`, and `Outcome`. Feature Review reports the votes and peer assessments for the configured reviewers. Missing triage is reported in `Problems` and returns unmerged findings in the same shape. Conditional findings carry `EvidenceChecks` with `SourceId`, `Reviewer`, `EvidenceToCheck`, `IfFound`, `IfNotFound`, and `Priority`.

Feature Review owns the fix rule under "Priority of a finding" in its `docs/multi-reviewer-design.md`. The consumer uses `Outcome` to route `fix` to `Fix`, `fix_if_evidence_found` to `FixIfEvidenceFound`, and `not_fixed` to `NotFixed`. `SuspectedFalsePositive` is informational. A resolved issue goes into `Discarded` when its `Key` matches a `not_found` result. The entry carries the resolved issue's key, source IDs, location, votes and triage note, and the implementer's evidence.

`Reviewers` passes through unchanged. Each entry has `Letter`, `Provider`, `Model`, `Status` (`active` or `absent`), `Reason`, and `Step`. An absent reviewer's peer votes and assessment verdicts are `absent`. They pass through unchanged in every list, and Feature Review's medians exclude them. `SavedSteps` lists the names in `Steps`. `RoundId` is the first run of a paused and resumed round. Later rounds qualify this round's source IDs with it.

`scripts/Invoke-TicketRound.ps1` reads the terminal event. Its `Type` is `findings_ready`, `implementer_blocked`, `failed`, or `paused`. Failed and paused events carry `Reason` (`Class`, `Step`, and when available `Provider`, `Model`, `LimitWindow`, `ResetsAt`, `Message`), `Recoverable` (`resume`, `retry`, or `fresh`), and `NextAction`. A paused event has reason class `user_pause` or `usage_limit`, `Recoverable: resume`, and `NextPhase`. The helper passes these four fields into its compact result. It requests a pause with feature-review's `scripts/Suspend-ReviewRun.ps1 -RunId -EvidenceRoot` and resumes with `Invoke-FeatureReview.ps1 -ResumeFrom <paused transcript>` and a new run ID. Before the claim, it checks only that the transcript and each earlier segment linked by `resume_from` in its `workflow_start` record exist and end with `type: workflow_paused`. A changed workspace on resume appears in `Problems`.

Changes to the report contract or fix rule need a matching change in feature-review. Agents in a pipeline run edit only this workspace. If your change affects the report contract or fix rule, name the matching feature-review change in your summary or questions. The user makes it in a separate run in the feature-review repository.

## Verification and workspace rules

Use these checks for the files you change.

- Parse every changed `.ps1` with `[System.Management.Automation.Language.Parser]::ParseFile` under `pwsh` and check the parse errors.
- Run `pwsh -NoProfile -File scripts/Test-TicketRound.ps1` when changing round coordination. It uses local fixtures and the sibling Feature Review watcher.
- If useful, run `scripts/Get-RoundFindings.ps1` read-only with a Feature Review PowerShell transcript and its original workspace. New runs save transcripts under `$HOME/.feature-review/runs`.

Agents leave paid checks to the user. List any applicable checks in your response for the user to run.

For a user-authorized dogfooding run, use the installed Feature Review launcher for every round. The user can authorize the run through a skill invocation or a request in an existing session.

Preserve unrelated edits. Never commit, push, stash, create or switch branches, or change the base revision.

## Writing

Use plain, short sentences in `SKILL.md`, docs, and comments. Describe the final state. Leave the history of the change to Git.
