# Dipakai oleh Matikan_Server_Chat.bat: mematikan server Kooma AI Chat (server.ps1).
param([int]$Port = 8765)

function Test-Server {
    try { $null = Invoke-WebRequest -UseBasicParsing "http://localhost:$Port/" -TimeoutSec 2; return $true } catch { return $false }
}

$all = @(Get-CimInstance Win32_Process)
$servers = @($all | Where-Object {
    $_.ProcessId -ne $PID -and $_.Name -match '^(pwsh|powershell)\.exe$' -and $_.CommandLine -and (
        $_.CommandLine -match ([regex]::Escape($PSScriptRoot) + '[\\/]+server\.ps1') -or
        ($_.CommandLine -match '(^|[\s"\\/])server\.ps1' -and $_.CommandLine -match "-Port\s+$Port\b"))
})

if ($servers.Count -eq 0) {
    if (Test-Server) {
        Write-Host ""
        Write-Host "  Server masih menyala, tapi prosesnya tidak bisa dikenali dari sini." -ForegroundColor Yellow
        Write-Host "  Biasanya karena server dijalankan dari jendela PowerShell Administrator."
        Write-Host "  Tutup jendela PowerShell yang menjalankan server.ps1 itu secara manual."
    } else {
        Write-Host ""
        Write-Host "  Server Kooma AI Chat memang sedang tidak menyala."
    }
    exit 0
}

foreach ($s in $servers) {
    # kalau dijalankan lewat Nyalakan_Server_Chat.bat, tutup juga jendela cmd-nya
    $parent = $all | Where-Object { $_.ProcessId -eq $s.ParentProcessId } | Select-Object -First 1
    $target = $s.ProcessId
    if ($parent -and $parent.Name -eq 'cmd.exe' -and $parent.CommandLine -match 'Nyalakan_Server_Chat') { $target = $parent.ProcessId }
    & taskkill.exe /PID $target /T /F *> $null
}

Start-Sleep -Milliseconds 800
if (Test-Server) {
    Write-Host ""
    Write-Host "  Server masih menjawab. Tutup jendela server secara manual, atau jalankan file ini sebagai Administrator." -ForegroundColor Yellow
} else {
    Write-Host ""
    Write-Host "  Server Kooma AI Chat sudah dimatikan." -ForegroundColor Green
}
