<#
.SYNOPSIS
Start / stop a headless Recaf with the recaf-mcp plugin on Windows.

.DESCRIPTION
Recaf 4 runs without its JavaFX UI ("--headless --idle"): no window, no JavaFX
memory, only the plugin's HTTP API. Counterpart of scripts/linux/start_recaf_headless.sh.

  .\start_recaf_headless.ps1 start -InputJar D:\target.jar
  .\start_recaf_headless.ps1 status
  .\start_recaf_headless.ps1 stop

Environment: RECAF_JAR, RECAF_PLUGIN_DIR, RECAF_DATA_DIR, RECAF_JAVA, RECAF_JVM_ARGS,
RECAF_MCP_PORT (first plugin port, default 8750), RECAF_LEAN_JVM=0 (drop the low-memory
JVM defaults that come before RECAF_JVM_ARGS).

The log goes to logs\recaf-headless.log; the pid to .run\recaf-headless.pid.
#>
param(
    [ValidateSet('start', 'stop', 'status', 'restart')]
    [string]$Action = 'start',
    [string]$Jar = '',
    [string]$PluginDir = '',
    [string]$DataDir = $env:RECAF_DATA_DIR,
    [string]$InputJar = '',
    [string]$Java = $env:RECAF_JAVA,
    [string]$JvmArgs = $env:RECAF_JVM_ARGS,
    [string]$BindHost = '127.0.0.1',
    [int]$Port = $(if ($env:RECAF_MCP_PORT) { [int]$env:RECAF_MCP_PORT } else { 8750 }),
    [int]$Timeout = 90,
    [switch]$Foreground
)

. (Join-Path $PSScriptRoot '_common.ps1')

function Find-OwnPlugin([int]$ProcessId) {
    Find-Plugins $BindHost $Port | Where-Object { $_.pid -eq $ProcessId } | Select-Object -First 1
}

function Show-Status {
    $processId = Read-PidFile $HeadlessPidFile
    if (-not (Test-PidAlive $processId)) {
        Write-Host 'not running'
        return $false
    }
    $plugin = Find-OwnPlugin $processId
    if ($plugin) {
        Write-Host "running (pid $processId), plugin ok at http://${BindHost}:$($plugin.port)"
        $plugin | Select-Object pid, port, headless, has_workspace, jar_name | Format-List | Out-String | Write-Host
        return $true
    }
    Write-Host "running (pid $processId), plugin NOT answering in $Port..$($Port + 19)"
    return $false
}

function Start-Recaf {
    $javaExe = Resolve-Java $Java -Console:$Foreground
    if (-not $javaExe) { Stop-WithError 'java not found; pass -Java or set JAVA_HOME' }
    $recafJar = Resolve-RecafJar $Jar
    if (-not $recafJar) { Stop-WithError 'recaf.jar not found; pass -Jar, set RECAF_JAR or put a Windows build at libs\recaf-windows.jar' }
    $plugins = Resolve-PluginDir $PluginDir
    if (-not $plugins) { Stop-WithError "no recaf-mcp-plugin*.jar found; run scripts\windows\install.ps1 or pass -PluginDir" }
    if ($InputJar -and -not (Test-Path -LiteralPath $InputJar)) { Stop-WithError "input workspace not found: $InputJar" }

    $existing = Read-PidFile $HeadlessPidFile
    if (Test-PidAlive $existing) {
        Write-Step "headless Recaf already running (pid $existing)"
        Show-Status | Out-Null
        return
    }

    $arguments = @()
    $arguments += @(Get-LeanJvmArgs $javaExe)
    if ($JvmArgs) { $arguments += ($JvmArgs -split '\s+' | Where-Object { $_ }) }
    $arguments += @('-jar', $recafJar, '--headless', '--idle', '-r', $plugins)
    # Its own data directory by default: Recaf loads the plugin installed in the user's one
    # first and ignores -r, so a stale install would win over the plugin directory.
    if (-not $DataDir) { $DataDir = Join-Path $RunDir 'recaf-data-headless' }
    $arguments += @('-d', $DataDir)
    if ($InputJar) { $arguments += @('-i', (Resolve-Path -LiteralPath $InputJar).Path) }

    # The plugin binds the first free port from RECAF_MCP_PORT, so a GUI Recaf the
    # user keeps open on 8750 is fine: this one takes the next port.
    $env:RECAF_MCP_HOST = $BindHost
    $env:RECAF_MCP_PORT = "$Port"

    Write-Step "starting headless Recaf (no window)"
    Write-Step "  $javaExe $(Join-Arguments $arguments)"
    if ($Foreground) {
        & $javaExe @arguments
        exit $LASTEXITCODE
    }

    Set-Content -LiteralPath $HeadlessLog -Value ''
    $errorLog = [IO.Path]::ChangeExtension($HeadlessLog, '.err.log')
    $process = Start-Process -FilePath $javaExe -ArgumentList (Join-Arguments $arguments) -WorkingDirectory (Split-Path -Parent $recafJar) `
        -RedirectStandardOutput $HeadlessLog -RedirectStandardError $errorLog -WindowStyle Hidden -PassThru
    Set-Content -LiteralPath $HeadlessPidFile -Value $process.Id

    $deadline = (Get-Date).AddSeconds($Timeout)
    $plugin = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $plugin = Find-OwnPlugin $process.Id
        if ($plugin) { break }
        if ($process.HasExited) {
            Remove-Item -LiteralPath $HeadlessPidFile -ErrorAction SilentlyContinue
            Show-LogTail $HeadlessLog
            Show-LogTail $errorLog
            Stop-WithError "Recaf exited with code $($process.ExitCode) before its plugin came up"
        }
    }
    if (-not $plugin) {
        Show-LogTail $HeadlessLog
        Stop-WithError "plugin did not answer within ${Timeout}s; Recaf is still running (pid $($process.Id)), check the log, then '.\start_recaf_headless.ps1 stop'"
    }
    Write-Step "ready: plugin on http://${BindHost}:$($plugin.port) (pid $($process.Id))"
    Write-Step "log: $HeadlessLog"
    Write-Step 'next: .\scripts\windows\start_mcp_http.ps1 start'
}

function Stop-Recaf {
    $processId = Read-PidFile $HeadlessPidFile
    if (-not (Test-PidAlive $processId)) {
        Write-Step 'headless Recaf is not running'
    } else {
        Stop-Pid $processId 'headless Recaf'
        Write-Step 'headless Recaf stopped'
    }
    Remove-Item -LiteralPath $HeadlessPidFile -ErrorAction SilentlyContinue
}

switch ($Action) {
    'start' { Start-Recaf }
    'stop' { Stop-Recaf }
    'restart' { Stop-Recaf; Start-Recaf }
    'status' { if (-not (Show-Status)) { exit 1 } }
}
