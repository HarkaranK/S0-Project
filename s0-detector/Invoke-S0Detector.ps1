<#
.SYNOPSIS
  Detects unusual per-process activity during Windows Modern Standby (S0) by correlating
  Kernel-Power Event 506/507 with the SRUM database, and compares it to a normal-S0 baseline.

.DESCRIPTION
  1. Event log   : Get-WinEvent -> S0 segments (506 enter, 507 exit) -> merged "episodes".
  2. SRUM        : reads SRUDB.dat natively through esent.dll (no third-party tools), or a SrumECmd CSV folder.
  3. Correlation : SRUM rows are assigned to S0 episodes by timestamp.
  4. Baseline    : each process row is compared with a per-process baseline profile (CSV).
  5. Output      : timeline CSV, flagged-rows CSV, episodes CSV and a Suspicious Activity Report (Markdown).

  Read-only on all inputs. The SRUM database is always copied to a temp folder before it is opened.
  Windows PowerShell 5.1 or PowerShell 7 on Windows. Reading SRUDB.dat needs Windows (esent.dll).

.EXAMPLE
  # Analyse a collected snapshot
  .\Invoke-S0Detector.ps1 -EventLogPath D:\snap\System.evtx -SrumPath D:\snap\SRUDB.dat -OutputDir D:\out

.EXAMPLE
  # Analyse the machine you are on (run elevated)
  .\Invoke-S0Detector.ps1 -Live -OutputDir C:\S0Report

.EXAMPLE
  # Use SrumECmd CSV output instead of reading the database
  .\Invoke-S0Detector.ps1 -EventLogPath System.evtx -SrumCsvDir .\srum_output
#>
[CmdletBinding()]
param(
    [string]$EventLogPath,
    [string]$SrumPath,
    [string]$SrumCsvDir,
    [switch]$Live,
    [string]$BaselineProfile,
    [string]$NetworkBaselineProfile,
    [string]$GroundTruthLog,
    [string]$OutputDir,
    [int]$GapSeconds = 120,
    [int]$SrumLagMinutes = 15,
    [double]$MinNetBytes = 10240
)

$ErrorActionPreference = 'Stop'
# $PSScriptRoot is empty inside param() defaults on some Windows PowerShell 5.1 setups, so resolve paths here
$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $BaselineProfile) { $BaselineProfile = Join-Path $here '..\baseline-of-normalization\data\process_baseline_profile.csv' }
if (-not $NetworkBaselineProfile) { $NetworkBaselineProfile = Join-Path (Split-Path -Parent $BaselineProfile) 'network_baseline_profile.csv' }
if (-not $OutputDir) { $OutputDir = Join-Path (Get-Location).Path 'S0Report' }
$inv = [Globalization.CultureInfo]::InvariantCulture
$ToolVersion = '0.1.0'

# ----------------------------------------------------------------------------------------------
# helpers
# ----------------------------------------------------------------------------------------------
function Format-Utc([object]$d) {
    if ($null -eq $d) { return '' }
    return ([datetime]$d).ToString('yyyy-MM-dd HH:mm:ss', $inv)
}

function ConvertTo-Num([object]$s) {
    if ($null -eq $s) { return $null }
    $t = "$s".Trim()
    if ($t -eq '') { return $null }
    $v = 0.0
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, $inv, [ref]$v)) { return $v }
    return $null
}

