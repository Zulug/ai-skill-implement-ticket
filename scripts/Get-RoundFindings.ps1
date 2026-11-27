# Splits one archon-review round's findings into those the implementer must fix and those left
# for the handover. The run data comes from archon-review's own report, so this script holds
# only implement-ticket's fix rule.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Transcript,
    [Parameter(Mandatory)][string]$Workspace
)

$ErrorActionPreference = 'Stop'
$reportScript = Join-Path $PSScriptRoot '..\..\archon-review\scripts\Get-ArchonRunReport.ps1'
$report = & $reportScript -Transcript $Transcript -Workspace $Workspace | ConvertFrom-Json

# A finding is fixed when its priority, the median of all reviewers' votes, is P0-P2.
$fix = [Collections.Generic.List[object]]::new()
$notFixed = [Collections.Generic.List[object]]::new()
foreach ($finding in $report.Findings) {
    $reason = switch -CaseSensitive ($finding.Priority) {
        { $_ -cin @('P0', 'P1', 'P2') } { $null; break }
        'P3' { 'low_priority' }
        'dispute' { 'peer_disputed' }
        'needs_evidence' { 'peer_needs_evidence' }
        default { 'not_cross_checked' }
    }
    $entry = [pscustomobject]@{
        Id = $finding.Key
        Location = $finding.Location
        Evidence = $finding.Evidence
        Impact = $finding.Impact
        ProposedFix = $finding.ProposedFix
        Priority = $finding.Priority
        Votes = @($finding.Votes)
        Assessments = @($finding.Assessments)
        Reason = $reason
    }
    if ($reason) { $notFixed.Add($entry) } else { $fix.Add($entry) }
}

[pscustomobject]@{
    RunId = $report.RunId
    Completed = $report.Completed
    Transcript = $report.Transcript
    Problems = @($report.Problems)
    MissingReviewOutputs = @($report.MissingReviewOutputs)
    Implementer = $report.Implementer
    Fix = @($fix)
    NotFixed = @($notFixed)
} | ConvertTo-Json -Depth 10
