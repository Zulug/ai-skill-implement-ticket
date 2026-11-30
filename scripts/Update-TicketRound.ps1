#Requires -Version 7.3
[CmdletBinding(DefaultParameterSetName = 'Get')]
param(
    [Parameter(Mandatory)][string]$Ledger,
    [Parameter(Mandatory, ParameterSetName = 'Start')][switch]$Start,
    [Parameter(Mandatory, ParameterSetName = 'Start')][string]$Workspace,
    [Parameter(ParameterSetName = 'Start')][string]$EvidenceRoot = (Join-Path $HOME '.feature-review/runs'),
    [Parameter(Mandatory, ParameterSetName = 'Receive')][string]$ReceiveEvent,
    [Parameter(Mandatory, ParameterSetName = 'Advance')][string]$Advance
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
        $evidence = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($EvidenceRoot)
        if (!$round) {
            $round = @{ RunId = [guid]::NewGuid().ToString('D'); Workspace = $root; EvidenceRoot = $evidence; Event = $null }
            Save-Round $round
            $action = 'launch'
        } elseif (![string]::Equals($round.Workspace, $root, $comparison) -or
            ($PSBoundParameters.ContainsKey('EvidenceRoot') -and
                ![string]::Equals($round.EvidenceRoot, $evidence, $comparison))) {
            throw 'Use the workspace and evidence root already saved in the ticket ledger.'
        }
    } elseif (!$round) {
        throw "Reserve the first round with -Start before using this ledger: $path"
    } elseif ($ReceiveEvent) {
        $event = ConvertFrom-Json -InputObject $ReceiveEvent -AsHashtable
        if ($event.RunId -ceq $round.RunId) {
            $runDirectory = Join-Path $round.EvidenceRoot $round.RunId
            $transcript = Join-Path $runDirectory 'transcript.jsonl'
            if ($event.EventId -cne "$($round.RunId)/terminal" -or
                $event.Type -cnotin @('findings_ready', 'implementer_blocked', 'failed') -or
                ![string]::Equals($event.Transcript, $transcript, $comparison) -or ![IO.File]::Exists($transcript)) {
                throw 'The review event does not match the active round or its transcript is missing.'
            }
            if (!$round.Event) {
                $terminal = [IO.File]::ReadAllText((Join-Path $runDirectory 'terminal.json')) | ConvertFrom-Json -AsHashtable
                if ($terminal.RunId -cne $event.RunId -or $terminal.EventId -cne $event.EventId -or
                    $terminal.Type -cne $event.Type -or ![string]::Equals($terminal.Transcript, $transcript, $comparison)) {
                    throw 'The review event differs from the outcome saved in the evidence directory.'
                }
                $round.Event = $terminal
                Save-Round $round
            } elseif ($event.Type -cne $round.Event.Type) {
                throw 'The review event type differs from the recorded outcome.'
            }
            $action = 'handle'
        }
    } elseif ($Advance -and $Advance -ceq $round.Event.EventId) {
        if ($round.Event.Type -eq 'failed') { throw 'A failed round requires user attention.' }
        $round.RunId = [guid]::NewGuid().ToString('D')
        $round.Event = $null
        Save-Round $round
        $action = 'launch'
    }

    [ordered]@{
        Action = $action
        RunId = $round.RunId
        Workspace = $round.Workspace
        EvidenceRoot = $round.EvidenceRoot
        Event = $round.Event
    } | ConvertTo-Json -Depth 8 -Compress
} finally {
    if ($locked) { $lock.ReleaseMutex() }
    $lock.Dispose()
}
