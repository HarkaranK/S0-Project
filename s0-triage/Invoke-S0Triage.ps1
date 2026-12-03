<#
.SYNOPSIS
  Triage of Windows Modern Standby (S0) sessions for possible unauthorized (fileless) activity.

.DESCRIPTION
  1. Finds S0 sessions from System log events Kernel-Power 506 (enter) and 507 (exit).
  2. Reads SRUM exports (SrumECmd CSV): AppResourceUseInfo and AppTimelineProvider.
  3. Compares each SRUM flush batch that falls in S0 with a baseline profile of normal S0 activity.
  4. Writes a Suspicious Activity Log (CSV) and a text summary.

  Indicators, not proof. SRUM only places activity inside one flush window (1 to 5 hours), and in the
  project's own tests short PowerShell runs were not reliably separable from normal background activity.

.PARAMETER SystemEvtx       Offline System.evtx. Omit to read the live System log.
.PARAMETER SrumCsvDir       Folder with SrumECmd output (*AppResourceUseInfo*.csv, *AppTimelineProvider*.csv).
.PARAMETER BaselineProfile  process_baseline_profile.csv (per-process baseline of normal S0 activity).
.PARAMETER FromUtc / ToUtc  Optional 'yyyy-MM-dd HH:mm' (UTC) limits for the batches that are reported.
.PARAMETER OutDir           Where the log and summary are written.
.PARAMETER ScoreThreshold   Number of processes above their own baseline p99 that makes a batch REVIEW (default 11).
.PARAMETER IncludePowerShellLog  Also use the live 'Windows PowerShell' log (event 400) as extra execution evidence.

.EXAMPLE
  .\Invoke-S0Triage.ps1 -SystemEvtx .\System.evtx -SrumCsvDir .\srum_output -BaselineProfile .\process_baseline_profile.csv -FromUtc '2026-10-28 20:00' -ToUtc '2026-11-01 12:00'
#>
[CmdletBinding()]
param(
    [string]$SystemEvtx,
    [Parameter(Mandatory)][string]$SrumCsvDir,
    [Parameter(Mandatory)][string]$BaselineProfile,
    [string]$FromUtc,
    [string]$ToUtc,
    [string]$OutDir,
    [double]$MinS0Fraction = 0.5,
    [int]$ScoreThreshold = 11,
    [switch]$IncludePowerShellLog
)

$ErrorActionPreference = 'Stop'
$inv  = [Globalization.CultureInfo]::InvariantCulture
$sty  = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
function ConvertTo-UtcDate([string]$s) { [datetime]::Parse($s, $inv, $sty) }
function Get-ProcKey([string]$exe) {
    if ([string]::IsNullOrEmpty($exe)) { return '' }
    ($exe -replace '^\\device\\harddiskvolume\d+', '').ToLowerInvariant()
}
function Write-Step([string]$m) { Write-Host ("[*] " + $m) -ForegroundColor Cyan }

if (-not $OutDir) { $OutDir = Join-Path (Get-Location) ("S0_Report_" + (Get-Date -Format 'yyyyMMdd_HHmmss')) }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$from = if ($FromUtc) { ConvertTo-UtcDate $FromUtc } else { [datetime]::new(2000,1,1,0,0,0,[DateTimeKind]::Utc) }
$to   = if ($ToUtc)   { ConvertTo-UtcDate $ToUtc }   else { [datetime]::new(2100,1,1,0,0,0,[DateTimeKind]::Utc) }

Write-Host ''
Write-Host '  S0 Triage - Modern Standby forensic utility' -ForegroundColor White
Write-Host '  Kernel-Power 506/507 + SRUM correlation' -ForegroundColor DarkGray
Write-Host ''

