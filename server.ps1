param(
    [int]$Port = 8787,
    [string]$RootDir = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = "Stop"
$refreshScript = Join-Path $PSScriptRoot "refresh-news.ps1"
$editionJsonPath = Join-Path $RootDir "data\edition.json"
$refreshIntervalHours = 12

$state = [hashtable]::Synchronized(@{
    RootDir         = $RootDir
    RefreshScript   = $refreshScript
    EditionJsonPath = $editionJsonPath
    IsRefreshing    = $false
    RefreshRequested = $false
    LastAttemptUtc  = [DateTime]::MinValue
    LastResult      = ""
    LastError       = ""
    LogPath         = (Join-Path $RootDir "data\refresh-log.txt")
    LastRefreshUtc  = if (Test-Path $editionJsonPath) { (Get-Item $editionJsonPath).LastWriteTimeUtc } else { [DateTime]::MinValue }
    MimeTypes       = @{
        ".html" = "text/html; charset=utf-8"
        ".css"  = "text/css; charset=utf-8"
        ".js"   = "application/javascript; charset=utf-8"
        ".json" = "application/json; charset=utf-8"
        ".svg"  = "image/svg+xml"
        ".png"  = "image/png"
        ".ico"  = "image/x-icon"
    }
    AllowedPaths    = @("/index.html", "/styles.css", "/app.js", "/data/edition.json", "/data/edition-data.js")
})

$pool = [runspacefactory]::CreateRunspacePool(1, 16)
$pool.Open()

$workerScript = {
    param([System.Net.Sockets.TcpClient]$Client, [hashtable]$State)

    function Send-HttpResponse {
        param(
            [System.Net.Sockets.NetworkStream]$Stream,
            [byte[]]$BodyBytes,
            [string]$ContentType,
            [int]$StatusCode = 200,
            [string]$StatusText = "OK"
        )
        $headerText = "HTTP/1.1 $StatusCode $StatusText`r`n" +
                      "Content-Type: $ContentType`r`n" +
                      "Content-Length: $($BodyBytes.Length)`r`n" +
                      "Cache-Control: no-store, no-cache, must-revalidate`r`n" +
                      "Connection: close`r`n`r`n"
        $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($headerText)
        $Stream.Write($headerBytes, 0, $headerBytes.Length)
        if ($BodyBytes.Length -gt 0) {
            $Stream.Write($BodyBytes, 0, $BodyBytes.Length)
        }
        $Stream.Flush()
    }

    function Read-FileSafe {
        param([string]$Path)
        for ($i = 0; $i -lt 10; $i++) {
            try { return [System.IO.File]::ReadAllBytes($Path) } catch { Start-Sleep -Milliseconds 200 }
        }
        return [System.IO.File]::ReadAllBytes($Path)
    }

    function Send-Json {
        param([System.Net.Sockets.NetworkStream]$Stream, [object]$Obj, [int]$StatusCode = 200, [string]$StatusText = "OK")
        $json = $Obj | ConvertTo-Json -Depth 4 -Compress
        Send-HttpResponse -Stream $Stream -BodyBytes ([System.Text.Encoding]::UTF8.GetBytes($json)) -ContentType "application/json; charset=utf-8" -StatusCode $StatusCode -StatusText $StatusText
    }

    $stream = $null
    try {
        $Client.ReceiveTimeout = 3000
        $Client.SendTimeout = 10000
        $stream = $Client.GetStream()
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)

        $requestLine = $reader.ReadLine()
        if ([string]::IsNullOrWhiteSpace($requestLine)) { return }

        while ($true) {
            $hdr = $reader.ReadLine()
            if ($null -eq $hdr -or $hdr -eq "") { break }
        }

        $parts = $requestLine.Split(" ")
        $rawTarget = if ($parts.Length -ge 2) { $parts[1] } else { "/" }
        $path = ($rawTarget -split "\?")[0]

        if ($path -eq "/api/edition") {
            if (-not (Test-Path $State.EditionJsonPath)) {
                & $State.RefreshScript -RootDir $State.RootDir | Out-Null
                $State.LastRefreshUtc = [DateTime]::UtcNow
            }
            $bytes = Read-FileSafe $State.EditionJsonPath
            Send-HttpResponse -Stream $stream -BodyBytes $bytes -ContentType "application/json; charset=utf-8"
        } elseif ($path -eq "/api/status") {
            Send-Json -Stream $stream -Obj ([PSCustomObject]@{
                isRefreshing     = [bool]$State.IsRefreshing
                refreshRequested = [bool]$State.RefreshRequested
                lastRefreshUtc   = $State.LastRefreshUtc.ToString("o")
                lastResult       = [string]$State.LastResult
                lastError        = [string]$State.LastError
            })
        } elseif ($path -eq "/api/refresh") {
            # Non-blocking: ask the main loop to start a background refresh and reply at once.
            # The page then polls /api/status until the new edition is ready.
            $status = "running"
            if (-not $State.IsRefreshing) {
                $State.RefreshRequested = $true
                $status = "started"
            }
            Send-Json -Stream $stream -Obj ([PSCustomObject]@{ status = $status }) -StatusCode 202 -StatusText "Accepted"
        } else {
            if ($path -eq "/" -or [string]::IsNullOrWhiteSpace($path)) {
                $path = "/index.html"
            }

            if (-not ($State.AllowedPaths -contains $path)) {
                $nfBytes = [System.Text.Encoding]::UTF8.GetBytes("Not Found")
                Send-HttpResponse -Stream $stream -BodyBytes $nfBytes -ContentType "text/plain; charset=utf-8" -StatusCode 404 -StatusText "Not Found"
                return
            }

            $relPath = $path.TrimStart("/").Replace("/", "\")
            $fullPath = [System.IO.Path]::GetFullPath((Join-Path $State.RootDir $relPath))
            $rootFull = [System.IO.Path]::GetFullPath($State.RootDir)

            if (-not $fullPath.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                $errBytes = [System.Text.Encoding]::UTF8.GetBytes("Forbidden")
                Send-HttpResponse -Stream $stream -BodyBytes $errBytes -ContentType "text/plain; charset=utf-8" -StatusCode 403 -StatusText "Forbidden"
            } elseif (Test-Path $fullPath -PathType Leaf) {
                $ext = [System.IO.Path]::GetExtension($fullPath).ToLowerInvariant()
                $ct = if ($State.MimeTypes.ContainsKey($ext)) { $State.MimeTypes[$ext] } else { "application/octet-stream" }
                $bytes = [System.IO.File]::ReadAllBytes($fullPath)
                Send-HttpResponse -Stream $stream -BodyBytes $bytes -ContentType $ct
            } else {
                $nfBytes = [System.Text.Encoding]::UTF8.GetBytes("Not Found")
                Send-HttpResponse -Stream $stream -BodyBytes $nfBytes -ContentType "text/plain; charset=utf-8" -StatusCode 404 -StatusText "Not Found"
            }
        }
    } catch {
        if ($stream) {
            try {
                $errMsg = [System.Text.Encoding]::UTF8.GetBytes(("Server error: " + $_.Exception.Message))
                Send-HttpResponse -Stream $stream -BodyBytes $errMsg -ContentType "text/plain; charset=utf-8" -StatusCode 500 -StatusText "Internal Server Error"
            } catch {}
        }
    } finally {
        if ($Client) { $Client.Close() }
    }
}

$bgRefreshScript = {
    param([hashtable]$State)
    # IsRefreshing was already set to $true by the main loop before this started.
    $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    try {
        $out = & $State.RefreshScript -RootDir $State.RootDir 2>&1
        $text = (@($out) | ForEach-Object { "$_" }) -join " "
        $State.LastRefreshUtc = [DateTime]::UtcNow
        $State.LastResult = $text
        $State.LastError = ""
        try { Add-Content -Path $State.LogPath -Value "[$stamp] OK  $text" -Encoding UTF8 } catch {}
    } catch {
        $State.LastError = $_.Exception.Message
        try { Add-Content -Path $State.LogPath -Value "[$stamp] ERROR  $($_.Exception.Message)" -Encoding UTF8 } catch {}
    } finally {
        $State.IsRefreshing = $false
    }
}

$ip = [System.Net.IPAddress]::Any
$listener = New-Object System.Net.Sockets.TcpListener($ip, $Port)
$listener.Start()

$lanIps = @([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
    Where-Object { $_.OperationalStatus -eq "Up" -and $_.NetworkInterfaceType -ne "Loopback" } |
    ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
    Where-Object { $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
    ForEach-Object { $_.Address.IPAddressToString } |
    Where-Object { $_ -notlike "127.*" -and $_ -notlike "169.254.*" } |
    Select-Object -Unique)

Write-Host "DWAITH TIMES multi-threaded server listening on:"
Write-Host "  Local: http://127.0.0.1:$Port/"
foreach ($lip in $lanIps) {
    Write-Host "  Wi-Fi: http://${lip}:$Port/"
}
Write-Host "Auto-refresh interval: $refreshIntervalHours hours. Press Ctrl+C to stop."

$activeJobs = New-Object System.Collections.ArrayList

function Dispatch-Worker {
    param([scriptblock]$Script, [object[]]$ArgList)
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($Script)
    foreach ($a in $ArgList) { [void]$ps.AddArgument($a) }
    $handle = $ps.BeginInvoke()
    [void]$activeJobs.Add([PSCustomObject]@{ Ps = $ps; Handle = $handle })
}

function Start-BackgroundRefresh {
    # Only the main loop calls this, so there is never more than one refresh at a time.
    if ($state.IsRefreshing) { return }
    $state.IsRefreshing = $true
    $state.RefreshRequested = $false
    $state.LastAttemptUtc = [DateTime]::UtcNow
    Write-Host ("[" + (Get-Date).ToString("HH:mm:ss") + "] Refreshing edition in the background...")
    Dispatch-Worker -Script $bgRefreshScript -ArgList @($state)
}

# Trigger non-blocking background refresh on startup if stale (>12h) or missing
if ((-not (Test-Path $editionJsonPath)) -or (([DateTime]::UtcNow - $state.LastRefreshUtc).TotalHours -ge $refreshIntervalHours)) {
    Start-BackgroundRefresh
}

$lastAutoCheck = [DateTime]::UtcNow

try {
    while ($true) {
        # Reap completed worker handles
        for ($i = $activeJobs.Count - 1; $i -ge 0; $i--) {
            if ($activeJobs[$i].Handle.IsCompleted) {
                try { $activeJobs[$i].Ps.EndInvoke($activeJobs[$i].Handle) } catch {}
                $activeJobs[$i].Ps.Dispose()
                $activeJobs.RemoveAt($i)
            }
        }

        # A page asked for a refresh (Refresh Now button or its 12-hour timer)
        if ($state.RefreshRequested -and -not $state.IsRefreshing) {
            Start-BackgroundRefresh
        }

        if (-not $listener.Pending()) {
            if (([DateTime]::UtcNow - $lastAutoCheck).TotalSeconds -ge 30) {
                $lastAutoCheck = [DateTime]::UtcNow
                $isStale = ([DateTime]::UtcNow - $state.LastRefreshUtc).TotalHours -ge $refreshIntervalHours
                $retryOk = ([DateTime]::UtcNow - $state.LastAttemptUtc).TotalMinutes -ge 15
                if ((-not $state.IsRefreshing) -and $isStale -and $retryOk) {
                    Start-BackgroundRefresh
                }
            }
            Start-Sleep -Milliseconds 30
            continue
        }

        $client = $listener.AcceptTcpClient()
        Dispatch-Worker -Script $workerScript -ArgList @($client, $state)
    }
} finally {
    $listener.Stop()
    $pool.Close()
    $pool.Dispose()
}
