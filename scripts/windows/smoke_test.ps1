<#
.SYNOPSIS
End-to-end check of the Windows low-footprint mode: only Python stays resident.

.DESCRIPTION
Counterpart of scripts/linux/smoke_test.sh --with-mcp and smoke_idle_stop.sh, on
its own ports, data directory and state file, so a Recaf you have open is not touched:

  1. a tool call starts a headless Recaf on demand (no window), and the MCP tools
     work against it (scripts/linux/smoke_mcp.py: workspace, classes, decompile,
     UI tools degrade)
  2. after -IdleSeconds without a call that Recaf is stopped; Python keeps running
  3. the next call starts a fresh Recaf
  4. a hard-killed server leaves its Recaf behind; the next server adopts it and
     recycles it when idle
  5. stopping the server leaves nothing behind

  .\scripts\windows\smoke_test.ps1
#>
param(
    [int]$Port = 8797,
    [int]$IdleSeconds = 15,
    [int]$StartupWait = 180,
    [string]$Jar = '',
    [string]$PluginDir = '',
    [string]$Workspace = '',
    [string]$JvmArgs = '-Xmx768m',
    [switch]$Keep
)

. (Join-Path $PSScriptRoot '_common.ps1')

$mcpPort = $Port + 1
$mcpUrl = "http://127.0.0.1:$mcpPort/mcp"
$recafJar = Resolve-RecafJar $Jar
if (-not $recafJar) { Stop-WithError 'recaf.jar not found; pass -Jar or put a Windows build at libs\recaf-windows.jar' }
$plugins = Resolve-PluginDir $PluginDir
if (-not $plugins) { Stop-WithError 'no plugin jar; run scripts\windows\install.ps1 first' }
$pythonExe = Resolve-Python ''
if (-not $pythonExe) { Stop-WithError 'python not found' }
if (-not $Workspace) { $Workspace = (Get-ChildItem -LiteralPath $plugins -Filter 'recaf-mcp-plugin*.jar' | Select-Object -First 1).FullName }

$work = Join-Path ([IO.Path]::GetTempPath()) ("recaf-mcp-smoke-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$stateFile = Join-Path $work 'owned.json'
$script:server = $null
$script:serverLog = $null

foreach ($busy in $Port..($Port + 1)) {
    if (Test-PortListening $busy) { Stop-WithError "port $busy is already in use; pick another -Port" }
}

function Invoke-Tool([string]$Tool, [string[]]$Arguments = @()) {
    $ErrorActionPreference = 'Continue'
    $output = & $pythonExe (Join-Path $RepoRoot 'scripts\mcp_call.py') --url $mcpUrl $Tool @Arguments 2>&1 |
        ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) {
        Show-LogTail $script:serverLog 40
        Stop-WithError "$Tool failed: $($output -join ' ')"
    }
    return ($output -join "`n")
}

function Get-TestRecafPid {
    $instance = Get-PluginInstance '127.0.0.1' $Port
    if ($instance) { return [int]$instance.pid }
    return $null
}

function Start-TestServer([string]$Name) {
    $arguments = @((Join-Path $RepoRoot 'recaf_mcp_server.py'), '--http', '--port', "$mcpPort", '--recaf-port', "$Port",
        '--auto-start-recaf', '--auto-start-wait', "$StartupWait", '--recaf-idle-stop', "$IdleSeconds",
        '--recaf-jar', $recafJar, '--recaf-plugins-dir', $plugins, '--recaf-data-dir', (Join-Path $work 'data'),
        "--java-args=$JvmArgs", '--recaf-launch-log', (Join-Path $work 'recaf-launch.log'))
    $env:RECAF_MCP_PORT = "$Port"
    $env:RECAF_MCP_HOST = '127.0.0.1'
    $env:RECAF_MCP_STATE_FILE = $stateFile
    $script:serverLog = Join-Path $work "$Name.err.log"
    $script:server = Start-Process -FilePath $pythonExe -ArgumentList (Join-Arguments $arguments) -WorkingDirectory $RepoRoot `
        -RedirectStandardOutput (Join-Path $work "$Name.out.log") -RedirectStandardError $script:serverLog `
        -WindowStyle Hidden -PassThru
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline -and -not (Test-McpAnswers $mcpUrl)) { Start-Sleep -Milliseconds 300 }
    if (-not (Test-McpAnswers $mcpUrl)) {
        Show-LogTail $script:serverLog 40
        Stop-WithError 'MCP server did not start'
    }
    Write-Step "MCP server is up (pid $($script:server.Id))"
}

function Wait-Exit([int]$ProcessId, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-PidAlive $ProcessId)) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

