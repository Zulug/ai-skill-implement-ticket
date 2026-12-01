#Requires -Version 7.3
# Starts a provider CLI session, or resumes one, with a message in its own process and returns at
# once. Hosts without subagents use it to start the worker and to pass results between sessions.
[CmdletBinding(DefaultParameterSetName = 'Text')]
param(
    [Parameter(Mandatory)][ValidateSet('codex', 'claude')][string]$Provider,
    # The session to resume. Without it, a new session starts.
    [string]$Session,
    [Parameter(Mandatory, ParameterSetName = 'Text')][string]$Message,
    # A UTF-8 file with the message, for text that is hard to quote, such as JSON.
    [Parameter(Mandatory, ParameterSetName = 'File')][string]$MessageFile,
    [Parameter(Mandatory)][string]$Workspace,
    # The session's JSONL output. Defaults to a file in the temporary directory.
    [string]$Log = (Join-Path ([IO.Path]::GetTempPath()) "implement-ticket-$([guid]::NewGuid()).jsonl")
)

$ErrorActionPreference = 'Stop'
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

$arguments = switch ($Provider) {
    'codex' { @('exec', '--skip-git-repo-check', '--json') + $(if ($Session) { @('resume', $Session) }) + '-' }
    'claude' { @('--print', '--output-format', 'stream-json', '--verbose') + $(if ($Session) { @('--resume', $Session) }) }
}
if ($Provider -eq 'claude') { Remove-Item Env:CLAUDECODE -ErrorAction Ignore }

if ($MessageFile) { $Message = [IO.File]::ReadAllText((Get-Item -LiteralPath $MessageFile).FullName) }
$stdin = [IO.Path]::Combine([IO.Path]::GetTempPath(), "implement-ticket-$([guid]::NewGuid()).txt")
[IO.File]::WriteAllText($stdin, $Message, [Text.UTF8Encoding]::new($false))
[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Log))
Push-Location -LiteralPath $root
try {
    if ($IsWindows) {
        $process = Start-Process -FilePath $executable -ArgumentList $arguments -WindowStyle Hidden -PassThru `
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
[IO.File]::Delete($stdin)
if (!$sessionId) {
    $detail = if ([IO.File]::Exists("$Log.err")) { (Get-Content -LiteralPath "$Log.err" -Tail 20) -join "`n" }
    throw "The $Provider session did not start. See $Log and $Log.err.`n$detail"
}
[ordered]@{ Provider = $Provider; SessionId = $sessionId; Log = $Log } | ConvertTo-Json -Compress
