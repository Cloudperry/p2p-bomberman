<#
.SYNOPSIS
Starts a local matchmaker server and launches N game clients connected to it.

.DESCRIPTION
Spins up bin\matchmaker.exe on 127.0.0.1 and opens N instances of
bin\distributed-systems.exe pointed at the local matchmaker. N is not capped
to an upper limit so larger player counts (e.g. 8) can be tested freely.
Stops the matchmaker and any remaining client processes once all client windows
close or when interrupted with Ctrl+C.

.PARAMETER Clients
Number of game client windows to launch (positive integer, no upper limit). Defaults to 2.

.PARAMETER Port
Local TCP/UDP port for the matchmaker server (1-65535). Defaults to 1999.

.PARAMETER Build
If specified, runs `nimble build` in the repository root before launching.

.EXAMPLE
.\scripts\run_local_test.ps1

.EXAMPLE
.\scripts\run_local_test.ps1 -Clients 4

.EXAMPLE
.\scripts\run_local_test.ps1 8 2005 -Build
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateScript({ $_ -ge 1 })]
    [int]$Clients = 2,

    [Parameter(Position = 1)]
    [ValidateRange(1, 65535)]
    [int]$Port = 1999,

    [switch]$Build
)

$ErrorActionPreference = "Stop"

$RootDir = Split-Path -Parent $PSScriptRoot
$HostAddr = "127.0.0.1"
$MatchmakerBin = Join-Path $RootDir "bin\matchmaker.exe"
$ClientBin = Join-Path $RootDir "bin\distributed-systems.exe"

if ($Build) {
    Write-Host "[run_local_test] Building binaries via nimble build..."
    Push-Location $RootDir
    try {
        & nimble build
        if ($LASTEXITCODE -ne 0) {
            throw "nimble build failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }
}

if (-not (Test-Path $MatchmakerBin) -or -not (Test-Path $ClientBin)) {
    Write-Error "Missing binaries in '$(Join-Path $RootDir 'bin')'. Run 'nimble build' (or re-run with -Build) first."
    exit 1
}

$matchmakerProc = $null
$clientProcs = @()

try {
    Write-Host "[run_local_test] Starting matchmaker on ${HostAddr}:${Port}..."
    $matchmakerProc = Start-Process -FilePath $MatchmakerBin `
        -ArgumentList @("--host=$HostAddr", "--port=$Port") `
        -WorkingDirectory $RootDir `
        -NoNewWindow `
        -PassThru

    Start-Sleep -Milliseconds 250
    if ($matchmakerProc.HasExited) {
        throw "Matchmaker exited immediately with code $($matchmakerProc.ExitCode) (is port $Port already in use?)."
    }

    Write-Host "[run_local_test] Launching $Clients client(s) connecting to ${HostAddr}:${Port}..."
    for ($i = 1; $i -le $Clients; $i++) {
        $proc = Start-Process -FilePath $ClientBin `
            -ArgumentList @("--host=$HostAddr", "--port=$Port") `
            -WorkingDirectory $RootDir `
            -PassThru
        $clientProcs += $proc
    }

    Write-Host "[run_local_test] Running ($Clients client(s)). Close all game windows or press Ctrl+C to stop."
    $clientIds = $clientProcs | ForEach-Object { $_.Id }
    if ($clientIds.Count -gt 0) {
        Wait-Process -Id $clientIds -ErrorAction SilentlyContinue
    }
} finally {
    foreach ($proc in $clientProcs) {
        if ($null -ne $proc -and -not $proc.HasExited) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        }
    }

    if ($null -ne $matchmakerProc -and -not $matchmakerProc.HasExited) {
        Write-Host "[run_local_test] Stopping matchmaker (PID $($matchmakerProc.Id))..."
        Stop-Process -Id $matchmakerProc.Id -Force -ErrorAction SilentlyContinue
    }
}
