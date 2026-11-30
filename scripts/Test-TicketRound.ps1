#Requires -Version 7.3
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ticketRound = Join-Path $PSScriptRoot 'Update-TicketRound.ps1'
$findings = Join-Path $PSScriptRoot 'Get-RoundFindings.ps1'
$reviewScripts = Join-Path (& (Join-Path $PSScriptRoot 'Get-FeatureReviewDirectory.ps1')) 'scripts'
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

try {
    $first = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence | ConvertFrom-Json
    $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    $repeatedStart = & $ticketRound -Ledger $ledger -Start -Workspace $workspace -EvidenceRoot $evidence | ConvertFrom-Json
    Assert-True ($first.Action -ceq 'launch' -and $first.RunId -ceq $reconnect.RunId -and
        $reconnect.Action -ceq 'none' -and $repeatedStart.Action -ceq 'none' -and $repeatedStart.RunId -ceq $first.RunId) `
        'Reconnecting or reserving twice changed the active run.'
    $implicitStart = & $ticketRound -Ledger $ledger -Start -Workspace $workspace | ConvertFrom-Json
    Assert-True ($implicitStart.Action -ceq 'none' -and $implicitStart.RunId -ceq $first.RunId -and
        $implicitStart.EvidenceRoot -ceq $first.EvidenceRoot) 'Reconnecting without an explicit root lost the saved evidence root.'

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
            review_a = @{ findings = @(@{ id = 'A1'; priority = 'P2'; location = 'fixture.ps1:1'; evidence = 'Evidence'
                    impact = 'Impact'; proposed_fix = 'Correction' }) }
            review_b = @{ findings = @() }
            cross_check_a = @{ assessments = @() }
            cross_check_b = @{ assessments = @(@{ peer_id = 'A1'; verdict = 'confirmed'; priority = 'P1'; rationale = 'Confirmed' }) }
        }
        foreach ($step in $outputs.Keys) {
            Write-ReviewRunRecord $run 'node_complete' @{ step = $step; output = $outputs[$step] }
        }
        Write-ReviewRunRecord $run 'workflow_complete' @{ status = 'completed' } -Durable
    } finally {
        $lease.Dispose()
    }

    $finished = & $status -RunId $run.RunId -EvidenceRoot $evidence | ConvertFrom-Json
    $delivered = & $watch -RunId $run.RunId -EvidenceRoot $evidence -TimeoutSeconds 1
    Assert-True (@($delivered).Count -eq 1 -and $finished.Event.Type -ceq 'findings_ready') 'A missed event was not recoverable.'
    $accepted = & $ticketRound -Ledger $ledger -ReceiveEvent ($finished.Event | ConvertTo-Json -Compress) | ConvertFrom-Json
    $replayed = & $ticketRound -Ledger $ledger -ReceiveEvent $delivered | ConvertFrom-Json
    $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
    Assert-True ($accepted.Action -ceq 'handle' -and $replayed.Action -ceq 'handle' -and
        $reconnect.Event.EventId -ceq $accepted.Event.EventId) 'A duplicate or reconnect lost the outcome before it was handled.'
    $report = & $findings -Transcript $accepted.Event.Transcript -Workspace $workspace | ConvertFrom-Json
    Assert-True ($report.Completed -and !$report.MissingReviewOutputs.Count -and $report.Fix.Count -eq 1 -and
        $report.Fix[0].Priority -ceq 'P2') 'The event did not yield the cross-checked finding at its median priority.'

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
    $stale = & $ticketRound -Ledger $ledger -ReceiveEvent $delivered | ConvertFrom-Json
    Assert-True ($stale.Action -ceq 'none' -and $stale.RunId -ceq $next.RunId -and !$stale.Event) `
        'A late notification replaced the next run.'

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
        if ($outcome -eq 'implementer_blocked') {
            $report = & $findings -Transcript $accepted.Event.Transcript -Workspace $workspace | ConvertFrom-Json
            Assert-True ($report.Implementer.Questions[0] -ceq 'Which option?') 'The blocker question was not available.'
            $next = & $ticketRound -Ledger $ledger -Advance $accepted.Event.EventId | ConvertFrom-Json
            Assert-True ($next.Action -ceq 'launch' -and $next.RunId -cne $run.RunId) 'The answered blocker did not reserve a retry.'
        } else {
            $rejected = $false
            try { $null = & $ticketRound -Ledger $ledger -Advance $accepted.Event.EventId } catch { $rejected = $true }
            $reconnect = & $ticketRound -Ledger $ledger | ConvertFrom-Json
            Assert-True ($rejected -and $reconnect.RunId -ceq $run.RunId -and
                $reconnect.Event.Message -ceq 'Fixture provider failure.') 'The failure was lost or reserved another run.'
        }
    }

    'Ticket round integration tests passed.'
} finally {
    foreach ($job in $jobs) { Remove-Job -Job $job -Force }
    if ([IO.Path]::GetDirectoryName($fixture) -eq $tempRoot -and [IO.Path]::GetFileName($fixture) -like 'implement-ticket-test-*' -and
        [IO.Directory]::Exists($fixture)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
