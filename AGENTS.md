# Implement ticket

This repository contains the implement-ticket skill. It plans a ticket, uses archon-review to implement and review it, and hands over the uncommitted changes for human review.

- [SKILL.md](SKILL.md) defines the workflow run by the coordinating agent.
- [scripts/Get-RoundFindings.ps1](scripts/Get-RoundFindings.ps1) classifies one round's findings into `Fix` and `NotFixed` using the fix rule.
- [scripts/Update-TicketRound.ps1](scripts/Update-TicketRound.ps1) reserves run IDs and records the active run's terminal event.

## Dogfooding

Develop in `C:\Develop\implement-ticket`, with archon-review cloned beside it at `C:\Develop\archon-review`. Do not rename either folder: `scripts/Get-RoundFindings.ps1` resolves the report through `..\..\archon-review` relative to its own script folder.

Dogfooding runs use the installed copies in `C:\Users\User\.agents\skills\implement-ticket` and `C:\Users\User\.agents\skills\archon-review`. Claude Code accesses them through the links in `C:\Users\User\.claude\skills`. Treat the installed copies as read-only. The user commits and pushes from the dev clones, then updates the installed copies with `git pull`.

## PowerShell compatibility

Keep scripts compatible with PowerShell 7.3 or later, the launcher's minimum. The coordinating session runs them in `pwsh`. `Get-RoundFindings.ps1` runs archon-review's `scripts/Get-ArchonRunReport.ps1` in the same process.

## Report contract with archon-review

`scripts/Get-RoundFindings.ps1` consumes JSON from archon-review's `scripts/Get-ArchonRunReport.ps1`. It reads `RunId`, `Completed`, `Transcript`, `Problems`, `MissingReviewOutputs`, `Implementer`, and `Findings`. The whole `Implementer` object is part of the contract and passes through unchanged. The round loop uses `Status` and `Questions`. The handover uses `Summary`, `Assumptions`, and `Questions`.

For each finding in the current two-reviewer report, the consumer reads `Origin`, `AssessedBy`, `Id`, `Location`, `Evidence`, `Impact`, `ProposedFix`, `ProposedPriority`, `Verdict`, `PeerPriority`, and `PeerRationale`. The consumer also accepts findings with a precomputed `Priority`. For that shape it reads `Key`, `Location`, `Evidence`, `Impact`, `ProposedFix`, `Priority`, `Votes`, and `Assessments`.

The fix rule is defined under "Priority of a finding" in archon-review's `docs/multi-reviewer-design.md`, and implemented in `scripts/Get-RoundFindings.ps1` and `SKILL.md`: a finding is fixed when the median of its votes is P0–P2.

Changes to the report contract or fix rule need a matching change in archon-review. Agents in a pipeline run edit only this workspace. If your change affects the report contract or fix rule, name the matching archon-review change in your summary or questions. The user makes it in a separate run in the archon-review repository.

## Verification and workspace rules

Use these checks for the files you change.

- Parse every changed `.ps1` with `[System.Management.Automation.Language.Parser]::ParseFile` under `pwsh` and check the parse errors.
- Run `pwsh -NoProfile -File scripts/Test-TicketRound.ps1` when changing round coordination. It uses local fixtures and the sibling Archon watcher.
- If useful, run `scripts/Get-RoundFindings.ps1` read-only with an existing archon-review run's `-Transcript` and the original `-Workspace`. Transcripts of runs against a dev clone are in `C:\Users\User\.archon\workspaces\_folder\<folder name>\logs\*.jsonl`. Their workspace is `C:\Develop\<folder name>`.

Agents leave paid checks to the user. No agent may start Archon runs, invoke `Invoke-ArchonReview.ps1` from either copy, run archon-review's `scripts/Resume-*.ps1` runners, or use a provider CLI. List any applicable checks in your response for the user to run.

As an exception to the paid-check rule, a session coordinating a user-authorized pipeline run against this workspace uses the installed launcher at `C:\Users\User\.agents\skills\archon-review\Invoke-ArchonReview.ps1`, never the dev clone's launcher or runners, for every round. The user can authorize the run through a skill invocation or a request in an existing session.

Preserve unrelated edits. Never commit, push, stash, create or switch branches, or change the base revision.

## Writing

Use plain, short sentences in `SKILL.md`, docs, and comments. Describe the final state. Leave the history of the change to Git.
