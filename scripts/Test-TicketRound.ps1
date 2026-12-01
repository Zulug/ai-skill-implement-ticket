#Requires -Version 7.3
# Local fixtures for round coordination. They use a fake provider CLI and call no paid service.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ticketRound = Join-Path $PSScriptRoot 'Update-TicketRound.ps1'
$sendMessage = Join-Path $PSScriptRoot 'Send-SessionMessage.ps1'
$workspace = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '..')).FullName
$tempRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
$fixture = Join-Path $tempRoot "implement-ticket-test-$([guid]::NewGuid())"
$ledger = Join-Path $fixture 'round-state.json'

function Assert-True([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Assert-Rejected([scriptblock]$Action, [string]$Pattern, [string]$Message) {
    $text = try { & $Action; $null } catch { $_.Exception.Message }
    Assert-True ($text -like $Pattern) "$Message Got: $text"
}

function Invoke-Round([hashtable]$Arguments) {
    & $ticketRound -Ledger $ledger @Arguments | ConvertFrom-Json
}

try {
    Assert-Rejected { Invoke-Round @{} } 'Reserve the first round*' 'A ledger without -Start was accepted.'

    # Only the call that creates the reservation returns launch. Repeated starts and reads return the same run.
    $first = Invoke-Round @{ Start = $true; Workspace = $workspace }
    $again = Invoke-Round @{ Start = $true; Workspace = $workspace }
    $read = Invoke-Round @{}
    Assert-True ($first.Action -ceq 'launch' -and $again.Action -ceq 'none' -and $read.RunId -ceq $first.RunId -and
        $again.RunId -ceq $first.RunId -and !$first.ContinueFrom) 'A repeated start reserved another run.'
    Assert-Rejected { Invoke-Round @{ Start = $true; Workspace = $fixture } } 'Use the workspace saved*' 'Another workspace was accepted.'

    # The worker session is saved once. A replacement must name the session it replaces.
    $null = Invoke-Round @{ SessionRunId = $first.RunId; SubagentSessionId = 'worker-1' }
    $null = Invoke-Round @{ SessionRunId = $first.RunId; SubagentSessionId = 'worker-1' }
    Assert-Rejected { Invoke-Round @{ SessionRunId = $first.RunId; SubagentSessionId = 'worker-2' } } 'The worker session changed*' 'A silent session replacement was accepted.'
    $replaced = Invoke-Round @{ SessionRunId = $first.RunId; SubagentSessionId = 'worker-2'; PreviousSessionId = 'worker-1' }
    Assert-True ($replaced.SubagentSessionId -ceq 'worker-2') 'The replacement session was not saved.'

    # A result can be handled again, but it cannot advance before it arrives or change once recorded.
    Assert-Rejected { Invoke-Round @{ Advance = $first.RunId } } 'Advance only from the active run*' 'A run advanced before its result.'
    $done = Invoke-Round @{ Complete = $first.RunId; Status = 'findings_ready' }
    $repeat = Invoke-Round @{ Complete = $first.RunId; Status = 'findings_ready' }
    Assert-True ($done.Action -ceq 'handle' -and $repeat.Action -ceq 'handle' -and $done.Status -ceq 'findings_ready') 'The result was not recorded.'
    Assert-Rejected { Invoke-Round @{ Complete = $first.RunId; Status = 'failed' } } '*already ended*' 'A recorded result changed.'

    # The next run continues the first run's implementer. A stale result is ignored.
    $second = Invoke-Round @{ Advance = $first.RunId }
    Assert-True ($second.Action -ceq 'launch' -and $second.RunId -cne $first.RunId -and $second.ContinueFrom -ceq $first.RunId -and
        $second.SubagentSessionId -ceq 'worker-2' -and !$second.Status) 'The next run was not reserved from the first.'
    Assert-Rejected { Invoke-Round @{ Advance = $first.RunId } } 'Advance only from the active run*' 'A stale result advanced again.'
    Assert-True ((Invoke-Round @{ Complete = $first.RunId; Status = 'findings_ready' }).Action -ceq 'stale') 'A stale result was handled.'

    # A failed run needs the user's decision, and the next run keeps continuing the last good one.
    $null = Invoke-Round @{ Complete = $second.RunId; Status = 'failed' }
    Assert-Rejected { Invoke-Round @{ Advance = $second.RunId } } '*needs the user*' 'A failed run advanced without a decision.'
    $third = Invoke-Round @{ Advance = $second.RunId; AfterFailure = $true }
    Assert-True ($third.Action -ceq 'launch' -and $third.ContinueFrom -ceq $first.RunId) 'A failed run became the continuation source.'

    # Concurrent advances from the same result reserve exactly one run.
    $null = Invoke-Round @{ Complete = $third.RunId; Status = 'implementer_blocked' }
    $jobs = foreach ($i in 1..4) {
        Start-Job -ArgumentList $ticketRound, $ledger, $third.RunId -ScriptBlock {
            param($script, $path, $runId)
            try { (& $script -Ledger $path -Advance $runId | ConvertFrom-Json).Action } catch { 'rejected' }
        }
    }
    $actions = @($jobs | Receive-Job -Wait -AutoRemoveJob)
    Assert-True (@($actions | Where-Object { $_ -ceq 'launch' }).Count -eq 1 -and
        @($actions | Where-Object { $_ -ceq 'rejected' }).Count -eq 3) "Concurrent advances reserved $($actions -join ', ')."
    Assert-True ((Invoke-Round @{}).ContinueFrom -ceq $third.RunId) 'A blocked run is not the continuation source.'

    # A session message starts the provider in its own process and returns its session ID at once.
    $fakeLog = Join-Path $fixture 'fake-provider.log'
    $fake = if ($IsWindows) {
        $path = Join-Path $fixture 'fake-codex.cmd'
        Set-Content -LiteralPath $path -Value ("@echo ARGS %*>>`"$fakeLog`"`r`n@echo {`"type`":`"thread.started`",`"thread_id`":`"fake-thread`"}`r`n" +
            "@findstr `"^`">>`"$fakeLog`"`r`n@ping -n 4 127.0.0.1 >nul")
        $path
    } else {
        $path = Join-Path $fixture 'fake-codex'
        Set-Content -LiteralPath $path -Value ("#!/bin/sh`necho `"ARGS `$*`" >> '$fakeLog'`n" +
            "echo '{`"type`":`"thread.started`",`"thread_id`":`"fake-thread`"}'`ncat >> '$fakeLog'`nsleep 3")
        & chmod +x $path
        $path
    }
    $previous = $env:CODEX_BIN_PATH
    $env:CODEX_BIN_PATH = $fake
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $sent = & $sendMessage -Provider codex -Session 'coordinator-thread' -Message "Result`nit's `"quoted`"" `
            -Workspace $workspace -Log (Join-Path $fixture 'session.jsonl') | ConvertFrom-Json
        $elapsed = $clock.Elapsed.TotalSeconds
    } finally {
        $env:CODEX_BIN_PATH = $previous
    }
    Assert-True ($sent.SessionId -ceq 'fake-thread' -and $elapsed -lt 3) "The message did not return the session at once: $sent after $elapsed s."
    $clock.Restart()
    while (!((Test-Path -LiteralPath $fakeLog) -and (Get-Content -LiteralPath $fakeLog -Raw) -match 'quoted') -and
        $clock.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 100 }
    $received = Get-Content -LiteralPath $fakeLog -Raw
    Assert-True ($received -match 'ARGS exec --skip-git-repo-check --json resume coordinator-thread -' -and
        $received.Contains("Result") -and $received.Contains("it's `"quoted`"")) "The provider did not receive the message: $received"
    'Ticket round fixtures passed.'
} finally {
    if ($fixture.StartsWith($tempRoot, [StringComparison]::Ordinal) -and [IO.Directory]::Exists($fixture)) {
        Start-Sleep -Seconds 3
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