$passed = $false
try {
    Write-Step "recaf.jar:  $recafJar"
    Write-Step "plugin dir: $plugins"
    Write-Step "workspace:  $Workspace"
    Write-Step "ports:      plugin $Port, mcp $mcpPort, idle stop ${IdleSeconds}s"

    Start-TestServer 'server1'

    Write-Host "`n== 1. a tool call starts a headless Recaf, and the tools work"
    $started = Get-Date
    Invoke-Tool 'open_workspace' @("path=$Workspace") | Out-Null
    $first = Get-TestRecafPid
    if (-not $first) { Stop-WithError "no Recaf answering on port $Port after the tool call" }
    Write-Step ("Recaf started on demand: pid {0} ({1:N1}s incl. opening the workspace)" -f $first, ((Get-Date) - $started).TotalSeconds)
    $instance = Get-PluginInstance '127.0.0.1' $Port
    if (-not $instance.headless) { Stop-WithError 'the auto-started Recaf is not headless' }
    $ErrorActionPreference = 'Continue'
    & $pythonExe (Join-Path $RepoRoot 'scripts\linux\smoke_mcp.py') --url $mcpUrl 2>&1 | ForEach-Object { "$_" }
    $ErrorActionPreference = 'Stop'
    if ($LASTEXITCODE -ne 0) { Stop-WithError 'MCP tool smoke test failed' }
    $listing = (Invoke-Tool 'get_all_classes' @('offset=0', 'count=500')) | ConvertFrom-Json
    $names = @($listing.items | ForEach-Object { $_.name })
    $foreign = @($names | Where-Object { $_ -notlike 'com.zinja.*' })
    if ($names.Count -eq 0 -or $foreign.Count -gt 0) { Stop-WithError "get_all_classes lists classes outside the workspace jar: $($foreign | Select-Object -First 3)" }
    Write-Step "get_all_classes: $($names.Count) classes, all from the workspace jar"
    $label = ((Invoke-Tool 'list_recaf_windows') | ConvertFrom-Json).windows[0].label
    if ($label -notlike '*recaf-mcp-plugin*') { Stop-WithError "window label is stale after open_workspace: $label" }
    Write-Step "window label follows the workspace: $label"
    $memory = [int]((Get-Process -Id $first).WorkingSet64 / 1MB)
    Write-Step "headless Recaf working set: $memory MB"

    Write-Host "`n== 2. stay quiet: Recaf goes away, Python stays"
    $started = Get-Date
    if (-not (Wait-Exit $first ($IdleSeconds + 15))) { Stop-WithError "Recaf pid $first still runs after $($IdleSeconds + 15)s idle" }
    Write-Step ("Recaf pid {0} stopped after {1:N0}s idle" -f $first, ((Get-Date) - $started).TotalSeconds)
    if (-not (Test-PidAlive $script:server.Id)) { Stop-WithError 'the MCP server exited too' }
    if (Test-PortListening $Port) { Stop-WithError "something still listens on $Port" }
    $python = [int]((Get-Process -Id $script:server.Id).WorkingSet64 / 1MB)
    Write-Step "only Python left: pid $($script:server.Id), working set $python MB"

    Write-Host "`n== 3. the next call starts a fresh Recaf"
    Invoke-Tool 'get_workspace_info' | Out-Null
    $second = Get-TestRecafPid
    if (-not $second -or $second -eq $first) { Stop-WithError "expected a new Recaf, got '$second'" }
    Write-Step "Recaf restarted on demand: pid $second"

    Write-Host "`n== 4. a killed server's Recaf is adopted by the next one and recycled"
    Stop-Process -Id $script:server.Id -Force
    Start-Sleep -Seconds 2
    if (-not (Test-PidAlive $second)) { Stop-WithError 'expected the orphaned Recaf to survive the killed server' }
    Write-Step "orphan confirmed: Recaf pid $second survived"
    Start-TestServer 'server2'
    $log = Get-Content -LiteralPath $script:serverLog -Raw
    if ($log -notmatch "adopted Recaf pid $second") { Stop-WithError "the new server did not adopt pid $second" }
    Write-Step "adopted by the new server"
    if (-not (Wait-Exit $second ($IdleSeconds + 20))) { Stop-WithError "the adopted Recaf pid $second was not recycled" }
    Write-Step "adopted Recaf recycled after the idle timeout"

    Write-Host "`n== 5. stopping the server leaves nothing behind"
    Invoke-Tool 'get_workspace_info' | Out-Null
    $third = Get-TestRecafPid
    $owned = @(Get-OwnedRecafPids $stateFile $script:server.Id)
    if ($owned -notcontains $third) { Stop-WithError "pid $third is not in the ownership state ($owned)" }
    Stop-Process -Id $script:server.Id -Force
    foreach ($recafPid in $owned) { Stop-Pid $recafPid 'test Recaf' }
    if (Test-PortListening $Port) { Stop-WithError "a Recaf still listens on $Port" }
    Write-Step 'no Recaf left (the stop script does the same through the state file)'

    $passed = $true
    Write-Host ''
    Write-Step 'PASS: on Windows only the Python side stays resident; Recaf exists only while it is used'
} finally {
    if ($script:server -and (Test-PidAlive $script:server.Id)) { Stop-Process -Id $script:server.Id -Force }
    foreach ($recafPid in @(Get-OwnedRecafPids $stateFile 0)) { Stop-Pid $recafPid 'test Recaf' }
    $leftover = Get-TestRecafPid
    if ($leftover) { Stop-Pid $leftover 'test Recaf' }
    if ($Keep -or -not $passed) { Write-Step "test data kept in $work" } else { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}
