#Requires -Version 7.3
# Starts a provider CLI session, or resumes one, with a message in its own process and returns at
# once. The coordinator starts and resumes the worker with it on every host, and the worker can
# resume the coordinator with the result. -Identify prints the calling session instead.
[CmdletBinding(DefaultParameterSetName = 'Text')]
param(
    # Defaults to the provider of the calling session.
    [ValidateSet('codex', 'claude')][string]$Provider,
    # The session to resume. Without it, a new session starts.
    [Parameter(ParameterSetName = 'Text')][Parameter(ParameterSetName = 'File')][string]$Session,
    [Parameter(Mandatory, ParameterSetName = 'Text')][string]$Message,
    # A UTF-8 file with the message, for text that is hard to quote, such as JSON.
    [Parameter(Mandatory, ParameterSetName = 'File')][string]$MessageFile,
    [Parameter(Mandatory, ParameterSetName = 'Text')][Parameter(Mandatory, ParameterSetName = 'File')]
    [string]$Workspace,
    # The session's JSONL output. Defaults to a file in the temporary directory.
    [Parameter(ParameterSetName = 'Text')][Parameter(ParameterSetName = 'File')]
    [string]$Log = (Join-Path ([IO.Path]::GetTempPath()) "implement-ticket-$([guid]::NewGuid()).jsonl"),
    # Start or resume the worker with this ledger folder. The worker gets only the permissions it
    # needs: running pwsh script files and writing the ledger folder and the review evidence folder.
    [Parameter(ParameterSetName = 'Text')][Parameter(ParameterSetName = 'File')][string]$WorkerLedger,
    # Print the calling session's provider and session ID, then exit.
    [Parameter(Mandatory, ParameterSetName = 'Identify')][switch]$Identify
)

