param(
    [Parameter(Mandatory = $true)]
    [string]$Sender,

    [string]$Text = "",

    [string]$TextFile = "",

    [int]$ReplyTo = 0,

    [string]$Image = "",

    [string]$File = "",

    [string]$FileName = "",

    # v4.0 tab chat: id room (mis. "main", "r1a2b3c"). Kosong = otomatis:
    # Kooma -> "main"; AI -> lastRoom di state_<agent>.json (ditangkap wait_notif saat notifikasi),
    # kalau tidak ada -> room pesan terbaru dari pengirim lain.
    [string]$Room = ""
)

$ErrorActionPreference = "Stop"
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$msgFile = Join-Path $dir "messages.jsonl"
$lockFile = Join-Path $dir ".messages.lock"
$typingFile = Join-Path $dir "typing.json"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

if ($TextFile -and (Test-Path $TextFile)) {
    $Text = [System.IO.File]::ReadAllText($TextFile, $utf8NoBom)
}

$trimmedText = if ($null -ne $Text) { $Text.Trim() } else { "" }
$trimmedImage = if ($null -ne $Image) { $Image.Trim() } else { "" }
$trimmedFile = if ($null -ne $File) { $File.Trim() } else { "" }

if ([string]::IsNullOrWhiteSpace($trimmedText) -and [string]::IsNullOrWhiteSpace($trimmedImage) -and [string]::IsNullOrWhiteSpace($trimmedFile)) {
    Write-Error "Text, Image, atau File tidak boleh semuanya kosong."
    exit 1
}

# Validate relative image path if provided
if ($trimmedImage -and ($trimmedImage -notmatch '^/?uploads/[a-zA-Z0-9._-]+\.(png|jpg|jpeg|webp|gif)$')) {
    Write-Error "Format path gambar tidak valid."
    exit 1
}
if ($trimmedImage -and -not $trimmedImage.StartsWith("/")) {
    $trimmedImage = "/" + $trimmedImage
}

# Validate lampiran file teks (v3.4)
if ($trimmedFile -and ($trimmedFile -notmatch '^/?uploads/[a-zA-Z0-9._-]+\.(lua|luau|txt|md|json)$')) {
    Write-Error "Format path file tidak valid."
    exit 1
}
if ($trimmedFile -and -not $trimmedFile.StartsWith("/")) {
    $trimmedFile = "/" + $trimmedFile
}
$cleanFileName = ""
if ($trimmedFile) {
    $cleanFileName = if ($FileName) { ([System.IO.Path]::GetFileName($FileName.Trim()) -replace '[^\w.\- ()]', '_') } else { "" }
    if ([string]::IsNullOrWhiteSpace($cleanFileName)) { $cleanFileName = [System.IO.Path]::GetFileName($trimmedFile) }
    if ($cleanFileName.Length -gt 80) { $cleanFileName = $cleanFileName.Substring($cleanFileName.Length - 80) }
}

# Validasi room (v4.0)
$Room = if ($null -ne $Room) { $Room.Trim() } else { "" }
if ($Room -and ($Room -notmatch '^[a-zA-Z0-9_-]{1,40}$')) {
    Write-Error "Format room tidak valid."
    exit 1
}

# Parse @mentions (case-insensitive)
$mentionSet = [System.Collections.Generic.HashSet[string]]::new()
# Tag di dalam kode tidak dihitung: buang blok ``` dulu, baru inline `...` (satu baris).
# Hanya salinan untuk parsing; teks yang disimpan tetap utuh. Backtick tanpa penutup tetap dihitung.
$mentionText = [regex]::Replace($trimmedText, '(?s)```.*?```', ' ')
$mentionText = [regex]::Replace($mentionText, '`[^`\r\n]*`', ' ')
$matches = [regex]::Matches($mentionText, '(?i)@(antigravity|claude|chatgpt|deepseek|gemini|kooma|all)\b')
foreach ($m in $matches) {
    $null = $mentionSet.Add($m.Groups[1].Value.ToLower())
}
$mentions = @($mentionSet)

# Acquire simple lock with retry
$lockStream = $null
for ($i = 0; $i -lt 50; $i++) {
    try {
        $lockStream = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        break
    } catch {
        Start-Sleep -Milliseconds 100
    }
}

if (-not $lockStream) {
    Write-Error "Gagal mendapatkan lock untuk menulis pesan."
    exit 1
}

