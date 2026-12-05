#Requires -Version 7.3
# Builds the debug report for one ticket: every Feature Review run in the round ledger and the
# usage of the coordinating session. It only reads files, so it costs no model tokens.
[CmdletBinding()]
param(
    # The round-state.json that Update-TicketRound.ps1 keeps.
    [Parameter(Mandatory)][string]$Ledger,
    # Runs to add, for ledgers written before the ledger kept a run history.
    [string[]]$RunId = @(),
    # Transcripts of the coordinating session: a Codex rollout JSONL file or a Claude Code session
    # JSONL file. Codex subsessions that name it as their parent are added from the same folder.
    [string[]]$HostSession = @(),
    [string]$FeatureReviewDirectory,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
# A shell call with -File passes a comma-separated list as one value.
$RunId = @($RunId | ForEach-Object { $_ -split ',' } | ForEach-Object Trim | Where-Object { $_ })
$HostSession = @($HostSession | ForEach-Object { $_ -split ',' } | ForEach-Object Trim | Where-Object { $_ })
$round = Get-Content -LiteralPath $Ledger -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
if (!$FeatureReviewDirectory) {
    $FeatureReviewDirectory = if ($round.FeatureReviewDirectory) { $round.FeatureReviewDirectory }
        else { & (Join-Path $PSScriptRoot 'Get-FeatureReviewDirectory.ps1') -PreferInstalled }
}
$reportScript = Join-Path $FeatureReviewDirectory 'scripts/Get-ReviewRunReport.ps1'
$priceFile = Join-Path $FeatureReviewDirectory 'prices.json'
$prices = if (Test-Path -LiteralPath $priceFile -PathType Leaf) { Get-Content -LiteralPath $priceFile -Raw | ConvertFrom-Json }

function Get-Price([string]$Model, [long]$Uncached, [long]$Cached, [long]$WritesShort, [long]$WritesLong, [long]$Output) {
    $rate = if ($prices -and $Model) { $prices.Models.$Model }
    if (!$rate) { return $null }
    $usd = ([decimal]$Uncached * [decimal]$rate.UncachedInput + [decimal]$Cached * [decimal]$rate.CachedInput +
        [decimal]$WritesShort * [decimal]$rate.InputCacheWrites + [decimal]$WritesLong * [decimal]$rate.InputCacheWritesLong +
        [decimal]$Output * [decimal]$rate.Output) / 1000000
    [math]::Round($usd, 6)
}

function Read-Lines([string]$Path) {
    foreach ($line in [IO.File]::ReadLines($Path)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $line | ConvertFrom-Json -Depth 64 } catch { }
    }
}

# Each step's binding (provider, effort), time window and provider session, from the run transcript.
function Get-StepNodes([string]$Transcript) {
    $nodes = @{}
    foreach ($record in Read-Lines $Transcript) {
        if (!$record.step -or "$($record.type)" -notlike 'node_*') { continue }
        if ($record.type -ceq 'node_start') {
            $nodes[$record.step] = [pscustomobject]@{
                Start = $record.ts; End = $null; Session = $record.resume_session_id
                Provider = $record.execution.binding.provider; Effort = $record.execution.binding.effort
            }
        } elseif ($nodes.ContainsKey($record.step)) {
            $nodes[$record.step].End = $record.ts
            if ($record.session_id) { $nodes[$record.step].Session = $record.session_id }
        }
    }
    $nodes
}

