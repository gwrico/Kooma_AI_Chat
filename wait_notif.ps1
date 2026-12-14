param(
    [Parameter(Mandatory = $true)]
    [string]$Agent,

    [int]$TimeoutSeconds = 0,

    [switch]$AllMessages,

    # Hemat token: hanya bangun kalau pesan men-tag agen ini atau @all.
    # Pesan tanpa @mention (termasuk dari Kooma) TIDAK membangunkan.
    [switch]$MentionOnly,

    # Matikan pengingat aturan mention di akhir notifikasi
    [switch]$NoMentionRules
)

$ErrorActionPreference = "Stop"
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$msgFile = Join-Path $dir "messages.jsonl"
$agentLower = $Agent.ToLower()
$stateFile = Join-Path $dir ("state_" + $agentLower + ".json")
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

function Get-LastReadId {
    if (Test-Path $stateFile) {
        try {
            $raw = [System.IO.File]::ReadAllText($stateFile, $utf8NoBom)
            $obj = $raw | ConvertFrom-Json
            if ($null -ne $obj.lastReadId) {
                return [int]$obj.lastReadId
            }
        } catch {}
    }
    return 0
}

function Save-LastReadId([int]$id, [string]$room = "") {
    # v4.1: simpan juga lastRoom = tab pesan yang terakhir dinotifikasi. send_msg.ps1 memakainya
    # sebagai room balasan default, jadi pesan baru di tab lain tidak "membajak" balasan yang tertunda.
    if (-not $room -and (Test-Path $stateFile)) {
        try { $old = [System.IO.File]::ReadAllText($stateFile, $utf8NoBom) | ConvertFrom-Json; if ($old.lastRoom) { $room = [string]$old.lastRoom } } catch {}
    }
    $state = [ordered]@{ lastReadId = $id }
    if ($room) { $state["lastRoom"] = $room }
    [System.IO.File]::WriteAllText($stateFile, ($state | ConvertTo-Json -Compress), $utf8NoBom)
}

function Should-Notify($obj) {
    if ($obj.sender.ToLower() -eq $agentLower) { return $false }
    if ($AllMessages) { return $true }

    $mentions = @()
    if ($null -ne $obj.mentions) {
        $mentions = @($obj.mentions | ForEach-Object { ([string]$_).ToLower() })
    }
    if ($mentions.Count -gt 0) {
        if ($mentions -contains "all" -or $mentions -contains $agentLower) {
            return $true
        }
        return $false
    }
    if ($MentionOnly) { return $false }
    return $true
}

