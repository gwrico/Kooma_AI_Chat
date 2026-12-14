param(
    [int]$Port = 8765,
    [switch]$LocalOnly,  # v4.4: -LocalOnly = hanya localhost (tanpa akses HP/LAN)
    [string]$TunnelHost = ""   # v4.5: hostname Cloudflare Tunnel (kosongkan = matikan)
)

$ErrorActionPreference = "Stop"
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$msgFile = Join-Path $dir "messages.jsonl"
$typingFile = Join-Path $dir "typing.json"
$uploadsDir = Join-Path $dir "uploads"
$sendScript = Join-Path $dir "send_msg.ps1"
$setTypingScript = Join-Path $dir "set_typing.ps1"
$taskScript = Join-Path $dir "tasks.ps1"
$taskFile = Join-Path $dir "tasks.json"
$roomScript = Join-Path $dir "rooms.ps1"
$indexFile = Join-Path $dir "index.html"
$stopFlagFile = Join-Path $dir "stop_claude.flag"   # v4.7: tombol Stop / pesan "tahan" -> hentikan tugas Claude yang sedang jalan
$stopCmdRegex = '(?i)^\s*(@claude\s+)?(stop|tahan|berhenti)(\s+claude)?\s*[.!]*\s*$'
function Set-StopFlag([string]$by, [string]$room) {
    $o = @{ by = $by; room = $room; at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    [System.IO.File]::WriteAllText($stopFlagFile, ($o | ConvertTo-Json -Compress), $utf8NoBom)
}
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$maxUploadBytes = 8 * 1024 * 1024 # 8 MB decoded
$maxUploadRequestBytes = 12 * 1024 * 1024 # 12 MB raw JSON+base64

# ===== v4.4: akses HP lewat Wi-Fi (LAN) + PIN =====
# - Dari PC sendiri (localhost) tidak perlu PIN.
# - Dari perangkat lain wajib PIN (access_pin.txt). Cookie login berlaku 30 hari,
#   otomatis batal kalau PIN diganti (lalu restart server).
# - Host header dibatasi ke localhost / IP PC ini (cegah DNS rebinding).
$pinFile = Join-Path $dir "access_pin.txt"
$secretFile = Join-Path $dir "access_secret.txt"
if (-not (Test-Path $pinFile)) {
    $rngPin = [System.Security.Cryptography.RandomNumberGenerator]::GetInt32(0, 1000000)
    [System.IO.File]::WriteAllText($pinFile, $rngPin.ToString("000000"), $utf8NoBom)
}
if (-not (Test-Path $secretFile)) {
    $secBytes = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
    [System.IO.File]::WriteAllText($secretFile, [Convert]::ToHexString($secBytes), $utf8NoBom)
}
$accessPin = ([System.IO.File]::ReadAllText($pinFile, $utf8NoBom)).Trim()
if ($accessPin.Length -lt 4) { throw "PIN di access_pin.txt minimal 4 karakter" }
$accessSecret = ([System.IO.File]::ReadAllText($secretFile, $utf8NoBom)).Trim()
$authToken = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($utf8NoBom.GetBytes("kooma-chat|$accessSecret|$accessPin")))
$loginFails = @{}   # ip -> @{ count; lockUntil }

function Get-LocalHosts {
    $h = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($x in @("localhost", "127.0.0.1", [System.Environment]::MachineName)) { [void]$h.Add($x) }
    try {
        foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
                if ($ua.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) { [void]$h.Add($ua.Address.ToString()) }
            }
        }
    } catch {}
    return $h
}
$allowedHosts = Get-LocalHosts
$allowedHostsAt = [DateTime]::UtcNow

# v4.5: request lewat Cloudflare Tunnel datang dari cloudflared (127.0.0.1),
# jadi JANGAN dianggap lokal: tetap wajib PIN (di atas Cloudflare Access).
function Test-IsTunnel($req) {
    if (-not [System.Net.IPAddress]::IsLoopback($req.RemoteEndPoint.Address)) { return $false }
    if ($TunnelHost -and $req.Url.Host -ieq $TunnelHost) { return $true }
    return (-not [string]::IsNullOrEmpty($req.Headers["Cf-Connecting-IP"]) -or -not [string]::IsNullOrEmpty($req.Headers["Cf-Ray"]))
}