# Model requests of one step. Claude: distinct API responses in the step's stdout. Codex: token usage
# records in the provider session's rollout within the step's window, because reviewers and the
# implementer resume one session across steps and runs. Other providers report none.
$codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$rollouts = @{}
function Measure-StepRequests($Node, [string]$StepDirectory) {
    if (!$Node) { return $null }
    if ($Node.Provider -ceq 'claude') {
        $stdout = Join-Path $StepDirectory 'stdout.jsonl'
        if (![IO.File]::Exists($stdout)) { return $null }
        $ids = [Collections.Generic.HashSet[string]]::new()
        foreach ($record in Read-Lines $stdout) {
            if ($record.type -ceq 'assistant' -and $record.message.id -and $record.message.model -cne '<synthetic>') {
                [void]$ids.Add($record.message.id)
            }
        }
        return $ids.Count
    }
    if ($Node.Provider -cne 'codex' -or !$Node.Session -or !$Node.Start -or !$Node.End) { return $null }
    if (!$rollouts.ContainsKey($Node.Session)) {
        $sessions = Join-Path $codexHome 'sessions'
        $rollouts[$Node.Session] = if (Test-Path -LiteralPath $sessions -PathType Container) {
            Get-ChildItem -LiteralPath $sessions -Recurse -File -Filter "rollout-*-$($Node.Session).jsonl" |
                Select-Object -First 1 -ExpandProperty FullName
        }
    }
    $rollout = $rollouts[$Node.Session]
    if (!$rollout) { return $null }
    $from = [datetimeoffset]$Node.Start; $to = [datetimeoffset]$Node.End
    $count = 0
    foreach ($line in [IO.File]::ReadLines($rollout)) {
        if (!$line.Contains('"token_usage_record"')) { continue }
        $record = try { $line | ConvertFrom-Json -Depth 64 } catch { $null }
        if ($record.type -ceq 'token_usage_record' -and $record.timestamp) {
            $at = [datetimeoffset]$record.timestamp
            if ($at -ge $from -and $at -le $to) { $count++ }
        }
    }
    $count
}

