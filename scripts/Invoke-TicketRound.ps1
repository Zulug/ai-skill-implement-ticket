#Requires -Version 7.3
[CmdletBinding(DefaultParameterSetName = 'Attach')]
param(
    [Parameter(Mandatory)][string]$Ledger,
    [Parameter(Mandatory)][guid]$RunId,
    [Parameter(Mandatory, ParameterSetName = 'Launch')]
    [Parameter(Mandatory, ParameterSetName = 'Resume')]
    [switch]$Launch,
    [Parameter(Mandatory, ParameterSetName = 'Launch')][string]$Feature,
    [Parameter(ParameterSetName = 'Launch')][string]$ContinueFrom,
    [Parameter(ParameterSetName = 'Launch')][string]$Corrections,
    [Parameter(ParameterSetName = 'Launch')][string]$Base,
    # The transcript of the paused run to resume. Feature Review keeps its request and corrections.
    [Parameter(Mandatory, ParameterSetName = 'Resume')][string]$ResumeFrom,
    [Parameter(Mandatory, ParameterSetName = 'Pause')][switch]$Pause,
    [Parameter(ParameterSetName = 'Pause')][ValidateRange(1, 86400)][int]$PauseWaitSeconds = 600,
    [Parameter(ParameterSetName = 'Attach')][ValidateRange(0, 86400)][int]$WaitSeconds = 0,
    [Parameter(ParameterSetName = 'Attach')][switch]$OutcomeOnly
)

$ErrorActionPreference = 'Stop'
$update = Join-Path $PSScriptRoot 'Update-TicketRound.ps1'
$Ledger = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Ledger)
$round = & $update -Ledger $Ledger | ConvertFrom-Json
$runKey = $RunId.ToString('D')
if ($Pause -and $round.RunId -cne $runKey) {
    # The run already ended and the ticket moved on. Nothing to pause.
    return [ordered]@{ RunId = $runKey; Result = 'stale'; ActiveRunId = $round.RunId } | ConvertTo-Json -Compress
}
if ($round.RunId -cne $runKey) {
    throw "Run $runKey is no longer active in $Ledger. The active run is $($round.RunId)."
}

$review = $round.FeatureReviewDirectory
if (!$review) { $review = & (Join-Path $PSScriptRoot 'Get-FeatureReviewDirectory.ps1') }
$evidence = $round.EvidenceRoot
$runDirectory = Join-Path $evidence $runKey
$coordinationDirectory = Join-Path $evidence "$runKey.coordination"
$launchRecord = Join-Path $runDirectory 'launch.json'
$terminalFile = Join-Path $runDirectory 'terminal.json'
$transcript = Join-Path $runDirectory 'transcript.jsonl'
$launcherLog = Join-Path $coordinationDirectory 'launcher.log'
$launcherExit = Join-Path $coordinationDirectory 'launcher-exit.json'

if ($Pause) {
    # Feature Review stops before its next phase. The caller keeps waiting for the terminal event.
    $result = if ($round.Event) { 'ended' } elseif ($round.LaunchFailure) { 'launch_failed' }
        elseif (!$round.LaunchClaimedAt) { 'not_launched' } else { 'not_started' }
    if ($result -ceq 'not_started') {
        # The launcher creates the run directory after it validates its arguments. Wait until it does or
        # the launch ends. The bound only guards against a claim whose launcher never started.
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (![IO.Directory]::Exists($runDirectory) -and ![IO.File]::Exists($launcherExit) -and
            $clock.Elapsed.TotalSeconds -lt $PauseWaitSeconds) {
            Start-Sleep -Milliseconds 100
            $current = & $update -Ledger $Ledger | ConvertFrom-Json
            if ($current.RunId -cne $runKey -or $current.LaunchFailure -or $current.Event) { break }
        }
        if ([IO.Directory]::Exists($runDirectory)) {
            $suspend = Join-Path $review 'scripts/Suspend-ReviewRun.ps1'
            $result = (& $suspend -RunId $RunId -EvidenceRoot $evidence | ConvertFrom-Json).Result
        } elseif ([IO.File]::Exists($launcherExit) -or $current.LaunchFailure) {
            $result = 'launch_failed'
        }
    }
    return [ordered]@{ RunId = $runKey; Result = $result } | ConvertTo-Json -Compress
}

