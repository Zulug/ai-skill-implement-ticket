# Classifies the outcomes reported by Feature Review for one round.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Transcript,
    [Parameter(Mandatory)][string]$Workspace,
    [string]$FeatureReviewDirectory = (& (Join-Path $PSScriptRoot 'Get-FeatureReviewDirectory.ps1'))
)

$ErrorActionPreference = 'Stop'
$reportScript = Join-Path $FeatureReviewDirectory 'scripts/Get-ReviewRunReport.ps1'
# The continuation fields give the round ID that qualifies this round's source IDs in later rounds.
$report = & $reportScript -Transcript $Transcript -Workspace $Workspace -IncludeContinuation | ConvertFrom-Json

$fix = [Collections.Generic.List[object]]::new()
$fixIfEvidenceFound = [Collections.Generic.List[object]]::new()
$notFixed = [Collections.Generic.List[object]]::new()
foreach ($finding in $report.Findings) {
    switch -CaseSensitive ($finding.Outcome) {
        'fix' { $fix.Add($finding) }
        'fix_if_evidence_found' { $fixIfEvidenceFound.Add($finding) }
        'not_fixed' {
            $reason = switch -CaseSensitive ($finding.Priority) {
                'P3' { 'low_priority' }
                'dispute' { 'peer_disputed' }
                'needs_evidence' { 'peer_needs_evidence' }
                default { 'not_cross_checked' }
            }
            $finding | Add-Member -NotePropertyName Reason -NotePropertyValue $reason
            $notFixed.Add($finding)
        }
    }
}

$discarded = @(foreach ($issue in $report.Resolved) {
    $result = $report.Implementer.EvidenceResults |
        Where-Object { $_.Key -ceq $issue.Key -and $_.Result -ceq 'not_found' } |
        Select-Object -First 1
    if ($result) {
        [pscustomobject]@{
            Key = $issue.Key
            SourceIds = $issue.SourceIds
            Location = $issue.Location
            Votes = $issue.Votes
            Evidence = $result.Evidence
            TriageNote = $issue.TriageNote
        }
    }
})

[pscustomobject]@{
    RunId = $report.RunId
    # The first run of a paused and resumed round. Later rounds cite this round's source IDs with it.
    RoundId = $(if ($report.RoundId) { $report.RoundId } else { $report.RunId })
    Completed = $report.Completed
    Transcript = $report.Transcript
    Problems = @($report.Problems)
    MissingReviewOutputs = @($report.MissingReviewOutputs)
    Implementer = $report.Implementer
    # Each reviewer's status. Absent votes and verdicts stay in the findings unchanged.
    Reviewers = @($report.Reviewers)
    # Completed steps that a resume or a later round keeps.
    SavedSteps = @($report.Steps | ForEach-Object Step)
    Fix = @($fix)
    FixIfEvidenceFound = @($fixIfEvidenceFound)
    NotFixed = @($notFixed)
    Discarded = $discarded
} | ConvertTo-Json -Depth 10