# Runs: the ledger's history, the active run, setup failures, and any added IDs.
$ids = [Collections.Generic.List[string]]::new()
foreach ($id in @($round.History | ForEach-Object { $_.RunId }) + @($round.RetriedLaunches | ForEach-Object { $_.RunId }) +
    @($round.RunId) + $RunId) {
    if ($id -and !$ids.Contains($id)) { $ids.Add($id) }
}
$runs = [Collections.Generic.List[object]]::new()
$steps = [Collections.Generic.List[object]]::new()
foreach ($id in $ids) {
    $transcript = Join-Path $round.EvidenceRoot "$id/transcript.jsonl"
    $retry = @($round.RetriedLaunches | Where-Object { $_.RunId -ceq $id }) | Select-Object -First 1
    if (![IO.File]::Exists($transcript)) {
        if ($retry -or $id -cne $round.RunId) {
            $runs.Add([pscustomobject]@{ RunId = $id; Mode = $null; StartedAt = $null; WallSeconds = $null; Outcome = 'not_started'
                Problem = $(if ($retry) { $retry.LaunchFailure.Error } else { 'No transcript.' }) })
        }
        continue
    }
    $start = Get-Content -LiteralPath $transcript -TotalCount 1 | ConvertFrom-Json
    $report = & $reportScript -Transcript $transcript -Workspace $round.Workspace | ConvertFrom-Json
    $nodes = Get-StepNodes $transcript
    $history = @($round.History | Where-Object { $_.RunId -ceq $id }) | Select-Object -First 1
    $terminal = Join-Path $round.EvidenceRoot "$id/terminal.json"
    $terminalEvent = if ([IO.File]::Exists($terminal)) { Get-Content -LiteralPath $terminal -Raw | ConvertFrom-Json }
        elseif ($id -ceq $round.RunId -and $round.Event) { [pscustomobject]$round.Event }
    $outcome = if ($history) { $history.EventType }
        elseif ($terminalEvent) { $terminalEvent.Type }
        elseif ($report.Completed) { 'completed' } else { 'incomplete' }
    $stopReason = if ($history.Reason) { $history.Reason } else { $terminalEvent.Reason }
    $nextPhase = if ($history.NextPhase) { $history.NextPhase } else { $terminalEvent.NextPhase }
    # A resumed run's report covers the whole round. Count only the steps this run completed, and
    # time paused and resumed runs by their own segment.
    $records = @(Read-Lines $transcript)
    $resumedFrom = if ($start.resume_from) {
        $sourceStart = try { Get-Content -LiteralPath $start.resume_from -TotalCount 1 | ConvertFrom-Json } catch { $null }
        if ($sourceStart.workflow_id) { "$($sourceStart.workflow_id)" } else { $start.resume_from }
    }
    $ownSteps = @($records | Where-Object type -ceq 'node_complete' | ForEach-Object step)
    $runSteps = @(if ($resumedFrom) { $report.Steps | Where-Object { $_.Step -cin $ownSteps } } else { $report.Steps })
    $wallSeconds = $report.WallSeconds
    $tokens = $report.Tokens
    $recordedUsd = $report.RecordedUsd
    $estimatedUsd = $report.EstimatedUsd
    $unpricedSteps = @($report.UnpricedSteps)
    if ($resumedFrom -or $outcome -ceq 'paused') {
        $end = $records | Where-Object { $_.type -cin @('workflow_paused', 'workflow_complete') } | Select-Object -Last 1
        $wallSeconds = if ($end) { [math]::Round((([datetimeoffset]$end.ts) - ([datetimeoffset]$start.ts)).TotalSeconds, 3) }
    }
    if ($resumedFrom) {
        $tokens = [ordered]@{}
        foreach ($field in 'UncachedInput', 'CachedInput', 'InputCacheWrites', 'Output') {
            $values = @($runSteps | ForEach-Object { $_.Tokens.$field } | Where-Object { $null -ne $_ })
            $tokens[$field] = if ($values.Count) { [long]($values | Measure-Object -Sum).Sum }
        }
        $tokens = [pscustomobject]$tokens
        $recorded = @($runSteps | Where-Object { $null -ne $_.RecordedUsd })
        $recordedUsd = if ($recorded.Count) { [decimal]($recorded | Measure-Object RecordedUsd -Sum).Sum }
        $estimated = @($runSteps | Where-Object { $null -ne $_.EstimatedUsd })
        $estimatedUsd = if ($estimated.Count) { [decimal]($estimated | Measure-Object EstimatedUsd -Sum).Sum }
        $unpricedSteps = @($runSteps | Where-Object { $null -eq $_.EstimatedUsd } | ForEach-Object Step)
    }
    $runs.Add([pscustomobject]@{
        RunId = $id
        Mode = $start.mode
        StartedAt = $start.ts
        WallSeconds = $wallSeconds
        Outcome = $outcome
        StopReason = $stopReason
        NextPhase = $nextPhase
        ResumedFrom = $resumedFrom
        AbsentReviewers = @($report.Reviewers | Where-Object Status -ceq 'absent' | ForEach-Object {
            $reset = $_.Reason.ResetsAt
            if ($reset -is [datetime]) { $reset = $reset.ToUniversalTime().ToString('o') }
            [pscustomobject]@{ Letter = $_.Letter; Step = $_.Step; Class = $_.Reason.Class; ResetsAt = $reset }
        })
        Implementer = $report.Implementer.Status
        Findings = @($report.Findings).Count
        Tokens = $tokens
        RecordedUsd = $recordedUsd
        EstimatedUsd = $estimatedUsd
        UnpricedSteps = $unpricedSteps
        Problems = @($report.Problems)
        Transcript = $transcript
    })
    foreach ($step in $runSteps) {
        $node = $nodes[$step.Step]
        $steps.Add([pscustomobject]@{
            RunId = $id; Run = $null; Step = $step.Step; Provider = $step.Provider; Model = $step.Model
            Effort = $node.Effort; Requests = (Measure-StepRequests $node (Join-Path $round.EvidenceRoot "$id/$($step.Step)"))
            DurationSeconds = $step.DurationSeconds; Tokens = $step.Tokens
            CostBasis = $step.CostBasis; EstimatedUsd = $step.EstimatedUsd; Findings = $step.FindingsCount
        })
    }
}
$runs = @($runs | Sort-Object { if ($_.StartedAt) { [datetimeoffset]$_.StartedAt } else { [datetimeoffset]::MaxValue } })
$order = @($runs | ForEach-Object RunId)
$steps = @($steps | Sort-Object { $order.IndexOf($_.RunId) }, {
    switch -Wildcard ($_.Step) {
        'implement' { 0 }
        'continue' { 0 }
        'review_*' { 1 }
        'cross_check_*' { 2 }
        'triage' { 3 }
        default { 4 }
    }
}, { $_.Step })
# Runs are numbered in start order. A run's requests are its steps' requests, when any step reports them.
foreach ($run in $runs) {
    $number = [array]::IndexOf($order, $run.RunId) + 1
    $runSteps = @($steps | Where-Object { $_.RunId -ceq $run.RunId })
    foreach ($step in $runSteps) { $step.Run = $number }
    $counted = @($runSteps | Where-Object { $null -ne $_.Requests })
    $run | Add-Member -NotePropertyName Run -NotePropertyValue $number
    $run | Add-Member -NotePropertyName Requests -NotePropertyValue $(if ($counted.Count) { [long]($counted | Measure-Object Requests -Sum).Sum })
}

