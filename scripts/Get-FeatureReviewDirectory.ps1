#Requires -Version 7.3

$parent = Join-Path $PSScriptRoot '../..'
foreach ($name in 'feature-review', 'ai-skill-feature-review', 'archon-review') {
    $directory = Join-Path $parent $name
    if (Test-Path -LiteralPath (Join-Path $directory 'Invoke-FeatureReview.ps1') -PathType Leaf) {
        return (Get-Item -LiteralPath $directory).FullName
    }
}
throw 'Place an up-to-date Feature Review checkout beside implement-ticket.'