if ($Launch) {
    if ([bool]$ContinueFrom -ne [bool]$Corrections) { throw 'Supply both -ContinueFrom and -Corrections to continue.' }

    $launcher = Join-Path $review 'Invoke-FeatureReview.ps1'
    $arguments = @{ Workspace = $round.Workspace; RunId = $RunId; EvidenceRoot = $evidence }
    if ($ResumeFrom) {
        # Check the paused transcripts before the claim, so a bad path leaves the reservation launchable.
        # Each earlier segment of the round, linked by resume_from, must also end with a pause.
        # The launcher validates the rest.
        $segment = $ResumeFrom
        $seen = [Collections.Generic.HashSet[string]]::new()
        while ($segment) {
            $records = try {
                @(Get-Content -LiteralPath $segment -Encoding UTF8 | Where-Object { $_.Trim() })
            } catch { @() }
            $first = try { $records[0] | ConvertFrom-Json } catch { $null }
            $last = try { $records[-1] | ConvertFrom-Json } catch { $null }
            if (!$seen.Add($segment) -or $first.type -cne 'workflow_start' -or $last.type -cne 'workflow_paused') {
                throw "Cannot resume from '$ResumeFrom'. The paused transcript '$segment' is missing or incomplete. Restore it and launch again."
            }
            $segment = $first.resume_from
        }
        $arguments.ResumeFrom = $ResumeFrom
    } else {
        $arguments.Feature = $Feature
    }
    if ($ContinueFrom) {
        $arguments.ContinueFrom = $ContinueFrom
        $arguments.Corrections = $Corrections
    }
    if ($Base) { $arguments.Base = $Base }

    # Keep coordination files beside the run directory. Feature Review creates the run directory itself.
    $round = & $update -Ledger $Ledger -ClaimLaunch $runKey | ConvertFrom-Json
    if ($round.Action -ceq 'claimed') {
        $ProgressPreference = 'SilentlyContinue'
        $launchError = $null
        $failurePath = $coordinationDirectory
        try {
            [void][IO.Directory]::CreateDirectory($coordinationDirectory)
            $failurePath = $launcherLog
            try {
                if (![IO.File]::Exists($launcher)) { throw "The Feature Review launcher is missing: $launcher" }
                & $launcher @arguments *> $launcherLog
            } catch {
                $launchError = $_.Exception.Message
                $_ | Out-File -LiteralPath $launcherLog -Append
            } finally {
                $temporary = "$launcherExit.tmp"
                $failurePath = $temporary
                [IO.File]::WriteAllText($temporary, (ConvertTo-Json -InputObject @{ Error = $launchError } -Compress))
                $failurePath = $launcherExit
                [IO.File]::Move($temporary, $launcherExit)
                $failurePath = $launcherLog
            }
        } catch {
            $failureMessage = $_.Exception.Message
            if ($launchError) { $failureMessage = "$launchError $failureMessage" }
            $round = & $update -Ledger $Ledger -FailLaunch $runKey -ClaimId $round.LaunchClaimId `
                -FailurePath $failurePath -FailureError $failureMessage | ConvertFrom-Json
        }
    } elseif ($round.RunId -cne $runKey -or !$round.LaunchFailure) {
        return
    }
}

$response = [ordered]@{
    RunId = $runKey
    RoundId = $null
    State = 'awaiting_launch'
    TerminalStatus = $null
    EventId = $null
    Transcript = $transcript
    EvidenceRoot = $evidence
    EvidenceDirectory = $runDirectory
    TerminalFile = $terminalFile
    LaunchRecord = $launchRecord
    LauncherLog = $launcherLog
    LauncherExit = $launcherExit
    Message = $null
    Reason = $null
    Recoverable = $null
    NextAction = $null
    NextPhase = $null
    Completed = $null
    Problems = @()
    MissingReviewOutputs = @()
    Implementer = $null
    Reviewers = @()
    SavedSteps = @()
    Fix = @()
    FixIfEvidenceFound = @()
    NotFixed = @()
    Discarded = @()
}

function Test-LauncherExitedBeforeLaunch {
    [IO.File]::Exists($launcherExit) -and ![IO.File]::Exists($launchRecord)
}

try {
    $event = $round.Event
    $launchClaimedAt = $round.LaunchClaimedAt
    $launchFailure = $round.LaunchFailure
    if (!$event -and !$launchFailure -and [IO.File]::Exists($terminalFile)) {
        $event = [IO.File]::ReadAllText($terminalFile) | ConvertFrom-Json
    }
    if (!$event -and !$launchFailure -and !(Test-LauncherExitedBeforeLaunch)) {
        $statusScript = Join-Path $review 'scripts/Get-ReviewRunStatus.ps1'
        $status = & $statusScript -RunId $RunId -EvidenceRoot $evidence | ConvertFrom-Json
        $event = $status.Event
        if (!$event -and $WaitSeconds -and !(Test-LauncherExitedBeforeLaunch)) {
            $watch = Join-Path $review 'scripts/Watch-ReviewRun.ps1'
            $clock = [Diagnostics.Stopwatch]::StartNew()
            # Check both startup failure sources between bounded Feature Review waits.
            while (!$event -and !$launchFailure -and $clock.Elapsed.TotalSeconds -lt $WaitSeconds -and
                !(Test-LauncherExitedBeforeLaunch)) {
                $event = & $watch -RunId $RunId -EvidenceRoot $evidence -TimeoutSeconds 1 | ConvertFrom-Json
                if (!$event -and ![IO.File]::Exists($launchRecord)) {
                    $current = & $update -Ledger $Ledger | ConvertFrom-Json
                    if ($current.RunId -ceq $runKey) {
                        $launchFailure = $current.LaunchFailure
                        $launchClaimedAt = $current.LaunchClaimedAt
                    }
                }
            }
            if (!$event -and !$launchFailure) {
                $status = & $statusScript -RunId $RunId -EvidenceRoot $evidence | ConvertFrom-Json
                $event = $status.Event
            }
        }
        $response.State = $status.State
    }

    if ($event) {
        $response.TerminalStatus = $event.Type
        $response.EventId = $event.EventId
        $record = & $update -Ledger $Ledger -ReceiveEvent (ConvertTo-Json -InputObject $event -Compress) | ConvertFrom-Json
        if ($record.Action -ceq 'handle') {
            $response.State = 'terminal'
            $response.Message = $record.Event.Message
            foreach ($field in 'Reason', 'Recoverable', 'NextAction', 'NextPhase') { $response[$field] = $record.Event.$field }
            $report = & (Join-Path $PSScriptRoot 'Get-RoundFindings.ps1') -Transcript $transcript `
                -Workspace $round.Workspace -FeatureReviewDirectory $review | ConvertFrom-Json
            if ($report.RunId -cne $runKey) { throw "The report has a different run ID. Inspect $transcript" }
            foreach ($field in 'RoundId', 'Completed', 'Problems', 'MissingReviewOutputs', 'Implementer', 'Reviewers', 'SavedSteps',
                'Fix', 'FixIfEvidenceFound', 'NotFixed', 'Discarded') {
                $response[$field] = $report.$field
            }
        } elseif ($record.RunId -ceq $runKey) {
            throw "The terminal event has a different run ID. Inspect $terminalFile"
        } else {
            $response.State = 'stale'
            $response.Message = "Run $($record.RunId) is now active. Read the ticket ledger: $Ledger"
        }
    } elseif ($launchFailure) {
        $response.State = 'launch_failed'
        $response.Message = "Could not prepare launch evidence at '$($launchFailure.Path)'. See the ticket ledger at '$Ledger'."
        $response.Problems = @($launchFailure.Error)
    } elseif ($response.State -ceq 'awaiting_launch' -and (Test-LauncherExitedBeforeLaunch)) {
        $response.State = 'launch_failed'
        $response.Message = "The launcher exited before publishing $launchRecord. Inspect $launcherLog for the startup error."
        $exit = [IO.File]::ReadAllText($launcherExit) | ConvertFrom-Json
        if ($exit.Error) { $response.Problems = @($exit.Error) }
    } elseif ($Launch) {
        throw "The launcher exited without a terminal result. Inspect $terminalFile and $launcherLog."
    } elseif ($WaitSeconds -and $response.State -ceq 'awaiting_launch' -and $launchClaimedAt -and
        ![IO.File]::Exists($launchRecord) -and ![IO.File]::Exists($launcherExit)) {
        $response.State = 'launch_unconfirmed'
        $response['LaunchClaimedAt'] = $launchClaimedAt
        $response.Message = "The launch is unconfirmed and may still be starting. Check the original host task, the ledger at '$Ledger', " +
            "the launch record at '$launchRecord', and the launcher log at '$launcherLog'. Reattach to the same run ID."
    }
} catch {
    $response.State = 'missing_evidence'
    $response.Problems = @($_.Exception.Message)
    if (!$response.Message) { $response.Message = "Could not read the round evidence. Inspect $runDirectory and $launcherLog." }
}

if (!$OutcomeOnly -or $response.State -cnotin @('awaiting_launch', 'running')) {
    ConvertTo-Json -InputObject $response -Depth 16 -Compress
}
