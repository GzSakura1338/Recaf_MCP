# Shared helpers for the Windows launcher scripts. Dot-source this file, do not run it.
#
# Same lookup order as scripts/linux/_common.sh: explicit parameter > environment
# variable > repository default. Local HTTP goes through HttpWebRequest with no
# proxy (Invoke-WebRequest follows the system proxy, even for 127.0.0.1), and
# ports are checked against the listener table first, because Windows needs ~2s
# to refuse a connection to a closed loopback port.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$RunDir = if ($env:RECAF_MCP_RUN_DIR) { $env:RECAF_MCP_RUN_DIR } else { Join-Path $RepoRoot '.run' }
$LogDir = if ($env:RECAF_MCP_LOG_DIR) { $env:RECAF_MCP_LOG_DIR } else { Join-Path $RepoRoot 'logs' }
$HeadlessPidFile = Join-Path $RunDir 'recaf-headless.pid'
$HeadlessLog = Join-Path $LogDir 'recaf-headless.log'
$McpPidFile = Join-Path $RunDir 'mcp-http.pid'
$McpLog = Join-Path $LogDir 'mcp-http.log'
$OwnedStateFile = Join-Path $RunDir 'recaf-mcp-owned.json'
New-Item -ItemType Directory -Force -Path $RunDir, $LogDir | Out-Null

$LeanJvm = $env:RECAF_LEAN_JVM -notin @('0', 'false', 'no', 'off')

function Get-JavaMajor([string]$Java) {
    $text = ''
    $release = Join-Path (Split-Path (Split-Path $Java -Parent) -Parent) 'release'
    if (Test-Path -LiteralPath $release) {
        $text = Get-Content -LiteralPath $release -Raw
    } else {
        # cmd merges stderr, which PowerShell 5.1 would otherwise turn into an error.
        $text = (& cmd.exe /c "`"$Java`" -version 2>&1") -join "`n"
    }
    if ($text -match 'version\s*=?\s*"(\d+)(?:\.(\d+))?') {
        if ($Matches[1] -eq '1') { return [int]$Matches[2] }
        return [int]$Matches[1]
    }
    return 0
}

# The low-memory JVM defaults the MCP server gives the Recaf it starts (LEAN_JAVA_ARGS in
# mcp-server/src/server/windows.py). User flags follow them, so a later one wins.
function Get-LeanJvmArgs([string]$Java) {
    if (-not $LeanJvm) { return @() }
    $flags = @('-XX:GCTimeRatio=4', '-XX:MinHeapFreeRatio=10', '-XX:MaxHeapFreeRatio=20')
    # Recaf runs on Java 22+, but only 25+ accepts compact headers without unlocking them.
    if ((Get-JavaMajor $Java) -ge 25) { $flags += '-XX:+UseCompactObjectHeaders' }
    return $flags + '-XX:+UseStringDeduplication'
}

function Write-Step([string]$Message) {
    Write-Host ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message)
}