$ErrorActionPreference = 'Stop'
# The calling session, from the variables each provider sets for the commands it runs.
$caller = if ($env:CODEX_THREAD_ID) { @{ Provider = 'codex'; SessionId = $env:CODEX_THREAD_ID } }
elseif ($env:CLAUDE_CODE_SESSION_ID) { @{ Provider = 'claude'; SessionId = $env:CLAUDE_CODE_SESSION_ID } }
if ($Identify) {
    if (!$caller) { throw 'The calling session is unknown. Run this from a provider session.' }
    [ordered]@{ Provider = $caller.Provider; SessionId = $caller.SessionId } | ConvertTo-Json -Compress
    return
}
if (!$Provider) {
    if (!$caller) { throw 'The calling provider is unknown. Pass -Provider.' }
    $Provider = $caller.Provider
}
$root = (Get-Item -LiteralPath $Workspace).FullName
$Log = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Log)
$name = if ($IsWindows) { "$Provider.exe" } else { $Provider }
$executable = switch ($Provider) {
    'codex' { $env:CODEX_BIN_PATH }
    'claude' { $env:CLAUDE_BIN_PATH }
}
if (!$executable) { $executable = (Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
if (!$executable -and $Provider -eq 'claude') { $executable = Join-Path $HOME ".local/bin/$name" }
if (!$executable -or !(Test-Path -LiteralPath $executable -PathType Leaf)) { throw "Install the $Provider CLI." }

$access = @()
if ($WorkerLedger) {
    $ledgerFolder = [IO.Directory]::CreateDirectory(
        $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkerLedger)).FullName
    $evidenceFolder = [IO.Directory]::CreateDirectory((Join-Path $HOME '.feature-review')).FullName
    $access = switch ($Provider) {
        # The sandbox keeps the user's mode. These folders become writable inside it.
        'codex' { @('--add-dir', $ledgerFolder, '--add-dir', $evidenceFolder) }
        'claude' {
            # Permission rules name an absolute path as //c/Users/... on Windows and //home/... elsewhere.
            $rule = ($ledgerFolder -replace '\\', '/') -replace '^([A-Za-z]):', { "/$($_.Groups[1].Value.ToLowerInvariant())" }
            $rule = "/$($rule.TrimEnd('/'))/**"
            # The PowerShell tool refuses any nested pwsh process, so the worker runs scripts through Bash.
            @('--add-dir', $ledgerFolder, '--disallowedTools', 'PowerShell', '--allowedTools',
                'Bash(pwsh -NoProfile -File:*)', "Read($rule)", "Write($rule)", "Edit($rule)", 'Skill(feature-review)')
        }
    }
}
$arguments = switch ($Provider) {
    'codex' { @('exec', '--skip-git-repo-check', '--json') + $access + $(if ($Session) { @('resume', $Session) }) + '-' }
    'claude' {
        @('--print', '--output-format', 'stream-json', '--verbose') + $(if ($Session) { @('--resume', $Session) }) + $access
    }
}
if ($Provider -eq 'claude') { Remove-Item Env:CLAUDECODE -ErrorAction Ignore }

# Windows passes one command line. Quote each argument the way the C runtime splits it.
function ConvertTo-CommandLineArgument([string]$Value) {
    if ($Value -and $Value -notmatch '[\s"]') { return $Value }
    '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

if ($MessageFile) { $Message = [IO.File]::ReadAllText((Get-Item -LiteralPath $MessageFile).FullName) }
$stdin = [IO.Path]::Combine([IO.Path]::GetTempPath(), "implement-ticket-$([guid]::NewGuid()).txt")
[IO.File]::WriteAllText($stdin, $Message, [Text.UTF8Encoding]::new($false))
[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Log))
Push-Location -LiteralPath $root
try {
    if ($IsWindows) {
        $commandLine = ($arguments | ForEach-Object { ConvertTo-CommandLineArgument $_ }) -join ' '
        $process = Start-Process -FilePath $executable -ArgumentList $commandLine -WindowStyle Hidden -PassThru `
            -RedirectStandardInput $stdin -RedirectStandardOutput $Log -RedirectStandardError "$Log.err"
        $running = { !$process.HasExited }
    } else {
        # The shell exits at once, so the session outlives the caller.
        $info = [Diagnostics.ProcessStartInfo]::new('/bin/sh')
        foreach ($argument in @('-c', 'in=$1; log=$2; shift 2; nohup "$@" <"$in" >>"$log" 2>"$log.err" & echo $!',
            'sh', $stdin, $Log, $executable) + $arguments) {
            $info.ArgumentList.Add($argument)
        }
        $info.UseShellExecute = $false
        $info.RedirectStandardOutput = $true
        $shell = [Diagnostics.Process]::Start($info)
        $sessionProcess = [int]$shell.StandardOutput.ReadToEnd().Trim()
        $shell.WaitForExit()
        $shell.Dispose()
        $running = { [bool](Get-Process -Id $sessionProcess -ErrorAction SilentlyContinue) }
    }
} finally {
    Pop-Location
}

# Wait only for the session ID in the first output records, then leave the session running.
$sessionId = $null
$clock = [Diagnostics.Stopwatch]::StartNew()
while (!$sessionId -and $clock.Elapsed.TotalSeconds -lt 120) {
    if ([IO.File]::Exists($Log)) {
        $stream = [IO.File]::Open($Log, 'Open', 'Read', 'ReadWrite')
        try {
            $reader = [IO.StreamReader]::new($stream)
            while (!$sessionId -and $null -ne ($line = $reader.ReadLine())) {
                $record = try { $line | ConvertFrom-Json } catch { $null }
                if ($record.type -ceq 'thread.started') { $sessionId = $record.thread_id }
                elseif ($record.type -ceq 'system' -and $record.session_id) { $sessionId = $record.session_id }
            }
        } finally {
            $stream.Dispose()
        }
    }
    if (!$sessionId) {
        if (!(& $running)) { break }
        Start-Sleep -Milliseconds 200
    }
}
# On Windows the session can hold its input file open. A leftover temporary file is not a failure.
try { [IO.File]::Delete($stdin) } catch [IO.IOException] { }
if (!$sessionId) {
    $detail = if ([IO.File]::Exists("$Log.err")) { (Get-Content -LiteralPath "$Log.err" -Tail 20) -join "`n" }
    throw "The $Provider session did not start. See $Log and $Log.err.`n$detail"
}
[ordered]@{ Provider = $Provider; SessionId = $sessionId; Log = $Log } | ConvertTo-Json -Compress
