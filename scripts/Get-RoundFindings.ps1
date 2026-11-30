# Splits one feature-review round's findings into those the implementer must fix and those left
# for the handover. The run data comes from feature-review's own report, so this script holds
# only implement-ticket's fix rule.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Transcript,
    [Parameter(Mandatory)][string]$Workspace,
    [string]$FeatureReviewDirectory = (& (Join-Path $PSScriptRoot 'Get-FeatureReviewDirectory.ps1'))
)

$ErrorActionPreference = 'Stop'
$reportScript = Join-Path $FeatureReviewDirectory 'scripts/Get-ReviewRunReport.ps1'
$report = & $reportScript -Transcript $Transcript -Workspace $Workspace | ConvertFrom-Json

# Setups with more than two reviewers report each finding's median priority and every peer's
# verdict. The two-reviewer setup reports the one peer's verdict instead; the median of its two
# votes, the proposed priority and the peer's, is the lower one. Disputes and requests for
# evidence rank below P3.
$voteRank = @{ P0 = 0; P1 = 1; P2 = 2; P3 = 3; dispute = 4; needs_evidence = 4 }
function ConvertTo-MedianFinding($Finding) {
    if ($Finding.PSObject.Properties['Priority']) { return $Finding }
    $peer = $Finding.AssessedBy -replace '^cross_check_'
    $vote = switch -CaseSensitive ($Finding.Verdict) {
        # A confirmation without a priority accepts the proposed one.
        'confirmed' { if ($Finding.PeerPriority -cin @('P0', 'P1', 'P2', 'P3')) { $Finding.PeerPriority } else { $Finding.ProposedPriority } }
        'disputed' { 'dispute' }
        'needs_evidence' { 'needs_evidence' }
        default { $null }
    }
    $priority = if (!$vote) { 'unknown' }
        elseif ($voteRank[$vote] -gt $voteRank[$Finding.ProposedPriority]) { $vote }
        else { $Finding.ProposedPriority }
    [pscustomobject]@{
        Key = "$($Finding.Origin -replace '^review_')/$($Finding.Id)"
        Location = $Finding.Location
        Evidence = $Finding.Evidence
        Impact = $Finding.Impact
        ProposedFix = $Finding.ProposedFix
        Priority = $priority
        Votes = @($Finding.ProposedPriority, $vote | Where-Object { $_ })
        Assessments = @([pscustomobject]@{
            Reviewer = "review_$peer"
            Verdict = $Finding.Verdict
            Priority = $Finding.PeerPriority
            Rationale = $Finding.PeerRationale
        })
    }
}

# A finding is fixed when its priority, the median of all reviewers' votes, is P0-P2.
$fix = [Collections.Generic.List[object]]::new()
$notFixed = [Collections.Generic.List[object]]::new()
foreach ($source in $report.Findings) {
    $finding = ConvertTo-MedianFinding $source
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