function Write-Warn([string]$Message) {
    Write-Host ('[{0}] warning: {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message) -ForegroundColor Yellow
}

function Stop-WithError([string]$Message) {
    Write-Host ('[{0}] error: {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message) -ForegroundColor Red
    exit 1
}

function Find-FirstFile([string[]]$Candidates) {
    foreach ($candidate in $Candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }
    return $null
}

# javaw for detached processes (no console window), java when attached to this console.
function Resolve-Java([string]$Explicit, [switch]$Console) {
    $names = if ($Console) { @('java.exe') } else { @('javaw.exe', 'java.exe') }
    if ($Explicit) {
        $found = Find-FirstFile @($Explicit)
        if ($found) { return $found }
        $command = Get-Command $Explicit -ErrorAction SilentlyContinue
        if ($command) { return $command.Source }
        Stop-WithError "java not found: $Explicit"
    }
    $candidates = @()
    foreach ($name in $names) {
        if ($env:RECAF_JAVA) { $candidates += (Join-Path (Split-Path -Parent $env:RECAF_JAVA) $name) }
        if ($env:JAVA_HOME) { $candidates += (Join-Path $env:JAVA_HOME "bin\$name") }
    }
    $found = Find-FirstFile $candidates
    if ($found) { return $found }
    foreach ($name in $names) {
        $command = Get-Command $name -ErrorAction SilentlyContinue
        if ($command) { return $command.Source }
    }
    return $null
}

function Resolve-RecafJar([string]$Explicit) {
    Find-FirstFile @($Explicit, $env:RECAF_JAR, (Join-Path $RepoRoot 'libs\recaf-windows.jar'),
        (Join-Path $RepoRoot 'libs\recaf.jar'), (Join-Path $RepoRoot '..\recaf\recaf.jar'))
}

function Resolve-PluginDir([string]$Explicit) {
    foreach ($candidate in @($Explicit, $env:RECAF_PLUGIN_DIR, $env:RECAF_EXTRA_PLUGINS, (Join-Path $RepoRoot 'build\libs'))) {
        if ($candidate -and (Get-ChildItem -LiteralPath $candidate -Filter 'recaf-mcp-plugin*.jar' -ErrorAction SilentlyContinue)) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }
    return $null
}

# Recaf's own plugin directory on Windows: a plain start (GUI or headless) loads it without -r.
function Get-PluginInstallDir {
    if ($env:RECAF_PLUGIN_INSTALL_DIR) { return $env:RECAF_PLUGIN_INSTALL_DIR }
    return (Join-Path $env:APPDATA 'Recaf\plugins')
}

function Resolve-Python([string]$Explicit) {
    $found = $null
    if ($Explicit) {
        $command = Get-Command $Explicit -ErrorAction SilentlyContinue
        if (-not $command) { Stop-WithError "python not found: $Explicit" }
        $found = $command.Source
    } else {
        $venv = Join-Path $RepoRoot '.venv\Scripts\python.exe'
        if (Test-Path -LiteralPath $venv) { $found = $venv }
        foreach ($name in @('python.exe', 'python3.exe', 'py.exe')) {
            if ($found) { break }
            $command = Get-Command $name -ErrorAction SilentlyContinue
            if ($command) { $found = $command.Source }
        }
    }
    if (-not $found) { return $null }
    # The Store / Python install manager python.exe (WindowsApps) and py.exe are launchers
    # that run the interpreter as a child: their pid is not the server's. Start the real one.
    $real = & $found -c 'import sys; print(sys.executable)' 2>$null
    if ($LASTEXITCODE -eq 0 -and $real -and (Test-Path -LiteralPath "$real".Trim())) { return "$real".Trim() }
    return $found
}

# Start-Process joins -ArgumentList with spaces and quotes nothing.
function Join-Arguments([string[]]$Arguments) {
    ($Arguments | ForEach-Object {
        if ($_ -eq '' -or $_ -match '[\s"]') { '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' } else { $_ }
    }) -join ' '
}

function Get-ListeningPorts {
    [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() |
        ForEach-Object { $_.Port }
}

function Test-PortListening([int]$Port) {
    return @(Get-ListeningPorts) -contains $Port
}

function Invoke-LocalHttp([string]$Url, [string]$Method = 'GET', [int]$TimeoutMs = 3000) {
    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.Proxy = $null
    $request.Method = $Method
    $request.Timeout = $TimeoutMs
    $request.ReadWriteTimeout = $TimeoutMs
    if ($Method -eq 'POST') {
        $request.ContentType = 'application/json'
        $request.ContentLength = 0
    }
    try {
        $response = $request.GetResponse()
    } catch [System.Net.WebException] {
        $response = $_.Exception.Response
        if (-not $response) { return $null }
    }
    try {
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
        return [pscustomobject]@{ Status = [int]$response.StatusCode; Body = $reader.ReadToEnd() }
    } finally {
        $response.Close()
    }
}

function Test-PluginHealth([string]$HostName, [int]$Port) {
    if (-not (Test-PortListening $Port)) { return $false }
    $answer = Invoke-LocalHttp "http://${HostName}:$Port/health"
    return ($null -ne $answer -and $answer.Status -eq 200 -and $answer.Body.Trim() -eq 'ok')
}

function Get-PluginInstance([string]$HostName, [int]$Port) {
    if (-not (Test-PortListening $Port)) { return $null }
    $answer = Invoke-LocalHttp "http://${HostName}:$Port/instance"
    if ($null -eq $answer -or $answer.Status -ne 200) { return $null }
    return ($answer.Body | ConvertFrom-Json)
}

# Every plugin that answers in [base, base+20), as /instance objects with their port.
function Find-Plugins([string]$HostName, [int]$Base) {
    $listening = @(Get-ListeningPorts)
    foreach ($port in $Base..($Base + 19)) {
        if ($listening -notcontains $port) { continue }
        $instance = Get-PluginInstance $HostName $port
        if ($instance) { $instance | Add-Member -NotePropertyName port -NotePropertyValue $port -Force -PassThru }
    }
}

function Test-McpAnswers([string]$Url) {
    if (-not (Test-PortListening ([Uri]$Url).Port)) { return $false }
    $answer = Invoke-LocalHttp $Url 'GET' 3000
    return ($null -ne $answer)
}

function Read-PidFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $text = (Get-Content -LiteralPath $Path -Raw).Trim()
    if ($text -match '^\d+$') { return [int]$text }
    return $null
}

function Test-PidAlive($ProcessId) {
    if (-not $ProcessId) { return $false }
    return [bool](Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Stop-Pid([int]$ProcessId, [string]$Name, [int]$WaitSeconds = 10) {
    if (-not (Test-PidAlive $ProcessId)) { return }
    Write-Step "stopping $Name (pid $ProcessId)"
    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ((Test-PidAlive $ProcessId) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
    if (Test-PidAlive $ProcessId) { Write-Warn "$Name (pid $ProcessId) is still running" }
}

# Headless Recaf processes an MCP server started and recorded as its own.
function Get-OwnedRecafPids([string]$StateFile, [int]$OwnerPid) {
    if (-not (Test-Path -LiteralPath $StateFile)) { return @() }
    try { $state = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json } catch { return @() }
    if ($OwnerPid -and $state.owner -ne $OwnerPid) { return @() }
    return @($state.pids | ForEach-Object { [int]$_.pid })
}

function Show-LogTail([string]$Path, [int]$Lines = 30) {
    if (Test-Path -LiteralPath $Path) {
        Write-Host "--- last $Lines lines of $Path ---"
        Get-Content -LiteralPath $Path -Tail $Lines
        Write-Host '---'
    }
}
