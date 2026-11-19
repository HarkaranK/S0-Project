<#
.SYNOPSIS
  Checks Invoke-S0Detector.ps1 against the results already produced by the Python pipeline.

.DESCRIPTION
  Runs the detector on a collected snapshot and compares:
    - S0 episodes (id, start, end, effective end, segment count, how it ended) with baseline-of-normalization/episodes/episodes.csv
    - the number of SRUM rows inside S0 episodes and their total CPU cycles with baseline-of-normalization/data/arui_rows.csv
    - the native esent.dll reader against the SrumECmd CSV reader on the same snapshot

  The snapshot folder must hold System.evtx, SRUDB.dat (with its SRU*.log files) and a srum_output folder of SrumECmd CSVs
  (for the project data this is Nov2\FinalFinalSnapshot\FinalSnapshot).

.EXAMPLE
  .\Test-Parity.ps1 -SnapshotDir D:\BCIT_Bach_Sem4\Gradproject\Nov2\FinalFinalSnapshot\FinalSnapshot
#>
param(
    [Parameter(Mandatory)][string]$SnapshotDir,
    [string]$RepoRoot,
    [switch]$SkipNative
)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$detectorDir = Split-Path -Parent $here
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $detectorDir }
$tool = Join-Path $detectorDir 'Invoke-S0Detector.ps1'
$evtx = Join-Path $SnapshotDir 'System.evtx'
$srumDb = Join-Path $SnapshotDir 'SRUDB.dat'
$srumCsv = Join-Path $SnapshotDir 'srum_output'
$base = Join-Path $RepoRoot 'baseline-of-normalization'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('s0parity_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null

$results = New-Object System.Collections.Generic.List[object]
function Test-Check([string]$name, [bool]$ok, [string]$detail) {
    $results.Add([pscustomobject]@{ Check = $name; Result = $(if ($ok) { 'PASS' } else { 'FAIL' }); Detail = $detail })
}

function Compare-Episodes([string]$label, $got, $exp) {
    Test-Check "$label : episode count" ($got.Count -eq $exp.Count) "got $($got.Count), expected $($exp.Count)"
    $bad = New-Object System.Collections.Generic.List[string]
    $expById = @{}; foreach ($e in $exp) { $expById[$e.episode_id] = $e }
    foreach ($g in $got) {
        if (-not $expById.ContainsKey($g.episode_id)) { $bad.Add("$($g.episode_id) missing in expected"); continue }
        $x = $expById[$g.episode_id]
        foreach ($f in 'start_utc', 'end_utc', 'effective_end_utc', 'n_segments', 'ended_by') {
            if ("$($g.$f)" -ne "$($x.$f)") { $bad.Add("$($g.episode_id).$f got '$($g.$f)' expected '$($x.$f)'") }
        }
    }
    $d = 'all fields match'; if ($bad.Count -gt 0) { $d = ($bad | Select-Object -First 5) -join '; ' }
    Test-Check "$label : episode fields" ($bad.Count -eq 0) $d
}

function Get-RowStats($timeline) {
    $n = 0; $sum = 0.0
    foreach ($r in $timeline) { if ("$($r.cycles_total)" -ne '') { $n++; $sum += [double]$r.cycles_total } }
    return [pscustomobject]@{ Count = $n; Cycles = $sum }
}

try {
    $expEp = @(Import-Csv -LiteralPath (Join-Path $base 'episodes\episodes.csv'))
    $expRows = @(Import-Csv -LiteralPath (Join-Path $base 'data\arui_rows.csv') | Where-Object { $_.episode_id -ne '' })
    $expCycles = 0.0; foreach ($r in $expRows) { $expCycles += [double]$r.cycles_total }

    # --- A: SrumECmd CSV reader
    $outA = Join-Path $tmp 'csv'
    & $tool -EventLogPath $evtx -SrumCsvDir $srumCsv -OutputDir $outA | Out-Null
    $epA = @(Import-Csv -LiteralPath (Join-Path $outA 's0_episodes.csv'))
    $tlA = @(Import-Csv -LiteralPath (Join-Path $outA 's0_timeline.csv'))
    Compare-Episodes 'CSV mode' $epA $expEp
    $sA = Get-RowStats $tlA
    Test-Check 'CSV mode : rows inside S0' ($sA.Count -eq $expRows.Count) "got $($sA.Count), expected $($expRows.Count)"
    Test-Check 'CSV mode : total CPU cycles' ([math]::Abs($sA.Cycles - $expCycles) -lt 1) ("got {0:N0}, expected {1:N0}" -f $sA.Cycles, $expCycles)

    # --- B: native esent.dll reader
    if (-not $SkipNative) {
        $outB = Join-Path $tmp 'native'
        & $tool -EventLogPath $evtx -SrumPath $srumDb -OutputDir $outB | Out-Null
        $epB = @(Import-Csv -LiteralPath (Join-Path $outB 's0_episodes.csv'))
        $tlB = @(Import-Csv -LiteralPath (Join-Path $outB 's0_timeline.csv'))
        Compare-Episodes 'Native mode' $epB $expEp
        $sB = Get-RowStats $tlB
        Test-Check 'Native mode : rows inside S0' ($sB.Count -eq $expRows.Count) "got $($sB.Count), expected $($expRows.Count)"
        Test-Check 'Native mode : total CPU cycles' ([math]::Abs($sB.Cycles - $expCycles) -lt 1) ("got {0:N0}, expected {1:N0}" -f $sB.Cycles, $expCycles)
        Test-Check 'Native vs CSV : identical flagged rows' (@($tlA | Where-Object { [int]$_.score -gt 0 }).Count -eq @($tlB | Where-Object { [int]$_.score -gt 0 }).Count) 'same number of flagged rows'
    }
} catch {
    Test-Check 'test run' $false $_.Exception.Message
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

$results | Format-Table -AutoSize -Wrap
$failed = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
if ($failed -gt 0) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