# case-sensitive on purpose: paths that differ only by case are separate rows in the Python pipeline
$script:KeyCache = New-Object 'System.Collections.Generic.Dictionary[string,object]'
function Get-ProcKey([string]$exe) {
    if ([string]::IsNullOrEmpty($exe)) { return [pscustomobject]@{ Path = ''; Key = ''; Base = '' } }
    if ($script:KeyCache.ContainsKey($exe)) { return $script:KeyCache[$exe] }
    $full = [regex]::Replace($exe, '^\\device\\harddiskvolume\d+', '', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $low = $full.ToLowerInvariant()
    $i = $low.LastIndexOf('\')
    if ($i -ge 0) { $base = $low.Substring($i + 1) } else { $base = $low }
    $o = [pscustomobject]@{ Path = $full; Key = $low; Base = $base }
    $script:KeyCache[$exe] = $o
    return $o
}

# ----------------------------------------------------------------------------------------------
# native ESE (esent.dll) reader
# ----------------------------------------------------------------------------------------------
$EseSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class S0Ese
{
    const string D = "esent.dll";

    [StructLayout(LayoutKind.Sequential)]
    struct ColDef
    {
        public uint cbStruct; public uint columnid; public uint coltyp;
        public ushort wCountry; public ushort langid; public ushort cp; public ushort wCollate;
        public uint cbMax; public uint grbit;
    }

    [DllImport(D, CharSet = CharSet.Unicode)] static extern int JetCreateInstanceW(out IntPtr instance, string name);
    [DllImport(D, CharSet = CharSet.Unicode)] static extern int JetSetSystemParameterW(ref IntPtr instance, IntPtr sesid, uint paramid, IntPtr lParam, string szParam);
    [DllImport(D)] static extern int JetInit(ref IntPtr instance);
    [DllImport(D)] static extern int JetTerm(IntPtr instance);
    [DllImport(D, CharSet = CharSet.Unicode)] static extern int JetBeginSessionW(IntPtr instance, out IntPtr sesid, string user, string pwd);
    [DllImport(D)] static extern int JetEndSession(IntPtr sesid, uint grbit);
    [DllImport(D, CharSet = CharSet.Unicode)] static extern int JetAttachDatabaseW(IntPtr sesid, string file, uint grbit);
    [DllImport(D, CharSet = CharSet.Unicode)] static extern int JetDetachDatabaseW(IntPtr sesid, string file);
    [DllImport(D, CharSet = CharSet.Unicode)] static extern int JetOpenDatabaseW(IntPtr sesid, string file, string connect, out uint dbid, uint grbit);
    [DllImport(D)] static extern int JetCloseDatabase(IntPtr sesid, uint dbid, uint grbit);
    [DllImport(D, CharSet = CharSet.Unicode)] static extern int JetOpenTableW(IntPtr sesid, uint dbid, string table, IntPtr pv, uint cb, uint grbit, out IntPtr tableid);
    [DllImport(D)] static extern int JetCloseTable(IntPtr sesid, IntPtr tableid);
    [DllImport(D, CharSet = CharSet.Unicode)] static extern int JetGetTableColumnInfoW(IntPtr sesid, IntPtr tableid, string col, ref ColDef info, uint cbMax, uint level);
    [DllImport(D)] static extern int JetRetrieveColumn(IntPtr sesid, IntPtr tableid, uint columnid, byte[] pv, uint cb, out uint actual, uint grbit, IntPtr retinfo);
    [DllImport(D)] static extern int JetMove(IntPtr sesid, IntPtr tableid, int rows, uint grbit);
    [DllImport(D, CharSet = CharSet.Unicode)] static extern int JetGetDatabaseFileInfoW(string file, out int value, uint cb, uint level);

    const int NoCurrentRecord = -1603;
    const int ColumnNull = 1004;

    static void Check(int err, string what)
    {
        if (err < 0) throw new InvalidOperationException("ESE error " + err + " in " + what);
    }

    // Returns one object[] per record, values in the order of 'columns'.
    // DateTime columns -> DateTime (UTC, rounded to the second); 4-byte -> long; 8-byte int -> long;
    // 1-byte -> long; 2-byte -> long; binary/long binary -> byte[]; anything else -> byte[].
    public static object[][] ReadTable(string dbPath, string tableName, string[] columns, string workDir)
    {
        int pageSize = 0;
        Check(JetGetDatabaseFileInfoW(dbPath, out pageSize, 4, 17), "JetGetDatabaseFileInfo(page size)");

        IntPtr inst = IntPtr.Zero, sesid = IntPtr.Zero, tableid = IntPtr.Zero;
        uint dbid = 0;
        bool attached = false, opened = false, tabOpen = false, sess = false, inited = false;
        var rows = new List<object[]>();
        try
        {
            Check(JetCreateInstanceW(out inst, "S0Detector_" + Guid.NewGuid().ToString("N")), "JetCreateInstance");
            string wd = workDir.EndsWith("\\") ? workDir : workDir + "\\";
            Check(JetSetSystemParameterW(ref inst, IntPtr.Zero, 0, IntPtr.Zero, wd), "SystemPath");
            Check(JetSetSystemParameterW(ref inst, IntPtr.Zero, 1, IntPtr.Zero, wd), "TempPath");
            Check(JetSetSystemParameterW(ref inst, IntPtr.Zero, 2, IntPtr.Zero, wd), "LogFilePath");
            Check(JetSetSystemParameterW(ref inst, IntPtr.Zero, 3, IntPtr.Zero, "S0D"), "BaseName");
            IntPtr none = IntPtr.Zero;
            int pe = JetSetSystemParameterW(ref none, IntPtr.Zero, 64, (IntPtr)pageSize, null);
            if (pe < 0 && pe != -1030) Check(pe, "DatabasePageSize");
            Check(JetSetSystemParameterW(ref inst, IntPtr.Zero, 34, IntPtr.Zero, "off"), "Recovery");
            Check(JetInit(ref inst), "JetInit"); inited = true;
            Check(JetBeginSessionW(inst, out sesid, null, null), "JetBeginSession"); sess = true;
            Check(JetAttachDatabaseW(sesid, dbPath, 1), "JetAttachDatabase (is the copy clean? run esentutl /r sru /i)"); attached = true;
            Check(JetOpenDatabaseW(sesid, dbPath, null, out dbid, 1), "JetOpenDatabase"); opened = true;
            Check(JetOpenTableW(sesid, dbid, tableName, IntPtr.Zero, 0, 4, out tableid), "JetOpenTable " + tableName); tabOpen = true;

            uint[] ids = new uint[columns.Length];
            uint[] types = new uint[columns.Length];
            for (int i = 0; i < columns.Length; i++)
            {
                ColDef cd = new ColDef();
                cd.cbStruct = (uint)Marshal.SizeOf(typeof(ColDef));
                Check(JetGetTableColumnInfoW(sesid, tableid, columns[i], ref cd, cd.cbStruct, 0), "ColumnInfo " + columns[i]);
                ids[i] = cd.columnid; types[i] = cd.coltyp;
            }

            byte[] buf = new byte[65536];
            int err = JetMove(sesid, tableid, int.MinValue, 0);
            while (err >= 0)
            {
                object[] row = new object[columns.Length];
                for (int i = 0; i < columns.Length; i++)
                {
                    uint actual;
                    int e = JetRetrieveColumn(sesid, tableid, ids[i], buf, (uint)buf.Length, out actual, 0, IntPtr.Zero);
                    if (e == ColumnNull || e == 0 && actual == 0) { row[i] = null; continue; }
                    Check(e, "RetrieveColumn " + columns[i]);
                    switch (types[i])
                    {
                        case 8:
                            DateTime dt = DateTime.SpecifyKind(DateTime.FromOADate(BitConverter.ToDouble(buf, 0)), DateTimeKind.Utc);
                            row[i] = new DateTime((dt.Ticks + TimeSpan.TicksPerSecond / 2) / TimeSpan.TicksPerSecond * TimeSpan.TicksPerSecond, DateTimeKind.Utc);
                            break;
                        case 4: row[i] = (long)BitConverter.ToUInt32(buf, 0); break;
                        case 14: row[i] = (long)BitConverter.ToUInt32(buf, 0); break;
                        case 15: row[i] = BitConverter.ToInt64(buf, 0); break;
                        case 5: row[i] = BitConverter.ToInt64(buf, 0); break;
                        case 2: row[i] = (long)buf[0]; break;
                        case 3: row[i] = (long)BitConverter.ToInt16(buf, 0); break;
                        case 17: row[i] = (long)BitConverter.ToUInt16(buf, 0); break;
                        default:
                            byte[] b = new byte[actual]; Array.Copy(buf, b, (int)actual); row[i] = b; break;
                    }
                }
                rows.Add(row);
                err = JetMove(sesid, tableid, 1, 0);
            }
            if (err != NoCurrentRecord) Check(err, "JetMove");
        }
        finally
        {
            if (tabOpen) JetCloseTable(sesid, tableid);
            if (opened) JetCloseDatabase(sesid, dbid, 0);
            if (attached) JetDetachDatabaseW(sesid, dbPath);
            if (sess) JetEndSession(sesid, 0);
            if (inited) JetTerm(inst);
        }
        return rows.ToArray();
    }
}
'@

$SrumGuid = @{
    AppResource = '{D10CA2FE-6FCF-4F6D-848E-B2E99266FA89}'   # Application Resource Usage
    Network     = '{973F5D5C-1D90-4944-BE8E-24B94231A174}'   # Network Data Usage
}

function Copy-SrumToTemp([string]$srumPath, [string]$tmp) {
    $srcDir = Split-Path -Parent (Resolve-Path -LiteralPath $srumPath).Path
    foreach ($f in Get-ChildItem -LiteralPath $srcDir -File -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -like 'SRU*' }) {
        Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $tmp $f.Name) -Force
    }
    if (-not (Test-Path (Join-Path $tmp 'SRUDB.dat'))) {
        Copy-Item -LiteralPath $srumPath -Destination (Join-Path $tmp 'SRUDB.dat') -Force
    }
}

