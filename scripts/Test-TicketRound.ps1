#Requires -Version 7.3
[CmdletBinding()]
param([switch]$PreferInstalled)

$ErrorActionPreference = 'Stop'
$ticketRound = Join-Path $PSScriptRoot 'Update-TicketRound.ps1'
$worker = Join-Path $PSScriptRoot 'Invoke-TicketRound.ps1'
$findings = Join-Path $PSScriptRoot 'Get-RoundFindings.ps1'
$debugReport = Join-Path $PSScriptRoot 'Get-TicketDebugReport.ps1'
$reviewScripts = Join-Path (& (Join-Path $PSScriptRoot 'Get-FeatureReviewDirectory.ps1') -PreferInstalled:$PreferInstalled) 'scripts'
. (Join-Path $reviewScripts 'ReviewRun.ps1')
$watch = Join-Path $reviewScripts 'Watch-ReviewRun.ps1'
$status = Join-Path $reviewScripts 'Get-ReviewRunStatus.ps1'
$workspace = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '..')).FullName
$tempRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
$fixture = Join-Path $tempRoot "implement-ticket-test-$([guid]::NewGuid())"
$ledger = Join-Path $fixture 'round-state.json'
$evidence = Join-Path $fixture 'evidence'
$launch = @{ Workspace = $workspace; Mode = 'implement'; Feature = 'Ticket fixture' }
$jobs = @()

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Assert-RetryRejected([string]$LedgerPath, [string]$RunId) {
    $rejected = $false
    try {
        $null = & $ticketRound -Ledger $LedgerPath -RetryLaunch $RunId
    } catch {
        $rejected = $_.Exception.Message -like 'A retry requires a recorded setup failure*'
    }
    Assert-True $rejected "Run $RunId was not rejected as unsafe to retry."
}

function New-FixtureIssue([string]$Key, [string[]]$SourceIds) {
    @{
        Key = $Key; SourceIds = $SourceIds; Status = 'new'; Location = 'fixture.ps1:3'
        Evidence = 'Triage evidence'; Impact = 'Triage impact'; ProposedFix = 'Triage fix'
        TriageNote = 'Triage reviewed the source findings.'
    }
}

