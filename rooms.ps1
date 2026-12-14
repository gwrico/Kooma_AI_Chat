# rooms.ps1 (v4.0) - daftar tab chat (room). Data: rooms.json
# Pesan tetap di messages.jsonl; tiap pesan punya field "room" (tanpa field = "main").
#   pwsh -File rooms.ps1 -Action list
#   pwsh -File rooms.ps1 -Action add -Name "Sky Beacon"
#   pwsh -File rooms.ps1 -Action rename -Id r1a2b3c -Name "Nama baru"
#   pwsh -File rooms.ps1 -Action remove -Id r1a2b3c   # tab disembunyikan, pesan TIDAK dihapus
param(
    [ValidateSet("list", "add", "rename", "remove")]
    [string]$Action = "list",
    [string]$Id = "",
    [string]$Name = ""
)

$ErrorActionPreference = "Stop"
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$roomFile = Join-Path $dir "rooms.json"
$lockFile = Join-Path $dir ".rooms.lock"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

function Out-Err([string]$msg) {
    Write-Output (@{ error = $msg } | ConvertTo-Json -Compress)
    exit 0
}

function Clean-Name([string]$n) {
    $n = ($n -replace '[\r\n\t]', ' ').Trim()
    if ($n.Length -gt 40) { $n = $n.Substring(0, 40).Trim() }
    return $n
}

function Read-Rooms {
    $list = [System.Collections.ArrayList]::new()
    if (Test-Path $roomFile) {
        try {
            $raw = [System.IO.File]::ReadAllText($roomFile, $utf8NoBom)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                foreach ($r in @($raw | ConvertFrom-Json)) {
                    if ($r -and $r.id) {
                        $null = $list.Add([ordered]@{
                            id        = [string]$r.id
                            name      = [string]$r.name
                            createdAt = $(if ($r.createdAt -is [datetime]) { $r.createdAt.ToString("yyyy-MM-ddTHH:mm:sszzz") } else { [string]$r.createdAt })
                            archived  = [bool]$r.archived
                        })
                    }
                }
            }
        } catch {}
    }
    if (-not ($list | Where-Object { $_.id -eq "main" })) {
        $list.Insert(0, [ordered]@{ id = "main"; name = "Ruang Utama"; createdAt = ""; archived = $false })
    }
    return , $list
}

function Save-Rooms($list) {
    $json = ConvertTo-Json -InputObject @($list) -Depth 4
    $tmp = "$roomFile.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $roomFile -Force
}

if ($Action -eq "list") {
    $rooms = Read-Rooms
    Write-Output (ConvertTo-Json -InputObject @($rooms) -Compress -Depth 4)
    exit 0
}

# Aksi tulis: pakai lock sederhana
$lock = $null
for ($i = 0; $i -lt 50; $i++) {
    try { $lock = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None); break }
    catch { Start-Sleep -Milliseconds 100 }
}
if (-not $lock) { Out-Err "Gagal mengunci rooms.json" }

try {
    $rooms = Read-Rooms
    switch ($Action) {
        "add" {
            $nm = Clean-Name $Name
            if (-not $nm) { $nm = "Chat " + (Get-Date -Format "dd/MM HH:mm") }
            $newId = "r" + [Guid]::NewGuid().ToString("N").Substring(0, 6)
            $room = [ordered]@{ id = $newId; name = $nm; createdAt = (Get-Date).ToString("yyyy-MM-ddTHH:mm:sszzz"); archived = $false }
            $null = $rooms.Add($room)
            Save-Rooms $rooms
            Write-Output ($room | ConvertTo-Json -Compress)
        }
        "rename" {
            $r = $rooms | Where-Object { $_.id -eq $Id } | Select-Object -First 1
            if (-not $r) { Out-Err "Tab tidak ditemukan" }
            $nm = Clean-Name $Name
            if (-not $nm) { Out-Err "Nama tab kosong" }
            $r.name = $nm
            Save-Rooms $rooms
            Write-Output ($r | ConvertTo-Json -Compress)
        }
        "remove" {
            if ($Id -eq "main") { Out-Err "Ruang Utama tidak bisa ditutup" }
            $r = $rooms | Where-Object { $_.id -eq $Id } | Select-Object -First 1
            if (-not $r) { Out-Err "Tab tidak ditemukan" }
            $r.archived = $true
            Save-Rooms $rooms
            Write-Output ($r | ConvertTo-Json -Compress)
        }
    }
} finally {
    $lock.Close(); $lock.Dispose()
}
