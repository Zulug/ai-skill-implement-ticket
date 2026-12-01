#Requires -Version 7.3
# The round ledger: one active Feature Review run per ticket. A run ID is reserved before the worker
# starts it, so a reconnect attaches to the same run instead of starting a second one.
[CmdletBinding(DefaultParameterSetName = 'Get')]
param(
    [Parameter(Mandatory)][string]$Ledger,
    [Parameter(Mandatory, ParameterSetName = 'Start')][switch]$Start,
    [Parameter(Mandatory, ParameterSetName = 'Start')][string]$Workspace,
    [Parameter(Mandatory, ParameterSetName = 'Session')][string]$SessionRunId,
    [Parameter(Mandatory, ParameterSetName = 'Session')][string]$SubagentSessionId,
    [Parameter(ParameterSetName = 'Session')][string]$PreviousSessionId,
    [Parameter(Mandatory, ParameterSetName = 'Complete')][string]$Complete,
    [Parameter(Mandatory, ParameterSetName = 'Complete')]
    [ValidateSet('findings_ready', 'implementer_blocked', 'failed')][string]$Status,
    [Parameter(Mandatory, ParameterSetName = 'Advance')][string]$Advance,
    # Reserve the next run after a failed one. Use it only after the user decided how to proceed.
    [Parameter(ParameterSetName = 'Advance')][switch]$AfterFailure
)

$ErrorActionPreference = 'Stop'
$path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Ledger)
$comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
$lockKey = if ($IsWindows) { $path.ToUpperInvariant() } else { $path }
$hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($lockKey)))
$lock = [Threading.Mutex]::new($false, "ImplementTicket-$hash")

function Save-Round($Round) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    $temporary = "$path.$([guid]::NewGuid()).tmp"
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Round -Depth 8 -Compress) + "`n")
    try {
        $stream = [IO.File]::Open($temporary, 'CreateNew', 'Write', 'None')
        try {
            $stream.Write($bytes)
            $stream.Flush($true)
        } finally {
            $stream.Dispose()
        }
        [IO.File]::Move($temporary, $path, $true)
    } finally {
        [IO.File]::Delete($temporary)
    }
}

$locked = $false
try {
    try {
        $locked = $lock.WaitOne([TimeSpan]::FromSeconds(10))
    } catch [Threading.AbandonedMutexException] {
        $locked = $true
    }
    if (!$locked) { throw "The ticket round ledger is busy. Retry with the same ledger: $path" }

    $round = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable }
    $action = 'none'
    if ($Start) {
        $root = (Get-Item -LiteralPath $Workspace).FullName
        if (!$round) {
            $round = @{
                RunId = [guid]::NewGuid().ToString('D')
                Workspace = $root
                ReservedAt = [DateTimeOffset]::UtcNow.ToString('o')
                ContinueFrom = $null
                Status = $null
            }
            Save-Round $round
            $action = 'launch'
        } elseif (![string]::Equals($round.Workspace, $root, $comparison)) {
            throw "Use the workspace saved in the ticket ledger: $path"
        }
    } elseif (!$round) {
        throw "Reserve the first round with -Start before using this ledger: $path"
    } elseif ($SessionRunId) {
        if ($SessionRunId -ceq $round.RunId -and $round.SubagentSessionId -cne $SubagentSessionId) {
            if ([string]$round.SubagentSessionId -cne $PreviousSessionId) {
                throw "The worker session changed. Read the current ticket ledger: $path"
            }
            $round.SubagentSessionId = $SubagentSessionId
            Save-Round $round
        }
    } elseif ($Complete) {
        if ($Complete -cne $round.RunId) {
            $action = 'stale'
        } elseif (!$round.Status) {
            $round.Status = $Status
            $round.CompletedAt = [DateTimeOffset]::UtcNow.ToString('o')
            Save-Round $round
            $action = 'handle'
        } elseif ($round.Status -ceq $Status) {
            # A repeated delivery of the same result.
            $action = 'handle'
        } else {
            throw "Run $Complete already ended with status $($round.Status). Read the ticket ledger: $path"
        }
    } elseif ($Advance) {
        if ($Advance -cne $round.RunId -or !$round.Status) {
            throw "Advance only from the active run after its result. Active run: $($round.RunId). Read the ticket ledger: $path"
        }
        if ($round.Status -ceq 'failed' -and !$AfterFailure) {
            throw "Run $Advance failed and needs the user's decision before another run."
        }
        # The next run continues the implementer session of the last run that did not fail.
        if ($round.Status -cne 'failed') { $round.ContinueFrom = $round.RunId }
        $round.RunId = [guid]::NewGuid().ToString('D')
        $round.ReservedAt = [DateTimeOffset]::UtcNow.ToString('o')
        $round.Status = $null
        $round.CompletedAt = $null
        Save-Round $round
        $action = 'launch'
    }

    [ordered]@{
        Action = $action
        RunId = $round.RunId
        Workspace = $round.Workspace
        ContinueFrom = $round.ContinueFrom
        SubagentSessionId = $round.SubagentSessionId
        Status = $round.Status
        ReservedAt = $round.ReservedAt
        CompletedAt = $round.CompletedAt
    } | ConvertTo-Json -Compress
} finally {
    if ($locked) { $lock.ReleaseMutex() }
    $lock.Dispose()
}
