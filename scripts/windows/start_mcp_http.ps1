<#
.SYNOPSIS
Start / stop the Recaf MCP server over streamable HTTP on Windows.

.DESCRIPTION
Counterpart of scripts/linux/start_mcp_http.sh. The Windows default is the
low-footprint mode: only this Python process stays resident. A tool call that
finds no Recaf starts a headless one (no window), and headless Recaf it started
is stopped again after -IdleStop seconds without a call (GUI windows are left
alone). Windows you open yourself are never touched.

  .\start_mcp_http.ps1 start            # http://127.0.0.1:8751/mcp
  .\start_mcp_http.ps1 status
  .\start_mcp_http.ps1 stop             # also stops the headless Recaf it started

-NoAutoStart and -IdleStop 0 restore the plain behaviour (Recaf must already run).
Logs: logs\mcp-http.log, pid: .run\mcp-http.pid.
#>
param(
    [ValidateSet('start', 'stop', 'status', 'restart')]
    [string]$Action = 'start',
    [string]$ListenHost = $(if ($env:RECAF_MCP_HTTP_HOST) { $env:RECAF_MCP_HTTP_HOST } else { '127.0.0.1' }),
    [int]$Port = $(if ($env:RECAF_MCP_HTTP_PORT) { [int]$env:RECAF_MCP_HTTP_PORT } else { 8751 }),
    [string]$RecafHost = $(if ($env:RECAF_HOST) { $env:RECAF_HOST } else { '127.0.0.1' }),
    [int]$RecafPort = $(if ($env:RECAF_PORT) { [int]$env:RECAF_PORT } else { 8750 }),
    [switch]$NoAutoStart,
    [int]$IdleStop = $(if ($env:RECAF_IDLE_STOP) { [int]$env:RECAF_IDLE_STOP } else { 300 }),
    [ValidateSet('', 'all', 'owned', 'off')]
    [string]$Single = '',
    [switch]$Headless,
    [switch]$Gui,
    [string]$RecafJar = '',
    [string]$RecafPluginsDir = '',
    [string]$RecafDataDir = '',
    [string]$JavaArgs = $env:RECAF_JAVA_ARGS,
    [string]$Python = '',
    [int]$Timeout = 30,
    [switch]$Foreground
)

. (Join-Path $PSScriptRoot '_common.ps1')

$mcpUrl = "http://${ListenHost}:$Port/mcp"

function Show-Status {
    $processId = Read-PidFile $McpPidFile
    if (-not (Test-PidAlive $processId)) {
        Write-Host 'not running'
        return $false
    }
    if (Test-McpAnswers $mcpUrl) {
        Write-Host "running (pid $processId), MCP at $mcpUrl"
    } else {
        Write-Host "running (pid $processId), MCP port not answering at $mcpUrl"
        return $false
    }
    $plugins = @(Find-Plugins $RecafHost $RecafPort)
    $owned = @(Get-OwnedRecafPids $OwnedStateFile $processId)
    if ($plugins.Count -eq 0) {
        Write-Host 'Recaf: none running (the next tool call starts one when auto-start is on)'
    }
    foreach ($plugin in $plugins) {
        $mode = if ($plugin.headless) { 'headless' } else { 'GUI' }
        $who = if ($owned -contains $plugin.pid) { ', started by this server' } else { '' }
        Write-Host ("Recaf: pid {0}, port {1}, {2}, jar {3}{4}" -f $plugin.pid, $plugin.port, $mode, $plugin.jar_name, $who)
    }
    return $true
}