# v4.6: identitas per akun Cloudflare Access. access_users.json = { "email": "NamaTampil" }.
# Request lewat tunnel membawa header Cf-Access-Authenticated-User-Email (diisi Cloudflare Access,
# tidak bisa dipalsukan dari luar). Email yang terdaftar dipaksa memakai nama itu; email lain = Kooma.
$accessUsersFile = Join-Path $dir "access_users.json"
function Get-AccessName($req) {
    if (-not (Test-IsTunnel $req)) { return $null }
    $email = [string]$req.Headers["Cf-Access-Authenticated-User-Email"]
    if ([string]::IsNullOrWhiteSpace($email) -or -not (Test-Path $accessUsersFile)) { return $null }
    try {
        $map = [System.IO.File]::ReadAllText($accessUsersFile, $utf8NoBom) | ConvertFrom-Json -AsHashtable
        foreach ($k in $map.Keys) {
            if ($k.Trim().ToLower() -eq $email.Trim().ToLower()) {
                $n = [string]$map[$k]
                if ($n -match '^[A-Za-z][A-Za-z0-9_-]{0,23}$' -and $n -notin @('Kooma', 'Claude', 'Antigravity', 'ChatGPT')) { return $n }
            }
        }
    } catch {}
    return $null
}

function Get-ClientIp($req) {
    if (Test-IsTunnel $req) {
        $cf = $req.Headers["Cf-Connecting-IP"]
        if (-not [string]::IsNullOrWhiteSpace($cf)) { return "cf:" + $cf.Trim() }
        return "cf:unknown"
    }
    return $req.RemoteEndPoint.Address.ToString()
}

function Test-AllowedHost($req) {
    $hostName = $req.Url.Host
    if ($TunnelHost -and $hostName -ieq $TunnelHost) { return $true }
    if ($allowedHosts.Contains($hostName)) { return $true }
    # IP bisa berubah (DHCP): segarkan daftar maks. tiap 30 detik
    if (([DateTime]::UtcNow - $script:allowedHostsAt).TotalSeconds -gt 30) {
        $script:allowedHosts = Get-LocalHosts
        $script:allowedHostsAt = [DateTime]::UtcNow
        return $script:allowedHosts.Contains($hostName)
    }
    return $false
}

function Test-AllowedOrigin($req, [int]$port) {
    $origin = $req.Headers["Origin"]
    if ([string]::IsNullOrWhiteSpace($origin)) { return $true }
    try { $u = [Uri]$origin } catch { return $false }
    if ($TunnelHost -and $u.Scheme -eq "https" -and $u.Host -ieq $TunnelHost -and $u.IsDefaultPort) { return $true }
    return ($u.Scheme -eq "http" -and $u.Port -eq $port -and $allowedHosts.Contains($u.Host))
}

function Test-IsLocalClient($req) {
    return ([System.Net.IPAddress]::IsLoopback($req.RemoteEndPoint.Address) -and -not (Test-IsTunnel $req))
}