try {
    $reviewDirectory = Split-Path -Parent $reviewScripts
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $reviewDirectory | ConvertFrom-Json
    $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    $repeatedStart = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence | ConvertFrom-Json
    Assert-True ($first.Action -ceq 'launch' -and $first.RunId -ceq $reconnect.RunId -and
        $reconnect.Action -ceq 'none' -and $repeatedStart.Action -ceq 'none' -and $repeatedStart.RunId -ceq $first.RunId) `
        'Reconnecting or reserving twice changed the active run.'
    $implicitStart = & $ticketRound -Ledger $ledger -Start -Workspace $workspace | ConvertFrom-Json
    Assert-True ($implicitStart.Action -ceq 'none' -and $implicitStart.RunId -ceq $first.RunId -and
        $implicitStart.EvidenceRoot -ceq $first.EvidenceRoot) 'Reconnecting without an explicit root lost the saved evidence root.'
    Assert-True ($reconnect.ReservedAt -and
        $reconnect.EvidenceRoot -ceq $evidence -and $reconnect.FeatureReviewDirectory -ceq $reviewDirectory) `
        'The first round lost its reservation time or saved paths.'

    $run = Get-ReviewRunPaths $first.RunId $first.EvidenceRoot
    $lease = Start-ReviewRun $run $launch
    try {
        Write-ReviewRunStart $run $launch
        Write-ReviewRunRecord $run 'node_start' @{ step = 'implement' }
        Assert-True ($null -eq (& $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1)) `
            'The bounded watcher woke for routine progress.'
        $progress = & $status -RunId $run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
        Assert-True ($progress.State -ceq 'running' -and $progress.Steps[0].Step -ceq 'implement') `
            'The active run lost its on-demand progress.'
        $pending = & $worker -Ledger $ledger -RunId $run.RunId -WaitSeconds 1 | ConvertFrom-Json
        Assert-True ($pending.State -ceq 'running' -and !$pending.EventId -and $pending.Transcript -ceq $run.Transcript) `
            'A bounded wait could not reattach to a live run.'
        Assert-True ($null -eq (& $worker -Ledger $ledger -RunId $run.RunId -WaitSeconds 1 -OutcomeOnly)) `
            'The notification command emitted an outcome for routine progress or a quiet timeout.'
        Assert-RetryRejected $ledger $run.RunId
        $premature = [ordered]@{
            RunId = $first.RunId; EventId = "$($first.RunId)/terminal"; Type = 'findings_ready'; Transcript = $run.Transcript
        } | ConvertTo-Json -Compress
        $rejected = $false
        try { $null = & $ticketRound -Ledger $ledger -ReceiveEvent $premature } catch { $rejected = $true }
        Assert-True $rejected 'The ticket accepted an event before Feature Review published it.'
        $unhandled = & $ticketRound -Ledger $ledger -Advance "$($first.RunId)/terminal" | ConvertFrom-Json
        Assert-True ($unhandled.Action -ceq 'none' -and $unhandled.RunId -ceq $first.RunId) 'The ticket advanced before its outcome.'

        $outputs = [ordered]@{
            implement = @{ status = 'implemented'; summary = 'Fixture complete'; assumptions = @(); questions = @() }
            review_a = @{ findings = @(foreach ($id in 'A1', 'A2') {
                @{ id = $id; priority = 'P2'; location = 'fixture.ps1:1'; evidence = 'Evidence'
                    impact = 'Impact'; proposed_fix = 'Correction' }
            }) }
            review_b = @{ findings = @(foreach ($id in 'B1', 'B2', 'B3', 'B4', 'B5') {
                @{ id = $id; priority = 'P2'; location = 'fixture.ps1:2'; evidence = 'Evidence'
                    impact = 'Impact'; proposed_fix = 'Correction' }
            }) }
            cross_check_a = @{ assessments = @(
                @{ peer_id = 'B1'; verdict = 'confirmed'; priority = 'P3'; rationale = 'Low impact' }
                @{ peer_id = 'B2'; verdict = 'disputed'; rationale = 'Disputed' }
                @{ peer_id = 'B3'; verdict = 'needs_evidence'; priority = 'P2'; rationale = 'Need a fixture'
                    evidence_to_check = 'A caller passes an empty string.'
                    if_found = 'Handle empty strings.'; if_not_found = 'Keep the existing behavior.' }
                @{ peer_id = 'B5'; verdict = 'needs_evidence'; priority = 'P3'; rationale = 'Low impact even with evidence' }
            ) }
            cross_check_b = @{ assessments = @(
                @{ peer_id = 'A1'; verdict = 'confirmed'; priority = 'P1'; rationale = 'Confirmed' }
                @{ peer_id = 'A2'; verdict = 'confirmed'; priority = 'P2'; rationale = 'Confirmed duplicate' }
            ) }
        }
        $merged = New-FixtureIssue 'merged' @('a/A1', 'a/A2')
        $merged.SuspectedFalsePositive = @{ Reason = 'Another caller may handle this.'; Evidence = 'fixture.ps1:5' }
        $issues = @($merged; foreach ($id in 'B1', 'B2', 'B3', 'B4', 'B5') { New-FixtureIssue $id "b/$id" })
        $binding = @{ binding = @{ provider = 'codex'; model = @{ requested = 'fixture-model' }; effort = 'medium' } }
        $recordedCosts = @{ cross_check_a = 0.1; cross_check_b = 0.2; triage = 0.3 }
        foreach ($step in @($outputs.Keys) + 'triage') {
            $output = if ($step -eq 'triage') { @{ issues = $issues } } else { $outputs[$step] }
            Write-ReviewRunRecord $run 'node_start' @{ step = $step; execution = $binding }
            Write-ReviewRunRecord $run 'node_complete' @{
                step = $step; output = $output; execution = $binding; cost_usd = $recordedCosts[$step]
            }
        }
        Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
    } finally {
        $lease.Dispose()
    }

    $finished = & $status -RunId $run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
    $delivered = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
    Assert-True (@($delivered).Count -eq 1 -and $finished.Event.Type -ceq 'findings_ready') 'A missed event was not recoverable.'
    $compact = & $worker -Ledger $ledger -RunId $run.RunId -OutcomeOnly
    $payload = $compact | ConvertFrom-Json
    $recorded = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True (@($compact).Count -eq 1 -and $payload.State -ceq 'terminal' -and $payload.TerminalStatus -ceq 'findings_ready' -and
        $payload.EventId -ceq $finished.Event.EventId -and $payload.Transcript -ceq $run.Transcript -and
        $payload.Completed -and !$payload.Problems.Count -and !$payload.MissingReviewOutputs.Count -and $recorded.TerminalReceivedAt) `
        'The compact return lost run evidence or the triage output.'
    $fixed = $payload.Fix[0]
    Assert-True ($payload.Fix.Count -eq 1 -and $fixed.Key -ceq 'merged' -and $fixed.Status -ceq 'new' -and
        $fixed.Outcome -ceq 'fix' -and $fixed.Priority -ceq 'P2' -and ($fixed.SourceIds -join ',') -ceq 'a/A1,a/A2' -and
        ($fixed.Votes -join ',') -ceq 'P2,P1,P2,P2' -and $fixed.Assessments[0].Reviewer -ceq 'cross_check_b' -and
        $fixed.SuspectedFalsePositive.Reason -ceq $merged.SuspectedFalsePositive.Reason -and
        $fixed.SuspectedFalsePositive.Evidence -ceq $merged.SuspectedFalsePositive.Evidence -and
        $fixed.TriageNote -ceq $merged.TriageNote) 'The merged fix lost triage fields, assessments, or votes.'
    $conditional = $payload.FixIfEvidenceFound[0]
    $check = $conditional.EvidenceChecks[0]
    Assert-True ($payload.FixIfEvidenceFound.Count -eq 1 -and $conditional.Key -ceq 'B3' -and
        $conditional.Outcome -ceq 'fix_if_evidence_found' -and $conditional.SourceIds[0] -ceq 'b/B3' -and
        ($conditional.Votes -join ',') -ceq 'P2,needs_evidence:P2' -and $conditional.EvidenceChecks.Count -eq 1 -and
        $check.SourceId -ceq 'b/B3' -and $check.Reviewer -ceq 'cross_check_a' -and $check.Priority -ceq 'P2' -and
        $check.EvidenceToCheck -ceq 'A caller passes an empty string.' -and $check.IfFound -ceq 'Handle empty strings.' -and
        $check.IfNotFound -ceq 'Keep the existing behavior.') 'The conditional correction lost its evidence check.'
    Assert-True ($payload.NotFixed.Count -eq 4 -and ($payload.NotFixed.Key -join ',') -ceq 'B1,B2,B4,B5' -and
        ($payload.NotFixed.Reason -join ',') -ceq 'low_priority,peer_disputed,not_cross_checked,peer_needs_evidence' -and
        !$payload.Discarded.Count) 'The compact return changed the not-fixed reasons or invented a discard.'
    # The pause fixtures replay the same round and compare its findings.
    $baselineSteps = @(foreach ($step in @($outputs.Keys) + 'triage') {
        @{ step = $step; output = $(if ($step -eq 'triage') { @{ issues = $issues } } else { $outputs[$step] }) }
    })
    $debug = & $debugReport -Ledger $ledger -Json | ConvertFrom-Json
    Assert-True (($debug.Steps.Step -join ',') -ceq 'implement,review_a,review_b,cross_check_a,cross_check_b,triage' -and
        $debug.Steps[-1].EstimatedUsd -eq 0.3 -and $debug.Steps[-1].CostBasis -ceq 'recorded' -and
        $debug.Runs[0].EstimatedUsd -eq 0.6 -and $debug.Totals.PipelineUsd -eq 0.6) `
        'The debug report lost triage order or cost.'
    Remove-Item -LiteralPath $run.Terminal
    $fallback = & $worker -Ledger $ledger -RunId $run.RunId
    Assert-True ($fallback -ceq $compact) 'Direct recovery did not produce the same compact return.'
    $accepted = & $ticketRound -Ledger $ledger -ReceiveEvent ($finished.Event | ConvertTo-Json -Compress) | ConvertFrom-Json
    $replayed = & $ticketRound -Ledger $ledger -ReceiveEvent $delivered | ConvertFrom-Json
    $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($accepted.Action -ceq 'handle' -and $replayed.Action -ceq 'handle' -and
        $reconnect.Event.EventId -ceq $accepted.Event.EventId -and
        $reconnect.TerminalReceivedAt -eq $recorded.TerminalReceivedAt) 'A duplicate or reconnect changed the recorded outcome.'
    $report = & $findings -Transcript $accepted.Event.Transcript -Workspace $workspace `
        -FeatureReviewDirectory $reviewDirectory | ConvertFrom-Json
    Assert-True ($report.Completed -and !$report.MissingReviewOutputs.Count -and $report.Fix.Count -eq 1 -and
        $report.Fix[0].Key -ceq 'merged') 'The event did not yield the triaged fix.'

    $jobs = @(foreach ($attempt in 1..2) {
        Start-Job -ArgumentList $ticketRound, $ledger, $accepted.Event.EventId -ScriptBlock {
            param($scriptPath, $ledgerPath, $eventId)
            & $scriptPath -Ledger $ledgerPath -Advance $eventId
        }
    })
    $advances = @(Receive-Job -Job $jobs -Wait | ConvertFrom-Json)
    $next = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($advances.Count -eq 2 -and @($advances | Where-Object Action -ceq 'launch').Count -eq 1 -and
        $next.RunId -cne $first.RunId -and !$next.Event -and $advances[0].RunId -ceq $advances[1].RunId -and
        $next.RunId -ceq $advances[0].RunId) 'Duplicate handling reserved more than one correction run.'
    Assert-True ($next.EvidenceRoot -ceq $evidence -and
        !$next.TerminalReceivedAt -and !$next.LaunchClaimedAt) 'The fix round lost its evidence root or inherited stale run state.'
    $stale = & $ticketRound -Ledger $ledger -ReceiveEvent $delivered | ConvertFrom-Json
    Assert-True ($stale.Action -ceq 'none' -and $stale.RunId -ceq $next.RunId -and !$stale.Event) `
        'A late notification replaced the next run.'

    $previousTranscript = $run.Transcript
    $previousOpenIds = @($issues | ForEach-Object SourceIds | ForEach-Object { "$($first.RunId)/$_" })
    $notFound = @{ key = 'B3'; result = 'not_found'; evidence = 'All callers reject empty strings before the call.' }
    $discardNote = 'The requested empty-string caller was not found.'
    foreach ($scenario in 'resolved', 'regressed', 'missing_triage') {
        $run = Get-ReviewRunPaths $next.RunId $next.EvidenceRoot
        $continuation = $launch.Clone()
        $continuation.Mode = 'continue'
        $continuation.ContinueFrom = $previousTranscript
        $continuation.Corrections = 'Fixture corrections'
        $lease = Start-ReviewRun $run $continuation
        try {
            Write-ReviewRunStart $run $continuation
            $implementation = $outputs.implement.Clone()
            if ($scenario -ceq 'resolved') { $implementation.evidence_results = @($notFound) }
            Write-ReviewRunRecord $run 'node_complete' @{ step = 'continue'; output = $implementation }
            foreach ($step in 'review_a', 'review_b', 'cross_check_a', 'cross_check_b') {
                $output = if ($scenario -ceq 'missing_triage' -or ($scenario -ceq 'regressed' -and
                    $step -cin @('review_a', 'cross_check_b'))) { $outputs[$step] }
                elseif ($step -like 'review_*') { @{ findings = @() } }
                else { @{ assessments = @() } }
                Write-ReviewRunRecord $run 'node_complete' @{ step = $step; output = $output }
            }
            if ($scenario -cne 'missing_triage') {
                $nextIssues = @(if ($scenario -ceq 'resolved') {
                    foreach ($issue in $issues) {
                        $continuedIssue = New-FixtureIssue $issue.Key @($issue.SourceIds | ForEach-Object { "$($first.RunId)/$_" })
                        $continuedIssue.Status = if ($issue.Key -ceq 'B1') { 'still_open' } else { 'resolved' }
                        if ($issue.Key -ceq 'B3') { $continuedIssue.TriageNote = $discardNote }
                        $continuedIssue
                    }
                } else {
                    $regressed = New-FixtureIssue 'merged' (@($merged.SourceIds | ForEach-Object { "$($first.RunId)/$_" }) + $merged.SourceIds)
                    $regressed.Status = 'regressed'
                    $regressed
                    $open = New-FixtureIssue 'B1' $previousOpenIds
                    $open.Status = 'still_open'
                    $open
                })
                Write-ReviewRunRecord $run 'node_complete' @{
                    step = 'triage'; output = @{ issues = $nextIssues }; previous_open_source_ids = $previousOpenIds
                }
            }
            Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
        } finally {
            $lease.Dispose()
        }
        $payload = & $worker -Ledger $ledger -RunId $run.RunId -OutcomeOnly | ConvertFrom-Json
        Assert-True ($payload.State -ceq 'terminal' -and $payload.TerminalStatus -ceq 'findings_ready' -and
            !$payload.MissingReviewOutputs.Count) "Continuation did not deliver findings in scenario $scenario."
        switch ($scenario) {
            'resolved' {
                $discarded = $payload.Discarded[0]
                Assert-True (!$payload.Problems.Count -and !$payload.Fix.Count -and !$payload.FixIfEvidenceFound.Count -and
                    $payload.NotFixed.Count -eq 1 -and $payload.NotFixed[0].Key -ceq 'B1' -and
                    $payload.NotFixed[0].Status -ceq 'still_open' -and
                    $payload.Discarded.Count -eq 1 -and $discarded.Key -ceq 'B3' -and
                    $discarded.SourceIds[0] -ceq "$($first.RunId)/b/B3" -and $discarded.Location -ceq 'fixture.ps1:3' -and
                    ($discarded.Votes -join ',') -ceq 'P2,needs_evidence:P2' -and $discarded.Evidence -ceq $notFound.evidence -and
                    $discarded.TriageNote -ceq $discardNote -and $payload.Implementer.EvidenceResults[0].Result -ceq 'not_found') `
                    'Resolved issues stayed open, or the discarded issue lost the evidence or triage note.'
                $previousOpenIds = @($payload.NotFixed[0].SourceIds)
            }
            'regressed' {
                Assert-True (!$payload.Problems.Count -and $payload.Fix.Count -eq 1 -and $payload.Fix[0].Key -ceq 'merged' -and
                    $payload.Fix[0].Status -ceq 'regressed' -and $payload.Fix[0].SourceIds.Count -eq 4 -and
                    !$payload.FixIfEvidenceFound.Count -and !$payload.Discarded.Count) 'The regressed issue did not reopen under its original key.'
            }
            'missing_triage' {
                Assert-True ($payload.Problems -match 'Missing triage output' -and $payload.Fix.Count -eq 2 -and
                    ($payload.Fix.Key -join ',') -ceq "$($run.RunId)/a/A1,$($run.RunId)/a/A2" -and
                    $payload.Fix[0].SourceIds[0] -ceq 'a/A1' -and !$payload.Fix[0].TriageNote -and
                    $payload.FixIfEvidenceFound.Count -eq 1 -and $payload.FixIfEvidenceFound[0].Key -ceq "$($run.RunId)/b/B3" -and
                    $payload.NotFixed.Count -eq 4 -and !$payload.Discarded.Count) 'Missing triage lost the unmerged outcomes.'
            }
        }
        $previousTranscript = $run.Transcript
        $next = & $ticketRound -Ledger $ledger -Advance $payload.EventId | ConvertFrom-Json
        Assert-True ($next.Action -ceq 'launch') "The ticket did not advance after scenario $scenario."
    }

    foreach ($outcome in 'implementer_blocked', 'failed') {
        $run = Get-ReviewRunPaths $next.RunId $next.EvidenceRoot
        $lease = Start-ReviewRun $run $launch
        try {
            Write-ReviewRunStart $run $launch
            if ($outcome -eq 'implementer_blocked') {
                Write-ReviewRunRecord $run 'node_complete' @{
                    step = 'implement'
                    output = @{ status = 'blocked'; summary = 'Fixture blocked'; assumptions = @(); questions = @('Which option?') }
                }
                Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'blocked' } -Durable
            } else {
                Write-ReviewRunFailure $run $launch 'Fixture provider failure.'
            }
        } finally {
            $lease.Dispose()
        }
        $delivered = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
        $accepted = & $ticketRound -Ledger $ledger -ReceiveEvent $delivered | ConvertFrom-Json
        Assert-True ($accepted.Action -ceq 'handle' -and $accepted.Event.Type -ceq $outcome -and
            $accepted.Event.Transcript -ceq $run.Transcript) 'The ticket lost a blocker or its evidence.'
        $payload = & $worker -Ledger $ledger -RunId $run.RunId | ConvertFrom-Json
        Assert-True ($payload.State -ceq 'terminal' -and $payload.TerminalStatus -ceq $outcome -and
            $payload.Transcript -ceq $run.Transcript -and $payload.EvidenceDirectory -ceq $run.Directory) `
            'The compact return lost the terminal status or evidence path.'
        if ($outcome -eq 'implementer_blocked') {
            Assert-True ($payload.Implementer.Questions[0] -ceq 'Which option?' -and !$payload.Fix.Count -and !$payload.FixIfEvidenceFound.Count -and
                !$payload.NotFixed.Count -and !$payload.Discarded.Count) `
                'The blocker question was not available or the empty report invented a finding.'
            $next = & $ticketRound -Ledger $ledger -Advance $accepted.Event.EventId | ConvertFrom-Json
            Assert-True ($next.Action -ceq 'launch' -and $next.RunId -cne $run.RunId -and
                $next.History[-1].RunId -ceq $run.RunId -and $next.History[-1].EventType -ceq 'implementer_blocked') `
                'The answered blocker did not reserve a retry or lost the blocked run.'
        } else {
            $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
            Assert-True ($reconnect.RunId -ceq $run.RunId -and $reconnect.Event.Message -ceq 'Fixture provider failure.') `
                'The failure was lost or reserved another run.'
            Assert-True ($payload.Message -ceq 'Fixture provider failure.' -and
                @($payload.Problems | Where-Object { $_.EndsWith($payload.Message) }).Count -and
                $payload.Reason.Class -ceq $reconnect.Event.Reason.Class -and $payload.Reason.Step -ceq 'launcher' -and
                $payload.Recoverable -cin @('fresh', 'retry') -and $payload.NextAction) `
                'The compact failure lost its actionable message or its recovery fields.'
            Remove-Item -LiteralPath $run.Transcript
            $lost = & $worker -Ledger $ledger -RunId $run.RunId | ConvertFrom-Json
            Assert-True ($lost.State -ceq 'missing_evidence' -and $lost.TerminalStatus -ceq 'failed' -and
                $lost.Problems[0].Contains($run.Transcript) -and $lost.TerminalFile -ceq $run.Terminal) `
                'Recovery did not pinpoint missing terminal evidence.'
            # The user said retry: the failed run reserves the next run once and stays in the history.
            $retried = & $ticketRound -Ledger $ledger -Advance $accepted.Event.EventId | ConvertFrom-Json
            $repeated = & $ticketRound -Ledger $ledger -Advance $accepted.Event.EventId | ConvertFrom-Json
            Assert-True ($retried.Action -ceq 'launch' -and $retried.RunId -cne $run.RunId -and
                $repeated.Action -ceq 'none' -and $repeated.RunId -ceq $retried.RunId -and !$repeated.LaunchClaimedAt -and
                $retried.History[-1].RunId -ceq $run.RunId -and $retried.History[-1].EventType -ceq 'failed' -and
                $retried.History[-1].Reason.Class -ceq $payload.Reason.Class) `
                'A failed run did not reserve one retry or lost its reason.'
        }
    }

    $fakeReview = Join-Path $fixture 'feature-review'
    $fakeScripts = Join-Path $fakeReview 'scripts'
    [void][IO.Directory]::CreateDirectory($fakeScripts)
    foreach ($name in 'ReviewRun.ps1', 'Watch-ReviewRun.ps1', 'Get-ReviewRunStatus.ps1', 'Get-ReviewRunReport.ps1', 'ReviewSession.ps1',
        'Suspend-ReviewRun.ps1') {
        Copy-Item -LiteralPath (Join-Path $reviewScripts $name) -Destination $fakeScripts
    }
    @'
param([string]$Workspace, [string]$Feature, [guid]$RunId, [string]$EvidenceRoot,
    [string]$ContinueFrom, [string]$Corrections, [string]$Base, [string]$ResumeFrom)
. (Join-Path $PSScriptRoot 'scripts/ReviewRun.ps1')
[IO.File]::AppendAllText((Join-Path $EvidenceRoot "$RunId.attempts"), "launcher called`n")
'Raw launcher output'
if ($ResumeFrom -or $Feature -cin @('pausable run', 'implementer limit')) {
    # Pause fixtures replay the saved round steps. Resume writes the steps the paused run did not finish.
    $fixtureSteps = [IO.File]::ReadAllText((Join-Path $EvidenceRoot 'pause-fixture-steps.json')) | ConvertFrom-Json
    $binding = @{ binding = @{ provider = 'codex'; model = @{ requested = 'fixture-model' }; effort = 'medium' } }
    $run = Get-ReviewRunPaths $RunId $EvidenceRoot
    $done = @()
    if ($ResumeFrom) {
        $source = Get-Content -LiteralPath $ResumeFrom | ConvertFrom-Json
        $launch = @{ Workspace = $Workspace; Mode = $source[0].mode; Feature = $source[0].feature; ResumeFrom = $ResumeFrom }
        $done = @($source | Where-Object type -eq 'node_complete' | ForEach-Object step)
    } else {
        $launch = @{ Workspace = $Workspace; Mode = 'implement'; Feature = $Feature }
    }
    $lease = Start-ReviewRun $run $launch
    try {
        Write-ReviewRunStart $run $launch
        if (Test-Path -LiteralPath (Join-Path $EvidenceRoot "$RunId.workspace-changed")) {
            Write-ReviewRunRecord $run 'workspace_changed' @{
                message = "Workspace changed since run $($source[0].workflow_id) paused. Workspace=$Workspace"
            } -Durable
        }
        if ($Feature -ceq 'implementer limit') {
            $limit = @{
                step = 'implement'; reason = 'usage_limit'; provider = 'codex'; model = 'fixture-model'
                resets_at = '2026-12-05T18:00:00.0000000Z'; message = 'Usage limit reached.'
            }
            Write-ReviewRunRecord $run 'node_start' @{ step = 'implement'; execution = $binding }
            Write-ReviewRunRecord $run 'node_failed' $limit
            Write-ReviewRunPause $run $Workspace 'implement' $limit
            return
        }
        foreach ($entry in $fixtureSteps) {
            if ($entry.step -cin $done) { continue }
            if (!$ResumeFrom -and $entry.step -like 'cross_check_*') {
                $clock = [Diagnostics.Stopwatch]::StartNew()
                while (![IO.File]::Exists($run.PauseRequest) -and $clock.Elapsed.TotalSeconds -lt 20) {
                    Start-Sleep -Milliseconds 50
                }
                if (![IO.File]::Exists($run.PauseRequest)) { throw 'The test did not pause the run.' }
                # Hold the run until the test has sent every pause request.
                $release = Join-Path $EvidenceRoot "$RunId.release-pause"
                while (![IO.File]::Exists($release) -and $clock.Elapsed.TotalSeconds -lt 40) {
                    Start-Sleep -Milliseconds 50
                }
                if (![IO.File]::Exists($release)) { throw 'The test did not release the paused run.' }
                Write-ReviewRunPause $run $Workspace 'cross_checks' @{ reason = 'user_pause'; step = 'cross_checks' }
                return
            }
            Write-ReviewRunRecord $run 'node_start' @{ step = $entry.step; execution = $binding }
            Write-ReviewRunRecord $run 'node_complete' @{ step = $entry.step; output = $entry.output; execution = $binding }
        }
        Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
    } finally {
        $lease.Dispose()
    }
    return
}
if ($Feature -ceq 'startup failure') {
    $waiting = Join-Path $EvidenceRoot "$RunId.waiting"
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (![IO.File]::Exists($waiting) -and $clock.Elapsed.TotalSeconds -lt 20) {
        Start-Sleep -Milliseconds 50
    }
    if (![IO.File]::Exists($waiting)) { throw 'The fixture never entered the watcher.' }
    throw 'Fixture startup error.'
}
$run = Get-ReviewRunPaths $RunId $EvidenceRoot
$step = if ($ContinueFrom) { 'continue' } else { 'implement' }
$launch = @{
    Workspace = $Workspace; Mode = $step; Feature = $Feature
    ContinueFrom = $ContinueFrom; Corrections = $Corrections; Base = $Base
}
$lease = Start-ReviewRun $run $launch
try {
    Write-ReviewRunStart $run $launch
    if ($Feature -ceq 'held run') {
        $release = Join-Path $EvidenceRoot "$RunId.release"
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (![IO.File]::Exists($release) -and $clock.Elapsed.TotalSeconds -lt 20) {
            Start-Sleep -Milliseconds 50
        }
        if (![IO.File]::Exists($release)) { throw 'The test did not release the launcher.' }
    }
    Write-ReviewRunRecord $run 'node_complete' @{ step = $step; output = @{ status = 'implemented' } }
    foreach ($name in 'review_a', 'review_b', 'cross_check_a', 'cross_check_b') {
        if ($name -eq 'cross_check_b' -and $Feature -ceq 'missing review') { continue }
        $key = if ($name.StartsWith('review')) { 'findings' } else { 'assessments' }
        Write-ReviewRunRecord $run 'node_complete' @{ step = $name; output = @{ $key = @() } }
    }
    Write-ReviewRunRecord $run 'node_complete' @{ step = 'triage'; output = @{ issues = @() } }
    Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
} finally {
    $lease.Dispose()
}
'@ | Set-Content -LiteralPath (Join-Path $fakeReview 'Invoke-FeatureReview.ps1')

    $ledger = Join-Path $fixture 'launch-state.json'
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $pending = & $worker -Ledger $ledger -RunId $first.RunId -WaitSeconds 1 | ConvertFrom-Json
    $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($pending.State -ceq 'awaiting_launch' -and !$reconnect.LaunchClaimedAt -and
        !(Test-Path -LiteralPath $pending.EvidenceDirectory)) 'Attach-only recovery started or claimed an undispatched run.'
    Assert-True ($null -eq (& $worker -Ledger $ledger -RunId $first.RunId -WaitSeconds 1 -OutcomeOnly)) `
        'An unclaimed reservation emitted a notification on timeout.'

    $brief = "Fixture brief`n'Quoted text' and `$literal"
    $launchJobs = @(foreach ($attempt in 1..2) {
        Start-Job -ArgumentList $worker, $ledger, $first.RunId, $brief -ScriptBlock {
            param($workerPath, $ledgerPath, $runId, $feature)
            & $workerPath -Ledger $ledgerPath -RunId $runId -Launch -Feature $feature
        }
    })
    $jobs += $launchJobs
    $launchOutput = @(Receive-Job -Job $launchJobs -Wait)
    $recovered = & $worker -Ledger $ledger -RunId $first.RunId
    $firstResult = $recovered | ConvertFrom-Json
    $record = Get-Content -LiteralPath $firstResult.LaunchRecord -Raw | ConvertFrom-Json
    $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($firstResult.TerminalStatus -ceq 'findings_ready' -and $record.Feature -ceq $brief -and
        $record.Workspace -ceq $workspace -and !$firstResult.Fix.Count -and !$firstResult.NotFixed.Count -and
        $reconnect.LaunchClaimedAt -and $launchOutput.Count -eq 1 -and $launchOutput[0] -ceq $recovered -and
        (Get-Content -LiteralPath $firstResult.LauncherLog -Raw).Contains('Raw launcher output') -and
        @(Get-Content -LiteralPath (Join-Path $evidence "$($first.RunId).attempts")).Count -eq 1) `
        'Concurrent dispatch did not return one recoverable result or invoked the launcher twice.'

    $next = & $ticketRound -Ledger $ledger -Advance $firstResult.EventId | ConvertFrom-Json
    $corrections = "A correction`nwith 'quotes'."
    $payload = & $worker -Ledger $ledger -RunId $next.RunId -Launch -Feature $brief -ContinueFrom $firstResult.Transcript `
        -Corrections $corrections -Base 'fixture-base' | ConvertFrom-Json
    $record = Get-Content -LiteralPath $payload.LaunchRecord -Raw | ConvertFrom-Json
    Assert-True ($payload.TerminalStatus -ceq 'findings_ready' -and $record.ContinueFrom -ceq $firstResult.Transcript -and
        $record.Corrections -ceq $corrections -and $record.Base -ceq 'fixture-base') 'A fix round lost its launch arguments.'
    $missing = & $ticketRound -Ledger $ledger -Advance $payload.EventId | ConvertFrom-Json
    Assert-True ($missing.History.Count -eq 2 -and $missing.History[0].RunId -ceq $first.RunId -and
        $missing.History[1].RunId -ceq $next.RunId -and $missing.History[1].EventType -ceq 'findings_ready' -and
        $missing.History[1].Transcript -ceq $payload.Transcript -and $missing.History[1].TerminalReceivedAt) `
        'The round ledger lost a finished run.'
    $failedLine = & $worker -Ledger $ledger -RunId $missing.RunId -Launch -Feature 'missing review'
    $payload = $failedLine | ConvertFrom-Json
    Assert-True ($payload.State -ceq 'terminal' -and $payload.TerminalStatus -ceq 'failed' -and
        $payload.MissingReviewOutputs -contains 'cross_check_b' -and $payload.Message.Contains('cross_check_b') -and
        (& $worker -Ledger $ledger -RunId $missing.RunId -OutcomeOnly) -ceq $failedLine) `
        'An incomplete review did not identify the missing cross-check.'

    # Retry after a failure. The ticket ledger saves launch arguments by run ID. The session ends after
    # -Advance, so a new session finds the failed run in History and launches the reservation with
    # that run's saved arguments.
    $savedArguments = @{ $missing.RunId = @{ Feature = 'missing review' } }
    $null = & $ticketRound -Ledger $ledger -Advance $payload.EventId
    $state = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    $failedRun = $state.History[-1]
    Assert-True (!$state.Event -and !$state.LaunchClaimedAt -and $failedRun.EventType -ceq 'failed' -and
        $failedRun.RunId -ceq $missing.RunId -and !$savedArguments.ContainsKey($state.RunId)) `
        'The retry reservation is not an unclaimed run after the failed run.'
    $retryArguments = $savedArguments[$failedRun.RunId]
    $retryLine = & $worker -Ledger $ledger -RunId $state.RunId -Launch @retryArguments
    $again = & $worker -Ledger $ledger -RunId $state.RunId -Launch @retryArguments
    $retryResult = $retryLine | ConvertFrom-Json
    $retryRecord = Get-Content -LiteralPath $retryResult.LaunchRecord -Raw | ConvertFrom-Json
    Assert-True ($retryResult.State -ceq 'terminal' -and $retryResult.TerminalStatus -ceq 'failed' -and
        $retryRecord.Feature -ceq 'missing review' -and !$again -and
        @(Get-Content -LiteralPath (Join-Path $evidence "$($state.RunId).attempts")).Count -eq 1) `
        'The retry reservation did not launch once with the failed run''s arguments.'

    $ledger = Join-Path $fixture 'process-wait-state.json'
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $startInfo = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($arg in '-NoProfile', '-File', $worker, '-Ledger', $ledger, '-RunId', $first.RunId, '-Launch', '-Feature', 'held run') {
        $startInfo.ArgumentList.Add($arg)
    }
    $process = [Diagnostics.Process]::Start($startInfo)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $run = Get-ReviewRunPaths $first.RunId $evidence
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (![IO.File]::Exists($run.Launch) -and !$process.HasExited -and $clock.Elapsed.TotalSeconds -lt 10) {
            Start-Sleep -Milliseconds 50
        }
        Assert-True ([IO.File]::Exists($run.Launch) -and !$process.WaitForExit(250)) 'The bounded process wait did not expire.'

        $cancellation = [Threading.CancellationTokenSource]::new()
        try {
            $wait = $process.WaitForExitAsync($cancellation.Token)
            $cancellation.Cancel()
            $interrupted = $false
            try { $wait.GetAwaiter().GetResult() } catch [OperationCanceledException] { $interrupted = $true }
            Assert-True ($interrupted -and !$process.HasExited) 'Interrupting the wait also stopped the launcher.'
        } finally {
            $cancellation.Dispose()
        }

        [IO.File]::WriteAllText((Join-Path $evidence "$($first.RunId).release"), '')
        Assert-True ($process.WaitForExit(10000)) 'Reattaching to the same process did not return its result.'
        $output = $stdout.GetAwaiter().GetResult().TrimEnd()
        $payload = $output | ConvertFrom-Json
        Assert-True ($process.ExitCode -eq 0 -and !$stderr.GetAwaiter().GetResult() -and $output -notmatch '[\r\n]' -and
            $payload.RunId -ceq $first.RunId -and $payload.TerminalStatus -ceq 'findings_ready' -and
            $payload.Transcript -ceq $run.Transcript -and $payload.TerminalFile -ceq $run.Terminal -and
            (& $worker -Ledger $ledger -RunId $first.RunId -OutcomeOnly) -ceq $output -and
            @(Get-Content -LiteralPath (Join-Path $evidence "$($first.RunId).attempts")).Count -eq 1) `
            'The same process did not deliver one recoverable result after timeout and interruption.'
    } finally {
        if (!$process.HasExited) { $process.Kill(); $process.WaitForExit() }
        $process.Dispose()
    }

    # Release the failing launcher only after attach has entered the Feature Review wait.
    Copy-Item -LiteralPath $watch -Destination (Join-Path $fakeScripts 'Watch-ReviewRunFixture.ps1')
    @'
param([guid]$RunId, [string]$EvidenceRoot, [int]$TimeoutSeconds)
[IO.File]::WriteAllText((Join-Path $EvidenceRoot "$RunId.waiting"), '')
& (Join-Path $PSScriptRoot 'Watch-ReviewRunFixture.ps1') @PSBoundParameters
'@ | Set-Content -LiteralPath (Join-Path $fakeScripts 'Watch-ReviewRun.ps1')

    $ledger = Join-Path $fixture 'startup-state.json'
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $startupJob = Start-Job -ArgumentList $worker, $ledger, $first.RunId -ScriptBlock {
        param($workerPath, $ledgerPath, $runId)
        & $workerPath -Ledger $ledgerPath -RunId $runId -Launch -Feature 'startup failure'
    }
    $jobs += $startupJob
    $attemptsFile = Join-Path $evidence "$($first.RunId).attempts"
    $ready = [Diagnostics.Stopwatch]::StartNew()
    while (![IO.File]::Exists($attemptsFile) -and $ready.Elapsed.TotalSeconds -lt 10) {
        Start-Sleep -Milliseconds 50
    }
    Assert-True ([IO.File]::Exists($attemptsFile)) 'The startup fixture did not enter the launcher.'
    $waitSeconds = 10
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $recovered = & $worker -Ledger $ledger -RunId $first.RunId -WaitSeconds $waitSeconds -OutcomeOnly
    $payload = $recovered | ConvertFrom-Json
    $clock.Stop()
    Assert-True ($clock.Elapsed.TotalSeconds -lt $waitSeconds) `
        "Attach waited $($clock.Elapsed.TotalSeconds) seconds after an early launcher exit with a $waitSeconds second bound."
    $launchOutput = @(Receive-Job -Job $startupJob -Wait)
    $duplicate = & $worker -Ledger $ledger -RunId $first.RunId -Launch -Feature $brief
    $launchRecord = Join-Path $evidence "$($first.RunId)/launch.json"
    $launcherLog = Join-Path $evidence "$($first.RunId).coordination/launcher.log"
    Assert-True ($payload.State -ceq 'launch_failed' -and $payload.LaunchRecord -ceq $launchRecord -and
        $payload.LauncherLog -ceq $launcherLog -and $payload.Message.Contains($launchRecord) -and
        $payload.Message.Contains($launcherLog) -and ![IO.File]::Exists($launchRecord) -and
        $payload.Problems[0] -ceq 'Fixture startup error.' -and !$duplicate -and
        $launchOutput.Count -eq 1 -and $launchOutput[0] -ceq $recovered -and
        (Get-Content -LiteralPath $payload.LauncherLog -Raw).Contains('Fixture startup error.') -and
        @(Get-Content -LiteralPath $attemptsFile).Count -eq 1) `
        'A startup failure lost its log or allowed the reservation to launch again.'
    Assert-RetryRejected $ledger $first.RunId

    $ledger = Join-Path $fixture 'preflight-state.json'
    $badRoot = Join-Path $fixture 'evidence-file'
    [IO.File]::WriteAllText($badRoot, 'This file occupies the evidence root.')
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $badRoot `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $launchOutput = & $worker -Ledger $ledger -RunId $first.RunId -Launch -Feature $brief
    $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    $recovered = & $worker -Ledger $ledger -RunId $first.RunId -OutcomeOnly
    $payload = $recovered | ConvertFrom-Json
    Assert-True (!$reconnect.LaunchClaimedAt -and $reconnect.LaunchFailure.Path -ceq $badRoot -and
        $launchOutput -ceq $recovered -and
        $payload.State -ceq 'launch_failed' -and $payload.Message.Contains($badRoot) -and $payload.Message.Contains($ledger) -and
        $payload.Problems[0] -and $payload.Problems[0] -ceq $reconnect.LaunchFailure.Error -and [IO.File]::Exists($badRoot)) `
        'An evidence root that is a file was claimed or lost its persisted setup failure.'
    Remove-Item -LiteralPath $badRoot
    $duplicate = & $ticketRound -Ledger $ledger -ClaimLaunch $first.RunId | ConvertFrom-Json
    Assert-True ($duplicate.Action -ceq 'none' -and $duplicate.LaunchFailure.Error -ceq $reconnect.LaunchFailure.Error) `
        'A repeated dispatch replaced a recorded preflight failure.'
    $retry = & $ticketRound -Ledger $ledger -RetryLaunch $first.RunId | ConvertFrom-Json
    Assert-True ($retry.Action -ceq 'launch' -and $retry.RunId -cne $first.RunId -and !$retry.LaunchFailure -and
        $retry.Workspace -ceq $workspace -and $retry.EvidenceRoot -ceq $badRoot -and
        $retry.FeatureReviewDirectory -ceq $first.FeatureReviewDirectory) `
        'Retrying a repaired preflight did not preserve the ticket settings.'
    $payload = & $worker -Ledger $ledger -RunId $retry.RunId -Launch -Feature $brief | ConvertFrom-Json
    $savedRetry = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($payload.TerminalStatus -ceq 'findings_ready' -and $savedRetry.RetriedLaunches.Count -eq 1 -and
        $savedRetry.RetriedLaunches[0].RunId -ceq $first.RunId -and
        $savedRetry.RetriedLaunches[0].LaunchFailure.Error -ceq $reconnect.LaunchFailure.Error) `
        'The fresh run did not finish or lost the failed preflight.'

    $ledger = Join-Path $fixture 'setup-state.json'
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $blockedPath = Join-Path $evidence "$($first.RunId).coordination"
    [IO.File]::WriteAllText($blockedPath, 'This file occupies the coordination directory.')
    $waiting = Join-Path $evidence "$($first.RunId).waiting"
    $setupJob = Start-Job -ArgumentList $worker, $ledger, $first.RunId, $brief, $waiting -ScriptBlock {
        param($workerPath, $ledgerPath, $runId, $feature, $waitingPath)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (![IO.File]::Exists($waitingPath) -and $clock.Elapsed.TotalSeconds -lt 15) {
            Start-Sleep -Milliseconds 50
        }
        if (![IO.File]::Exists($waitingPath)) { throw 'The setup fixture never entered the watcher.' }
        & $workerPath -Ledger $ledgerPath -RunId $runId -Launch -Feature $feature
    }
    $jobs += $setupJob
    $notification = & $worker -Ledger $ledger -RunId $first.RunId -WaitSeconds 15 -OutcomeOnly
    $null = Receive-Job -Job $setupJob -Wait
    $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    $recovered = & $worker -Ledger $ledger -RunId $first.RunId -OutcomeOnly
    $payload = $notification | ConvertFrom-Json
    Assert-True ($reconnect.LaunchClaimedAt -and $reconnect.LaunchFailure.Path -ceq $blockedPath -and
        $notification -ceq $recovered -and $payload.State -ceq 'launch_failed' -and
        $payload.Message.Contains($blockedPath) -and $payload.Message.Contains($ledger) -and
        $payload.Problems[0] -and $payload.Problems[0] -ceq $reconnect.LaunchFailure.Error -and
        ![IO.File]::Exists($payload.LauncherExit) -and ![IO.File]::Exists((Join-Path $evidence "$($first.RunId).attempts"))) `
        'A post-claim setup failure could not be recovered from the ledger alone.'

    $retryJobs = @(foreach ($attempt in 1..2) {
        Start-Job -ArgumentList $ticketRound, $ledger, $first.RunId -ScriptBlock {
            param($scriptPath, $ledgerPath, $runId)
            & $scriptPath -Ledger $ledgerPath -RetryLaunch $runId
        }
    })
    $jobs += $retryJobs
    $retries = @(Receive-Job -Job $retryJobs -Wait | ConvertFrom-Json)
    $staleRetry = & $ticketRound -Ledger $ledger -RetryLaunch $first.RunId | ConvertFrom-Json
    $oldClaim = & $ticketRound -Ledger $ledger -ClaimLaunch $first.RunId | ConvertFrom-Json
    $archived = $staleRetry.RetriedLaunches[0]
    Assert-True ($retries.Count -eq 2 -and @($retries | Where-Object Action -ceq 'launch').Count -eq 1 -and
        $retries[0].RunId -ceq $retries[1].RunId -and $staleRetry.RunId -ceq $retries[0].RunId -and
        $staleRetry.RunId -cne $first.RunId -and $staleRetry.Action -ceq 'none' -and $oldClaim.Action -ceq 'none' -and
        !$staleRetry.LaunchClaimedAt -and $staleRetry.RetriedLaunches.Count -eq 1 -and $archived.RunId -ceq $first.RunId -and
        $archived.LaunchFailure.Path -ceq $blockedPath -and $archived.LaunchRecord -ceq $payload.LaunchRecord -and
        $archived.LauncherLog -ceq $payload.LauncherLog -and [IO.File]::Exists($blockedPath)) `
        'Concurrent or stale retries changed the reservation or lost the original evidence.'

    $ledger = Join-Path $fixture 'interrupted-state.json'
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $claim = & $ticketRound -Ledger $ledger -ClaimLaunch $first.RunId | ConvertFrom-Json
    $wrongOwner = & $ticketRound -Ledger $ledger -FailLaunch $first.RunId -ClaimId ([guid]::NewGuid().ToString('D')) `
        -FailurePath $evidence -FailureError 'Competing launch owner' | ConvertFrom-Json
    $staleFailure = & $ticketRound -Ledger $ledger -FailLaunch ([guid]::NewGuid().ToString('D')) -ClaimId $claim.LaunchClaimId `
        -FailurePath $evidence -FailureError 'Stale run' | ConvertFrom-Json
    Assert-True (!$wrongOwner.LaunchFailure -and !$staleFailure.LaunchFailure) `
        'A stale run or competing launch owner recorded a setup failure.'
    $pending = & $worker -Ledger $ledger -RunId $first.RunId | ConvertFrom-Json
    $unconfirmed = & $worker -Ledger $ledger -RunId $first.RunId -WaitSeconds 1 -OutcomeOnly | ConvertFrom-Json
    Assert-True ($unconfirmed.State -ceq 'launch_unconfirmed' -and $unconfirmed.LaunchClaimedAt -eq $claim.LaunchClaimedAt -and
        $unconfirmed.Message.Contains('may still be starting') -and $unconfirmed.Message.Contains($ledger) -and
        $unconfirmed.Message.Contains($pending.LaunchRecord) -and $unconfirmed.Message.Contains($pending.LauncherLog)) `
        'An interrupted claim did not notify with its timestamp and evidence paths.'
    Assert-RetryRejected $ledger $first.RunId
    & $worker -Ledger $ledger -RunId $first.RunId -Launch -Feature $brief
    Assert-True ($claim.Action -ceq 'claimed' -and $pending.State -ceq 'awaiting_launch' -and
        !(Test-Path -LiteralPath (Join-Path $evidence "$($first.RunId).attempts"))) `
        'A disconnect between claiming and starting the launcher allowed a second launch.'

    $ledger = Join-Path $fixture 'three-reviewer-state.json'
    $reserved = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $reviewDirectory | ConvertFrom-Json
    $run = Get-ReviewRunPaths $reserved.RunId $reserved.EvidenceRoot
    $lease = Start-ReviewRun $run $launch
    try {
        Write-ReviewRunStart $run $launch -ReviewerLetters @('a', 'b', 'c')
        $outputs = [ordered]@{
            implement = @{ status = 'implemented'; summary = 'Fixture complete'; assumptions = @(); questions = @() }
        }
        foreach ($letter in 'c', 'b', 'a') {
            $outputs["review_$letter"] = @{ findings = @(
                @{ id = "$($letter.ToUpperInvariant())1"; priority = 'P2'; location = 'fixture.ps1:1'
                    evidence = 'Evidence'; impact = 'Impact'; proposed_fix = 'Correction' }
            ) }
        }
        $outputs.cross_check_c = @{ assessments = @(
            @{ peer_id = 'a/A1'; verdict = 'confirmed'; priority = 'P2'; rationale = 'Confirmed' }
            @{ peer_id = 'b/B1'; verdict = 'confirmed'; priority = 'P3'; rationale = 'Low impact' }
        ) }
        $outputs.cross_check_b = @{ assessments = @(
            @{ peer_id = 'a/A1'; verdict = 'confirmed'; priority = 'P1'; rationale = 'High impact' }
            @{ peer_id = 'c/C1'; verdict = 'disputed'; rationale = 'Disputed' }
        ) }
        $outputs.cross_check_a = @{ assessments = @(
            @{ peer_id = 'b/B1'; verdict = 'needs_evidence'; priority = 'P2'; rationale = 'Need a fixture'
                evidence_to_check = 'A caller passes an empty string.'
                if_found = 'Handle empty strings.'; if_not_found = 'Keep the existing behavior.' }
            @{ peer_id = 'c/C1'; verdict = 'disputed'; rationale = 'Disputed' }
        ) }
        $outputs.triage = @{ issues = @(
            New-FixtureIssue 'fix' 'a/A1'
            New-FixtureIssue 'conditional' 'b/B1'
            New-FixtureIssue 'disputed' 'c/C1'
        ) }
        foreach ($step in $outputs.Keys) {
            Write-ReviewRunRecord $run 'node_start' @{ step = $step; execution = $binding }
            Write-ReviewRunRecord $run 'node_complete' @{ step = $step; output = $outputs[$step]; execution = $binding }
        }
        Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
    } finally {
        $lease.Dispose()
    }

    $payload = & $worker -Ledger $ledger -RunId $run.RunId -OutcomeOnly | ConvertFrom-Json
    Assert-True ($payload.Completed -and !$payload.Problems.Count -and !$payload.MissingReviewOutputs.Count -and
        $payload.Fix.Count -eq 1 -and $payload.FixIfEvidenceFound.Count -eq 1 -and $payload.NotFixed.Count -eq 1) `
        'Three reviewers did not produce all three triaged outcomes.'
    $fixed = $payload.Fix[0]
    Assert-True ($fixed.Key -ceq 'fix' -and $fixed.Priority -ceq 'P2' -and
        ($fixed.Votes -join ',') -ceq 'P2,P1,P2' -and
        ($fixed.Assessments.Reviewer -join ',') -ceq 'cross_check_b,cross_check_c' -and
        ($fixed.Assessments.Verdict -join ',') -ceq 'confirmed,confirmed') 'The fix lost votes or peer assessments.'
    $conditional = $payload.FixIfEvidenceFound[0]
    Assert-True ($conditional.Key -ceq 'conditional' -and $conditional.Priority -ceq 'P2' -and
        ($conditional.Votes -join ',') -ceq 'P2,needs_evidence:P2,P3' -and
        ($conditional.Assessments.Reviewer -join ',') -ceq 'cross_check_a,cross_check_c' -and
        ($conditional.Assessments.Verdict -join ',') -ceq 'needs_evidence,confirmed') `
        'The conditional fix lost votes or peer assessments.'
    $disputed = $payload.NotFixed[0]
    Assert-True ($disputed.Key -ceq 'disputed' -and $disputed.Priority -ceq 'dispute' -and
        $disputed.Reason -ceq 'peer_disputed' -and ($disputed.Votes -join ',') -ceq 'P2,dispute,dispute' -and
        ($disputed.Assessments.Reviewer -join ',') -ceq 'cross_check_a,cross_check_b' -and
        ($disputed.Assessments.Verdict -join ',') -ceq 'disputed,disputed') `
        'The disputed issue lost its median, reason, votes, or peer assessments.'
    $debug = & $debugReport -Ledger $ledger -Json | ConvertFrom-Json
    $stepOrder = $debug.Steps.Step -join ','
    Assert-True ($stepOrder -ceq 'implement,review_a,review_b,review_c,cross_check_a,cross_check_b,cross_check_c,triage') `
        "Unexpected debug step order '$stepOrder'."

    # Pause during the reviews, then resume. The resumed round yields the findings of the round without a pause.
    [IO.File]::WriteAllText((Join-Path $evidence 'pause-fixture-steps.json'), (ConvertTo-Json -InputObject $baselineSteps -Depth 20))
    $baseline = $compact | ConvertFrom-Json
    $ledger = Join-Path $fixture 'pause-state.json'
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $notLaunched = & $worker -Ledger $ledger -RunId $first.RunId -Pause | ConvertFrom-Json
    Assert-True ($notLaunched.Result -ceq 'not_launched') 'A pause before launch did not report that nothing runs.'
    $pauseJob = Start-Job -ArgumentList $worker, $ledger, $first.RunId -ScriptBlock {
        param($workerPath, $ledgerPath, $runId)
        & $workerPath -Ledger $ledgerPath -RunId $runId -Launch -Feature 'pausable run'
    }
    $jobs += $pauseJob
    $run = Get-ReviewRunPaths $first.RunId $evidence
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (![IO.File]::Exists($run.Launch) -and $clock.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 50 }
    $requested = & $worker -Ledger $ledger -RunId $first.RunId -Pause | ConvertFrom-Json
    $again = & $worker -Ledger $ledger -RunId $first.RunId -Pause | ConvertFrom-Json
    [IO.File]::WriteAllText((Join-Path $evidence "$($first.RunId).release-pause"), '')
    $pausedLine = @(Receive-Job -Job $pauseJob -Wait)
    $paused = $pausedLine[0] | ConvertFrom-Json
    $afterEnd = & $worker -Ledger $ledger -RunId $first.RunId -Pause | ConvertFrom-Json
    Assert-True ($requested.Result -ceq 'requested' -and $again.Result -ceq 'already_requested' -and
        $afterEnd.Result -ceq 'ended' -and $pausedLine.Count -eq 1) 'A repeated or late pause changed the run.'
    Assert-True ($paused.State -ceq 'terminal' -and $paused.TerminalStatus -ceq 'paused' -and
        $paused.Reason.Class -ceq 'user_pause' -and $paused.Recoverable -ceq 'resume' -and
        $paused.NextPhase -ceq 'cross_checks' -and $paused.NextAction.Contains('-ResumeFrom') -and
        ($paused.SavedSteps -join ',') -ceq 'implement,review_a,review_b' -and
        ($paused.Reviewers.Status -join ',') -ceq 'active,active' -and !$paused.Fix.Count) `
        'The paused round lost its reason, next phase, saved steps, or reviewers.'

    # A pause sent right after the claim waits until the launcher creates the run directory.
    $lateLedger = Join-Path $fixture 'late-pause-state.json'
    $late = & $ticketRound -Ledger $lateLedger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $null = & $ticketRound -Ledger $lateLedger -ClaimLaunch $late.RunId
    $latePause = Start-Job -ArgumentList $worker, $lateLedger, $late.RunId -ScriptBlock {
        param($workerPath, $ledgerPath, $runId)
        & $workerPath -Ledger $ledgerPath -RunId $runId -Pause
    }
    $jobs += $latePause
    Start-Sleep -Seconds 2
    $lateRun = Get-ReviewRunPaths $late.RunId $evidence
    $lease = Start-ReviewRun $lateRun $launch
    try {
        $lateResult = @(Receive-Job -Job $latePause -Wait) | ConvertFrom-Json
        Assert-True ($lateResult.Result -ceq 'requested' -and [IO.File]::Exists($lateRun.PauseRequest)) `
            'A pause sent before the run directory existed was dropped.'
    } finally {
        $lease.Dispose()
    }
    $neverLedger = Join-Path $fixture 'never-started-state.json'
    $never = & $ticketRound -Ledger $neverLedger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $null = & $ticketRound -Ledger $neverLedger -ClaimLaunch $never.RunId
    $neverResult = & $worker -Ledger $neverLedger -RunId $never.RunId -Pause -PauseWaitSeconds 1 | ConvertFrom-Json
    Assert-True ($neverResult.Result -ceq 'not_started') 'A claim whose launcher never started did not report not_started.'

    # A new coordinator session rebuilds the resume from the round ledger alone.
    $state = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($state.Event.Type -ceq 'paused' -and $state.RunId -ceq $first.RunId) 'The ledger lost the paused event.'
    $resumed = & $ticketRound -Ledger $ledger -Advance $state.Event.EventId | ConvertFrom-Json
    $stale = & $ticketRound -Ledger $ledger -Advance $state.Event.EventId | ConvertFrom-Json
    $source = $resumed.History[-1]
    Assert-True ($resumed.Action -ceq 'launch' -and $stale.Action -ceq 'none' -and $stale.RunId -ceq $resumed.RunId -and
        $source.RunId -ceq $first.RunId -and $source.EventType -ceq 'paused' -and $source.Reason.Class -ceq 'user_pause' -and
        $source.NextPhase -ceq 'cross_checks' -and $source.Transcript -ceq $run.Transcript) `
        'The paused run did not reserve one resume or lost its reason in the history.'
    $rejected = $false
    try {
        $null = & $worker -Ledger $ledger -RunId $resumed.RunId -Launch -ResumeFrom $source.Transcript -ContinueFrom $source.Transcript `
            -Corrections 'Not allowed'
    } catch { $rejected = $true }
    Assert-True $rejected 'A resume accepted continue arguments.'
    $rejected = $false
    try {
        $null = & $worker -Ledger $ledger -RunId $resumed.RunId -Launch -ResumeFrom (Join-Path $fixture 'missing.jsonl')
    } catch { $rejected = $_.Exception.Message -like 'Cannot resume from*' }
    try {
        $null = & $worker -Ledger $ledger -RunId $resumed.RunId -Launch -ResumeFrom $baseline.Transcript
        $rejected = $false
    } catch { $rejected = $rejected -and $_.Exception.Message -like 'Cannot resume from*' }
    $unclaimed = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($rejected -and $unclaimed.RunId -ceq $resumed.RunId -and !$unclaimed.LaunchClaimedAt -and !$unclaimed.LaunchFailure) `
        'A missing or completed transcript claimed the reservation.'
    $finished = & $worker -Ledger $ledger -RunId $resumed.RunId -Launch -ResumeFrom $source.Transcript | ConvertFrom-Json
    $record = Get-Content -LiteralPath $finished.LaunchRecord -Raw | ConvertFrom-Json
    Assert-True ($finished.TerminalStatus -ceq 'findings_ready' -and $record.ResumeFrom -ceq $source.Transcript -and
        !$finished.Problems.Count -and $finished.RunId -ceq $resumed.RunId -and $finished.RoundId -ceq $first.RunId -and
        ($finished.SavedSteps -join ',') -ceq 'implement,review_a,review_b,cross_check_a,cross_check_b,triage') `
        'The resumed round did not finish from where it stopped.'
    foreach ($list in 'Fix', 'FixIfEvidenceFound', 'NotFixed', 'Discarded') {
        Assert-True ((ConvertTo-Json -InputObject @($finished.$list) -Depth 20 -Compress) -ceq
            (ConvertTo-Json -InputObject @($baseline.$list) -Depth 20 -Compress)) "The resumed round changed $list."
    }
    $debug = & $debugReport -Ledger $ledger -Json | ConvertFrom-Json
    Assert-True ($debug.Runs.Count -eq 2 -and $debug.Runs[0].Outcome -ceq 'paused' -and
        $debug.Runs[0].StopReason.Class -ceq 'user_pause' -and $debug.Runs[0].NextPhase -ceq 'cross_checks' -and
        $debug.Runs[1].ResumedFrom -ceq $first.RunId -and
        ($debug.Steps.Step -join ',') -ceq 'implement,review_a,review_b,cross_check_a,cross_check_b,triage' -and
        ($debug.Steps.Run -join ',') -ceq '1,1,1,2,2,2') 'The debug report lost the paused or resumed run.'
    $markdown = & $debugReport -Ledger $ledger
    Assert-True ($markdown.Contains('resumes run 1') -and $markdown.Contains('paused (user_pause at cross_checks, next cross_checks)')) `
        'The debug tables did not show the pause and the resume.'

    # The next round cites the resumed round's source IDs with its round ID, the first run of the round.
    $next = & $ticketRound -Ledger $ledger -Advance $finished.EventId | ConvertFrom-Json
    $run = Get-ReviewRunPaths $next.RunId $evidence
    $continuation = $launch.Clone()
    $continuation.Mode = 'continue'
    $continuation.ContinueFrom = $finished.Transcript
    $continuation.Corrections = 'Fixture corrections'
    $carried = New-FixtureIssue 'merged' @($finished.Fix[0].SourceIds | ForEach-Object { "$($finished.RoundId)/$_" })
    $openIds = @($carried.SourceIds)
    $carried.Status = 'still_open'
    $lease = Start-ReviewRun $run $continuation
    try {
        Write-ReviewRunStart $run $continuation
        Write-ReviewRunRecord $run 'node_complete' @{ step = 'continue'; output = $outputs.implement }
        foreach ($step in 'review_a', 'review_b') { Write-ReviewRunRecord $run 'node_complete' @{ step = $step; output = @{ findings = @() } } }
        foreach ($step in 'cross_check_a', 'cross_check_b') {
            Write-ReviewRunRecord $run 'node_complete' @{ step = $step; output = @{ assessments = @() } }
        }
        Write-ReviewRunRecord $run 'node_complete' @{
            step = 'triage'; output = @{ issues = @($carried) }; previous_open_source_ids = $openIds
        }
        Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
    } finally {
        $lease.Dispose()
    }
    $continued = & $worker -Ledger $ledger -RunId $run.RunId -OutcomeOnly | ConvertFrom-Json
    Assert-True ($continued.TerminalStatus -ceq 'findings_ready' -and !$continued.Problems.Count -and
        $continued.RoundId -ceq $run.RunId -and $continued.Fix.Count -eq 1 -and $continued.Fix[0].Key -ceq 'merged' -and
        $continued.Fix[0].Status -ceq 'still_open') 'A carried issue from a resumed round did not resolve by its round ID.'

    # A usage limit pauses the implementer while the coordinator is gone. The resume session follows
    # SKILL.md: it recovers the unhandled paused event, resumes without waiting, and after another lost
    # session launches the stranded reservation without a second -Advance.
    $ledger = Join-Path $fixture 'limit-state.json'
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $null = & $worker -Ledger $ledger -RunId $first.RunId -Launch -Feature 'implementer limit'
    $state = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    $limited = & $worker -Ledger $ledger -RunId $state.RunId -OutcomeOnly | ConvertFrom-Json
    Assert-True ($limited.TerminalStatus -ceq 'paused' -and $limited.Reason.Class -ceq 'usage_limit' -and
        $limited.Reason.Step -ceq 'implement' -and $limited.Reason.Provider -ceq 'codex' -and
        $limited.Reason.Model -ceq 'fixture-model' -and $limited.Reason.ResetsAt -and $limited.Recoverable -ceq 'resume' -and
        $limited.NextPhase -ceq 'implement' -and $limited.NextAction.Contains('after') -and !$limited.SavedSteps.Count) `
        'The implementer usage limit lost its reason, reset time, or next phase.'
    $state = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($state.Event.Type -ceq 'paused' -and $state.Event.EventId -ceq $limited.EventId) `
        'The recovered paused event is not the active event.'
    $pausedEventId = $state.Event.EventId
    $reserved = & $ticketRound -Ledger $ledger -Advance $pausedEventId | ConvertFrom-Json
    # The session ended between the reservation and the launch. The next resume session finds an
    # unclaimed reservation after the paused run. Another -Advance reserves nothing.
    $resumed = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    $again = & $ticketRound -Ledger $ledger -Advance $pausedEventId | ConvertFrom-Json
    Assert-True ($reserved.Action -ceq 'launch' -and !$resumed.Event -and !$resumed.LaunchClaimedAt -and
        $resumed.RunId -ceq $reserved.RunId -and $resumed.History[-1].EventType -ceq 'paused' -and
        $again.Action -ceq 'none' -and $again.RunId -ceq $reserved.RunId) `
        'The ledger did not keep one unclaimed reservation after the paused run.'
    [IO.File]::WriteAllText((Join-Path $evidence "$($resumed.RunId).workspace-changed"), '')
    $finished = & $worker -Ledger $ledger -RunId $resumed.RunId -Launch -ResumeFrom $resumed.History[-1].Transcript | ConvertFrom-Json
    Assert-True ($finished.TerminalStatus -ceq 'findings_ready' -and
        @($finished.Problems | Where-Object { $_.StartsWith("Workspace changed since run $($first.RunId) paused.") }).Count -eq 1 -and
        $finished.Fix.Count -eq $baseline.Fix.Count) 'The resume lost the workspace change or the findings.'

    # Three reviewers with one absent: the round goes on and keeps the absent votes.
    $limit = @{
        step = 'review_c'; reason = 'usage_limit'; provider = 'claude'; model = 'fixture-model'
        resets_at = '2026-12-05T18:00:00.0000000Z'; message = 'Usage limit reached.'
    }
    $ledger = Join-Path $fixture 'absent-state.json'
    $reserved = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $reviewDirectory | ConvertFrom-Json
    $run = Get-ReviewRunPaths $reserved.RunId $reserved.EvidenceRoot
    $lease = Start-ReviewRun $run $launch
    try {
        Write-ReviewRunStart $run $launch '' @('a', 'b', 'c')
        foreach ($entry in $baselineSteps) {
            if ($entry.step -eq 'cross_check_a') {
                Write-ReviewRunRecord $run 'node_start' @{ step = 'review_c'; execution = $binding }
                Write-ReviewRunRecord $run 'reviewer_absent' ($limit + @{ letter = 'c' }) -Durable
                Write-ReviewRunRecord $run 'node_failed' $limit
            }
            Write-ReviewRunRecord $run 'node_start' @{ step = $entry.step; execution = $binding }
            Write-ReviewRunRecord $run 'node_complete' @{ step = $entry.step; output = $entry.output; execution = $binding }
        }
        Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
    } finally {
        $lease.Dispose()
    }
    $payload = & $worker -Ledger $ledger -RunId $run.RunId -OutcomeOnly | ConvertFrom-Json
    $absent = $payload.Reviewers | Where-Object Status -ceq 'absent'
    Assert-True ($payload.TerminalStatus -ceq 'findings_ready' -and !$payload.MissingReviewOutputs.Count -and
        ($payload.Reviewers.Letter -join ',') -ceq 'a,b,c' -and @($absent).Count -eq 1 -and $absent.Letter -ceq 'c' -and
        $absent.Step -ceq 'review_c' -and $absent.Reason.Class -ceq 'usage_limit' -and $absent.Reason.ResetsAt -and
        @($payload.Problems | Where-Object { $_.StartsWith('Reviewer c absent at review_c (usage_limit).') }).Count -eq 1) `
        'The round with an absent reviewer lost the reviewer or its reset time.'
    $fixed = $payload.Fix[0]
    Assert-True ($fixed.Key -ceq 'merged' -and @($fixed.Votes -ceq 'absent').Count -ge 1 -and
        @($fixed.Assessments | Where-Object { $_.Reviewer -ceq 'cross_check_c' }).Verdict -ceq 'absent' -and
        @($fixed.Assessments | Where-Object Reviewer -ceq 'cross_check_c').Count -eq @($fixed.SourceIds).Count) `
        'The absent reviewer lost its absent vote or verdict.'
    $debug = & $debugReport -Ledger $ledger -Json | ConvertFrom-Json
    Assert-True ($debug.Runs[0].AbsentReviewers.Count -eq 1 -and $debug.Runs[0].AbsentReviewers[0].Letter -ceq 'c' -and
        $debug.Runs[0].AbsentReviewers[0].Step -ceq 'review_c' -and $debug.Runs[0].AbsentReviewers[0].ResetsAt) `
        'The debug report lost the absent reviewer.'

    # Fewer than two reviewers left: the round pauses and retries the reviews phase on resume. The
    # coordinator exited before the pause reached the round ledger, so a resume session finds a claimed
    # run with no event and checks it at once.
    $limit.step = 'review_b'
    $ledger = Join-Path $fixture 'too-few-state.json'
    $reserved = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $reviewDirectory | ConvertFrom-Json
    $null = & $ticketRound -Ledger $ledger -ClaimLaunch $reserved.RunId
    $run = Get-ReviewRunPaths $reserved.RunId $reserved.EvidenceRoot
    $lease = Start-ReviewRun $run $launch
    try {
        Write-ReviewRunStart $run $launch
        foreach ($entry in $baselineSteps | Where-Object { $_.step -cin @('implement', 'review_a') }) {
            Write-ReviewRunRecord $run 'node_start' @{ step = $entry.step; execution = $binding }
            Write-ReviewRunRecord $run 'node_complete' @{ step = $entry.step; output = $entry.output; execution = $binding }
        }
        Write-ReviewRunRecord $run 'node_start' @{ step = 'review_b'; execution = $binding }
        Write-ReviewRunRecord $run 'reviewer_absent' ($limit + @{ letter = 'b' }) -Durable
        Write-ReviewRunRecord $run 'node_failed' $limit
        Write-ReviewRunPause $run $workspace 'reviews' $limit
    } finally {
        $lease.Dispose()
    }
    $state = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True (!$state.Event -and $state.LaunchClaimedAt) 'The fixture did not leave a claimed run without an event.'
    $payload = & $worker -Ledger $ledger -RunId $state.RunId -WaitSeconds 0 | ConvertFrom-Json
    Assert-True ($payload.TerminalStatus -ceq 'paused' -and $payload.Reason.Class -ceq 'usage_limit' -and
        $payload.Reason.Step -ceq 'review_b' -and $payload.Reason.Provider -ceq 'claude' -and $payload.Recoverable -ceq 'resume' -and
        $payload.NextPhase -ceq 'reviews' -and ($payload.Reviewers.Status -join ',') -ceq 'active,absent' -and
        ($payload.SavedSteps -join ',') -ceq 'implement,review_a') 'Losing one of two reviewers did not pause the round.'

    # A round paused twice: the second segment links to the first. A missing first segment leaves the
    # reservation unclaimed, and restoring it lets the same reservation launch.
    $ledger = Join-Path $fixture 'chain-state.json'
    $reserved = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence `
        -FeatureReviewDirectory $fakeReview | ConvertFrom-Json
    $segments = @()
    $previous = $null
    foreach ($attempt in 1..2) {
        $segment = Get-ReviewRunPaths ([guid]::NewGuid()) $evidence
        $segmentLaunch = $launch.Clone()
        if ($previous) { $segmentLaunch.ResumeFrom = $previous }
        $lease = Start-ReviewRun $segment $segmentLaunch
        try {
            Write-ReviewRunStart $segment $segmentLaunch
            Write-ReviewRunPause $segment $workspace 'implement' @{ reason = 'user_pause'; step = 'implement' }
        } finally {
            $lease.Dispose()
        }
        $segments += $segment
        $previous = $segment.Transcript
    }
    $hidden = "$($segments[0].Transcript).hidden"
    Move-Item -LiteralPath $segments[0].Transcript -Destination $hidden
    $rejected = $false
    try {
        $null = & $worker -Ledger $ledger -RunId $reserved.RunId -Launch -ResumeFrom $segments[1].Transcript
    } catch { $rejected = $_.Exception.Message.Contains($segments[0].Transcript) }
    $unclaimed = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($rejected -and !$unclaimed.LaunchClaimedAt -and !$unclaimed.LaunchFailure) `
        'A missing earlier segment did not stop the resume before the claim.'
    Move-Item -LiteralPath $hidden -Destination $segments[0].Transcript
    $chained = & $worker -Ledger $ledger -RunId $reserved.RunId -Launch -ResumeFrom $segments[1].Transcript | ConvertFrom-Json
    Assert-True ($chained.TerminalStatus -ceq 'findings_ready' -and $chained.RoundId -ceq $segments[0].RunId) `
        'The restored round did not resume from its second segment.'

    'Ticket round integration tests passed.'
} finally {
    foreach ($job in $jobs) { Remove-Job -Job $job -Force }
    if ([IO.Path]::GetDirectoryName($fixture) -eq $tempRoot -and [IO.Path]::GetFileName($fixture) -like 'implement-ticket-test-*' -and
        [IO.Directory]::Exists($fixture)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