function Copy-LiveSrumToTemp([string]$tmp) {
    $src = Join-Path $env:SystemRoot 'System32\sru'
    foreach ($n in 'SRUDB.dat', 'SRU.chk', 'SRU.log', 'SRUtmp.log', 'SRUres00001.jrs', 'SRUres00002.jrs', 'SRUDB.jfm') {
        $s = Join-Path $src $n
        $d = Join-Path $tmp $n
        $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        & esentutl.exe /y $s /vss /d $d 2>&1 | Out-Null
        $code = $LASTEXITCODE
        $ErrorActionPreference = $old
        if ($code -ne 0 -and $n -eq 'SRUDB.dat') {
            throw "Could not copy the live SRUDB.dat with esentutl /vss. Run PowerShell as Administrator, or pass -SrumPath with a copy."
        }
    }
}

function Read-SrumNative([string]$dbPathIn, [bool]$isLive) {
    if (-not ('S0Ese' -as [type])) { Add-Type -TypeDefinition $EseSource -Language CSharp }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('s0det_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        if ($isLive) { Copy-LiveSrumToTemp $tmp } else { Copy-SrumToTemp $dbPathIn $tmp }
        $db = Join-Path $tmp 'SRUDB.dat'
        Push-Location $tmp
        try {
            # replay the transaction logs so the copy is in a clean state
            $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            & esentutl.exe /r sru /i 2>&1 | Out-Null
            $code = $LASTEXITCODE
            $ErrorActionPreference = $old
            if ($code -ne 0) { Write-Warning "esentutl /r returned $code; trying to read the copy as is." }
        } finally { Pop-Location }

        Write-Verbose 'Reading SruDbIdMapTable'
        $idRows = [S0Ese]::ReadTable($db, 'SruDbIdMapTable', [string[]]@('IdType', 'IdIndex', 'IdBlob'), $tmp)
        $idmap = @{}
        foreach ($r in $idRows) {
            $t = [int64]$r[0]; $ix = [int64]$r[1]; $b = [byte[]]$r[2]
            if ($t -le 2 -and $null -ne $b) {
                $idmap[$ix] = [Text.Encoding]::Unicode.GetString($b).TrimEnd([char]0)
            }
        }

        Write-Verbose 'Reading Application Resource Usage'
        $aCols = [string[]]@('TimeStamp', 'AppId', 'UserId', 'ForegroundCycleTime', 'BackgroundCycleTime', 'FaceTime',
            'ForegroundContextSwitches', 'BackgroundContextSwitches', 'ForegroundBytesRead', 'ForegroundBytesWritten',
            'BackgroundBytesRead', 'BackgroundBytesWritten')
        $aRows = [S0Ese]::ReadTable($db, $SrumGuid.AppResource, $aCols, $tmp)
        $arui = New-Object System.Collections.Generic.List[object]
        foreach ($r in $aRows) {
            $exe = $null
            if ($idmap.ContainsKey([int64]$r[1])) { $exe = $idmap[[int64]$r[1]] }
            $arui.Add([pscustomobject]@{
                Ts = [datetime]$r[0]; Exe = $exe; UserId = [int64]$r[2]
                FgCycles = [double][int64]$r[3]; BgCycles = [double][int64]$r[4]; FaceTime = [double][int64]$r[5]
                FgCtx = [double][int64]$r[6]; BgCtx = [double][int64]$r[7]
                FgRead = [double][int64]$r[8]; FgWrite = [double][int64]$r[9]; BgRead = [double][int64]$r[10]; BgWrite = [double][int64]$r[11]
            })
        }

        Write-Verbose 'Reading Network Data Usage'
        $nCols = [string[]]@('TimeStamp', 'AppId', 'UserId', 'BytesSent', 'BytesRecvd')
        $nRows = [S0Ese]::ReadTable($db, $SrumGuid.Network, $nCols, $tmp)
        $net = New-Object System.Collections.Generic.List[object]
        foreach ($r in $nRows) {
            $exe = $null
            if ($idmap.ContainsKey([int64]$r[1])) { $exe = $idmap[[int64]$r[1]] }
            $net.Add([pscustomobject]@{
                Ts = [datetime]$r[0]; Exe = $exe; UserId = [int64]$r[2]
                Sent = [double][int64]$r[3]; Recv = [double][int64]$r[4]
            })
        }
        return [pscustomobject]@{ Arui = $arui; Net = $net }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Read-SrumCsv([string]$dir) {
    $aFile = Get-ChildItem -LiteralPath $dir -Filter '*AppResourceUseInfo*Output.csv' | Select-Object -First 1
    $nFile = Get-ChildItem -LiteralPath $dir -Filter '*NetworkUsages*Output.csv' | Select-Object -First 1
    if (-not $aFile) { throw "No *AppResourceUseInfo*Output.csv in $dir" }
    $arui = New-Object System.Collections.Generic.List[object]
    foreach ($r in (Import-Csv -LiteralPath $aFile.FullName)) {
        $exe = $r.ExeInfo; if ($exe -eq '') { $exe = $null }
        $arui.Add([pscustomobject]@{
            Ts = [datetime]::ParseExact($r.Timestamp, 'yyyy-MM-dd HH:mm:ss', $inv); Exe = $exe; UserId = [int64]$r.UserId
            FgCycles = [double]$r.ForegroundCycleTime; BgCycles = [double]$r.BackgroundCycleTime; FaceTime = [double]$r.FaceTime
            FgCtx = [double]$r.ForegroundContextSwitches; BgCtx = [double]$r.BackgroundContextSwitches
            FgRead = [double]$r.ForegroundBytesRead; FgWrite = [double]$r.ForegroundBytesWritten
            BgRead = [double]$r.BackgroundBytesRead; BgWrite = [double]$r.BackgroundBytesWritten
        })
    }
    $net = New-Object System.Collections.Generic.List[object]
    if ($nFile) {
        foreach ($r in (Import-Csv -LiteralPath $nFile.FullName)) {
            $exe = $r.ExeInfo; if ($exe -eq '') { $exe = $null }
            $net.Add([pscustomobject]@{
                Ts = [datetime]::ParseExact($r.Timestamp, 'yyyy-MM-dd HH:mm:ss', $inv); Exe = $exe; UserId = [int64]$r.UserId
                Sent = [double]$r.BytesSent; Recv = [double]$r.BytesReceived
            })
        }
    }
    return [pscustomobject]@{ Arui = $arui; Net = $net }
}

# ----------------------------------------------------------------------------------------------
# module 1: event log -> S0 segments -> episodes
# ----------------------------------------------------------------------------------------------
function Read-PowerEvents([string]$path) {
    $filter = @{ Id = @(1, 12, 13, 41, 506, 507, 1074, 6005, 6006, 6008) }
    if ($path) { $filter['Path'] = $path } else { $filter['LogName'] = 'System' }
    $ev = @(Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue)
    $recs = New-Object System.Collections.Generic.List[object]
    $clockFix = $null
    foreach ($e in ($ev | Sort-Object RecordId)) {
        $t = $e.TimeCreated.ToUniversalTime()
        $recs.Add([pscustomobject]@{ Rid = [int64]$e.RecordId; T = $t; Id = [int]$e.Id; Prov = [string]$e.ProviderName })
        if ($e.ProviderName -eq 'Microsoft-Windows-Kernel-General' -and $e.Id -eq 1) {
            $x = [xml]$e.ToXml()
            $d = @{}
            foreach ($n in $x.Event.EventData.Data) { $d[$n.Name] = $n.'#text' }
            if ($d.ContainsKey('OldTime') -and $d.ContainsKey('NewTime')) {
                $style = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
                $o = [datetime]::Parse($d['OldTime'], $inv, $style)
                $n2 = [datetime]::Parse($d['NewTime'], $inv, $style)
                if (($o - $n2).TotalSeconds -gt 3600) { $clockFix = [pscustomobject]@{ Rid = [int64]$e.RecordId; Old = $o; New = $n2 } }
            }
        }
    }
    $bogMin = $null; $bogMax = $null
    if ($clockFix) {
        # the window has to come from every event before the correction, not only the power events loaded above
        $xp = "*[System[EventRecordID < $($clockFix.Rid)]]"
        if ($path) { $before = @(Get-WinEvent -Path $path -FilterXPath $xp -ErrorAction SilentlyContinue) }
        else { $before = @(Get-WinEvent -LogName System -FilterXPath $xp -ErrorAction SilentlyContinue) }
        $lim = $clockFix.New.AddHours(1)
        $fut = @($before | ForEach-Object { $_.TimeCreated.ToUniversalTime() } | Where-Object { $_ -gt $lim } | Sort-Object)
        if ($fut.Count -gt 0) { $bogMin = $fut[0]; $bogMax = $fut[$fut.Count - 1] }
    }
    return [pscustomobject]@{ Recs = $recs; ClockFix = $clockFix; BogMin = $bogMin; BogMax = $bogMax }
}

function Find-EndEvidence($recs, [int64]$r0, [int64]$r1) {
    $unclean = @('Microsoft-Windows-Kernel-Power|41', 'EventLog|6008')
    $others = @('User32|1074', 'EventLog|6006', 'Microsoft-Windows-Kernel-General|13', 'Microsoft-Windows-Kernel-General|12', 'EventLog|6005')
    $hit = @($recs | Where-Object { $_.Rid -gt $r0 -and $_.Rid -lt $r1 -and (($unclean + $others) -contains ("$($_.Prov)|$($_.Id)")) })
    if ($hit.Count -eq 0) { return $null }
    $isUnclean = $false
    foreach ($h in $hit) { if ($unclean -contains ("$($h.Prov)|$($h.Id)")) { $isUnclean = $true } }
    $reason = 'clean_shutdown'; if ($isUnclean) { $reason = 'unclean_reboot' }
    return [pscustomobject]@{ Time = $hit[0].T; Reason = $reason }
}

function Get-S0Episodes($pe, [int]$gap) {
    $recs = $pe.Recs
    $kp = @($recs | Where-Object { $_.Prov -eq 'Microsoft-Windows-Kernel-Power' -and ($_.Id -eq 506 -or $_.Id -eq 507) })
    $segs = New-Object System.Collections.Generic.List[object]
    $open = $null
    foreach ($k in $kp) {
        if ($k.Id -eq 506) {
            if ($null -ne $open) {
                $fe = Find-EndEvidence $recs $open.Rid $k.Rid
                if ($null -ne $fe) {
                    $segs.Add([pscustomobject]@{ Start = $open.T; End = $fe.Time; RidStart = $open.Rid; EndReason = $fe.Reason })
                }
            }
            $open = $k
        } else {
            if ($null -ne $open) {
                $segs.Add([pscustomobject]@{ Start = $open.T; End = $k.T; RidStart = $open.Rid; EndReason = 'wake_507' })
                $open = $null
            }
        }
    }
    $fixRid = $null
    if ($pe.ClockFix) { $fixRid = $pe.ClockFix.Rid }
    $bogMin = $pe.BogMin; $bogMax = $pe.BogMax
    $valid = @($segs | Where-Object { ($null -eq $fixRid -or $_.RidStart -ge $fixRid) -and $_.End -ge $_.Start } | Sort-Object Start)

    $eps = New-Object System.Collections.Generic.List[object]
    foreach ($s in $valid) {
        $last = $null
        if ($eps.Count -gt 0) { $last = $eps[$eps.Count - 1] }
        if ($null -ne $last) {
            $lastSeg = $last.Segs[$last.Segs.Count - 1]
            if ($lastSeg.EndReason -eq 'wake_507' -and ($s.Start - $lastSeg.End).TotalSeconds -le $gap) {
                $last.Segs.Add($s); continue
            }
        }
        $segList = New-Object System.Collections.Generic.List[object]
        $segList.Add($s)
        $eps.Add([pscustomobject]@{ Id = ''; Start = $s.Start; End = $s.End; EffEnd = $s.End; EndedBy = ''; Segs = $segList })
    }
    $n = 0
    foreach ($e in $eps) {
        $n++
        $e.Id = 'E{0:D3}' -f $n
        $e.End = ($e.Segs | Measure-Object -Property End -Maximum).Maximum
        $e.EndedBy = $e.Segs[$e.Segs.Count - 1].EndReason
        $e.EffEnd = $e.End
    }
    return [pscustomobject]@{ Episodes = $eps; BogMin = $bogMin; BogMax = $bogMax; ClockFix = $pe.ClockFix }
}

# ----------------------------------------------------------------------------------------------
# module 2: SRUM rows -> aggregated rows, assigned to episodes
# ----------------------------------------------------------------------------------------------
function Group-Arui($rows) {
    $map = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    $order = New-Object System.Collections.Generic.List[object]
    foreach ($r in $rows) {
        $k = Get-ProcKey $r.Exe
        $id = '{0}|{1}|{2}|{3}' -f $r.Ts.Ticks, $k.Key, $k.Path, $r.UserId
        if ($map.ContainsKey($id)) {
            $a = $map[$id]
            $a.FgCycles += $r.FgCycles; $a.BgCycles += $r.BgCycles; $a.FaceTime += $r.FaceTime
            $a.FgCtx += $r.FgCtx; $a.BgCtx += $r.BgCtx
            $a.FgRead += $r.FgRead; $a.FgWrite += $r.FgWrite; $a.BgRead += $r.BgRead; $a.BgWrite += $r.BgWrite
            $a.NRec++
        } else {
            $a = [pscustomobject]@{
                Ts = $r.Ts; Key = $k.Key; Path = $k.Path; Base = $k.Base; UserId = $r.UserId
                FgCycles = $r.FgCycles; BgCycles = $r.BgCycles; FaceTime = $r.FaceTime; FgCtx = $r.FgCtx; BgCtx = $r.BgCtx
                FgRead = $r.FgRead; FgWrite = $r.FgWrite; BgRead = $r.BgRead; BgWrite = $r.BgWrite; NRec = 1
                CyclesTotal = 0.0; BytesRw = 0.0
                EpisodeId = $null; PostWake = $false; ClockAmb = $false
                Net = $null; Flags = @(); Score = 0
            }
            $map[$id] = $a; $order.Add($a)
        }
    }
    foreach ($a in $order) {
        $a.CyclesTotal = $a.FgCycles + $a.BgCycles
        $a.BytesRw = $a.FgRead + $a.FgWrite + $a.BgRead + $a.BgWrite
    }
    return $order
}

function Group-Net($rows) {
    $map = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    $order = New-Object System.Collections.Generic.List[object]
    foreach ($r in $rows) {
        $k = Get-ProcKey $r.Exe
        $id = '{0}|{1}|{2}|{3}' -f $r.Ts.Ticks, $k.Key, $k.Path, $r.UserId
        if ($map.ContainsKey($id)) {
            $map[$id].Sent += $r.Sent; $map[$id].Recv += $r.Recv
        } else {
            $a = [pscustomobject]@{
                Ts = $r.Ts; Key = $k.Key; Path = $k.Path; Base = $k.Base; UserId = $r.UserId
                Sent = $r.Sent; Recv = $r.Recv; NullExe = ($k.Key -eq '')
                EpisodeId = $null; PostWake = $false; ClockAmb = $false; Flags = @(); Score = 0
            }
            $map[$id] = $a; $order.Add($a)
        }
    }
    return $order
}

function Set-EpisodeEffectiveEnd($eps, $arui, $net) {
    foreach ($e in $eps) {
        if ($e.EndedBy -ne 'unclean_reboot') { continue }
        # SRUM rows after the last flush were never written; trim the episode to the last row that reached the database
        $stamps = @($arui | Where-Object { $_.Ts -gt $e.Start -and $_.Ts -le $e.End } | ForEach-Object { $_.Ts }) +
                  @($net | Where-Object { $_.Ts -gt $e.Start -and $_.Ts -le $e.End } | ForEach-Object { $_.Ts })
        if ($stamps.Count -gt 0) { $e.EffEnd = ($stamps | Measure-Object -Maximum).Maximum } else { $e.EffEnd = $e.Start }
    }
}

function Set-EpisodeAssignment($rows, $eps, [int]$lagMin, $bogMin, $bogMax) {
    $lag = [TimeSpan]::FromMinutes($lagMin)
    foreach ($e in $eps) {
        foreach ($r in $rows) {
            if ($null -eq $r.EpisodeId -and $r.Ts -gt $e.Start -and $r.Ts -le $e.EffEnd) { $r.EpisodeId = $e.Id }
        }
    }
    foreach ($e in $eps) {
        if ($e.EndedBy -eq 'unclean_reboot') { continue }
        foreach ($r in $rows) {
            if ($null -eq $r.EpisodeId -and $r.Ts -gt $e.EffEnd -and $r.Ts -le ($e.EffEnd + $lag)) { $r.EpisodeId = $e.Id; $r.PostWake = $true }
        }
    }
    if ($null -ne $bogMin) {
        foreach ($r in $rows) { if ($r.Ts -ge $bogMin -and $r.Ts -le $bogMax) { $r.ClockAmb = $true } }
    }
}

# ----------------------------------------------------------------------------------------------
# module 3: compare with the baseline profile
# ----------------------------------------------------------------------------------------------
function Import-Baseline([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { throw "Baseline profile not found: $path" }
    $d = @{}
    foreach ($r in (Import-Csv -LiteralPath $path)) {
        $d[$r.proc_key] = [pscustomobject]@{
            CyclesP99 = ConvertTo-Num $r.cycles_p99; CyclesMax = ConvertTo-Num $r.cycles_max
            BytesMax = ConvertTo-Num $r.bytesrw_max
            NetBatches = ConvertTo-Num $r.net_batches
            SentMax = ConvertTo-Num $r.net_sent_max; RecvMax = ConvertTo-Num $r.net_recv_max
            BatchRate = ConvertTo-Num $r.batch_appearance_rate
        }
    }
    return $d
}

function Import-NetBaseline([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { throw "Network baseline profile not found: $path" }
    $d = @{}
    foreach ($r in (Import-Csv -LiteralPath $path)) {
        $d[$r.proc_key] = [pscustomobject]@{ SentMax = ConvertTo-Num $r.sent_max; RecvMax = ConvertTo-Num $r.recv_max }
    }
    return $d
}

function Add-Flag($row, [string]$flag, [int]$weight) {
    $row.Flags = @($row.Flags) + $flag
    $row.Score += $weight
}

function Test-Rows($arui, $net, $profile, $netProfile) {
    foreach ($r in $arui) {
        if ($null -eq $r.EpisodeId -or $r.ClockAmb) { continue }
        if (-not $profile.ContainsKey($r.Key)) {
            if ($r.CyclesTotal -gt 0) { Add-Flag $r 'NOVEL_PROCESS' 2 }
            continue
        }
        $p = $profile[$r.Key]
        if ($null -ne $p.CyclesMax -and $r.CyclesTotal -gt $p.CyclesMax) { Add-Flag $r 'CPU_OVER_BASELINE_MAX' 2 }
        elseif ($null -ne $p.CyclesP99 -and $r.CyclesTotal -gt $p.CyclesP99) { Add-Flag $r 'CPU_OVER_P99' 1 }
        if ($null -ne $p.BytesMax -and $r.BytesRw -gt $p.BytesMax) { Add-Flag $r 'DISK_OVER_BASELINE_MAX' 1 }
    }
    foreach ($r in $net) {
        if ($null -eq $r.EpisodeId -or $r.ClockAmb -or $r.NullExe) { continue }
        $total = $r.Sent + $r.Recv
        if (-not $netProfile.ContainsKey($r.Key)) {
            if ($total -ge $MinNetBytes) { Add-Flag $r 'NET_NOVEL_PROCESS' 2 }
            continue
        }
        $p = $netProfile[$r.Key]
        if (($null -ne $p.SentMax -and $r.Sent -gt $p.SentMax) -or ($null -ne $p.RecvMax -and $r.Recv -gt $p.RecvMax)) {
            Add-Flag $r 'NET_OVER_BASELINE_MAX' 2
        }
    }
}

function Get-Severity([int]$score) {
    if ($score -ge 3) { return 'High' }
    if ($score -eq 2) { return 'Medium' }
    if ($score -eq 1) { return 'Low' }
    return ''
}

# ----------------------------------------------------------------------------------------------
# main
# ----------------------------------------------------------------------------------------------
if (-not $EventLogPath -and -not $Live) { throw 'Give -EventLogPath (an exported System.evtx) or use -Live.' }
if (-not $SrumPath -and -not $SrumCsvDir -and -not $Live) { throw 'Give -SrumPath (SRUDB.dat), -SrumCsvDir (SrumECmd output) or use -Live.' }
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

Write-Host "[1/5] Reading power events"
$pe = Read-PowerEvents $EventLogPath
$ep = Get-S0Episodes $pe $GapSeconds
$eps = $ep.Episodes
Write-Host ("      {0} S0 episodes" -f $eps.Count)

Write-Host "[2/5] Reading SRUM"
if ($SrumCsvDir) { $srum = Read-SrumCsv $SrumCsvDir }
else { $srum = Read-SrumNative $SrumPath ([bool]$Live -and -not $SrumPath) }
Write-Host ("      {0} app-resource rows, {1} network rows" -f $srum.Arui.Count, $srum.Net.Count)

Write-Host "[3/5] Correlating SRUM rows with S0 episodes"
Set-EpisodeEffectiveEnd $eps $srum.Arui $srum.Net
$arui = Group-Arui $srum.Arui
$net = Group-Net $srum.Net
Set-EpisodeAssignment $arui $eps $SrumLagMinutes $ep.BogMin $ep.BogMax
Set-EpisodeAssignment $net $eps $SrumLagMinutes $ep.BogMin $ep.BogMax
$assigned = @($arui | Where-Object { $null -ne $_.EpisodeId })
Write-Host ("      {0} aggregated app rows, {1} inside S0 episodes" -f $arui.Count, $assigned.Count)

Write-Host "[4/5] Comparing with the baseline"
$profile = Import-Baseline $BaselineProfile
$netProfile = Import-NetBaseline $NetworkBaselineProfile
Test-Rows $arui $net $profile $netProfile

Write-Host "[5/5] Writing outputs to $OutputDir"
# network rows joined to app rows by (stamp, process)
$netIdx = @{}
foreach ($n in $net) { $kk = '{0}|{1}' -f $n.Ts.Ticks, $n.Key; $netIdx[$kk] = $n }

$timeline = New-Object System.Collections.Generic.List[object]
foreach ($r in ($arui | Where-Object { $null -ne $_.EpisodeId } | Sort-Object Ts, Key)) {
    $n = $null; $nk = '{0}|{1}' -f $r.Ts.Ticks, $r.Key
    if ($netIdx.ContainsKey($nk)) { $n = $netIdx[$nk] }
    $flags = @($r.Flags); $score = [int]$r.Score
    if ($null -ne $n) { $flags += @($n.Flags); $score += [int]$n.Score }
    $timeline.Add([pscustomobject][ordered]@{
        ts_utc = Format-Utc $r.Ts; episode_id = $r.EpisodeId; process = $r.Base; path = $r.Path; user_id = $r.UserId
        cycles_total = [int64]$r.CyclesTotal; bytes_rw_total = [int64]$r.BytesRw
        net_sent = $(if ($n) { [int64]$n.Sent } else { '' }); net_recv = $(if ($n) { [int64]$n.Recv } else { '' })
        post_wake_lag = $r.PostWake; clock_ambiguous = $r.ClockAmb
        score = $score; severity = (Get-Severity $score); flags = ($flags -join ';')
    })
}
# network rows with no matching app row still deserve a look if flagged
$appIdx = @{}
foreach ($a in $arui) { $ak = '{0}|{1}' -f $a.Ts.Ticks, $a.Key; $appIdx[$ak] = $true }
foreach ($n in ($net | Where-Object { $null -ne $_.EpisodeId -and $_.Score -gt 0 })) {
    $nk2 = '{0}|{1}' -f $n.Ts.Ticks, $n.Key
    if (-not $appIdx.ContainsKey($nk2)) {
        $timeline.Add([pscustomobject][ordered]@{
            ts_utc = Format-Utc $n.Ts; episode_id = $n.EpisodeId; process = $n.Base; path = $n.Path; user_id = $n.UserId
            cycles_total = ''; bytes_rw_total = ''; net_sent = [int64]$n.Sent; net_recv = [int64]$n.Recv
            post_wake_lag = $n.PostWake; clock_ambiguous = $n.ClockAmb
            score = [int]$n.Score; severity = (Get-Severity ([int]$n.Score)); flags = (@($n.Flags) -join ';')
        })
    }
}
$timeline | Export-Csv -LiteralPath (Join-Path $OutputDir 's0_timeline.csv') -NoTypeInformation -Encoding UTF8
$flagged = @($timeline | Where-Object { $_.score -gt 0 } | Sort-Object @{Expression = 'score'; Descending = $true}, @{Expression = 'ts_utc'})
$flagged | Export-Csv -LiteralPath (Join-Path $OutputDir 'flagged_rows.csv') -NoTypeInformation -Encoding UTF8

$epRows = foreach ($e in $eps) {
    $s0 = 0.0; foreach ($s in $e.Segs) { $s0 += ($s.End - $s.Start).TotalSeconds }
    $nrows = @($arui | Where-Object { $_.EpisodeId -eq $e.Id }).Count
    [pscustomobject][ordered]@{
        episode_id = $e.Id; start_utc = (Format-Utc $e.Start); end_utc = (Format-Utc $e.End)
        effective_end_utc = (Format-Utc $e.EffEnd); duration_h = [math]::Round(($e.End - $e.Start).TotalHours, 2)
        n_segments = $e.Segs.Count; s0_time_s = [math]::Round($s0, 1); ended_by = $e.EndedBy; srum_rows = $nrows
    }
}
$epRows | Export-Csv -LiteralPath (Join-Path $OutputDir 's0_episodes.csv') -NoTypeInformation -Encoding UTF8

# optional evaluation against the ground-truth log of simulated runs (in-sample if the baseline came from the same capture)
$evalLines = @()
if ($GroundTruthLog) {
    $stamps = @($srum.Arui | ForEach-Object { $_.Ts } | Sort-Object -Unique)
    $labelled = @{}
    foreach ($g in (Import-Csv -LiteralPath $GroundTruthLog)) {
        $st = [datetime]::Parse($g.StartTimeUtc, $inv, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
        $en = [datetime]::Parse($g.EndTimeUtc, $inv, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
        $i0 = -1; $i1 = -1
        for ($i = 0; $i -lt $stamps.Count; $i++) {
            if ($i0 -lt 0 -and $stamps[$i] -ge $st) { $i0 = $i }
            if ($i1 -lt 0 -and $stamps[$i] -ge $en) { $i1 = $i }
        }
        if ($i0 -lt 0) { continue }
        if ($i1 -lt 0) { $i1 = $stamps.Count - 1 }
        for ($i = $i0; $i -le $i1; $i++) { $labelled[$stamps[$i].Ticks] = $true }
    }
    $batchMax = @{}
    foreach ($r in $timeline) {
        if ($r.clock_ambiguous) { continue }
        $tk = ([datetime]::ParseExact($r.ts_utc, 'yyyy-MM-dd HH:mm:ss', $inv)).Ticks
        if (-not $batchMax.ContainsKey($tk) -or $batchMax[$tk] -lt $r.score) { $batchMax[$tk] = [int]$r.score }
    }
    $nAtk = 0; $nOth = 0; $atk2 = 0; $atk3 = 0; $oth2 = 0; $oth3 = 0
    foreach ($k in $batchMax.Keys) {
        $v = $batchMax[$k]
        if ($labelled.ContainsKey($k)) {
            $nAtk++
            if ($v -ge 2) { $atk2++ }
            if ($v -ge 3) { $atk3++ }
        } else {
            $nOth++
            if ($v -ge 2) { $oth2++ }
            if ($v -ge 3) { $oth3++ }
        }
    }
    $psRows = 0; $psFlagged = 0
    foreach ($r in $timeline) {
        $tk = ([datetime]::ParseExact($r.ts_utc, 'yyyy-MM-dd HH:mm:ss', $inv)).Ticks
        if ($labelled.ContainsKey($tk) -and $r.process -eq 'powershell.exe') {
            $psRows++
            if ([int]$r.score -gt 0) { $psFlagged++ }
        }
    }
    $evalLines = @(
        '## Evaluation against the ground-truth log', '',
        'A batch is a set of SRUM rows sharing one flush stamp. Attack batches are those whose interval overlaps a simulated run.', '',
        '| batch score at least | attack batches flagged | other batches flagged |', '|---|---|---|',
        "| 2 (Medium or High) | $atk2 of $nAtk | $oth2 of $nOth |",
        "| 3 (High) | $atk3 of $nAtk | $oth3 of $nOth |", '',
        "Rows of powershell.exe inside attack batches: $psFlagged of $psRows flagged.", '',
        '> Read with care. Other batches include batches the baseline never saw (episodes left out of it, such as the first flush after the clock correction), so they are not a clean false-positive measure. Batches that were part of the baseline score too low by construction (in-sample). The validated figure is the leave-one-batch-out analysis done in Python: best recall about 18% at a 10% false positive rate.', ''
    )
}

# Suspicious Activity Report
$sb = New-Object System.Collections.Generic.List[string]
$sb.Add('# Suspicious Activity Report: Modern Standby (S0)'); $sb.Add('')
$sb.Add("Generated: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss', $inv)) UTC | Tool: Invoke-S0Detector $ToolVersion | Host: $env:COMPUTERNAME"); $sb.Add('')
$sb.Add('## Summary'); $sb.Add('')
$sb.Add('| item | value |'); $sb.Add('|---|---|')
$sb.Add("| S0 episodes | $($eps.Count) |")
$totalH = 0.0; foreach ($e in $eps) { $totalH += ($e.EffEnd - $e.Start).TotalHours }
$sb.Add(("| S0 time covered | {0:N1} h |" -f $totalH))
$sb.Add("| SRUM app rows inside S0 | $($assigned.Count) |")
$nHigh = @($flagged | Where-Object { $_.severity -eq 'High' }).Count
$nMed = @($flagged | Where-Object { $_.severity -eq 'Medium' }).Count
$nLow = @($flagged | Where-Object { $_.severity -eq 'Low' }).Count
$sb.Add("| flagged rows (High / Medium / Low) | $nHigh / $nMed / $nLow |")
$sb.Add("| baseline profiles | $(Split-Path -Leaf $BaselineProfile) ($($profile.Count) processes), $(Split-Path -Leaf $NetworkBaselineProfile) ($($netProfile.Count) network entries) |")
if ($ep.ClockFix) { $sb.Add("| clock correction found | rows between $(Format-Utc $ep.BogMin) and $(Format-Utc $ep.BogMax) UTC excluded |") }
$sb.Add('')
$sb.Add('## Top flagged rows'); $sb.Add('')
if ($flagged.Count -eq 0) { $sb.Add('No rows exceeded the baseline.') }
else {
    $sb.Add('| time (UTC) | episode | process | CPU cycles | net sent | net recv | score | flags |'); $sb.Add('|---|---|---|---|---|---|---|---|')
    foreach ($f in ($flagged | Select-Object -First 25)) {
        $sb.Add("| $($f.ts_utc) | $($f.episode_id) | $($f.process) | $($f.cycles_total) | $($f.net_sent) | $($f.net_recv) | $($f.score) ($($f.severity)) | $($f.flags) |")
    }
}
$sb.Add('')
foreach ($l in $evalLines) { $sb.Add($l) }
$sb.Add('## S0 episodes'); $sb.Add('')
$sb.Add('| episode | start (UTC) | end (UTC) | hours | ended by | SRUM rows |'); $sb.Add('|---|---|---|---|---|---|')
foreach ($e in $epRows) { $sb.Add("| $($e.episode_id) | $($e.start_utc) | $($e.end_utc) | $($e.duration_h) | $($e.ended_by) | $($e.srum_rows) |") }
$sb.Add('')
$sb.Add('## How to read this report'); $sb.Add('')
$sb.Add('- Score: NOVEL process = 2, CPU above baseline max = 2, CPU above baseline p99 = 1, disk above baseline max = 1, network above its network-baseline max = 2, network use of at least $MinNetBytes bytes by a process with no network baseline = 2. Rows are summed per process and flush stamp.')
$sb.Add('- SRUM writes one aggregate per process per flush, and flushes are hours apart. Activity lasting seconds or minutes may not exceed the baseline, so an empty report does not prove that nothing ran during S0.')
$sb.Add('- Rows listed here are leads for an investigator, not verdicts. Confirm with other artifacts (memory, EDR, PowerShell logs).')
$sb | Set-Content -LiteralPath (Join-Path $OutputDir 'suspicious_activity_report.md') -Encoding UTF8

Write-Host "Done. Report: $(Join-Path $OutputDir 'suspicious_activity_report.md')"