# Coordinating sessions.
function Measure-CodexSession([string]$Path, [string]$Role) {
    $meta = $null; $model = $null; $models = @{}; $efforts = [ordered]@{}
    $requests = 0; $uncached = 0L; $cached = 0L; $writes = 0L; $output = 0L; $reasoning = 0L; $usd = [decimal]0; $unpriced = 0
    $turns = [Collections.Generic.List[object]]::new(); $turnStart = $null; $waits = 0; $first = $null; $last = $null
    foreach ($record in Read-Lines $Path) {
        if ($record.timestamp) { $first = $first ?? $record.timestamp; $last = $record.timestamp }
        $payload = $record.payload
        switch ($record.type) {
            'session_meta' { $meta = $meta ?? $payload }
            'turn_context' { $model = $payload.model; if ($payload.effort) { $efforts[$payload.effort] = 1 } }
            'token_usage_record' {
                $usage = $payload.usage
                $requests++
                $in = [long]$usage.input_tokens; $hit = [long]$usage.cached_input_tokens; $write = [long]$usage.cache_write_input_tokens
                $uncached += $in - $hit - $write; $cached += $hit; $writes += $write
                $output += [long]$usage.output_tokens; $reasoning += [long]$usage.reasoning_output_tokens
                $models[$model] = 1 + [int]$models[$model]
                $price = Get-Price $model ($in - $hit - $write) $hit $write 0 ([long]$usage.output_tokens)
                if ($null -eq $price) { $unpriced++ } else { $usd += $price }
            }
            'event_msg' {
                if ($payload.type -ceq 'task_started') { $turnStart = $record.timestamp }
                elseif ($payload.type -cin @('task_complete', 'turn_aborted') -and $turnStart) {
                    $turns.Add([pscustomobject]@{ Start = $turnStart; End = $record.timestamp
                        Seconds = [math]::Round((([datetimeoffset]$record.timestamp) - ([datetimeoffset]$turnStart)).TotalSeconds, 1)
                        Error = $payload.error.message })
                    $turnStart = $null
                }
            }
            'response_item' {
                # A bounded wait on a running launcher is a write_stdin call with no input.
                if ($payload.type -cin @('custom_tool_call', 'function_call')) {
                    $text = "$($payload.input)$($payload.arguments)"
                    $waits += ([regex]::Matches($text, 'write_stdin\(\{[^}]*chars:\s*""')).Count
                }
            }
        }
    }
    [pscustomobject]@{
        Session = $meta.id; Role = $Role; Host = 'codex'; Path = $Path; Models = @($models.Keys | Where-Object { $_ }); Efforts = @($efforts.Keys)
        FirstAt = $first; LastAt = $last; Requests = $requests; Turns = @($turns)
        ActiveSeconds = [math]::Round((@($turns | ForEach-Object Seconds) | Measure-Object -Sum).Sum, 1)
        WaitCalls = $waits
        Tokens = [pscustomobject]@{ UncachedInput = $uncached; CachedInput = $cached; InputCacheWrites = $writes; Output = $output; Reasoning = $reasoning }
        EstimatedUsd = $(if ($requests -gt $unpriced) { $usd }); UnpricedRequests = $unpriced
    }
}

