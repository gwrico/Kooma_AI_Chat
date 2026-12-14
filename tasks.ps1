# tasks.ps1 - Papan Klaim Tugas (dipakai server.ps1 dan AI lewat terminal)
# Contoh:
#   pwsh -File tasks.ps1 -Action list
#   pwsh -File tasks.ps1 -Action add   -Title "Kirim file .lua" -Owner Claude -Files "server.ps1,index.html" -By Claude
#   pwsh -File tasks.ps1 -Action claim -Id 2 -Owner Claude -By Claude      (status jadi 'doing')
#   pwsh -File tasks.ps1 -Action done  -Id 2 -By Claude
#   pwsh -File tasks.ps1 -Action todo  -Id 2 -By Kooma                      (kembalikan ke antrean)
#   pwsh -File tasks.ps1 -Action remove -Id 2 -By Kooma
# Output selalu JSON: daftar tugas terbaru, atau {"error": "..."} (exit 1).

param(
    [ValidateSet("list", "add", "claim", "done", "todo", "remove", "update")]
    [string]$Action = "list",
    [int]$Id = 0,
    [string]$Title = "",
    [string]$Owner = "",
    [string]$Files = "",
    [string]$By = ""
)

$ErrorActionPreference = "Stop"
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$taskFile = Join-Path $dir "tasks.json"
$lockFile = Join-Path $dir ".tasks.lock"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$validOwners = @("Kooma", "Antigravity", "Claude", "ChatGPT", "DeepSeek", "Gemini")

function Fail([string]$msg) {
    Write-Output (@{ error = $msg } | ConvertTo-Json -Compress)
    exit 1
}

function Normalize-Owner([string]$name) {
    if ([string]::IsNullOrWhiteSpace($name)) { return "" }
    foreach ($o in $validOwners) { if ($o -ieq $name.Trim()) { return $o } }
    Fail "Pemilik tidak dikenal: $name (pilih Kooma/Antigravity/Claude/ChatGPT/DeepSeek/Gemini)"
}

function Read-Tasks {
    if (-not (Test-Path $taskFile)) { return , [System.Collections.ArrayList]::new() }
    $raw = [System.IO.File]::ReadAllText($taskFile, $utf8NoBom)
    if ([string]::IsNullOrWhiteSpace($raw)) { return , [System.Collections.ArrayList]::new() }
    $list = [System.Collections.ArrayList]::new()
    foreach ($t in @($raw | ConvertFrom-Json)) { if ($t) { $null = $list.Add($t) } }
    return , $list
}

function Out-Tasks($list) {
    Write-Output (ConvertTo-Json -InputObject @($list) -Compress -Depth 4)
}

if ($Action -eq "list") {
    Out-Tasks (Read-Tasks)
    exit 0
}

# Semua perubahan memakai lock agar tidak tabrakan saat 2 AI menulis bersamaan
$lockStream = $null
for ($i = 0; $i -lt 50; $i++) {
    try {
        $lockStream = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        break
    } catch { Start-Sleep -Milliseconds 100 }
}
if (-not $lockStream) { Fail "Papan tugas sedang dipakai, coba lagi." }

try {
    $tasks = Read-Tasks
    $now = (Get-Date).ToString("yyyy-MM-ddTHH:mm:sszzz")
    $byName = if ($By) { $By.Trim() } else { "?" }
    $fileList = @($Files -split '[,;\n]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })

    if ($Action -eq "add") {
        $cleanTitle = $Title.Trim()
        if (-not $cleanTitle) { Fail "Judul tugas wajib diisi." }
        if ($cleanTitle.Length -gt 200) { $cleanTitle = $cleanTitle.Substring(0, 200) }
        $owner = Normalize-Owner $Owner
        $nextId = 1
        foreach ($t in $tasks) { if ([int]$t.id -ge $nextId) { $nextId = [int]$t.id + 1 } }
        $new = [ordered]@{
            id        = $nextId
            title     = $cleanTitle
            owner     = $owner
            files     = $fileList
            status    = if ($owner) { "doing" } else { "todo" }
            createdAt = $now
            updatedAt = $now
            updatedBy = $byName
        }
        $null = $tasks.Add([pscustomobject]$new)
    } else {
        $task = $tasks | Where-Object { [int]$_.id -eq $Id } | Select-Object -First 1
        if (-not $task) { Fail "Tugas #$Id tidak ditemukan." }

        switch ($Action) {
            "remove" { $tasks.Remove($task) }
            "claim" {
                $owner = Normalize-Owner $(if ($Owner) { $Owner } else { $By })
                if (-not $owner) { Fail "Isi -Owner untuk klaim tugas." }
                $task.owner = $owner
                $task.status = "doing"
            }
            "done" { $task.status = "done" }
            "todo" { $task.status = "todo" }
            "update" {
                if ($Title.Trim()) { $task.title = $Title.Trim() }
                if ($PSBoundParameters.ContainsKey("Owner")) { $task.owner = Normalize-Owner $Owner }
                if ($PSBoundParameters.ContainsKey("Files")) { $task.files = $fileList }
            }
        }
        if ($Action -ne "remove") {
            $task.updatedAt = $now
            $task.updatedBy = $byName
        }
    }

    $json = ConvertTo-Json -InputObject @($tasks) -Depth 4
    $tmp = "$taskFile.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
    Move-Item -Path $tmp -Destination $taskFile -Force
    Out-Tasks $tasks
} finally {
    $lockStream.Close()
}
