<#
.SYNOPSIS
    Run this manually, while awake, right before closing the lid for a
    FilelessSim session. It:
      1. Tags the next wake as a FilelessSim session (for collect_session.ps1).
      2. Registers a one-time, WakeToRun task that fires run_benign_harness.ps1
         a few minutes from now — using the SAME mechanism Windows' own
         maintenance tasks use to run during Modern Standby (this is why
         "Windows maintenance scheduler" shows up as a wake reason in your
         Sleep Study data already).
      3. Tells you when to close the lid.

.NOTES
    Run this AS ADMINISTRATOR, in the isolated test VM, with
    local_test_listener.ps1 already running in another window.
#>

param(
    [int]$DelayMinutes = 3,
    [int]$CpuBurnSeconds = 30,
    [string]$ListenerHost = "127.0.0.1",
    [int]$ListenerPort = 8765,
    [string]$ScriptsRoot = "C:\Users\harkt\Documents\S0Research\scripts",
    [string]$ResearchRoot = "C:\Users\harkt\Documents\S0Research"
)

$ErrorActionPreference = "Stop"

# 1. Tag the next wake as FilelessSim -------------------------------------
$flagFile = Join-Path $ResearchRoot "next_session_type.txt"
"FilelessSim" | Out-File $flagFile -Encoding ascii -NoNewline
Write-Host "Tagged next session as FilelessSim ($flagFile)"

# 2. Register a one-time WakeToRun task -------------------------------------
$taskName = "S0FilelessSimHarness"
$fireTime = (Get-Date).AddMinutes($DelayMinutes)

# Remove any previous registration of this task so each session gets a fresh trigger time
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue

$harnessScript = Join-Path $ScriptsRoot "run_benign_harness.ps1"
$argList = "-NoProfile -ExecutionPolicy Bypass -File `"$harnessScript`" " +
           "-CpuBurnSeconds $CpuBurnSeconds -ListenerHost $ListenerHost -ListenerPort $ListenerPort"

$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $argList
$trigger = New-ScheduledTaskTrigger -Once -At $fireTime
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -WakeToRun -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Limited

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal `
    -Description "Benign FilelessSim test harness - fires once during the upcoming S0 session" | Out-Null

Write-Host ""
Write-Host "Harness scheduled to fire at: $($fireTime.ToString('yyyy-MM-dd HH:mm:ss'))"
Write-Host "That's $DelayMinutes minute(s) from now."
Write-Host ""
Write-Host ">>> Close the lid NOW. <<<"
Write-Host "The task will wake the machine just enough to run the harness, then it goes back to S0."
Write-Host "Make sure local_test_listener.ps1 is still running in another window."