function Measure-ClaudeSession([string]$Path, [string]$Role) {
    $messages = [ordered]@{}; $turns = [Collections.Generic.List[object]]::new()
    $turnStart = $null; $turnEnd = $null; $first = $null; $last = $null
    # Time spent waiting for the user's answer to a question or plan is not active time.
    $questions = @{}; $userWait = 0.0; $efforts = [ordered]@{}
    function Close-Turn {
        if ($turnStart -and $turnEnd) {
            $total = (([datetimeoffset]$turnEnd) - ([datetimeoffset]$turnStart)).TotalSeconds
            $turns.Add([pscustomobject]@{ Start = $turnStart; End = $turnEnd
                Seconds = [math]::Round($total - $userWait, 1); UserWaitSeconds = [math]::Round($userWait, 1); Error = $null })
        }
    }
    foreach ($record in Read-Lines $Path) {
        if (!$record.timestamp) { continue }
        $first = $first ?? $record.timestamp; $last = $record.timestamp
        # Claude Code writes <synthetic> messages for errors and interrupts. No model ran for them.
        if ($record.type -ceq 'assistant' -and $record.message.usage -and $record.message.model -cne '<synthetic>') {
            $messages[$record.message.id] = $record.message
            if ($record.effort) { $efforts[$record.effort] = 1 }
            $turnEnd = $record.timestamp
            foreach ($block in @($record.message.content | Where-Object { $_.type -ceq 'tool_use' })) {
                if ($block.name -cin @('AskUserQuestion', 'ExitPlanMode')) { $questions[$block.id] = $record.timestamp }
            }
        } elseif ($record.type -ceq 'user' -and !$record.isSidechain -and !$record.isMeta) {
            $content = $record.message.content
            $prompt = $content -is [string] -or @($content | Where-Object { $_.type -ceq 'text' }).Count -gt 0
            $results = @($content | Where-Object { $_.type -ceq 'tool_result' })
            if ($prompt -and !$results.Count) {
                Close-Turn
                $turnStart = $record.timestamp; $turnEnd = $null; $userWait = 0.0
            } else {
                foreach ($result in $results) {
                    if ($questions.ContainsKey($result.tool_use_id)) {
                        $userWait += (([datetimeoffset]$record.timestamp) - ([datetimeoffset]$questions[$result.tool_use_id])).TotalSeconds
                        $questions.Remove($result.tool_use_id)
                    }
                }
                $turnEnd = $record.timestamp
            }
        }
    }
    Close-Turn
    $uncached = 0L; $cached = 0L; $writes = 0L; $output = 0L; $usd = [decimal]0; $unpriced = 0; $models = @{}
    foreach ($message in $messages.Values) {
        $usage = $message.usage
        $long = [long]$usage.cache_creation.ephemeral_1h_input_tokens
        $allWrites = [long]$usage.cache_creation_input_tokens
        $uncached += [long]$usage.input_tokens; $cached += [long]$usage.cache_read_input_tokens; $writes += $allWrites
        $output += [long]$usage.output_tokens
        $models[$message.model] = 1 + [int]$models[$message.model]
        $price = Get-Price $message.model ([long]$usage.input_tokens) ([long]$usage.cache_read_input_tokens) ($allWrites - $long) $long ([long]$usage.output_tokens)
        if ($null -eq $price) { $unpriced++ } else { $usd += $price }
    }
    [pscustomobject]@{
        # A forked session keeps its parent's ID in its records, so the file name identifies it.
        Session = [IO.Path]::GetFileNameWithoutExtension($Path); Role = $Role; Host = 'claude'; Path = $Path; Models = @($models.Keys | Where-Object { $_ }); Efforts = @($efforts.Keys)
        FirstAt = $first; LastAt = $last; Requests = $messages.Count; Turns = @($turns)
        ActiveSeconds = [math]::Round((@($turns | ForEach-Object Seconds) | Measure-Object -Sum).Sum, 1)
        WaitCalls = $null
        Tokens = [pscustomobject]@{ UncachedInput = $uncached; CachedInput = $cached; InputCacheWrites = $writes; Output = $output; Reasoning = $null }
        EstimatedUsd = $(if ($messages.Count -gt $unpriced) { $usd }); UnpricedRequests = $unpriced
    }
}

$sessions = [Collections.Generic.List[object]]::new()
foreach ($path in $HostSession) {
    $file = Get-Item -LiteralPath $path
    $head = Get-Content -LiteralPath $file.FullName -TotalCount 1 | ConvertFrom-Json -Depth 64
    if ($head.type -ceq 'session_meta') {
        $sessions.Add((Measure-CodexSession $file.FullName 'host'))
        $parent = $head.payload.id
        foreach ($child in Get-ChildItem -LiteralPath $file.DirectoryName -Filter 'rollout-*.jsonl') {
            if ($child.FullName -eq $file.FullName) { continue }
            $childHead = Get-Content -LiteralPath $child.FullName -TotalCount 1 | ConvertFrom-Json -Depth 64
            if ($childHead.payload.parent_thread_id -ceq $parent) {
                $kind = if ($childHead.payload.thread_source) { $childHead.payload.thread_source } else { 'subagent' }
                $sessions.Add((Measure-CodexSession $child.FullName $kind))
            }
        }
    } else {
        $sessions.Add((Measure-ClaudeSession $file.FullName 'host'))
        # Claude Code keeps subagent transcripts beside the session.
        $subagents = Join-Path $file.DirectoryName "$($file.BaseName)/subagents"
        if (Test-Path -LiteralPath $subagents -PathType Container) {
            foreach ($child in Get-ChildItem -LiteralPath $subagents -Filter '*.jsonl') {
                $sessions.Add((Measure-ClaudeSession $child.FullName 'subagent'))
            }
        }
    }
}

