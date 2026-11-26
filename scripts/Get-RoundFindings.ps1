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

# A finding is fixed only when the peer confirms it and both reviewers rate it P0-P2. A peer
# that confirms without assigning a priority accepts the proposed one.
$actionable = @('P0', 'P1', 'P2')
$fix = [Collections.Generic.List[object]]::new()
$notFixed = [Collections.Generic.List[object]]::new()
foreach ($finding in $report.Findings) {
    $peerPriority = if ($finding.PeerPriority -and $finding.PeerPriority -cne 'unassigned') { $finding.PeerPriority }
        elseif ($finding.Verdict -ceq 'confirmed') { $finding.ProposedPriority }
    $reason = switch -CaseSensitive ($finding.Verdict) {
        'confirmed' {
            if ($finding.ProposedPriority -cin $actionable -and $peerPriority -cin $actionable) { $null } else { 'low_priority' }
        }
        'disputed' { 'peer_disputed' }
        'needs_evidence' { 'peer_needs_evidence' }
        default { 'not_cross_checked' }
    }
    $entry = [pscustomobject]@{
        Id = "$($finding.Origin)/$($finding.Id)"
        Location = $finding.Location
        Evidence = $finding.Evidence
        Impact = $finding.Impact
        ProposedFix = $finding.ProposedFix
        ProposedPriority = $finding.ProposedPriority
        PeerPriority = $peerPriority
        Verdict = $finding.Verdict
        PeerRationale = $finding.PeerRationale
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