# ---- 1. S0 sessions -----------------------------------------------------------------------------
Write-Step 'Reading Kernel-Power events 506 (enter S0) and 507 (exit S0)'
$flt = @{ Id = 506, 507; ProviderName = 'Microsoft-Windows-Kernel-Power' }
if ($SystemEvtx) { $flt['Path'] = (Resolve-Path $SystemEvtx).Path } else { $flt['LogName'] = 'System' }
$events = @(Get-WinEvent -FilterHashtable $flt -ErrorAction SilentlyContinue | Sort-Object TimeCreated)
$sessions = New-Object System.Collections.Generic.List[object]
$open = $null
foreach ($e in $events) {
    $t = $e.TimeCreated.ToUniversalTime()
    if ($e.Id -eq 506) { $open = $t }
    elseif ($e.Id -eq 507 -and $null -ne $open) {
        $sessions.Add([pscustomobject]@{ Start = $open; End = $t }); $open = $null
    }
}
Write-Host ("    {0} S0 sessions found" -f $sessions.Count)
if ($sessions.Count -eq 0) {
    Write-Host '    No Modern Standby (S0) sessions in this log. This machine probably uses S3 sleep, which does not write events 506/507.' -ForegroundColor Yellow
    Write-Host '    Run the tool against a System.evtx and SRUM export collected on an S0 machine instead.' -ForegroundColor Yellow
    return
}

function Get-S0Seconds([datetime]$p, [datetime]$t) {
    $sum = 0.0
    foreach ($s in $sessions) {
        $a = if ($s.Start -gt $p) { $s.Start } else { $p }
        $b = if ($s.End -lt $t) { $s.End } else { $t }
        if ($b -gt $a) { $sum += ($b - $a).TotalSeconds }
    }
    $sum
}
function Test-InS0([datetime]$t) {
    # SRUM stamps are whole seconds, event times have fractions: allow 2 s slack at each end
    foreach ($s in $sessions) { if ($t -ge $s.Start.AddSeconds(-2) -and $t -le $s.End.AddSeconds(2)) { return $true } }
    $false
}

# ---- 2. Baseline and SRUM data -----------------------------------------------------------------
Write-Step 'Loading baseline profile of normal S0 activity'
$prof = @{}
foreach ($p in (Import-Csv $BaselineProfile)) { $prof[$p.proc_key] = $p }
Write-Host ("    {0} processes in baseline" -f $prof.Count)

Write-Step 'Parsing SRUM AppResourceUseInfo (per-process CPU cycles per flush)'
$aruiFile = Get-ChildItem $SrumCsvDir -Filter '*AppResourceUseInfo*.csv' | Select-Object -First 1
if (-not $aruiFile) { throw "No *AppResourceUseInfo*.csv in $SrumCsvDir" }
$byTs = @{}
foreach ($r in (Import-Csv $aruiFile.FullName)) {
    $ts = $r.Timestamp
    if (-not $byTs.ContainsKey($ts)) { $byTs[$ts] = @{} }
    $key = Get-ProcKey $r.ExeInfo
    $kk  = $key + '|' + $r.UserId
    $cyc = [double]$r.BackgroundCycleTime + [double]$r.ForegroundCycleTime
    if ($byTs[$ts].ContainsKey($kk)) { $byTs[$ts][$kk].Cyc += $cyc }
    else { $byTs[$ts][$kk] = [pscustomobject]@{ Key = $key; Cyc = $cyc } }
}
Write-Host ("    {0} flush stamps" -f $byTs.Count)

Write-Step 'Parsing SRUM AppTimelineProvider (PowerShell execution rows inside S0)'
$psRows = New-Object System.Collections.Generic.List[object]
$tlFile = Get-ChildItem $SrumCsvDir -Filter '*AppTimelineProvider*.csv' | Select-Object -First 1
if ($tlFile) {
    foreach ($r in (Import-Csv $tlFile.FullName)) {
        if ($r.ExeInfo -match '^(powershell|pwsh|powershell_ise)\.exe$') {
            $t = ConvertTo-UtcDate $r.Timestamp
            if (Test-InS0 $t) { $psRows.Add([pscustomobject]@{ Time = $t; Source = 'SRUM App Timeline'; Detail = ("{0} ran {1:N1}s" -f $r.ExeInfo, ([double]$r.DurationMs / 1000)) }) }
        }
    }
    Write-Host ("    {0} PowerShell rows stamped inside S0 sessions" -f $psRows.Count)
} else { Write-Host '    no AppTimelineProvider CSV found, skipped' -ForegroundColor Yellow }

