<#
.SYNOPSIS
    Benign loopback TCP listener for the FilelessSim phase.
    Accepts one short message per connection from run_benign_harness.ps1,
    logs it, and keeps listening. Does nothing with the data except log it.

.NOTES
    Run this manually (or via a simple startup task) in the isolated VM
    BEFORE starting any sleep/wake cycles, and leave it running in its own
    window for the whole collection session. Stop with Ctrl+C.
#>

param(
    [string]$ListenAddress = "127.0.0.1",
    [int]$Port = 8765,
    [string]$LogPath = "C:\Users\harkt\Documents\S0Research\FilelessSim\listener_log.csv"
)

$logDir = Split-Path $LogPath -Parent
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
if (-not (Test-Path $LogPath)) {
    "ReceivedAtLocal,ReceivedAtUtc,RemoteEndpoint,Bytes,Message" | Out-File $LogPath -Encoding utf8
}

$ip = [System.Net.IPAddress]::Parse($ListenAddress)
$listener = New-Object System.Net.Sockets.TcpListener($ip, $Port)
$listener.Start()
Write-Host "Benign test listener running on $ListenAddress`:$Port"
Write-Host "Logging received connections to $LogPath"
Write-Host "Press Ctrl+C to stop."

try {
    while ($true) {
        $client = $listener.AcceptTcpClient()
        $remote = $client.Client.RemoteEndPoint.ToString()
        $stream = $client.GetStream()
        $buffer = New-Object byte[] 1024
        $read = $stream.Read($buffer, 0, $buffer.Length)
        $msg = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)

        $now = Get-Date
        $row = '"{0}","{1}","{2}",{3},"{4}"' -f `
            $now.ToString("o"), $now.ToUniversalTime().ToString("o"), $remote, $read, ($msg -replace '"','""')
        Add-Content -Path $LogPath -Value $row

        Write-Host "[$($now.ToString('HH:mm:ss'))] Received $read bytes from $remote`: $msg"

        $client.Close()
    }
} finally {
    $listener.Stop()
    Write-Host "Listener stopped."
}