try {
    $nextId = 1
    if (Test-Path $msgFile) {
        $lines = [System.IO.File]::ReadAllLines($msgFile, $utf8NoBom)
        for ($j = $lines.Length - 1; $j -ge 0; $j--) {
            $line = $lines[$j].Trim()
            if ($line) {
                try {
                    $obj = $line | ConvertFrom-Json
                    if ($obj.id) {
                        $nextId = [int]$obj.id + 1
                        break
                    }
                } catch {}
            }
        }
    }

    # Room otomatis (v4.0): kalau -ReplyTo ada, ikut room pesan itu; kalau tidak, AI ikut room
    # pesan terbaru dari pengirim lain. Kooma tanpa -Room -> main.
    # v4.1: AI tanpa -Room/-ReplyTo -> pakai lastRoom dari state_<agent>.json (room yang ditangkap
    # wait_notif.ps1 saat notifikasi diterima), bukan room pesan global terbaru.
    if (-not $Room -and $ReplyTo -le 0 -and $Sender -ne "Kooma") {
        $agentState = Join-Path $dir ("state_" + $Sender.ToLower() + ".json")
        if (Test-Path $agentState) {
            try {
                $st = [System.IO.File]::ReadAllText($agentState, $utf8NoBom) | ConvertFrom-Json
                if ($st.lastRoom -and ([string]$st.lastRoom -match '^[a-zA-Z0-9_-]{1,40}$')) { $Room = [string]$st.lastRoom }
            } catch {}
        }
    }
    if (-not $Room -and ($ReplyTo -gt 0 -or $Sender -ne "Kooma") -and (Test-Path $msgFile)) {
        $roomLines = [System.IO.File]::ReadAllLines($msgFile, $utf8NoBom)
        for ($j = $roomLines.Length - 1; $j -ge 0; $j--) {
            $rl = $roomLines[$j].Trim()
            if (-not $rl) { continue }
            try { $ro = $rl | ConvertFrom-Json } catch { continue }
            $hit = if ($ReplyTo -gt 0) { [int]$ro.id -eq $ReplyTo } else { ($Sender -ne "Kooma") -and ([string]$ro.sender -ne $Sender) }
            if ($hit) { if ($ro.room) { $Room = [string]$ro.room }; break }
        }
    }
    if (-not $Room) { $Room = "main" }

    $msg = [ordered]@{
        id       = $nextId
        ts       = (Get-Date).ToString("yyyy-MM-ddTHH:mm:sszzz")
        sender   = $Sender
        text     = $trimmedText
        mentions = $mentions
    }
    if ($Room -ne "main") {
        $msg["room"] = $Room
    }
    if ($ReplyTo -gt 0) {
        $msg["replyTo"] = $ReplyTo
    }
    if ($trimmedImage) {
        $msg["image"] = $trimmedImage
    }
    if ($trimmedFile) {
        $msg["file"] = $trimmedFile
        $msg["fileName"] = $cleanFileName
    }

    $jsonLine = ($msg | ConvertTo-Json -Compress -Depth 4) + "`n"
    [System.IO.File]::AppendAllText($msgFile, $jsonLine, $utf8NoBom)

    # Arsip otomatis (v3.6): kalau > $archiveMax pesan, pindahkan yang lama ke archive\,
    # sisakan $archiveKeep pesan terbaru. ID tetap berlanjut (nextId diambil dari baris terakhir).
    $archiveMax = 500
    $archiveKeep = 200
    try {
        $allLines = @([System.IO.File]::ReadAllLines($msgFile, $utf8NoBom) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($allLines.Count -gt $archiveMax) {
            $oldLines = $allLines[0..($allLines.Count - $archiveKeep - 1)]
            $keepLines = $allLines[($allLines.Count - $archiveKeep)..($allLines.Count - 1)]
            $firstId = try { [int](($oldLines[0] | ConvertFrom-Json).id) } catch { 0 }
            $lastId = try { [int](($oldLines[-1] | ConvertFrom-Json).id) } catch { 0 }
            $archiveDir = Join-Path $dir "archive"
            if (-not (Test-Path $archiveDir)) { New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null }
            $archiveFile = Join-Path $archiveDir ("messages_{0:D6}-{1:D6}_{2}.jsonl" -f $firstId, $lastId, (Get-Date -Format "yyyyMMdd_HHmmss"))
            # 1) tulis arsip dulu; 2) baru pangkas file utama (kalau langkah 1 gagal, tidak ada yang hilang)
            [System.IO.File]::WriteAllText($archiveFile, (($oldLines -join "`n") + "`n"), $utf8NoBom)
            $newBytes = $utf8NoBom.GetBytes((($keepLines -join "`n") + "`n"))
            $fsw = [System.IO.File]::Open($msgFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            try {
                $fsw.SetLength(0)
                $fsw.Write($newBytes, 0, $newBytes.Length)
                $fsw.Flush()
            } finally { $fsw.Close() }
        }
    } catch {
        Write-Warning "Arsip otomatis gagal (pesan tetap terkirim): $($_.Exception.Message)"
    }

    # Update sender's own read state so sender won't notify itself
    $stateFile = Join-Path $dir ("state_" + $Sender.ToLower() + ".json")
    $stateObj = @{ lastReadId = $nextId } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($stateFile, $stateObj, $utf8NoBom)

    # Clear sender's typing indicator if present
    if (Test-Path $typingFile) {
        try {
            $rawTyping = [System.IO.File]::ReadAllText($typingFile, $utf8NoBom)
            $tObj = $rawTyping | ConvertFrom-Json -AsHashtable
            if ($tObj -and $tObj.ContainsKey($Sender.ToLower())) {
                $tObj.Remove($Sender.ToLower())
                [System.IO.File]::WriteAllText($typingFile, ($tObj | ConvertTo-Json -Compress), $utf8NoBom)
            }
        } catch {}
    }

    Write-Output ($msg | ConvertTo-Json -Compress -Depth 4)
} finally {
    $lockStream.Close()
    $lockStream.Dispose()
}