if ($IncludePowerShellLog) {
    Write-Step "Reading live 'Windows PowerShell' log (event 400 = engine start)"
    try {
        foreach ($e in (Get-WinEvent -FilterHashtable @{ LogName = 'Windows PowerShell'; Id = 400 })) {
            $t = $e.TimeCreated.ToUniversalTime()
            if (Test-InS0 $t) {
                $host_ = if ($e.Message -match 'HostApplication=([^\r\n]+)') { $Matches[1] } else { 'unknown host' }
                $psRows.Add([pscustomobject]@{ Time = $t; Source = 'PowerShell log 400'; Detail = $host_ })
            }
        }
    } catch { Write-Host ('    could not read the PowerShell log: ' + $_.Exception.Message) -ForegroundColor Yellow }
}

# ---- 3. Score each SRUM batch that falls in S0 ------------------------------------------------
Write-Step 'Comparing S0 flush batches with the baseline'
$stamps = @($byTs.Keys | ForEach-Object { ConvertTo-UtcDate $_ } | Sort-Object)
$log = New-Object System.Collections.Generic.List[object]
$summary = New-Object System.Collections.Generic.List[object]
for ($i = 1; $i -lt $stamps.Count; $i++) {
    $p = $stamps[$i - 1]; $t = $stamps[$i]
    if ($t -lt $from -or $t -gt $to) { continue }
    $span = ($t - $p).TotalSeconds
    if ($span -le 0) { continue }
    if ((Get-S0Seconds $p $t) / $span -lt $MinS0Fraction) { continue }

    $tsKey = $t.ToString('yyyy-MM-dd HH:mm:ss', $inv)
    $rows = $null
    foreach ($k in $byTs.Keys) { if ((ConvertTo-UtcDate $k) -eq $t) { $rows = $byTs[$k]; break } }
    if ($null -eq $rows) { continue }

    $above = New-Object System.Collections.Generic.List[object]
    $novel = New-Object System.Collections.Generic.List[object]
    foreach ($row in $rows.Values) {
        if ($row.Cyc -le 0) { continue }
        if (-not $prof.ContainsKey($row.Key)) { $novel.Add($row); continue }
        $p99 = [double]$prof[$row.Key].cycles_p99
        if ($row.Cyc -gt $p99) { $above.Add([pscustomobject]@{ Key = $row.Key; Cyc = $row.Cyc; Ratio = $(if ($p99 -gt 0) { $row.Cyc / $p99 } else { [double]::PositiveInfinity }) }) }
    }
    $psIn = @($psRows | Where-Object { $_.Time -gt $p -and $_.Time -le $t } | Sort-Object Time)

    $reasons = @()
    if ($psIn.Count -gt 0)               { $reasons += ("PowerShell executed during S0 ({0} records)" -f $psIn.Count) }
    if ($above.Count -ge $ScoreThreshold) { $reasons += ("{0} processes above their baseline p99 (threshold {1})" -f $above.Count, $ScoreThreshold) }
    $verdict = if ($reasons.Count -gt 0) { 'REVIEW' } else { 'CLEAN' }

    $hours = [math]::Round($span / 3600, 2)
    foreach ($x in $psIn) {
        $log.Add([pscustomobject]@{ BatchEndUtc = $tsKey; WindowHours = $hours; Verdict = $verdict; Indicator = 'POWERSHELL_IN_S0'; Subject = 'powershell'; EventTimeUtc = $x.Time.ToString('yyyy-MM-dd HH:mm:ss'); Evidence = ($x.Source + ': ' + $x.Detail) })
    }
    foreach ($x in ($above | Sort-Object Ratio -Descending | Select-Object -First 10)) {
        $log.Add([pscustomobject]@{ BatchEndUtc = $tsKey; WindowHours = $hours; Verdict = $verdict; Indicator = 'CPU_ABOVE_BASELINE_P99'; Subject = $x.Key; EventTimeUtc = ''; Evidence = ('{0:N2}x baseline p99 ({1:N0} cycles)' -f $x.Ratio, $x.Cyc) })
    }
    foreach ($x in ($novel | Sort-Object Cyc -Descending | Select-Object -First 5)) {
        $log.Add([pscustomobject]@{ BatchEndUtc = $tsKey; WindowHours = $hours; Verdict = $verdict; Indicator = 'PROCESS_NOT_IN_BASELINE'; Subject = $x.Key; EventTimeUtc = ''; Evidence = ('{0:N0} cycles, never seen in baseline S0 batches' -f $x.Cyc) })
    }
    $summary.Add([pscustomobject]@{
        WindowStartUtc = $p.ToString('yyyy-MM-dd HH:mm'); WindowEndUtc = $t.ToString('yyyy-MM-dd HH:mm'); Hours = $hours
        AboveP99 = $above.Count; NotInBaseline = $novel.Count; PowerShellInS0 = $psIn.Count
        Verdict = $verdict; Reasons = ($reasons -join '; ')
    })
}