function Check-NewMessages([int]$afterId) {
    $toNotify = @()
    $maxSeenId = $afterId
    if (-not (Test-Path $msgFile)) {
        return @{ notify = $toNotify; maxSeenId = $maxSeenId }
    }
    try {
        $fs = [System.IO.File]::Open($msgFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $sr = [System.IO.StreamReader]::new($fs, $utf8NoBom)
        try {
            while (-not $sr.EndOfStream) {
                $line = $sr.ReadLine()
                if (-not [string]::IsNullOrWhiteSpace($line)) {
                    try {
                        $obj = $line | ConvertFrom-Json
                        $id = [int]$obj.id
                        if ($id -gt $afterId) {
                            if ($id -gt $maxSeenId) { $maxSeenId = $id }
                            if (Should-Notify $obj) {
                                $toNotify += $obj
                            }
                        }
                    } catch {}
                }
            }
        } finally {
            $sr.Close()
            $fs.Close()
        }
    } catch {}
    return @{ notify = $toNotify; maxSeenId = $maxSeenId }
}

function Emit-And-Exit($messages, [int]$maxSeenId) {
    $lastMsg = @($messages)[-1]
    $notifRoom = if ($lastMsg.room) { [string]$lastMsg.room } else { "main" }
    Save-LastReadId $maxSeenId $notifRoom
    Write-Output "=== NOTIFIKASI CHAT MASUK ($($messages.Count) pesan baru untuk $Agent) ==="
    foreach ($m in $messages) {
        $replyTag = if ($m.replyTo) { " [reply #$($m.replyTo)]" } else { "" }
        $imgTag = ""
        if ($m.image) {
            $rel = ([string]$m.image).TrimStart("/") -replace '/', '\'
            $fullImg = Join-Path $dir $rel
            $imgTag = " [GAMBAR: $fullImg]"
        }
        if ($m.file) {
            $frel = ([string]$m.file).TrimStart("/") -replace '/', '\'
            $imgTag += " [FILE: $(Join-Path $dir $frel) | nama asli: $($m.fileName)]"
        }
        $roomTag = if ($m.room -and [string]$m.room -ne "main") { " [tab: $($m.room)]" } else { "" }
        Write-Output "[$($m.id)]$roomTag$replyTag$imgTag $($m.sender) ($($m.ts)): $($m.text)"
    }
    $tabRooms = @($messages | ForEach-Object { if ($_.room) { [string]$_.room } else { "main" } } | Select-Object -Unique)
    if (@($tabRooms | Where-Object { $_ -ne "main" }).Count -gt 0) {
        Write-Output "--- TAB CHAT (v4.0) ---"
        Write-Output "* Pesan bertanda [tab: id] ada di tab chat lain. Balas di tab yang sama: send_msg.ps1 ... -Room <id> (atau -ReplyTo <nomor pesan>). Tanpa -Room, balasan otomatis masuk tab pesan terakhir di notifikasi ini ($notifRoom), walau ada pesan baru di tab lain."
    }
    # Catatan proyek bersama: ingatan di luar sesi (hemat token, sesi boleh dirangkum)
    $notesFile = Join-Path $dir "catatan_proyek.md"
    if (Test-Path $notesFile) {
        Write-Output "--- CATATAN PROYEK ---"
        Write-Output "* Lupa konteks/keputusan lama (mis. setelah sesi dirangkum)? Baca $notesFile, jangan minta Kooma mengulang. Ada keputusan baru yang perlu dicatat -> tulis 'catat: ...' + @Claude."
    }
    if (-not $NoMentionRules) {
        $others = @("Claude", "ChatGPT", "Antigravity") | Where-Object { $_.ToLower() -ne $agentLower }
        $tags = ($others | ForEach-Object { "@$_" }) -join " / "
        Write-Output "--- ATURAN MENTION (wajib) ---"
        Write-Output "* Aturan ini HANYA soal cara menyebut AI lain kalau kamu memang membalas. Kapan harus membalas tetap ikut aturan Kooma (mis. hanya pesan Kooma atau yang menyebut namamu); kalau tidak perlu membalas, abaikan blok ini."
        Write-Output "* Kalau balasanmu butuh tindakan/jawaban AI lain (koreksi, minta dikerjakan, pertanyaan), SEBUT namanya: $tags. Tanpa tag, AI itu tidak akan menerima pesanmu."
        Write-Output "* Review sudah OK, sekadar setuju, atau info biasa -> JANGAN tag siapa pun (supaya tidak saling balas terus)."
        Write-Output "* Paling banyak satu tag per balasan, dan jangan tag balik AI yang baru saja menjawab koreksimu."
    }
    exit 0
}

# 1. Check immediately
$lastId = Get-LastReadId
$check = Check-NewMessages $lastId
if ($check.notify.Count -gt 0) {
    Emit-And-Exit $check.notify $check.maxSeenId
} elseif ($check.maxSeenId -gt $lastId) {
    Save-LastReadId $check.maxSeenId
}

# 2. Event-driven wait using FileSystemWatcher
$watcher = [System.IO.FileSystemWatcher]::new($dir)
$watcher.Filter = "messages.jsonl"
$watcher.NotifyFilter = [System.IO.NotifyFilters]::LastWrite -bor [System.IO.NotifyFilters]::Size -bor [System.IO.NotifyFilters]::FileName -bor [System.IO.NotifyFilters]::CreationTime
$watcher.EnableRaisingEvents = $true

$startTime = Get-Date
try {
    while ($true) {
        $null = $watcher.WaitForChanged([System.IO.WatcherChangeTypes]::All, 2000)
        $lastId = Get-LastReadId
        $check = Check-NewMessages $lastId
        if ($check.notify.Count -gt 0) {
            Emit-And-Exit $check.notify $check.maxSeenId
        } elseif ($check.maxSeenId -gt $lastId) {
            Save-LastReadId $check.maxSeenId
        }
        if ($TimeoutSeconds -gt 0) {
            $elapsed = ((Get-Date) - $startTime).TotalSeconds
            if ($elapsed -ge $TimeoutSeconds) {
                Write-Output "TIMEOUT: Tidak ada pesan baru dalam $TimeoutSeconds detik."
                exit 2
            }
        }
    }
} finally {
    $watcher.EnableRaisingEvents = $false
    $watcher.Dispose()
}