function Start-Server {
    $pythonExe = Resolve-Python $Python
    if (-not $pythonExe) { Stop-WithError 'python not found; install Python 3.10+ or pass -Python' }

    $existing = Read-PidFile $McpPidFile
    if (-not (Test-PidAlive $existing) -and (Test-PortListening $Port)) {
        # Started some other way (e.g. by hand): take it over instead of fighting for the port.
        $owner = (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1).OwningProcess
        $commandLine = if ($owner) { (Get-CimInstance Win32_Process -Filter "ProcessId=$owner").CommandLine } else { '' }
        if ($commandLine -notmatch 'recaf_mcp_server\.py') { Stop-WithError "port $Port is taken by another program (pid $owner)" }
        Set-Content -LiteralPath $McpPidFile -Value $owner
        $existing = $owner
        Write-Warn "found an MCP server started outside this script (pid $owner); use 'restart' to apply these options"
    }
    if (Test-PidAlive $existing) {
        Write-Step "MCP server already running (pid $existing)"
        Show-Status | Out-Null
        return
    }

    $arguments = @((Join-Path $RepoRoot 'recaf_mcp_server.py'), '--http', '--host', $ListenHost, '--port', "$Port",
        '--recaf-host', $RecafHost, '--recaf-port', "$RecafPort", '--recaf-idle-stop', "$IdleStop")
    if (-not $NoAutoStart) { $arguments += '--auto-start-recaf' }
    if ($Single -eq 'off') { $arguments += '--multi-recaf' } elseif ($Single) { $arguments += @('--single-recaf', $Single) }
    if ($Headless) { $arguments += '--headless' }
    if ($Gui) { $arguments += '--gui' }
    $jar = Resolve-RecafJar $RecafJar
    if ($jar) { $arguments += @('--recaf-jar', $jar) }
    $plugins = Resolve-PluginDir $RecafPluginsDir
    if ($plugins) { $arguments += @('--recaf-plugins-dir', $plugins) }
    # Headless Recaf gets its own data directory: Recaf loads the plugin installed in its
    # default one first and ignores -r, so a stale install would win over build\libs.
    # GUI windows keep the user's directory.
    if (-not $RecafDataDir) {
        $RecafDataDir = if ($env:RECAF_DATA_DIR) { $env:RECAF_DATA_DIR } else { Join-Path $RunDir 'recaf-data-mcp' }
    }
    $arguments += @('--recaf-data-dir', $RecafDataDir)
    if ($JavaArgs) { $arguments += "--java-args=$JavaArgs" }

    # The server records the headless Recaf it starts here, so 'stop' can take them down
    # too: Windows has no SIGTERM, a stopped Python never runs its exit cleanup.
    $env:RECAF_MCP_STATE_FILE = $OwnedStateFile

    if ($Foreground) {
        Write-Step "starting MCP server in the foreground: $mcpUrl"
        & $pythonExe @arguments
        exit $LASTEXITCODE
    }

    Write-Step "starting MCP server on $mcpUrl"
    Write-Step "  $pythonExe $(Join-Arguments $arguments)"
    Set-Content -LiteralPath $McpLog -Value ''
    $errorLog = [IO.Path]::ChangeExtension($McpLog, '.err.log')
    $process = Start-Process -FilePath $pythonExe -ArgumentList (Join-Arguments $arguments) -WorkingDirectory $RepoRoot `
        -RedirectStandardOutput $McpLog -RedirectStandardError $errorLog -WindowStyle Hidden -PassThru
    Set-Content -LiteralPath $McpPidFile -Value $process.Id

    $deadline = (Get-Date).AddSeconds($Timeout)
    while ((Get-Date) -lt $deadline -and -not (Test-McpAnswers $mcpUrl)) {
        if ($process.HasExited) {
            Remove-Item -LiteralPath $McpPidFile -ErrorAction SilentlyContinue
            Show-LogTail $errorLog
            Stop-WithError "MCP server exited with code $($process.ExitCode) during startup"
        }
        Start-Sleep -Milliseconds 300
    }
    if (-not (Test-McpAnswers $mcpUrl)) {
        Show-LogTail $errorLog
        Stop-WithError "MCP server did not answer on $mcpUrl within ${Timeout}s (pid $($process.Id))"
    }
    Write-Step "ready: MCP at $mcpUrl (pid $($process.Id))"
    if (-not $NoAutoStart) { Write-Step 'auto-start: a tool call with no Recaf running starts a headless one' }
    if ($IdleStop -gt 0) { Write-Step "idle stop: headless Recaf started here stops after ${IdleStop}s without a tool call" }
    Write-Step "log: $errorLog"
    Write-Step "client config: {`"mcpServers`":{`"recaf-mcp`":{`"type`":`"http`",`"url`":`"$mcpUrl`"}}}"
}

function Stop-Server {
    $processId = Read-PidFile $McpPidFile
    if (-not (Test-PidAlive $processId)) {
        Write-Step 'MCP server is not running'
        Remove-Item -LiteralPath $McpPidFile -ErrorAction SilentlyContinue
        return
    }
    $owned = @(Get-OwnedRecafPids $OwnedStateFile $processId)
    Stop-Pid $processId 'MCP server'
    foreach ($recafPid in $owned) {
        Stop-Pid $recafPid 'headless Recaf started by the MCP server'
    }
    Remove-Item -LiteralPath $McpPidFile, $OwnedStateFile -ErrorAction SilentlyContinue
    Write-Step 'MCP server stopped'
}

switch ($Action) {
    'start' { Start-Server }
    'stop' { Stop-Server }
    'restart' { Stop-Server; Start-Server }
    'status' { if (-not (Show-Status)) { exit 1 } }
}