# ---- 4. Output ---------------------------------------------------------------------------------
$logPath = Join-Path $OutDir 'SuspiciousActivityLog.csv'
$sumPath = Join-Path $OutDir 'S0_Summary.csv'
$txtPath = Join-Path $OutDir 'S0_Summary.txt'
$log | Export-Csv -NoTypeInformation -Path $logPath
$summary | Export-Csv -NoTypeInformation -Path $sumPath

Write-Host ''
Write-Host ('{0,-17} {1,-17} {2,6}  {3,8} {4,10} {5,5}  {6}' -f 'Window start', 'Window end', 'Hours', 'AboveP99', 'PowerShell', 'New', 'Verdict') -ForegroundColor White
foreach ($s in $summary) {
    $color = if ($s.Verdict -eq 'REVIEW') { 'Yellow' } else { 'Green' }
    Write-Host ('{0,-17} {1,-17} {2,6}  {3,8} {4,10} {5,5}  {6}' -f $s.WindowStartUtc, $s.WindowEndUtc, $s.Hours, $s.AboveP99, $s.PowerShellInS0, $s.NotInBaseline, $s.Verdict) -ForegroundColor $color
}
$review = @($summary | Where-Object { $_.Verdict -eq 'REVIEW' })
Write-Host ''
if ($summary.Count -eq 0) {
    Write-Host 'No S0 flush batches in the selected range.' -ForegroundColor Yellow
} elseif ($review.Count -gt 0) {
    Write-Host ("RESULT: {0} of {1} S0 batches have indicators that need review." -f $review.Count, $summary.Count) -ForegroundColor Yellow
} else {
    Write-Host ("RESULT: no indicators in {0} S0 batches." -f $summary.Count) -ForegroundColor Green
}
Write-Host 'Indicators are leads, not proof. Activity can only be placed inside the flush window shown.' -ForegroundColor DarkGray

$lines = @()
$lines += 'S0 Triage summary'
$lines += ('Generated (UTC): ' + [datetime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss'))
$lines += ('S0 sessions found: ' + $sessions.Count + '; batches reviewed: ' + $summary.Count + '; batches to review: ' + $review.Count)
$lines += ''
foreach ($s in $review) { $lines += ('{0} to {1} ({2} h): {3}' -f $s.WindowStartUtc, $s.WindowEndUtc, $s.Hours, $s.Reasons) }
$lines += ''
$lines += 'Limits: SRUM aggregates per process per flush (1 to 5 h). Short runs inside a resident process may not be separable from normal activity.'
$lines | Set-Content -Path $txtPath -Encoding UTF8

Write-Host ''
Write-Host ('Suspicious activity log: ' + $logPath) -ForegroundColor Cyan
Write-Host ('Summary:                 ' + $txtPath) -ForegroundColor Cyan
