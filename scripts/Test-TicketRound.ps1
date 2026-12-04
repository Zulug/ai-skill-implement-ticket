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
            $rejected = $false
            try { $null = & $ticketRound -Ledger $ledger -Advance $accepted.Event.EventId } catch { $rejected = $true }
            $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
            Assert-True ($rejected -and $reconnect.RunId -ceq $run.RunId -and
                $reconnect.Event.Message -ceq 'Fixture provider failure.') 'The failure was lost or reserved another run.'
            Assert-True ($payload.Message -ceq 'Fixture provider failure.' -and $payload.Problems -contains $payload.Message) `
                'The compact failure lost its actionable message.'
            Remove-Item -LiteralPath $run.Transcript
            $lost = & $worker -Ledger $ledger -RunId $run.RunId | ConvertFrom-Json
            Assert-True ($lost.State -ceq 'missing_evidence' -and $lost.TerminalStatus -ceq 'failed' -and
                $lost.Problems[0].Contains($run.Transcript) -and $lost.TerminalFile -ceq $run.Terminal) `
                'Recovery did not pinpoint missing terminal evidence.'
        }
    }

    $fakeReview = Join-Path $fixture 'feature-review'
    $fakeScripts = Join-Path $fakeReview 'scripts'
    [void][IO.Directory]::CreateDirectory($fakeScripts)
    foreach ($name in 'ReviewRun.ps1', 'Watch-ReviewRun.ps1', 'Get-ReviewRunStatus.ps1', 'Get-ReviewRunReport.ps1', 'ReviewSession.ps1') {
        Copy-Item -LiteralPath (Join-Path $reviewScripts $name) -Destination $fakeScripts
    }
    @'
param([string]$Workspace, [string]$Feature, [guid]$RunId, [string]$EvidenceRoot,
    [string]$ContinueFrom, [string]$Corrections, [string]$Base)
. (Join-Path $PSScriptRoot 'scripts/ReviewRun.ps1')
[IO.File]::AppendAllText((Join-Path $EvidenceRoot "$RunId.attempts"), "launcher called`n")
'Raw launcher output'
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

    'Ticket round integration tests passed.'
} finally {
    foreach ($job in $jobs) { Remove-Job -Job $job -Force }
    if ([IO.Path]::GetDirectoryName($fixture) -eq $tempRoot -and [IO.Path]::GetFileName($fixture) -like 'implement-ticket-test-*' -and
        [IO.Directory]::Exists($fixture)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
