#Requires -Version 7.3
[CmdletBinding(DefaultParameterSetName = 'Get')]
param(
    [Parameter(Mandatory)][string]$Ledger,
    [Parameter(Mandatory, ParameterSetName = 'Start')][switch]$Start,
    [Parameter(Mandatory, ParameterSetName = 'Start')][string]$Workspace,
    [Parameter(ParameterSetName = 'Start')][string]$EvidenceRoot = (Join-Path $HOME '.feature-review/runs'),
    [Parameter(ParameterSetName = 'Start')][string]$FeatureReviewDirectory,
    [Parameter(Mandatory, ParameterSetName = 'Claim')][string]$ClaimLaunch,
    [Parameter(Mandatory, ParameterSetName = 'LaunchFailure')][string]$FailLaunch,
    [Parameter(Mandatory, ParameterSetName = 'LaunchFailure')][string]$ClaimId,
    [Parameter(Mandatory, ParameterSetName = 'LaunchFailure')][string]$FailurePath,
    [Parameter(Mandatory, ParameterSetName = 'LaunchFailure')][string]$FailureError,
    [Parameter(Mandatory, ParameterSetName = 'Receive')][string]$ReceiveEvent,
    [Parameter(Mandatory, ParameterSetName = 'Advance')][string]$Advance,
    [Parameter(Mandatory, ParameterSetName = 'Retry')][string]$RetryLaunch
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
        $review = if ($FeatureReviewDirectory) { (Get-Item -LiteralPath $FeatureReviewDirectory).FullName }
        if (!$round) {
            $round = @{
                RunId = [guid]::NewGuid().ToString('D')
                Workspace = $root
                EvidenceRoot = $evidence
                FeatureReviewDirectory = $review
                ReservedAt = [DateTimeOffset]::UtcNow.ToString('o')
                Event = $null
            }
            Save-Round $round
            $action = 'launch'
        } elseif (![string]::Equals($round.Workspace, $root, $comparison) -or
            ($PSBoundParameters.ContainsKey('EvidenceRoot') -and
                ![string]::Equals($round.EvidenceRoot, $evidence, $comparison)) -or
            ($review -and ![string]::Equals($round.FeatureReviewDirectory, $review, $comparison))) {
            throw "Use the workspace, evidence root, and Feature Review directory saved in the ticket ledger: $path"
        }
    } elseif (!$round) {
        throw "Reserve the first round with -Start before using this ledger: $path"
    } elseif ($ClaimLaunch) {
        $runDirectory = Join-Path $round.EvidenceRoot $round.RunId
        $coordinationDirectory = Join-Path $round.EvidenceRoot "$($round.RunId).coordination"
        if ($ClaimLaunch -ceq $round.RunId -and !$round.LaunchClaimedAt -and !$round.LaunchFailure -and !$round.Event -and
            ![IO.Directory]::Exists($runDirectory) -and ![IO.Directory]::Exists($coordinationDirectory)) {
            $evidence = $round.EvidenceRoot
            try {
                $relative = [IO.Path]::GetRelativePath($round.Workspace, $evidence)
                if (![IO.Path]::IsPathRooted($relative) -and $relative -ne '..' -and
                    !$relative.StartsWith("..$([IO.Path]::DirectorySeparatorChar)", [StringComparison]::Ordinal)) {
                    throw 'Use an evidence root outside the workspace.'
                }
                [void][IO.Directory]::CreateDirectory($evidence)
                $probe = Join-Path $evidence ".ticket-write-$([guid]::NewGuid())"
                [IO.FileStream]::new($probe, 'CreateNew', 'Write', 'None', 1, 'DeleteOnClose').Dispose()
            } catch {
                $round.LaunchFailure = @{ Path = $evidence; Error = $_.Exception.Message }
            }
            if (!$round.LaunchFailure) {
                $round.LaunchClaimedAt = [DateTimeOffset]::UtcNow.ToString('o')
                $round.LaunchClaimId = [guid]::NewGuid().ToString('D')
                $action = 'claimed'
            }
            Save-Round $round
        }
    } elseif ($FailLaunch) {
        if ($FailLaunch -ceq $round.RunId -and $ClaimId -ceq $round.LaunchClaimId -and !$round.LaunchFailure -and
            !$round.Event -and ![IO.File]::Exists((Join-Path $round.EvidenceRoot "$($round.RunId)/launch.json"))) {
            $round.LaunchFailure = @{ Path = $FailurePath; Error = $FailureError }
            Save-Round $round
        }
    } elseif ($ReceiveEvent) {
        $event = ConvertFrom-Json -InputObject $ReceiveEvent -AsHashtable
        if ($event.RunId -ceq $round.RunId) {
            $runDirectory = Join-Path $round.EvidenceRoot $round.RunId
            $transcript = Join-Path $runDirectory 'transcript.jsonl'
            $terminalFile = Join-Path $runDirectory 'terminal.json'
            if ($event.EventId -cne "$($round.RunId)/terminal" -or
                $event.Type -cnotin @('findings_ready', 'implementer_blocked', 'failed', 'paused') -or
                ![string]::Equals($event.Transcript, $transcript, $comparison)) {
                throw "The review event does not match the active round. Expected terminal event: $terminalFile"
            }
            if (![IO.File]::Exists($transcript)) { throw "The review transcript is missing: $transcript" }
            if (!$round.Event) {
                $terminal = [IO.File]::ReadAllText($terminalFile) | ConvertFrom-Json -AsHashtable
                if ($terminal.RunId -cne $event.RunId -or $terminal.EventId -cne $event.EventId -or
                    $terminal.Type -cne $event.Type -or ![string]::Equals($terminal.Transcript, $transcript, $comparison)) {
                    throw "The review event differs from the outcome saved at $terminalFile"
                }
                $round.Event = $terminal
                $round.TerminalReceivedAt = [DateTimeOffset]::UtcNow.ToString('o')
                Save-Round $round
            } elseif ($event.Type -cne $round.Event.Type) {
                throw "The review event type differs from the outcome recorded in $path"
            }
            $action = 'handle'
        }
    } elseif (($Advance -and $Advance -ceq $round.Event.EventId) -or ($RetryLaunch -and $RetryLaunch -ceq $round.RunId)) {
        if ($RetryLaunch) {
            $runDirectory = Join-Path $round.EvidenceRoot $round.RunId
            $coordinationDirectory = Join-Path $round.EvidenceRoot "$($round.RunId).coordination"
            # Only these setup paths record failures before the launcher call.
            $setupPath = if ($round.LaunchClaimedAt) { $coordinationDirectory } else { $round.EvidenceRoot }
            if (!$round.LaunchFailure -or ![string]::Equals($round.LaunchFailure.Path, $setupPath, $comparison) -or
                $round.Event -or [IO.Directory]::Exists($runDirectory)) {
                throw "A retry requires a recorded setup failure before the launcher call. Inspect the active run in $path"
            }
            $round.RetriedLaunches += @(@{
                RunId = $round.RunId
                LaunchClaimedAt = $round.LaunchClaimedAt
                LaunchFailure = $round.LaunchFailure
                EvidenceDirectory = $runDirectory
                LaunchRecord = Join-Path $runDirectory 'launch.json'
                LauncherLog = Join-Path $coordinationDirectory 'launcher.log'
                LauncherExit = Join-Path $coordinationDirectory 'launcher-exit.json'
            })
        } else {
            # Finished runs stay listed for the debug report. The coordinator advances a failed run
            # only after the user says retry or start fresh, and a paused run only on resume.
            $finished = @{
                RunId = $round.RunId
                ReservedAt = $round.ReservedAt
                LaunchClaimedAt = $round.LaunchClaimedAt
                TerminalReceivedAt = $round.TerminalReceivedAt
                EventType = $round.Event.Type
                Transcript = $round.Event.Transcript
            }
            if ($round.Event.Type -cin @('paused', 'failed')) {
                if ($round.Event.Reason) { $finished.Reason = $round.Event.Reason }
                if ($round.Event.NextPhase) { $finished.NextPhase = $round.Event.NextPhase }
            }
            $round.History += @($finished)
        }
        $round.RunId = [guid]::NewGuid().ToString('D')
        $round.ReservedAt = [DateTimeOffset]::UtcNow.ToString('o')
        $round.LaunchClaimedAt = $null
        $round.LaunchClaimId = $null
        $round.LaunchFailure = $null
        $round.TerminalReceivedAt = $null
        $round.Event = $null
        Save-Round $round
        $action = 'launch'
    }

    [ordered]@{
        Action = $action
        RunId = $round.RunId
        Workspace = $round.Workspace
        EvidenceRoot = $round.EvidenceRoot
        FeatureReviewDirectory = $round.FeatureReviewDirectory
        ReservedAt = $round.ReservedAt
        LaunchClaimedAt = $round.LaunchClaimedAt
        LaunchClaimId = if ($action -ceq 'claimed') { $round.LaunchClaimId }
        LaunchFailure = $round.LaunchFailure
        RetriedLaunches = $round.RetriedLaunches
        History = $round.History
        TerminalReceivedAt = $round.TerminalReceivedAt
        Event = $round.Event
    } | ConvertTo-Json -Depth 8 -Compress
} finally {
    if ($locked) { $lock.ReleaseMutex() }
    $lock.Dispose()
}
