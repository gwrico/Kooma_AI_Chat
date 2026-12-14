param(
    [Parameter(Mandatory = $true)]
    [string]$Sender,

    [bool]$Typing = $true
)

$ErrorActionPreference = "Stop"
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$typingFile = Join-Path $dir "typing.json"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

$map = @{}
if (Test-Path $typingFile) {
    try {
        $raw = [System.IO.File]::ReadAllText($typingFile, $utf8NoBom)
        $parsed = $raw | ConvertFrom-Json -AsHashtable
        if ($parsed) { $map = $parsed }
    } catch {}
}

$key = $Sender.ToLower()
if ($Typing) {
    $map[$key] = @{
        sender    = $Sender
        expiresAt = [DateTimeOffset]::UtcNow.AddSeconds(15).ToUnixTimeSeconds()
    }
} else {
    $map.Remove($key)
}

[System.IO.File]::WriteAllText($typingFile, ($map | ConvertTo-Json -Compress -Depth 4), $utf8NoBom)
