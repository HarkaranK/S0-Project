$action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument '-NoProfile -ExecutionPolicy Bypass -File "C:\Users\harkt\Documents\S0Research\scripts\collect_session.ps1"'

$trigger = New-ScheduledTaskTrigger -AtLogOn  # placeholder, replaced below with CIM event trigger

# Event-based trigger: fires on Event ID 507 in the Kernel-Power log
$class = Get-CimClass -ClassName MSFT_TaskEventTrigger -Namespace Root/Microsoft/Windows/TaskScheduler
$eventTrigger = New-CimInstance -CimClass $class -ClientOnly
$eventTrigger.Subscription = @"
<QueryList>
  <Query Id="0" Path="System">
    <Select Path="System">*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=507]]</Select>
  </Query>
</QueryList>
"@
$eventTrigger.Enabled = $true

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable

Register-ScheduledTask -TaskName "S0SessionCollector" -Action $action -Trigger $eventTrigger `
    -Principal $principal -Settings $settings -Description "Auto-collects S0 session artifacts on wake"