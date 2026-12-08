# Kept for existing shortcuts and notes: forwards to scripts\windows\start_mcp_http.ps1,
# which also has stop / status / restart and the low-footprint defaults.
param(
    [ValidateSet('start', 'stop', 'status', 'restart')]
    [string]$Action = 'start',
    [string]$ListenHost = '127.0.0.1',
    [int]$Port = 8751,
    [string]$RecafHost = '127.0.0.1',
    [int]$RecafPort = 8750,
    [switch]$Foreground
)

& (Join-Path $PSScriptRoot 'scripts\windows\start_mcp_http.ps1') $Action -ListenHost $ListenHost -Port $Port `
    -RecafHost $RecafHost -RecafPort $RecafPort -Foreground:$Foreground
exit $LASTEXITCODE
