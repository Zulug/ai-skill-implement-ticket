# Implement ticket

This repository contains the implement-ticket skill. It plans a ticket, uses feature-review to implement and review it, and hands over the uncommitted changes for human review.

- [SKILL.md](SKILL.md) defines the workflow of the coordinator and the worker.
- [scripts/Update-TicketRound.ps1](scripts/Update-TicketRound.ps1) reserves run IDs and records each run's result.
- [scripts/Send-SessionMessage.ps1](scripts/Send-SessionMessage.ps1) starts or resumes a provider CLI session in its own process. It is the only way to start the worker.
- [scripts/Wait-TicketResult.ps1](scripts/Wait-TicketResult.ps1) waits for the worker's result file in a coordinator's monitor tool.

## README

[README.md](README.md) holds the requirements and the flow. Reflect every change to this repository there. Agents can decide the details marked [ID] (implementation detail) and [D] (debug). The requirements and the rest of the flow change only at the user's request or by the user's decision.

## Dogfooding

Runs and tests use the skills installed in the host's skill folder and find them by name. A test runner installs the copies under test there before it starts the agent. Nothing resolves a development checkout by its location.

Use the existing development checkout under `C:\Develop`. Dogfooding runs use the existing installed checkouts under `C:\Users\User\.agents\skills`. Claude Code accesses them through the links in `C:\Users\User\.claude\skills`. Treat the installed copies as read-only. The user commits and pushes from the dev clones, then updates the installed copies with `git pull`.

## PowerShell compatibility

Keep scripts compatible with PowerShell 7.3 or later. The coordinating session runs them in `pwsh`.

## Contract with feature-review

implement-ticket uses feature-review only through the skill and the result its `SKILL.md` defines. It never runs feature-review's scripts or reads its run files. The fix rule is implement-ticket's own: fix a finding when its `Priority`, the median of the reviewers' votes, is P0–P2.

## Verification and workspace rules

Use these checks for the files you change.

- Parse every changed `.ps1` with `[System.Management.Automation.Language.Parser]::ParseFile` under `pwsh` and check the parse errors.
- Run `pwsh -NoProfile -File scripts/Test-TicketRound.ps1` when changing round coordination. It uses local fixtures and a fake provider CLI.

For a user-authorized dogfooding run, use the installed feature-review skill for every round. The user can authorize the run through a skill invocation or a request in an existing session.

Preserve unrelated edits. Never commit, push, stash, create or switch branches, or change the base revision.

## Writing

Use plain, short sentences in `SKILL.md`, docs, and comments. Describe the final state. Leave the history of the change to Git.
