<#
.SYNOPSIS
    Automatically collects forensic artifacts for the most recent S0 session.
    Triggered by Task Scheduler on Event ID 507 (Kernel-Power: exiting Modern Standby).

.NOTES
    Requires admin privileges (set via the scheduled task's RunLevel).
    Expects SrumECmd.exe to exist at $srumECmdPath below — update if yours is elsewhere.
#>

# ---------- CONFIG: adjust these paths if needed ----------
$researchRoot   = "C:\Users\harkt\Documents\S0Research"
$srumECmdPath   = "C:\Users\harkt\Downloads\SrumECmd\SrumECmd.exe"
$liveSrumDbPath = "C:\Windows\System32\SRU\SRUDB.dat"
$sessionIndex   = Join-Path $researchRoot "session_index.csv"
$sessionTypeFlagFile = Join-Path $researchRoot "next_session_type.txt"
# ------------------------------------------------------------

$ErrorActionPreference = "Stop"
$logLines = @()
function Log($msg) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg"
    $script:logLines += $line
    Write-Host $line
}

Log "collect_session.ps1 started."

# 1. Get the most recent 506/507 pair -----------------------------------
$events = Get-WinEvent -FilterHashtable @{
    LogName = 'System'
    ProviderName = 'Microsoft-Windows-Kernel-Power'
    Id = 506,507
} -MaxEvents 10 | Sort-Object TimeCreated

$exitEvent  = $events | Where-Object Id -eq 507 | Select-Object -Last 1
$entryEvent = $events | Where-Object { $_.Id -eq 506 -and $_.TimeCreated -lt $exitEvent.TimeCreated } |
              Select-Object -Last 1

if (-not $exitEvent -or -not $entryEvent) {
    Log "Could not find a matching 506/507 pair. Aborting."
    exit 1
}

$entryLocal = $entryEvent.TimeCreated
$exitLocal  = $exitEvent.TimeCreated
$entryUtc   = $entryLocal.ToUniversalTime()
$exitUtc    = $exitLocal.ToUniversalTime()
$durationSec = [math]::Round((New-TimeSpan -Start $entryLocal -End $exitLocal).TotalSeconds, 1)

Log "Session found: $entryLocal  ->  $exitLocal  local  ($durationSec sec)"

# 2. Avoid double-processing the same session ----------------------------
$sessionTag = $entryUtc.ToString("yyyyMMdd_HHmmss") + "Z"

if (Test-Path $sessionIndex) {
    $already = Import-Csv $sessionIndex | Where-Object { $_.SessionTag -eq $sessionTag }
    if ($already) {
        Log "Session $sessionTag already collected. Skipping."
        exit 0
    }
}

# 3. Determine session type (baseline vs fileless sim) -------------------
$sessionType = "Baseline"
if (Test-Path $sessionTypeFlagFile) {
    $sessionType = (Get-Content $sessionTypeFlagFile -Raw).Trim()
    Remove-Item $sessionTypeFlagFile -Force
    Log "Session type flag found: $sessionType"
} else {
    Log "No session type flag found. Defaulting to Baseline."
}

$sessionFolder = Join-Path $researchRoot "$sessionType\S0_$sessionTag"
New-Item -ItemType Directory -Path $sessionFolder -Force | Out-Null
Log "Session folder: $sessionFolder"

# 4. Export the System event log -----------------------------------------
try {
    $evtxPath = Join-Path $sessionFolder "System.evtx"
    wevtutil epl System $evtxPath
    Log "Exported System event log."
} catch {
    Log "ERROR exporting event log: $_"
}

# 5. Copy + repair SRUM, then run SrumECmd --------------------------------
try {
    $srumCopyPath = Join-Path $sessionFolder "SRUDB.dat"
    esentutl /y $liveSrumDbPath /d $srumCopyPath /vss | Out-Null
    Log "Copied SRUM database."

    esentutl /p $srumCopyPath /o | Out-Null
    Log "Repaired SRUM copy (soft recovery / dirty shutdown fix)."

    $srumOutDir = Join-Path $sessionFolder "srum_output"
    & $srumECmdPath -f $srumCopyPath --csv $srumOutDir | Out-Null
    Log "Parsed SRUM with SrumECmd into $srumOutDir"
} catch {
    Log "ERROR processing SRUM: $_"
}

# 6. Sleep Study report -----------------------------------------------------
try {
    $sleepStudyPath = Join-Path $sessionFolder "sleepstudy.html"
    powercfg /sleepstudy /output $sleepStudyPath | Out-Null
    Log "Saved Sleep Study report."
} catch {
    Log "ERROR generating Sleep Study report: $_"
}

# 7. Power / network settings snapshot (for this session's conditions) -----
try {
    $settingsPath = Join-Path $sessionFolder "power_settings.txt"
    powercfg /a | Out-File $settingsPath -Encoding utf8
    Log "Saved power settings snapshot."
} catch {
    Log "ERROR saving power settings: $_"
}

# 8. Metadata file -----------------------------------------------------------
$metadata = [ordered]@{
    SessionTag       = $sessionTag
    SessionType      = $sessionType
    EntryTimeLocal   = $entryLocal.ToString("o")
    ExitTimeLocal    = $exitLocal.ToString("o")
    EntryTimeUtc     = $entryUtc.ToString("o")
    ExitTimeUtc      = $exitUtc.ToString("o")
    DurationSeconds  = $durationSec
    ComputerName     = $env:COMPUTERNAME
    CollectedAtLocal = (Get-Date).ToString("o")
}
$metadata | ConvertTo-Json | Out-File (Join-Path $sessionFolder "metadata.json") -Encoding utf8
Log "Wrote metadata.json"

# 9. Hash everything in the session folder -----------------------------------
try {
    Get-ChildItem $sessionFolder -Recurse -File |
        Where-Object { $_.Name -ne "hashes.csv" } |
        Get-FileHash -Algorithm SHA256 |
        Select-Object Path, Hash |
        Export-Csv (Join-Path $sessionFolder "hashes.csv") -NoTypeInformation
    Log "Wrote hashes.csv"
} catch {
    Log "ERROR hashing files: $_"
}

# 10. Append to master session index ------------------------------------------
$indexRow = [pscustomobject]@{
    SessionTag      = $sessionTag
    SessionType     = $sessionType
    EntryTimeLocal  = $entryLocal
    ExitTimeLocal   = $exitLocal
    DurationSeconds = $durationSec
    Folder          = $sessionFolder
}

if (-not (Test-Path $sessionIndex)) {
    $indexRow | Export-Csv $sessionIndex -NoTypeInformation
} else {
    $indexRow | Export-Csv $sessionIndex -NoTypeInformation -Append
}
Log "Appended to session_index.csv"

# 11. Write this run's log into the session folder too -------------------------
$logLines | Out-File (Join-Path $sessionFolder "collection_log.txt") -Encoding utf8

Log "collect_session.ps1 finished."