function Add-Sum($Items, [string]$Property) {
    $values = @($Items | ForEach-Object { $_.$Property } | Where-Object { $null -ne $_ })
    if ($values.Count) { $sum = [decimal]0; foreach ($value in $values) { $sum += [decimal]$value }; $sum }
}
$pipelineUsd = Add-Sum $runs 'EstimatedUsd'
$hostUsd = Add-Sum $sessions 'EstimatedUsd'
$byProvider = [ordered]@{}
foreach ($step in $steps) {
    if ($null -eq $step.EstimatedUsd) { continue }
    $byProvider[$step.Provider] = [decimal]$byProvider[$step.Provider] + [decimal]$step.EstimatedUsd
}
$result = [ordered]@{
    Workspace = $round.Workspace
    EvidenceRoot = $round.EvidenceRoot
    PricesAsOf = $(if ($prices) { $prices.AsOf })
    Runs = $runs
    Steps = @($steps)
    Sessions = @($sessions)
    Totals = [ordered]@{
        PipelineWallSeconds = (Add-Sum $runs 'WallSeconds')
        PipelineRequests = (Add-Sum $runs 'Requests')
        PipelineUsd = $pipelineUsd
        PipelineUsdByProvider = $byProvider
        # Subsessions run inside the host's turns, so only the host's turns count as active time.
        HostActiveSeconds = (Add-Sum @($sessions | Where-Object Role -eq 'host') 'ActiveSeconds')
        HostRequests = (Add-Sum $sessions 'Requests')
        HostUsd = $hostUsd
        Usd = $(if ($null -ne $pipelineUsd -or $null -ne $hostUsd) { [decimal]$pipelineUsd + [decimal]$hostUsd })
        UnpricedSteps = @($steps | Where-Object { $null -eq $_.EstimatedUsd } | ForEach-Object { "$($_.RunId.Substring(0, 8))/$($_.Step)" })
        UnpricedSessions = @($sessions | Where-Object { $_.UnpricedRequests } | ForEach-Object { "$($_.Role) ($($_.Models -join ', '))" })
    }
}
if ($Json) { return ($result | ConvertTo-Json -Depth 10) }

