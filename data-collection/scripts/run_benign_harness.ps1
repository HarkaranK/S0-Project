<#
.SYNOPSIS
    Benign, self-authored test harness for the FilelessSim phase.

    Runs entirely inside its own PowerShell process (no new file dropped to
    disk, no other process touched, no persistence, no destructive or
    scanning behavior). It does exactly two harmless, observable things:
      1. Burns CPU for a fixed duration (so SRUM AppResourceUseInfo records
         real cycles against this process during S0).
      2. Sends ONE short message to a local loopback listener you control
         (so SRUM NetworkUsages records real bytes during S0).
    Then it logs ground truth and exits.

    This reproduces the *telemetry signature* that process-injection-style
    fileless execution leaves in SRUM/Event logs, without implementing any
    actual injection, memory manipulation of another process, or payload
    delivery. It is meant to run ONLY in the isolated test VM, triggered by
    a WakeToRun scheduled task set up via start_fileless_session.ps1.

.NOTES
    Nothing here reaches outside localhost. Nothing here is destructive.
#>

param(
    [int]$CpuBurnSeconds = 30,
    [string]$ListenerHost = "127.0.0.1",
    [int]$ListenerPort = 8765,
    [string]$GroundTruthLog = "C:\Users\harkt\Documents\S0Research\FilelessSim\ground_truth_log.csv"
)

$ErrorActionPreference = "Stop"

$startLocal = Get-Date
$startUtc = $startLocal.ToUniversalTime()
$hostProcessId = $PID
$hostProcessName = (Get-Process -Id $PID).ProcessName

$networkAttempted = $false
$networkSucceeded = $false
$networkError = ""

# --- 1. CPU burn: benign, self-contained computation (no other process touched) ---
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$rng = New-Object System.Random
$buffer = New-Object byte[] 4096
$sha256 = [System.Security.Cryptography.SHA256]::Create()
while ($sw.Elapsed.TotalSeconds -lt $CpuBurnSeconds) {
    $rng.NextBytes($buffer)
    [void]$sha256.ComputeHash($buffer)
}
$sw.Stop()

# --- 2. One benign network call to a listener you control ---
try {
    $networkAttempted = $true
    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect($ListenerHost, $ListenerPort)
    $stream = $client.GetStream()
    $payload = "FilelessSim test beacon from PID $hostProcessId at $($startLocal.ToString('o'))"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
    $client.Close()
    $networkSucceeded = $true
} catch {
    $networkError = $_.Exception.Message
}

$endLocal = Get-Date
$endUtc = $endLocal.ToUniversalTime()
$durationSec = [math]::Round((New-TimeSpan -Start $startLocal -End $endLocal).TotalSeconds, 2)

# --- 3. Ground truth log (this is what detection accuracy gets scored against) ---
$logDir = Split-Path $GroundTruthLog -Parent
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
if (-not (Test-Path $GroundTruthLog)) {
    "StartTimeLocal,EndTimeLocal,StartTimeUtc,EndTimeUtc,DurationSeconds,HostProcessName,HostPID,CpuBurnSeconds,NetworkAttempted,NetworkSucceeded,NetworkError" |
        Out-File $GroundTruthLog -Encoding utf8
}

$row = '"{0}","{1}","{2}","{3}",{4},"{5}",{6},{7},{8},{9},"{10}"' -f `
    $startLocal.ToString("o"), $endLocal.ToString("o"), $startUtc.ToString("o"), $endUtc.ToString("o"), `
    $durationSec, $hostProcessName, $hostProcessId, $CpuBurnSeconds, $networkAttempted, $networkSucceeded, `
    ($networkError -replace '"','""')

Add-Content -Path $GroundTruthLog -Value $row

# Exit cleanly. No file was written except this researcher-owned ground-truth log.
exit 0
