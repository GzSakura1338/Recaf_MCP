<#
.SYNOPSIS
One-shot Windows setup for Recaf MCP.

.DESCRIPTION
  1. build the plugin jar against the Recaf that runs on this machine (gradlew jar)
  2. copy it into %APPDATA%\Recaf\plugins (the previous jar is kept in build\plugin-backup)
  3. install the Python dependencies (into .venv with -Venv)

Counterpart of scripts/linux/install.sh. Afterwards:
  .\scripts\windows\start_mcp_http.ps1 start
#>
param(
    [string]$Jar = '',
    [string]$PluginsDir = '',
    [switch]$NoBuild,
    [switch]$NoPython,
    [switch]$Venv,
    [string]$Python = ''
)

. (Join-Path $PSScriptRoot '_common.ps1')

$recafJar = Resolve-RecafJar $Jar
if (-not $recafJar) {
    Stop-WithError "recaf.jar not found. Put a Windows build of Recaf 4 (e.g. recaf-4x-alpha-win-86-x64.jar) at libs\recaf-windows.jar, or pass -Jar / set RECAF_JAR."
}
Write-Step "recaf.jar: $recafJar"
if (-not $PluginsDir) { $PluginsDir = Get-PluginInstallDir }

if (-not $NoBuild) {
    Write-Step 'building the plugin (gradlew jar)'
    $previous = $env:RECAF_JAR
    $env:RECAF_JAR = $recafJar
    try {
        Push-Location $RepoRoot
        & (Join-Path $RepoRoot 'gradlew.bat') jar --no-daemon -q
        if ($LASTEXITCODE -ne 0) { Stop-WithError "gradle build failed (exit $LASTEXITCODE)" }
    } finally {
        Pop-Location
        $env:RECAF_JAR = $previous
    }
}

$pluginJar = Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'build\libs') -Filter 'recaf-mcp-plugin*.jar' -ErrorAction SilentlyContinue |
    Select-Object -First 1
if (-not $pluginJar) { Stop-WithError 'no plugin jar in build\libs; run without -NoBuild' }
Write-Step "plugin jar: $($pluginJar.FullName)"

New-Item -ItemType Directory -Force -Path $PluginsDir | Out-Null
$installed = Join-Path $PluginsDir $pluginJar.Name
if (Test-Path -LiteralPath $installed) {
    $backupDir = Join-Path $RepoRoot 'build\plugin-backup'
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $backup = Join-Path $backupDir ('{0}.{1}.jar' -f $pluginJar.BaseName, (Get-Item -LiteralPath $installed).LastWriteTime.ToString('yyyyMMdd-HHmmss'))
    Copy-Item -LiteralPath $installed -Destination $backup -Force
    Write-Step "previous plugin kept at $backup"
}
try {
    Copy-Item -LiteralPath $pluginJar.FullName -Destination $installed -Force
} catch {
    Stop-WithError "cannot replace $installed (a running Recaf keeps it open); close Recaf and run again with -NoBuild"
}
Write-Step "installed into $PluginsDir"

if (-not $NoPython) {
    $pythonExe = Resolve-Python $Python
    if (-not $pythonExe) { Stop-WithError 'python not found; install Python 3.10+ or pass -Python' }
    if ($Venv) {
        $venvPython = Join-Path $RepoRoot '.venv\Scripts\python.exe'
        if (-not (Test-Path -LiteralPath $venvPython)) {
            Write-Step 'creating .venv'
            & $pythonExe -m venv (Join-Path $RepoRoot '.venv')
        }
        $pythonExe = $venvPython
    }
    Write-Step "installing Python dependencies with $pythonExe"
    & $pythonExe -m pip install --quiet --disable-pip-version-check -r (Join-Path $RepoRoot 'requirements.txt')
    if ($LASTEXITCODE -ne 0) { Stop-WithError "pip install failed (exit $LASTEXITCODE)" }
}

Write-Host @"

Installed.

Next steps:
  1. MCP server (starts a headless Recaf on demand, stops it when idle):
       .\scripts\windows\start_mcp_http.ps1 start
  2. point your MCP client at:
       {"mcpServers": {"recaf-mcp": {"type": "http", "url": "http://127.0.0.1:8751/mcp"}}}

A GUI Recaf started from $recafJar also loads the plugin from $PluginsDir.
"@