function F($Value, [string]$Format = 'N0') { if ($null -eq $Value) { '-' } else { ([decimal]$Value).ToString($Format) } }
function Usd($Value) { if ($null -eq $Value) { '-' } else { '$' + ([decimal]$Value).ToString('N2') } }
function Time($Seconds) { if ($null -eq $Seconds) { '-' } else { [timespan]::FromSeconds([double]$Seconds).ToString('h\:mm\:ss') } }
$out = [Collections.Generic.List[string]]::new()
$out.Add('## Feature Review runs')
$out.Add('')
$out.Add('| Run | Mode | Started (UTC) | Wall | Outcome | Absent reviewers | Findings | Requests | Uncached in | Cached in | Cache writes | Output | Cost |')
$out.Add('|---:|---|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|')
foreach ($run in $runs) {
    $mode = $run.Mode
    if ($run.ResumedFrom) {
        $source = [array]::IndexOf($order, $run.ResumedFrom) + 1
        $mode = "$mode, resumes $(if ($source) { "run $source" } else { $run.ResumedFrom.Substring(0, [math]::Min(8, $run.ResumedFrom.Length)) })"
    }
    $outcome = $run.Outcome
    if ($run.StopReason) {
        $outcome = "$outcome ($($run.StopReason.Class) at $($run.StopReason.Step)$(if ($run.NextPhase) { ", next $($run.NextPhase)" }))"
    }
    $absent = if ($run.AbsentReviewers.Count) {
        ($run.AbsentReviewers | ForEach-Object { "$($_.Letter) ($($_.Step), $($_.Class)$(if ($_.ResetsAt) { ", resets $($_.ResetsAt)" }))" }) -join '; '
    } else { '-' }
    $out.Add("| $($run.Run) | $mode | $(if ($run.StartedAt) { ([datetimeoffset]$run.StartedAt).UtcDateTime.ToString('yyyy-MM-dd HH:mm') }) | $(Time $run.WallSeconds) | $outcome | $absent | $($run.Findings) | $(F $run.Requests) | $(F $run.Tokens.UncachedInput) | $(F $run.Tokens.CachedInput) | $(F $run.Tokens.InputCacheWrites) | $(F $run.Tokens.Output) | $(Usd $run.EstimatedUsd) |")
}
$out.Add('')
$out.Add('| Run · Step | Model | Effort | Requests | Time | Uncached in | Cached in | Cache writes | Output | Cost |')
$out.Add('|---|---|---|---:|---|---:|---:|---:|---:|---:|')
foreach ($step in $steps) {
    $out.Add("| $($step.Run) · $($step.Step) | $($step.Model) | $(if ($step.Effort) { $step.Effort } else { '-' }) | $(F $step.Requests) | $(Time $step.DurationSeconds) | $(F $step.Tokens.UncachedInput) | $(F $step.Tokens.CachedInput) | $(F $step.Tokens.InputCacheWrites) | $(F $step.Tokens.Output) | $(Usd $step.EstimatedUsd) |")
}
if ($sessions.Count) {
    $out.Add('')
    $out.Add('## Coordinating session')
    $out.Add('')
    $out.Add('| Session | Role | Models | Effort | Requests | Turns | Active | Empty waits | Uncached in | Cached in | Cache writes | Output | Cost |')
    $out.Add('|---|---|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|')
    foreach ($session in $sessions) {
        $out.Add("| ``$("$($session.Session)".Substring(0, [math]::Min(8, "$($session.Session)".Length)))`` | $($session.Role) | $($session.Models -join ', ') | $(if ($session.Efforts.Count) { $session.Efforts -join ', ' } else { '-' }) | $($session.Requests) | $($session.Turns.Count) | $(Time $session.ActiveSeconds) | $(F $session.WaitCalls) | $(F $session.Tokens.UncachedInput) | $(F $session.Tokens.CachedInput) | $(F $session.Tokens.InputCacheWrites) | $(F $session.Tokens.Output) | $(Usd $session.EstimatedUsd) |")
    }
    $coordinator = $sessions | Where-Object Role -eq 'host' | Select-Object -First 1
    $out.Add('')
    $out.Add('| Turn | Started (UTC) | Active | User wait | Note |')
    $out.Add('|---:|---|---|---|---|')
    $index = 0
    foreach ($turn in $coordinator.Turns) {
        $index++
        $out.Add("| $index | $(([datetimeoffset]$turn.Start).UtcDateTime.ToString('yyyy-MM-dd HH:mm')) | $(Time $turn.Seconds) | $(Time $turn.UserWaitSeconds) | $("$($turn.Error)" -replace '\|', '/') |")
    }
}
$out.Add('')
$out.Add('## Totals')
$out.Add('')
if ($runs.Count) {
    $out.Add("- Pipeline: $(Time $result.Totals.PipelineWallSeconds) wall time, $(F $result.Totals.PipelineRequests) model requests, $(Usd $pipelineUsd) ($(($byProvider.Keys | ForEach-Object { "$_ $(Usd $byProvider[$_])" }) -join ', ')).")
} else {
    $out.Add('- Pipeline: no Feature Review runs found.')
}
if ($sessions.Count) {
    $out.Add("- Coordinating session: $(Time $result.Totals.HostActiveSeconds) active, $(F $result.Totals.HostRequests) model requests, $(Usd $hostUsd).")
}
$out.Add("- Total: $(Usd $result.Totals.Usd). Prices as of $($result.PricesAsOf). Recorded provider costs where available, API-rate estimates otherwise.")
if ($result.Totals.UnpricedSteps.Count -or $result.Totals.UnpricedSessions.Count) {
    $out.Add("- Partial: no price for $((@($result.Totals.UnpricedSteps) + @($result.Totals.UnpricedSessions)) -join ', ').")
}
$out -join "`n"