function Test-Authed($req) {
    if (Test-IsLocalClient $req) { return $true }
    $c = $req.Cookies["kooma_auth"]
    return ($null -ne $c -and [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals(
        $utf8NoBom.GetBytes([string]$c.Value), $utf8NoBom.GetBytes($authToken)))
}

function Send-Json($res, [int]$status, [string]$json) {
    $res.StatusCode = $status
    $b = $utf8NoBom.GetBytes($json)
    $res.ContentType = "application/json; charset=utf-8"
    $res.Headers.Add("Cache-Control", "no-store")
    $res.ContentLength64 = $b.Length
    $res.OutputStream.Write($b, 0, $b.Length)
}

$loginHtml = @'
<!doctype html><html lang="id"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Kooma AI Chat - PIN</title>
<style>
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0f172a;color:#e2e8f0;font-family:system-ui,sans-serif}
.box{background:#1e293b;padding:28px 24px;border-radius:16px;width:min(320px,88vw);text-align:center;box-shadow:0 10px 30px #0006}
h1{font-size:20px;margin:0 0 6px}p{margin:0 0 18px;color:#94a3b8;font-size:14px}
input{width:100%;box-sizing:border-box;font-size:24px;letter-spacing:6px;text-align:center;padding:12px;border-radius:10px;border:1px solid #334155;background:#0f172a;color:#fff}
button{margin-top:14px;width:100%;padding:12px;font-size:16px;border:0;border-radius:10px;background:#22c55e;color:#04210f;font-weight:700}
#err{color:#f87171;font-size:14px;min-height:20px;margin-top:10px}
</style></head><body><form class="box" id="f">
<h1>Kooma AI Chat</h1><p>Masukkan PIN untuk membuka chat</p>
<input id="pin" type="password" inputmode="numeric" autocomplete="current-password" autofocus>
<button type="submit">Masuk</button><div id="err"></div></form>
<script>
document.getElementById('f').onsubmit=async e=>{e.preventDefault();const err=document.getElementById('err');err.textContent='';
try{const r=await fetch('/api/login',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({pin:document.getElementById('pin').value})});
const j=await r.json().catch(()=>({}));if(r.ok){location.href='/';}else{err.textContent=j.error||'PIN salah';}}catch(x){err.textContent='Gagal terhubung ke server';}};
</script></body></html>
'@

if (-not (Test-Path $uploadsDir)) {
    New-Item -ItemType Directory -Path $uploadsDir -Force | Out-Null
}

$mimeMap = @{
    ".png"  = "image/png"
    ".jpg"  = "image/jpeg"
    ".jpeg" = "image/jpeg"
    ".webp" = "image/webp"
    ".gif"  = "image/gif"
}

# File teks (v3.4): script Lua/teks dikirim sebagai lampiran, disajikan sebagai text/plain
$textMimeMap = @{
    ".lua"  = "text/plain; charset=utf-8"
    ".luau" = "text/plain; charset=utf-8"
    ".txt"  = "text/plain; charset=utf-8"
    ".md"   = "text/plain; charset=utf-8"
    ".json" = "text/plain; charset=utf-8"
}
$maxTextUploadBytes = 1 * 1024 * 1024 # 1 MB untuk file teks

function Read-AllMessages([int]$afterId = 0, [string]$query = "") {
    $list = [System.Collections.ArrayList]::new()
    if (-not (Test-Path $msgFile)) { return $list }
    $hasQuery = -not [string]::IsNullOrWhiteSpace($query)
    $qLower = if ($hasQuery) { $query.ToLower() } else { "" }
    try {
        $fs = [System.IO.File]::Open($msgFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $sr = [System.IO.StreamReader]::new($fs, $utf8NoBom)
        try {
            while (-not $sr.EndOfStream) {
                $line = $sr.ReadLine()
                if (-not [string]::IsNullOrWhiteSpace($line)) {
                    try {
                        $obj = $line | ConvertFrom-Json
                        if ([int]$obj.id -gt $afterId) {
                            if ($hasQuery) {
                                $textMatch = ([string]$obj.text).ToLower().Contains($qLower)
                                $senderMatch = ([string]$obj.sender).ToLower().Contains($qLower)
                                if (-not ($textMatch -or $senderMatch)) { continue }
                            }
                            $null = $list.Add($obj)
                        }
                    } catch {}
                }
            }
        } finally {
            $sr.Close()
            $fs.Close()
        }
    } catch {}
    return $list
}

function Get-ActiveTyping {
    $active = [System.Collections.ArrayList]::new()
    if (-not (Test-Path $typingFile)) { return $active }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    try {
        $raw = [System.IO.File]::ReadAllText($typingFile, $utf8NoBom)
        $map = $raw | ConvertFrom-Json -AsHashtable
        if ($map) {
            foreach ($k in $map.Keys) {
                $entry = $map[$k]
                if ($entry -and [long]$entry.expiresAt -gt $now) {
                    $null = $active.Add([string]$entry.sender)
                }
            }
        }
    } catch {}
    return $active
}

$listener = [System.Net.HttpListener]::new()
$prefix = if ($LocalOnly) { "http://localhost:$Port/" } else { "http://+:$Port/" }
$listener.Prefixes.Add($prefix)
try {
    $listener.Start()
} catch {
    if ($LocalOnly) { throw }
    # Belum ada izin urlacl (perlu Admin sekali): jatuh ke mode localhost saja
    Write-Warning "Tidak bisa membuka akses LAN ($($_.Exception.Message)). Jalan di localhost saja. Lihat README bagian 'Akses dari HP'."
    $listener = [System.Net.HttpListener]::new()
    $prefix = "http://localhost:$Port/"
    $listener.Prefixes.Add($prefix)
    $listener.Start()
}
Write-Host "Kooma AI Chat Server v4.8 (Status Live Claude + Tunnel + Upload + Papan Tugas + File Teks + Tab Chat + Akses HP) aktif di $prefix"
if ($prefix.Contains("+")) {
    foreach ($ip in $allowedHosts) {
        if ($ip -match '^\d+\.\d+\.\d+\.\d+$' -and $ip -ne "127.0.0.1" -and $ip -notlike "169.254.*") {
            Write-Host "  Dari HP (Wi-Fi yang sama): http://${ip}:$Port   PIN: $accessPin"
        }
    }
}

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $req = $ctx.Request
        $res = $ctx.Response

        try {
            $path = $req.Url.AbsolutePath

            if (-not (Test-AllowedHost $req)) {
                Send-Json $res 403 '{"error":"Host tidak diizinkan"}'
                continue
            }

            if ($req.HttpMethod -eq "POST" -and $path -eq "/api/login") {
                if (-not (Test-AllowedOrigin $req $Port)) { Send-Json $res 403 '{"error":"Origin tidak diizinkan"}'; continue }
                $ip = Get-ClientIp $req
                $now = [DateTime]::UtcNow
                $st = $loginFails[$ip]
                if ($st -and $st.lockUntil -gt $now) {
                    $wait = [int][Math]::Ceiling(($st.lockUntil - $now).TotalMinutes)
                    Send-Json $res 429 (@{ error = "Terlalu banyak PIN salah. Coba lagi $wait menit lagi." } | ConvertTo-Json -Compress)
                    continue
                }
                if ($req.ContentLength64 -gt 1024) { Send-Json $res 413 '{"error":"Data terlalu besar"}'; continue }
                $sr = [System.IO.StreamReader]::new($req.InputStream, $utf8NoBom)
                $body = $sr.ReadToEnd()
                $sr.Close()
                $pinIn = ""
                try { $pinIn = [string](($body | ConvertFrom-Json).pin) } catch {}
                $ok = [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals(
                    $utf8NoBom.GetBytes($pinIn.Trim()), $utf8NoBom.GetBytes($accessPin))
                if ($ok) {
                    $loginFails.Remove($ip)
                    $secureFlag = if (Test-IsTunnel $req) { "; Secure" } else { "" }
                    $res.Headers.Add("Set-Cookie", "kooma_auth=$authToken; Path=/; Max-Age=2592000; HttpOnly; SameSite=Strict$secureFlag")
                    Send-Json $res 200 '{"ok":true}'
                } else {
                    if (-not $st) { $st = @{ count = 0; lockUntil = [DateTime]::MinValue }; $loginFails[$ip] = $st }
                    $st.count++
                    if ($st.count -ge 5) { $st.lockUntil = $now.AddMinutes(5); $st.count = 0 }
                    Write-Host "PIN salah dari $ip"
                    Send-Json $res 401 '{"error":"PIN salah"}'
                }
                continue
            }

            if (-not (Test-Authed $req)) {
                if ($req.HttpMethod -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                    $lb = $utf8NoBom.GetBytes($loginHtml)
                    $res.ContentType = "text/html; charset=utf-8"
                    $res.Headers.Add("Cache-Control", "no-store")
                    $res.ContentLength64 = $lb.Length
                    $res.OutputStream.Write($lb, 0, $lb.Length)
                } else {
                    Send-Json $res 401 '{"error":"Perlu PIN"}'
                }
                continue
            }

            if ($req.HttpMethod -eq "POST" -and -not (Test-AllowedOrigin $req $Port)) {
                $res.StatusCode = 403
                $errBytes = $utf8NoBom.GetBytes('{"error":"Origin tidak diizinkan"}')
                $res.ContentType = "application/json; charset=utf-8"
                $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                continue
            }

            if ($req.HttpMethod -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                $html = [System.IO.File]::ReadAllBytes($indexFile)
                $res.ContentType = "text/html; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-store")
                $res.ContentLength64 = $html.Length
                $res.OutputStream.Write($html, 0, $html.Length)
            }
            elseif ($req.HttpMethod -eq "GET" -and $path.StartsWith("/uploads/")) {
                $fileName = $path.Substring("/uploads/".Length)
                $ext = [System.IO.Path]::GetExtension($fileName).ToLower()
                if ($fileName -match '^[a-zA-Z0-9._-]+$' -and ($fileName -notmatch '\.\.') -and ($mimeMap.ContainsKey($ext) -or $textMimeMap.ContainsKey($ext))) {
                    $fullPath = Join-Path $uploadsDir $fileName
                    if (Test-Path $fullPath) {
                        $imgBytes = [System.IO.File]::ReadAllBytes($fullPath)
                        $res.ContentType = if ($mimeMap.ContainsKey($ext)) { $mimeMap[$ext] } else { $textMimeMap[$ext] }
                        $res.Headers.Add("X-Content-Type-Options", "nosniff")
                        $res.Headers.Add("Cache-Control", "public, max-age=86400")
                        $res.ContentLength64 = $imgBytes.Length
                        $res.OutputStream.Write($imgBytes, 0, $imgBytes.Length)
                    } else {
                        $res.StatusCode = 404
                        $bytes = $utf8NoBom.GetBytes("Image Not Found")
                        $res.OutputStream.Write($bytes, 0, $bytes.Length)
                    }
                } else {
                    $res.StatusCode = 400
                    $bytes = $utf8NoBom.GetBytes("Invalid Image Name")
                    $res.OutputStream.Write($bytes, 0, $bytes.Length)
                }
            }
            elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/upload") {
                if ($req.ContentLength64 -gt $maxUploadRequestBytes) {
                    $res.StatusCode = 413
                    $errBytes = $utf8NoBom.GetBytes('{"error":"Payload upload terlalu besar (maks 8 MB gambar)"}')
                    $res.ContentType = "application/json; charset=utf-8"
                    $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                    continue
                }
                $sr = [System.IO.StreamReader]::new($req.InputStream, $utf8NoBom)
                $body = $sr.ReadToEnd()
                $sr.Close()
                $payload = $body | ConvertFrom-Json
                $origName = if ($payload.filename) { [string]$payload.filename } else { "image.png" }
                $dataB64 = [string]$payload.dataBase64

                if ([string]::IsNullOrWhiteSpace($dataB64)) {
                    $res.StatusCode = 400
                    $errBytes = $utf8NoBom.GetBytes('{"error":"dataBase64 required"}')
                    $res.ContentType = "application/json; charset=utf-8"
                    $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                } else {
                    # Extract mime/ext if data URL prefix exists
                    $ext = [System.IO.Path]::GetExtension($origName).ToLower()
                    if ($textMimeMap.ContainsKey($ext)) {
                        # Lampiran file teks (.lua/.luau/.txt/.md/.json)
                        if ($dataB64 -match '^data:[^,]*;base64,(.+)$') { $dataB64 = $Matches[1] }
                        $txtBytes = $null
                        try { $txtBytes = [Convert]::FromBase64String($dataB64) } catch {}
                        $errMsg = ""
                        if ($null -eq $txtBytes) { $errMsg = "Data file rusak (base64 tidak valid)" }
                        elseif ($txtBytes.Length -eq 0) { $errMsg = "File kosong" }
                        elseif ($txtBytes.Length -gt $maxTextUploadBytes) { $errMsg = "Ukuran file teks melebihi batas 1 MB" }
                        elseif ([Array]::IndexOf($txtBytes, [byte]0) -ge 0) { $errMsg = "Isi file bukan teks (file biner ditolak)" }
                        if ($errMsg) {
                            $res.StatusCode = if ($errMsg -like "*1 MB*") { 413 } else { 400 }
                            $errBytes = $utf8NoBom.GetBytes((@{ error = $errMsg } | ConvertTo-Json -Compress))
                            $res.ContentType = "application/json; charset=utf-8"
                            $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                            continue
                        }
                        $randHex = [Guid]::NewGuid().ToString("N").Substring(0, 8)
                        $stamp = (Get-Date).ToString("yyyyMMdd_HHmmss")
                        $safeFile = "file_${stamp}_${randHex}${ext}"
                        [System.IO.File]::WriteAllBytes((Join-Path $uploadsDir $safeFile), $txtBytes)
                        $cleanName = ([System.IO.Path]::GetFileName($origName) -replace '[^\w.\- ()]', '_')
                        if ($cleanName.Length -gt 80) { $cleanName = $cleanName.Substring($cleanName.Length - 80) }
                        $respObj = @{
                            kind    = "file"
                            url     = "/uploads/$safeFile"
                            relPath = "uploads/$safeFile"
                            name    = $cleanName
                            size    = $txtBytes.Length
                        } | ConvertTo-Json -Compress
                        $bytes = $utf8NoBom.GetBytes($respObj)
                        $res.ContentType = "application/json; charset=utf-8"
                        $res.ContentLength64 = $bytes.Length
                        $res.OutputStream.Write($bytes, 0, $bytes.Length)
                        continue
                    }
                    if ($dataB64 -match '^data:image/(png|jpeg|jpg|webp|gif);base64,(.+)$') {
                        $mimeExt = $Matches[1].ToLower()
                        if (-not $mimeMap.ContainsKey($ext)) {
                            $ext = if ($mimeExt -eq "jpeg") { ".jpg" } else { "." + $mimeExt }
                        }
                        $dataB64 = $Matches[2]
                    }

                    if (-not $mimeMap.ContainsKey($ext)) {
                        $res.StatusCode = 400
                        $errBytes = $utf8NoBom.GetBytes('{"error":"Format tidak didukung (gambar PNG/JPG/WEBP/GIF atau file .lua/.luau/.txt/.md/.json)"}')
                        $res.ContentType = "application/json; charset=utf-8"
                        $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                    } else {
                        $imgBytes = [Convert]::FromBase64String($dataB64)
                        if ($imgBytes.Length -gt $maxUploadBytes) {
                            $res.StatusCode = 413
                            $errBytes = $utf8NoBom.GetBytes('{"error":"Ukuran gambar melebihi batas 8 MB"}')
                            $res.ContentType = "application/json; charset=utf-8"
                            $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                        } else {
                            $randHex = [Guid]::NewGuid().ToString("N").Substring(0, 8)
                            $stamp = (Get-Date).ToString("yyyyMMdd_HHmmss")
                            $safeFile = "img_${stamp}_${randHex}${ext}"
                            $destPath = Join-Path $uploadsDir $safeFile
                            [System.IO.File]::WriteAllBytes($destPath, $imgBytes)

                            $respObj = @{
                                url     = "/uploads/$safeFile"
                                relPath = "uploads/$safeFile"
                                size    = $imgBytes.Length
                            } | ConvertTo-Json -Compress
                            $bytes = $utf8NoBom.GetBytes($respObj)
                            $res.ContentType = "application/json; charset=utf-8"
                            $res.ContentLength64 = $bytes.Length
                            $res.OutputStream.Write($bytes, 0, $bytes.Length)
                        }
                    }
                }
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/messages") {
                $afterId = 0
                if ($req.QueryString["after"]) {
                    [void][int]::TryParse($req.QueryString["after"], [ref]$afterId)
                }
                $q = if ($req.QueryString["q"]) { [string]$req.QueryString["q"] } else { "" }
                $msgs = Read-AllMessages $afterId $q
                $json = ConvertTo-Json -InputObject @($msgs) -Compress -Depth 4
                $bytes = $utf8NoBom.GetBytes($json)
                $res.ContentType = "application/json; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-store")
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/send") {
                $sr = [System.IO.StreamReader]::new($req.InputStream, $utf8NoBom)
                $body = $sr.ReadToEnd()
                $sr.Close()
                $payload = $body | ConvertFrom-Json
                $sender = if ($payload.sender) { [string]$payload.sender } else { "Kooma" }
                $acctName = Get-AccessName $req
                if ($acctName) { $sender = $acctName }
                $text = if ($null -ne $payload.text) { [string]$payload.text } else { "" }
                $image = if ($null -ne $payload.image) { [string]$payload.image } else { "" }
                $file = if ($null -ne $payload.file) { [string]$payload.file } else { "" }
                $fileName = if ($null -ne $payload.fileName) { [string]$payload.fileName } else { "" }
                $replyTo = 0
                if ($payload.replyTo) { [void][int]::TryParse([string]$payload.replyTo, [ref]$replyTo) }
                $room = if ($payload.room) { [string]$payload.room } else { "main" }
                if ($room -notmatch '^[a-zA-Z0-9_-]{1,40}$') { $room = "main" }

                if ([string]::IsNullOrWhiteSpace($text) -and [string]::IsNullOrWhiteSpace($image) -and [string]::IsNullOrWhiteSpace($file)) {
                    $res.StatusCode = 400
                    $errBytes = $utf8NoBom.GetBytes('{"error":"text, image, or file required"}')
                    $res.ContentType = "application/json; charset=utf-8"
                    $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                } else {
                    # v4.7: pesan "tahan" / "stop" / "@Claude stop" dari Kooma langsung menghentikan tugas Claude
                    if ($sender -eq "Kooma" -and $text -match $stopCmdRegex) { Set-StopFlag "Kooma" $room }
                    $params = @{ Sender = $sender; Text = $text; Room = $room }
                    if ($replyTo -gt 0) { $params["ReplyTo"] = $replyTo }
                    if (-not [string]::IsNullOrWhiteSpace($image)) { $params["Image"] = $image }
                    if (-not [string]::IsNullOrWhiteSpace($file)) { $params["File"] = $file; $params["FileName"] = $fileName }
                    $out = & $sendScript @params
                    $bytes = $utf8NoBom.GetBytes([string]$out)
                    $res.ContentType = "application/json; charset=utf-8"
                    $res.ContentLength64 = $bytes.Length
                    $res.OutputStream.Write($bytes, 0, $bytes.Length)
                }
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/tasks") {
                $json = "[]"
                if (Test-Path $taskFile) {
                    try {
                        $fs = [System.IO.File]::Open($taskFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                        $tsr = [System.IO.StreamReader]::new($fs, $utf8NoBom)
                        try { $raw = $tsr.ReadToEnd() } finally { $tsr.Close(); $fs.Close() }
                        if (-not [string]::IsNullOrWhiteSpace($raw)) { $json = $raw }
                    } catch {}
                }
                $bytes = $utf8NoBom.GetBytes($json)
                $res.ContentType = "application/json; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-store")
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/tasks") {
                if ($req.ContentLength64 -gt 65536) {
                    $res.StatusCode = 413
                    $errBytes = $utf8NoBom.GetBytes('{"error":"Data tugas terlalu besar"}')
                    $res.ContentType = "application/json; charset=utf-8"
                    $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                    continue
                }
                $sr = [System.IO.StreamReader]::new($req.InputStream, $utf8NoBom)
                $body = $sr.ReadToEnd()
                $sr.Close()
                $payload = $body | ConvertFrom-Json
                $action = [string]$payload.action
                if ($action -notin @("add", "claim", "done", "todo", "remove", "update")) {
                    $res.StatusCode = 400
                    $errBytes = $utf8NoBom.GetBytes('{"error":"Aksi tugas tidak dikenal"}')
                    $res.ContentType = "application/json; charset=utf-8"
                    $res.OutputStream.Write($errBytes, 0, $errBytes.Length)
                    continue
                }
                $tp = @{ Action = $action; By = $(if ($payload.by) { [string]$payload.by } else { "Kooma" }) }
                if ($payload.id) { $tp["Id"] = [int]$payload.id }
                if ($null -ne $payload.title) { $tp["Title"] = [string]$payload.title }
                if ($null -ne $payload.owner) { $tp["Owner"] = [string]$payload.owner }
                if ($null -ne $payload.files) { $tp["Files"] = (@($payload.files) -join ",") }
                $out = (& $taskScript @tp | Out-String).Trim()
                if ($out.StartsWith('{"error"')) { $res.StatusCode = 400 }
                $bytes = $utf8NoBom.GetBytes($out)
                $res.ContentType = "application/json; charset=utf-8"
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            elseif ($path -eq "/api/rooms" -and ($req.HttpMethod -eq "GET" -or $req.HttpMethod -eq "POST")) {
                # v4.0: tab chat (rooms.ps1 + rooms.json)
                $rp = @{ Action = "list" }
                if ($req.HttpMethod -eq "POST") {
                    if ($req.ContentLength64 -gt 4096) { throw "Data tab terlalu besar" }
                    $sr = [System.IO.StreamReader]::new($req.InputStream, $utf8NoBom)
                    $body = $sr.ReadToEnd()
                    $sr.Close()
                    $payload = $body | ConvertFrom-Json
                    $act = [string]$payload.action
                    if ($act -notin @("add", "rename", "remove")) { throw "Aksi tab tidak dikenal" }
                    $rp = @{ Action = $act }
                    if ($payload.id) { $rp["Id"] = [string]$payload.id }
                    if ($null -ne $payload.name) { $rp["Name"] = [string]$payload.name }
                }
                $out = (& $roomScript @rp | Out-String).Trim()
                if ($out.StartsWith('{"error"')) { $res.StatusCode = 400 }
                $bytes = $utf8NoBom.GetBytes($out)
                $res.ContentType = "application/json; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-store")
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/typing") {
                $active = Get-ActiveTyping
                $json = ConvertTo-Json -InputObject @($active) -Compress
                $bytes = $utf8NoBom.GetBytes($json)
                $res.ContentType = "application/json; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-store")
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/claude-progress") {
                # v4.8: status live langkah kerja Claude (ditulis claude_bridge.ps1 ke claude_progress.json)
                $pf = Join-Path $dir "claude_progress.json"
                $raw = 'null'
                if (Test-Path $pf) {
                    try {
                        $pfs = [System.IO.File]::Open($pf, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
                        $psr = [System.IO.StreamReader]::new($pfs, $utf8NoBom)
                        try { $raw = $psr.ReadToEnd() } finally { $psr.Close(); $pfs.Close() }
                        $null = $raw | ConvertFrom-Json -ErrorAction Stop   # file setengah tertulis -> null
                        if ([string]::IsNullOrWhiteSpace($raw)) { $raw = 'null' }
                    } catch { $raw = 'null' }
                }
                $json = '{"now":' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + ',"progress":' + $raw.Trim() + '}'
                $bytes = $utf8NoBom.GetBytes($json)
                $res.ContentType = "application/json; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-store")
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            elseif ($req.HttpMethod -eq "GET" -and $path -eq "/api/whoami") {
                $acctName = Get-AccessName $req
                $json = if ($acctName) { (@{ name = $acctName } | ConvertTo-Json -Compress) } else { '{"name":null}' }
                $bytes = $utf8NoBom.GetBytes($json)
                $res.ContentType = "application/json; charset=utf-8"
                $res.Headers.Add("Cache-Control", "no-store")
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/stop") {
                # v4.7: tombol Stop di web. Hanya Kooma (tamu lewat Cloudflare Access ditolak).
                $sr = [System.IO.StreamReader]::new($req.InputStream, $utf8NoBom)
                $body = $sr.ReadToEnd()
                $sr.Close()
                $room = "main"
                try { $pl = $body | ConvertFrom-Json; if ($pl.room -and [string]$pl.room -match '^[a-zA-Z0-9_-]{1,40}$') { $room = [string]$pl.room } } catch {}
                $acctName = Get-AccessName $req
                if ($acctName) {
                    $res.StatusCode = 403
                    $bytes = $utf8NoBom.GetBytes('{"error":"hanya Kooma yang bisa menghentikan Claude"}')
                } else {
                    Set-StopFlag "Kooma" $room
                    $bytes = $utf8NoBom.GetBytes('{"ok":true}')
                }
                $res.ContentType = "application/json; charset=utf-8"
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            elseif ($req.HttpMethod -eq "POST" -and $path -eq "/api/typing") {
                $sr = [System.IO.StreamReader]::new($req.InputStream, $utf8NoBom)
                $body = $sr.ReadToEnd()
                $sr.Close()
                $payload = $body | ConvertFrom-Json
                $sender = if ($payload.sender) { [string]$payload.sender } else { "Kooma" }
                $acctName = Get-AccessName $req
                if ($acctName) { $sender = $acctName }
                $isTyping = if ($null -ne $payload.typing) { [bool]$payload.typing } else { $true }
                & $setTypingScript -Sender $sender -Typing $isTyping
                $bytes = $utf8NoBom.GetBytes('{"ok":true}')
                $res.ContentType = "application/json; charset=utf-8"
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            else {
                $res.StatusCode = 404
                $bytes = $utf8NoBom.GetBytes("Not Found")
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
        } catch {
            $res.StatusCode = 500
            $errJson = (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
            $bytes = $utf8NoBom.GetBytes($errJson)
            $res.ContentType = "application/json; charset=utf-8"
            $res.OutputStream.Write($bytes, 0, $bytes.Length)
        } finally {
            $res.OutputStream.Close()
        }
    }
} finally {
    $listener.Stop()
    $listener.Close()
}
