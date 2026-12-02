#Requires -Version 7.3
# Local fixtures for round coordination. They use a fake provider CLI and call no paid service.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ticketRound = Join-Path $PSScriptRoot 'Update-TicketRound.ps1'
$sendMessage = Join-Path $PSScriptRoot 'Send-SessionMessage.ps1'
$waitResult = Join-Path $PSScriptRoot 'Wait-TicketResult.ps1'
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
    # A fake provider logs its arguments and input, prints its first record, and holds its input open.
    function New-FakeProvider([string]$Name, [string]$Record, [string]$LogPath) {
        if ($IsWindows) {
            $path = Join-Path $fixture "$Name.cmd"
            Set-Content -LiteralPath $path -Value ("@echo ARGS %*>>`"$LogPath`"`r`n@echo $Record`r`n" +
                "@findstr `"^`">>`"$LogPath`"`r`n@ping -n 4 127.0.0.1 >nul")
        } else {
            $path = Join-Path $fixture $Name
            Set-Content -LiteralPath $path -Value ("#!/bin/sh`necho `"ARGS `$*`" >> '$LogPath'`n" +
                "echo '$Record'`ncat >> '$LogPath'`nsleep 3")
            & chmod +x $path
        }
        $path
    }
    function Wait-FakeLog([string]$LogPath, [string]$Pattern) {
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while (!((Test-Path -LiteralPath $LogPath) -and (Get-Content -LiteralPath $LogPath -Raw) -match $Pattern) -and
            $wait.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 100 }
        if (Test-Path -LiteralPath $LogPath) { Get-Content -LiteralPath $LogPath -Raw }
    }
    $fakeLog = Join-Path $fixture 'fake-provider.log'
    $fake = New-FakeProvider 'fake-codex' '{"type":"thread.started","thread_id":"fake-thread"}' $fakeLog
    $fakeClaudeLog = Join-Path $fixture 'fake-claude.log'
    $fakeClaude = New-FakeProvider 'fake-claude' '{"type":"system","session_id":"fake-claude"}' $fakeClaudeLog
    $saved = @{}
    foreach ($name in 'CODEX_BIN_PATH', 'CLAUDE_BIN_PATH', 'CODEX_THREAD_ID', 'CLAUDE_CODE_SESSION_ID') {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $null)
    }
    try {
        # Without a provider session, the caller is unknown.
        Assert-Rejected { & $sendMessage -Identify } '*calling session is unknown*' 'An unknown caller was identified.'
        Assert-Rejected { & $sendMessage -Message 'x' -Workspace $workspace } '*Pass -Provider*' 'An unknown provider was accepted.'

        # The calling session's provider is the default.
        $env:CODEX_BIN_PATH = $fake
        $env:CODEX_THREAD_ID = 'caller-thread'
        $env:CLAUDE_CODE_SESSION_ID = 'other-session'
        $caller = & $sendMessage -Identify | ConvertFrom-Json
        Assert-True ($caller.Provider -ceq 'codex' -and $caller.SessionId -ceq 'caller-thread') "The caller was misidentified: $caller"
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $sent = & $sendMessage -Session 'coordinator-thread' -Message "Result`nit's `"quoted`"" `
            -Workspace $workspace -Log (Join-Path $fixture 'session.jsonl') | ConvertFrom-Json
        $elapsed = $clock.Elapsed.TotalSeconds
        $env:CODEX_THREAD_ID = $null
        $caller = & $sendMessage -Identify | ConvertFrom-Json
        Assert-True ($caller.Provider -ceq 'claude' -and $caller.SessionId -ceq 'other-session') "The caller was misidentified: $caller"

        # A worker gets only its own permissions, as flags for its process. A folder with a space stays one argument.
        $env:CLAUDE_BIN_PATH = $fakeClaude
        $workerLedger = Join-Path $fixture 'ledger dir'
        $worker = & $sendMessage -Message 'round' -Workspace $workspace -Log (Join-Path $fixture 'worker.jsonl') `
            -WorkerLedger $workerLedger | ConvertFrom-Json
        $codexWorker = & $sendMessage -Provider codex -Session 'worker-thread' -Message 'next round' -Workspace $workspace `
            -Log (Join-Path $fixture 'codex-worker.jsonl') -WorkerLedger $workerLedger | ConvertFrom-Json
    } finally {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
    Assert-True ($sent.SessionId -ceq 'fake-thread' -and $elapsed -lt 3) "The message did not return the session at once: $sent after $elapsed s."
    $clock.Restart()
    while (!((Test-Path -LiteralPath $fakeLog) -and (Get-Content -LiteralPath $fakeLog -Raw) -match 'quoted') -and
        $clock.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 100 }
    $received = Get-Content -LiteralPath $fakeLog -Raw
    Assert-True ($received -match 'ARGS exec --skip-git-repo-check --json resume coordinator-thread -' -and
        $received.Contains("Result") -and $received.Contains("it's `"quoted`"")) "The provider did not receive the message: $received"

    $ledgerPath = [IO.Path]::GetFullPath($workerLedger)
    $rulePath = '/' + (($ledgerPath -replace '\\', '/') -replace '^([A-Za-z]):', { "/$($_.Groups[1].Value.ToLowerInvariant())" }) + '/**'
    $quote = if ($IsWindows) { '"' } else { '' }
    $claudeArgs = Wait-FakeLog $fakeClaudeLog 'round'
    Assert-True ($worker.SessionId -ceq 'fake-claude' -and [IO.Directory]::Exists($ledgerPath)) "The worker did not start: $worker"
    foreach ($expected in @("--add-dir $quote$ledgerPath$quote", '--disallowedTools PowerShell',
            "$($quote)Bash(pwsh -NoProfile -File:*)$quote", "Write($rulePath)", "Edit($rulePath)", 'Skill(feature-review)')) {
        Assert-True $claudeArgs.Contains($expected) "The worker's permissions lack $expected. Got: $claudeArgs"
    }
    $codexArgs = Wait-FakeLog $fakeLog 'next round'
    $evidencePath = (Join-Path $HOME '.feature-review')
    Assert-True ($codexWorker.SessionId -ceq 'fake-thread' -and
        $codexArgs.Contains("exec --skip-git-repo-check --json --add-dir $quote$ledgerPath$quote --add-dir $evidencePath resume worker-thread -")) `
        "The Codex worker did not get its folders: $codexArgs"

    # The result wait reports a timeout, ignores a partial file, and returns when the file is complete.
    $resultFile = Join-Path $fixture 'result-wait.json'
    $timedOut = & $waitResult -ResultFile $resultFile -TimeoutSeconds 1 | ConvertFrom-Json
    Assert-True ($timedOut.Status -ceq 'timeout') "The wait did not time out: $timedOut"
    $writer = Start-Job -ArgumentList $resultFile -ScriptBlock {
        param($Path)
        Start-Sleep -Seconds 1
        [IO.File]::WriteAllText($Path, '{"Result":{"Status":')
        Start-Sleep -Seconds 1
        [IO.File]::WriteAllText($Path, '{"Result":{"Status":"findings_ready"}}')
    }
    try {
        $clock.Restart()
        $waited = & $waitResult -ResultFile $resultFile -TimeoutSeconds 30 | ConvertFrom-Json
        $elapsed = $clock.Elapsed.TotalSeconds
    } finally {
        $writer | Wait-Job | Remove-Job
    }
    Assert-True ($waited.Status -ceq 'findings_ready' -and $waited.ResultFile -ceq $resultFile -and $elapsed -ge 1.5) `
        "The wait did not return the complete result: $waited after $elapsed s."
    $again = & $waitResult -ResultFile $resultFile | ConvertFrom-Json
    Assert-True ($again.Status -ceq 'findings_ready') "An existing result was not returned at once: $again"
    'Ticket round fixtures passed.'
} finally {
    if ($fixture.StartsWith($tempRoot, [StringComparison]::Ordinal) -and [IO.Directory]::Exists($fixture)) {
        Start-Sleep -Seconds 3
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
