#Requires -Version 7.3
# Waits until the worker writes a complete result file, then prints one JSON line and exits. A
# coordinator with a monitor tool runs it there and ends its turn, so the result wakes it.
param(
    [Parameter(Mandatory)][string]$ResultFile,
    # 0 waits without a limit. On a timeout it prints a line with Status "timeout".
    [int]$TimeoutSeconds = 0
)

$ErrorActionPreference = 'Stop'
$path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultFile)
$folder = [IO.Path]::GetDirectoryName($path)
if (![IO.Directory]::Exists($folder)) { throw "The result folder does not exist: $folder" }

# A file that is still being written does not parse yet.
function Read-Result {
    if (![IO.File]::Exists($path)) { return $null }
    try {
        $result = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    } catch {
        return $null
    }
    if ($result.Result) { $result = $result.Result }
    @{ Status = [string]$result.Status }
}

$watcher = [IO.FileSystemWatcher]::new($folder, [IO.Path]::GetFileName($path))
$clock = [Diagnostics.Stopwatch]::StartNew()
try {
    $watcher.EnableRaisingEvents = $true
    while (!($result = Read-Result)) {
        if ($TimeoutSeconds -gt 0 -and $clock.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
            [ordered]@{ ResultFile = $path; Status = 'timeout' } | ConvertTo-Json -Compress
            return
        }
        # The short timeout covers a change that lands between the read and the wait.
        [void]$watcher.WaitForChanged([IO.WatcherChangeTypes]::All, 5000)
    }
} finally {
    $watcher.Dispose()
}
[ordered]@{ ResultFile = $path; Status = $result.Status } | ConvertTo-Json -Compress
