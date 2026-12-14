param(
    [string]$RootDir = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = "Stop"
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

# Works with the normal folder layout (config\...) and with all files in one folder
$configDir   = if (Test-Path (Join-Path $RootDir "config\profile.json")) { Join-Path $RootDir "config" } else { $RootDir }
$profilePath = Join-Path $configDir "profile.json"
$feedsPath   = Join-Path $configDir "feeds.json"
$dataDir     = Join-Path $RootDir "data"
$jsonOutPath = Join-Path $dataDir "edition.json"
$jsOutPath   = Join-Path $dataDir "edition-data.js"

if (-not (Test-Path $dataDir)) {
    New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
}

$profile = Get-Content -Path $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
$feedsConfig = Get-Content -Path $feedsPath -Raw -Encoding UTF8 | ConvertFrom-Json

# ---- Portfolio & Watchlist company lists ----
# Kept in GitHub secrets (DWAITH_PORTFOLIO, DWAITH_WATCHLIST), never in the code.
# Format: one company per line, aliases separated by "|", e.g.  Example Industries | EXIND
# For laptop use, the same text can instead be put in config\portfolio.txt and config\watchlist.txt.
function Parse-CompanyList {
    param([string]$Text)
    $out = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $entries = if ($Text -match "[|\r\n;]") { $Text -split "[\r\n;]+" } else { $Text -split "," }
    foreach ($e in $entries) {
        $parts = @($e -split "\|" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($parts.Count -eq 0) { continue }
        [void]$out.Add([PSCustomObject]@{ Name = $parts[0]; Aliases = $parts })
    }
    return @($out.ToArray())
}

function Get-ListText {
    param([string[]]$EnvValues, [string]$FilePath)
    foreach ($v in $EnvValues) { if (-not [string]::IsNullOrWhiteSpace($v)) { return $v } }
    if (Test-Path $FilePath) { return (Get-Content -Path $FilePath -Raw -Encoding UTF8) }
    return ""
}

$portfolioCompanies = @(Parse-CompanyList (Get-ListText @($env:DWAITH_PORTFOLIO, $env:DWAITH_HOLDINGS) (Join-Path $RootDir "config\portfolio.txt")))
$watchlistAll = @(Parse-CompanyList (Get-ListText @($env:DWAITH_WATCHLIST) (Join-Path $RootDir "config\watchlist.txt")))

# A company on both lists is shown only under Portfolio
$portAliasSet = @{}
foreach ($c in $portfolioCompanies) { foreach ($a in $c.Aliases) { $portAliasSet[$a.ToLowerInvariant()] = $true } }
$watchlistCompanies = @($watchlistAll | Where-Object {
    $dup = $false
    foreach ($a in $_.Aliases) { if ($portAliasSet.ContainsKey($a.ToLowerInvariant())) { $dup = $true; break } }
    -not $dup
})

# Portfolio names also quietly boost related stories in the general sections
if ($portfolioCompanies.Count -gt 0) {
    $profile.silentHoldingsKeywords = @($portfolioCompanies | ForEach-Object { $_.Aliases } | Select-Object -Unique)
}

function Get-IstZone {
    # Windows calls it "India Standard Time", Linux (GitHub) calls it "Asia/Kolkata"
    foreach ($id in @("India Standard Time", "Asia/Kolkata", "Asia/Calcutta")) {
        try { return [System.TimeZoneInfo]::FindSystemTimeZoneById($id) } catch {}
    }
    return [System.TimeZoneInfo]::CreateCustomTimeZone("IST", [TimeSpan]::FromHours(5.5), "India Standard Time", "IST")
}

function Clean-Text {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return "" }
    $decoded = [System.Net.WebUtility]::HtmlDecode($Text)
    $noTags  = [System.Text.RegularExpressions.Regex]::Replace($decoded, "<[^>]+>", " ")
    $noCtrl  = [System.Text.RegularExpressions.Regex]::Replace($noTags, "\s+", " ").Trim()
    return $noCtrl
}

function Normalize-SourceName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return "Trusted Press" }
    $n = $Name.Trim()
    switch -Regex ($n) {
        "^(?i)livemint(\.com)?$" { return "Mint" }
        "^(?i)(www\.)?economictimes\.indiatimes\.com$" { return "The Economic Times" }
        "^(?i)bfsi\.economictimes\.indiatimes\.com$" { return "ET BFSI" }
        "^(?i)electronics\.economictimes\.indiatimes\.com$" { return "ET Electronics" }
        "^(?i)energy\.economictimes\.indiatimes\.com$" { return "ET EnergyWorld" }
        "^(?i)auto\.economictimes\.indiatimes\.com$" { return "ET Auto" }
        "^(?i)pharma\.economictimes\.indiatimes\.com$" { return "ET Pharma" }
        "^(?i)legal\.economictimes\.indiatimes\.com$" { return "ET LegalWorld" }
        "^(?i)ETLegalWorld$" { return "ET LegalWorld" }
        "^(?i)ETCFO\.com$" { return "ET CFO" }
        "^(?i)(www\.)?business-standard\.com$" { return "Business Standard" }
        "^(?i)(www\.)?moneycontrol\.com$" { return "Moneycontrol" }
        "^(?i)(www\.)?reuters\.com$" { return "Reuters" }
        "^(?i)(www\.)?financialexpress\.com$" { return "The Financial Express" }
        "^(?i)(www\.)?thehindubusinessline\.com$" { return "The Hindu BusinessLine" }
        default { return $n }
    }
}

function Trim-Summary {
    param([string]$Text, [string]$Headline, [string]$SourceLabel, [string]$SectionKicker)
    $clean = Clean-Text $Text
    if (-not [string]::IsNullOrWhiteSpace($Headline)) {
        $escapedHead = [regex]::Escape($Headline.Trim())
        $clean = [regex]::Replace($clean, "^$escapedHead[\s\-:\|]*", "", "IgnoreCase").Trim()
    }
    # Remove trailing "Read more..." or source boilerplate
    $clean = [regex]::Replace($clean, "\s*(Read more|Continue reading|Click here).*$", "", "IgnoreCase").Trim()

    $isDomainOrSource = ($clean -match "^[a-zA-Z0-9\.-]+\.[a-zA-Z]{2,}$") -or ($clean -ieq $SourceLabel) -or (-not ($clean -match "\s"))
    if ([string]::IsNullOrWhiteSpace($clean) -or $clean.Length -lt 30 -or $isDomainOrSource) {
        return "Full report published by $SourceLabel covering $SectionKicker developments and market implications."
    }

    if ($clean.Length -gt 240) {
        $slice = $clean.Substring(0, 237)
        $lastSpace = $slice.LastIndexOf(" ")
        if ($lastSpace -gt 140) {
            $slice = $slice.Substring(0, $lastSpace)
        }
        $clean = $slice.TrimEnd(".", ",", ";", " ") + "..."
    }
    return $clean
}

function Normalize-TitleKey {
    param([string]$Title)
    $t = $Title.ToLowerInvariant()
    $t = [regex]::Replace($t, "[^a-z0-9\s]", "")
    $t = [regex]::Replace($t, "\s+", " ").Trim()
    if ($t.Length -gt 75) { $t = $t.Substring(0, 75) }
    return $t
}

function Match-Keyword {
    param([string]$Haystack, [string]$Keyword)
    if ([string]::IsNullOrWhiteSpace($Keyword)) { return $false }
    $esc = [regex]::Escape($Keyword.Trim())
    if ($Keyword.Length -le 4 -and ($Keyword -cmatch "^[A-Z0-9&]+$")) {
        return [regex]::IsMatch($Haystack, "(?<![A-Za-z0-9])$esc(?![A-Za-z0-9])")
    }
    return [regex]::IsMatch($Haystack, "(?<![A-Za-z0-9])$esc(?![A-Za-z0-9])", "IgnoreCase")
}

function Parse-PubDate {
    param([string]$DateStr)
    if ([string]::IsNullOrWhiteSpace($DateStr)) {
        return [DateTimeOffset]::Now
    }
    $clean = $DateStr.Trim()
    $clean = $clean -replace "\s+IST$", " +05:30"
    $clean = $clean -replace "\s+GMT$", " +00:00"
    $clean = $clean -replace "\s+UTC$", " +00:00"
    $dto = [DateTimeOffset]::Now
    if ([DateTimeOffset]::TryParse($clean, [ref]$dto)) {
        return $dto
    }
    return [DateTimeOffset]::Now
}

function Format-IstDisplay {
    param([DateTimeOffset]$Dto)
    $istZone = (Get-IstZone)
    $istTime = [System.TimeZoneInfo]::ConvertTime($Dto, $istZone)
    return $istTime.ToString("dd MMM yyyy, hh:mm tt 'IST'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Format-RelativeAge {
    param([DateTimeOffset]$Dto, [DateTimeOffset]$Now)
    $span = $Now - $Dto
    if ($span.TotalMinutes -lt 2) { return "Just now" }
    if ($span.TotalMinutes -lt 60) { return "$([int][Math]::Floor($span.TotalMinutes))m ago" }
    if ($span.TotalHours -lt 24) { return "$([int][Math]::Floor($span.TotalHours))h ago" }
    $days = [int][Math]::Floor($span.TotalDays)
    if ($days -eq 1) { return "1d ago" }
    return "${days}d ago"
}

$nowDto = [DateTimeOffset]::Now
$istZone = (Get-IstZone)
$nowIst = [System.TimeZoneInfo]::ConvertTime($nowDto, $istZone)
$nextRefreshIst = $nowIst.AddHours([double]$profile.refreshIntervalHours)

$rawArticles = New-Object System.Collections.ArrayList
$feedStats = New-Object System.Collections.ArrayList

foreach ($feed in $feedsConfig.feeds) {
    $itemsAdded = 0
    try {
        $req = [System.Net.HttpWebRequest]::Create($feed.rssUrl)
        $req.Method = "GET"
        $req.Timeout = 5000
        $req.ReadWriteTimeout = 5000
        $req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) DwaithTimesAggregator/1.0"
        $req.Accept = "application/rss+xml, application/xml, text/xml, */*"

        $resp = $req.GetResponse()
        $stream = $resp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $xmlText = $reader.ReadToEnd()
        $reader.Close()
        $resp.Close()

        [xml]$xml = $xmlText

        $nodes = @()
        if ($xml.rss -and $xml.rss.channel -and $xml.rss.channel.item) {
            $nodes = @($xml.rss.channel.item)
        } elseif ($xml.feed -and $xml.feed.entry) {
            $nodes = @($xml.feed.entry)
        }

        $maxPerFeed = 25
        $count = 0
        foreach ($node in $nodes) {
            if ($count -ge $maxPerFeed) { break }
            $count++

            $title = ""
            if ($node.title -is [System.Xml.XmlElement]) {
                $title = $node.title.InnerText
            } else {
                $title = [string]$node.title
            }
            $title = Clean-Text $title
            if ([string]::IsNullOrWhiteSpace($title) -or $title.Length -lt 15) { continue }

            $link = ""
            if ($node.link -is [System.Xml.XmlElement]) {
                if ($node.link.href) { $link = [string]$node.link.href }
                else { $link = $node.link.InnerText }
            } elseif ($node.link -is [System.Array]) {
                $link = [string]$node.link[0].href
                if (-not $link) { $link = [string]$node.link[0] }
            } else {
                $link = [string]$node.link
            }
            $link = $link.Trim()
            if ([string]::IsNullOrWhiteSpace($link) -or -not ($link -match "^https?://")) { continue }

            $desc = ""
            if ($node.description) {
                if ($node.description -is [System.Xml.XmlElement]) { $desc = $node.description.InnerText }
                else { $desc = [string]$node.description }
            } elseif ($node.summary) {
                if ($node.summary -is [System.Xml.XmlElement]) { $desc = $node.summary.InnerText }
                else { $desc = [string]$node.summary }
            }

            $pubRaw = ""
            if ($node.pubDate) { $pubRaw = [string]$node.pubDate }
            elseif ($node.published) { $pubRaw = [string]$node.published }
            elseif ($node.updated) { $pubRaw = [string]$node.updated }
            $pubDto = Parse-PubDate $pubRaw

            # Extract Google News actual publisher name if present
            $sourceName = $feed.sourceLabel
            $sourceHome = $feed.homeUrl
            if ($node.source) {
                $srcText = ""
                if ($node.source -is [System.Xml.XmlElement]) {
                    $srcText = Clean-Text $node.source.InnerText
                    if ($node.source.url) { $sourceHome = [string]$node.source.url }
                } else {
                    $srcText = Clean-Text ([string]$node.source)
                }
                if (-not [string]::IsNullOrWhiteSpace($srcText)) {
                    $escapedSrc = [regex]::Escape($srcText)
                    $title = [regex]::Replace($title, "\s+-\s+$escapedSrc$", "", "IgnoreCase").Trim()
                    $sourceName = Normalize-SourceName $srcText
                }
            }
            $sourceName = Normalize-SourceName $sourceName

            [void]$rawArticles.Add([PSCustomObject]@{
                Title       = $title
                Description = $desc
                Url         = $link
                Source      = $sourceName
                SourceHome  = $sourceHome
                PubDto      = $pubDto
                DefaultSec  = $feed.defaultSection
                TrustTier   = [int]$feed.trustTier
            })
            $itemsAdded++
        }

        [void]$feedStats.Add([PSCustomObject]@{ Name = $feed.name; Status = "ok"; Count = $itemsAdded })
    } catch {
        [void]$feedStats.Add([PSCustomObject]@{ Name = $feed.name; Status = "error"; Count = 0; Error = $_.Exception.Message })
    }
}

# ================= Portfolio Desk & Watchlist Wire =================
$deskWindowDays = 7
$deskCredibleSources = @(
    "economic times", "economictimes", "et now", "etmarkets", "et energyworld", "et healthworld", "et auto", "et retail", "et infra",
    "mint", "livemint", "business standard", "moneycontrol", "cnbc", "financial express", "hindu businessline", "businessline",
    "the hindu", "reuters", "bloomberg", "ndtv profit", "ndtv", "business today", "zee business", "times of india", "hindustan times",
    "indian express", "fortune india", "forbes india", "outlook business", "inc42", "entrackr", "the ken", "the morning context",
    "medianama", "upstox", "angel one", "bq prime", "vccircle", "news18", "india today", "deccan herald", "the print", "theprint",
    "pharmabiz", "express pharma", "autocar", "rushlane", "et telecom", "telecomtalk", "capital market", "business line"
)

function Test-CredibleSource {
    param([string]$Source)
    if ([string]::IsNullOrWhiteSpace($Source)) { return $false }
    $s = $Source.ToLowerInvariant()
    foreach ($c in $deskCredibleSources) { if ($s.Contains($c)) { return $true } }
    return $false
}

function Build-AliasMatcher {
    param($Companies)
    # One big regex per case mode, longest aliases first; map alias -> company
    $map = @{}
    $ci = New-Object System.Collections.ArrayList
    $cs = New-Object System.Collections.ArrayList
    foreach ($c in $Companies) {
        foreach ($a in $c.Aliases) {
            if ($a.Length -lt 3) { continue }
            $isShortCaps = ($a.Length -le 5 -and $a -cmatch "^[A-Z0-9&\.\-]+$")
            $key = if ($isShortCaps) { "cs:" + $a } else { "ci:" + $a.ToLowerInvariant() }
            if ($map.ContainsKey($key)) { continue }
            $map[$key] = $c
            if ($isShortCaps) { [void]$cs.Add($a) } else { [void]$ci.Add($a) }
        }
    }
    $mk = {
        param($list, $opts)
        if ($list.Count -eq 0) { return $null }
        $alts = @($list | Sort-Object -Property Length -Descending | ForEach-Object { [regex]::Escape($_) })
        return New-Object System.Text.RegularExpressions.Regex(("(?<![A-Za-z0-9])(" + ($alts -join "|") + ")(?![A-Za-z0-9])"), $opts)
    }
    return [PSCustomObject]@{
        Map = $map
        CI  = (& $mk $ci ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::Compiled))
        CS  = (& $mk $cs ([System.Text.RegularExpressions.RegexOptions]::Compiled))
    }
}

function Find-Company {
    param($Matcher, [string]$Text)
    $best = $null; $bestLen = 0
    if ($Matcher.CI) {
        foreach ($m in $Matcher.CI.Matches($Text)) {
            $c = $Matcher.Map["ci:" + $m.Value.ToLowerInvariant()]
            if ($c -and $m.Value.Length -gt $bestLen) { $best = $c; $bestLen = $m.Value.Length }
        }
    }
    if ($Matcher.CS) {
        foreach ($m in $Matcher.CS.Matches($Text)) {
            $c = $Matcher.Map["cs:" + $m.Value]
            if ($c -and $m.Value.Length -gt $bestLen) { $best = $c; $bestLen = $m.Value.Length }
        }
    }
    return $best
}

function Fetch-RssItems {
    param([string]$Url)
    $items = New-Object System.Collections.ArrayList
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = "GET"; $req.Timeout = 8000; $req.ReadWriteTimeout = 8000
    $req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) DwaithTimesAggregator/1.0"
    $req.Accept = "application/rss+xml, application/xml, text/xml, */*"
    $resp = $req.GetResponse()
    $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
    $xmlText = $sr.ReadToEnd(); $sr.Close(); $resp.Close()
    [xml]$xml = $xmlText
    if (-not ($xml.rss -and $xml.rss.channel -and $xml.rss.channel.item)) { return @() }
    foreach ($node in @($xml.rss.channel.item)) {
        $title = if ($node.title -is [System.Xml.XmlElement]) { $node.title.InnerText } else { [string]$node.title }
        $title = Clean-Text $title
        $link = ([string]$node.link).Trim()
        if ([string]::IsNullOrWhiteSpace($title) -or -not ($link -match "^https?://")) { continue }
        $src = ""; $srcHome = ""
        if ($node.source) {
            if ($node.source -is [System.Xml.XmlElement]) { $src = Clean-Text $node.source.InnerText; if ($node.source.url) { $srcHome = [string]$node.source.url } }
            else { $src = Clean-Text ([string]$node.source) }
        }
        if ($src) { $title = [regex]::Replace($title, "\s+-\s+" + [regex]::Escape($src) + "$", "", "IgnoreCase").Trim() }
        [void]$items.Add([PSCustomObject]@{
            Title = $title; Url = $link; Source = (Normalize-SourceName $src); SourceHome = $srcHome
            PubDto = (Parse-PubDate ([string]$node.pubDate)); FromSearch = $true
        })
    }
    return @($items.ToArray())
}

function Get-DeskSearchItems {
    param($Companies, [int]$BatchSize = 8)
    $all = New-Object System.Collections.ArrayList
    $ok = 0; $failed = 0
    for ($i = 0; $i -lt $Companies.Count; $i += $BatchSize) {
        $batch = @($Companies[$i..([Math]::Min($i + $BatchSize, $Companies.Count) - 1)])
        $terms = @($batch | ForEach-Object { '"' + $_.Aliases[0] + '"' })
        $q = "(" + ($terms -join " OR ") + ") when:" + $deskWindowDays + "d"
        $searchBase = if ($env:DWAITH_SEARCH_BASE) { $env:DWAITH_SEARCH_BASE } else { "https://news.google.com/rss/search" }
        $url = $searchBase + "?q=" + [uri]::EscapeDataString($q) + "&hl=en-IN&gl=IN&ceid=IN:en"
        try {
            foreach ($it in (Fetch-RssItems $url)) { [void]$all.Add($it) }
            $ok++
        } catch { $failed++ }
        Start-Sleep -Milliseconds 600
    }
    Write-Host ("Desk search: " + $ok + " ok, " + $failed + " failed, " + $all.Count + " items")
    return @($all.ToArray())
}

function Build-Desk {
    param([string]$Id, [string]$Title, [string]$Kicker, $Companies, $Candidates, [hashtable]$TakenUrls, [int]$MaxCompanies, [int]$PerCompany = 2)
    $matcher = Build-AliasMatcher $Companies
    $byCompany = @{}
    $cutoff = $nowDto.AddDays(-$deskWindowDays)
    foreach ($a in $Candidates) {
        if ($TakenUrls.ContainsKey($a.Url)) { continue }
        if ($a.PubDto -lt $cutoff) { continue }
        if ($a.FromSearch -and -not (Test-CredibleSource $a.Source)) { continue }
        $noise = $false
        foreach ($bad in $profile.noiseBlacklist) { if (Match-Keyword $a.Title $bad) { $noise = $true; break } }
        if ($noise) { continue }
        $c = Find-Company $matcher $a.Title
        if (-not $c) { continue }
        if (-not $byCompany.ContainsKey($c.Name)) { $byCompany[$c.Name] = New-Object System.Collections.ArrayList }
        [void]$byCompany[$c.Name].Add($a)
    }
    $groups = New-Object System.Collections.ArrayList
    foreach ($name in $byCompany.Keys) {
        $seen = @{}
        $picked = New-Object System.Collections.ArrayList
        foreach ($a in @($byCompany[$name] | Sort-Object -Property PubDto -Descending)) {
            $k = Normalize-TitleKey $a.Title
            $k40 = if ($k.Length -gt 40) { $k.Substring(0, 40) } else { $k }
            if ($seen.ContainsKey($k40) -or $TakenUrls.ContainsKey($a.Url)) { continue }
            $seen[$k40] = $true
            $TakenUrls[$a.Url] = $true
            [void]$picked.Add([PSCustomObject]@{
                title = $a.Title; url = $a.Url; source = $a.Source
                publishedAt = $a.PubDto.ToString("o"); publishedDisplay = (Format-IstDisplay $a.PubDto)
                relativeAge = (Format-RelativeAge $a.PubDto $nowDto)
            })
            if ($picked.Count -ge $PerCompany) { break }
        }
        if ($picked.Count -gt 0) {
            [void]$groups.Add([PSCustomObject]@{ name = $name; latest = [DateTimeOffset]::Parse($picked[0].publishedAt).UtcTicks; stories = @($picked.ToArray()) })
        }
    }
    $sorted = @($groups | Sort-Object -Property latest -Descending | Select-Object -First $MaxCompanies | ForEach-Object {
        [PSCustomObject]@{ name = $_.name; stories = $_.stories }
    })
    return [PSCustomObject]@{
        id = $Id; title = $Title; kicker = $Kicker
        trackedCount = $Companies.Count; windowDays = $deskWindowDays
        storyCount = [int]((@($sorted | ForEach-Object { $_.stories.Count }) | Measure-Object -Sum).Sum)
        companies = @($sorted)
    }
}

$desks = New-Object System.Collections.ArrayList
$deskTakenUrls = @{}
if ($portfolioCompanies.Count -gt 0 -or $watchlistCompanies.Count -gt 0) {
    $deskCandidates = New-Object System.Collections.ArrayList
    foreach ($r in $rawArticles) {
        [void]$deskCandidates.Add([PSCustomObject]@{ Title = $r.Title; Url = $r.Url; Source = $r.Source; SourceHome = $r.SourceHome; PubDto = $r.PubDto; FromSearch = ($r.TrustTier -ne 1) })
    }
    if ($portfolioCompanies.Count -gt 0) { foreach ($it in (Get-DeskSearchItems $portfolioCompanies)) { [void]$deskCandidates.Add($it) } }
    if ($watchlistCompanies.Count -gt 0) { foreach ($it in (Get-DeskSearchItems $watchlistCompanies)) { [void]$deskCandidates.Add($it) } }

    if ($portfolioCompanies.Count -gt 0) {
        [void]$desks.Add((Build-Desk -Id "portfolio" -Title "Portfolio Desk" -Kicker "Your Holdings in the News" -Companies $portfolioCompanies -Candidates $deskCandidates -TakenUrls $deskTakenUrls -MaxCompanies 30))
    }
    if ($watchlistCompanies.Count -gt 0) {
        [void]$desks.Add((Build-Desk -Id "watchlist" -Title "Watchlist Wire" -Kicker "Companies on Your Radar" -Companies $watchlistCompanies -Candidates $deskCandidates -TakenUrls $deskTakenUrls -MaxCompanies 36))
    }
}

# Filter noise and score articles silently against profile
$seenKeys = @{}
$seenUrls = @{}
$scoredArticles = New-Object System.Collections.ArrayList

foreach ($item in $rawArticles) {
    $normKey = Normalize-TitleKey $item.Title
    if ($seenKeys.ContainsKey($normKey) -or $seenUrls.ContainsKey($item.Url)) { continue }
    if ($deskTakenUrls.ContainsKey($item.Url)) { continue }

    $combined = ($item.Title + " " + (Clean-Text $item.Description))

    # Noise check
    $isNoise = $false
    foreach ($bad in $profile.noiseBlacklist) {
        if (Match-Keyword $combined $bad) { $isNoise = $true; break }
    }
    if ($isNoise) { continue }

    $isNonSeriousPolitics = $false
    foreach ($badPol in $profile.nonSeriousPoliticsBlacklist) {
        if (Match-Keyword $combined $badPol) { $isNonSeriousPolitics = $true; break }
    }

    # Silent holdings & sector relevance scoring (never exposed to output)
    $holdingBoost = 0.0
    foreach ($hk in $profile.silentHoldingsKeywords) {
        if (Match-Keyword $combined $hk) {
            $holdingBoost += 35.0
            break
        }
    }

    $sectorBoost = 0.0
    $sectorHits = 0
    foreach ($sk in $profile.wideSectorKeywords) {
        if (Match-Keyword $combined $sk) {
            $sectorHits++
            if ($sectorHits -le 3) { $sectorBoost += 10.0 }
        }
    }

    # Recency score (0 to 25)
    $ageHours = [Math]::Max(0.0, ($nowDto - $item.PubDto).TotalHours)
    $recencyScore = [Math]::Max(0.0, 25.0 - ($ageHours * 0.45))

    # Trust tier bonus (prefer direct publisher feeds over search aggregates)
    $tierBonus = if ($item.TrustTier -eq 1) { 18.0 } else { 4.0 }

    # Determine best section
    $bestSecId = $item.DefaultSec
    $bestSecScore = -1.0
    $secScores = @{}

    foreach ($sec in $feedsConfig.sections) {
        if ($sec.id -eq "serious-politics" -and $isNonSeriousPolitics) {
            $secScores[$sec.id] = -100.0
            continue
        }
        $sScore = 0.0
        if ($sec.id -eq $item.DefaultSec) { $sScore += 12.0 }
        foreach ($kw in $sec.keywords) {
            if (Match-Keyword $combined $kw) {
                $sScore += 8.0
            }
        }
        $secScores[$sec.id] = $sScore
        if ($sScore -gt $bestSecScore) {
            $bestSecScore = $sScore
            $bestSecId = $sec.id
        }
    }

    if ($isNonSeriousPolitics -and $bestSecId -eq "serious-politics") { continue }

    $totalScore = $holdingBoost + $sectorBoost + $recencyScore + $tierBonus + $bestSecScore

    $seenKeys[$normKey] = $true
    $seenUrls[$item.Url] = $true

    [void]$scoredArticles.Add([PSCustomObject]@{
        Title        = $item.Title
        Description  = $item.Description
        Url          = $item.Url
        Source       = $item.Source
        SourceHome   = $item.SourceHome
        PubDto       = $item.PubDto
        BestSection  = $bestSecId
        SecScores    = $secScores
        TotalScore   = $totalScore
        TrustTier    = $item.TrustTier
    })
}

$sortedAll = @($scoredArticles | Sort-Object -Property TotalScore -Descending)

# Build 11 sections cleanly with 6-9 stories per section, zero duplicates across sections
$usedUrls = @{}
$sectionsOut = New-Object System.Collections.ArrayList
$minStories = [int]$profile.minStoriesPerSection
$maxStories = [int]$profile.maxStoriesPerSection

# Pass 1: primary section assignment
$buckets = @{}
foreach ($sec in $feedsConfig.sections) {
    $buckets[$sec.id] = New-Object System.Collections.ArrayList
}

foreach ($art in $sortedAll) {
    $b = $buckets[$art.BestSection]
    if ($b.Count -lt $maxStories) {
        [void]$b.Add($art)
        $usedUrls[$art.Url] = $true
    }
}

# Pass 2: top up any section that has fewer than minStories from remaining high-scoring matching pool
foreach ($sec in $feedsConfig.sections) {
    $b = $buckets[$sec.id]
    if ($b.Count -lt $minStories) {
        $candidates = @($sortedAll | Where-Object {
            (-not $usedUrls.ContainsKey($_.Url)) -and ($_.SecScores[$sec.id] -gt 0)
        } | Sort-Object -Property @{Expression = { $_.SecScores[$sec.id] * 2 + $_.TotalScore }; Descending = $true})

        foreach ($cand in $candidates) {
            if ($b.Count -ge $minStories) { break }
            [void]$b.Add($cand)
            $usedUrls[$cand.Url] = $true
        }
    }
    # Final fallback if still below minStories
    if ($b.Count -lt $minStories) {
        $fallback = @($sortedAll | Where-Object { -not $usedUrls.ContainsKey($_.Url) })
        foreach ($fb in $fallback) {
            if ($b.Count -ge $minStories) { break }
            [void]$b.Add($fb)
            $usedUrls[$fb.Url] = $true
        }
    }
}

$sourceRegistry = @{}
$storyCounter = 1

foreach ($sec in $feedsConfig.sections) {
    $storiesOut = New-Object System.Collections.ArrayList
    $list = @($buckets[$sec.id] | Sort-Object -Property TotalScore -Descending)

    foreach ($st in $list) {
        $summary = Trim-Summary -Text $st.Description -Headline $st.Title -SourceLabel $st.Source -SectionKicker $sec.kicker
        $pubIst = Format-IstDisplay $st.PubDto
        $relAge = Format-RelativeAge $st.PubDto $nowDto

        [void]$storiesOut.Add([PSCustomObject]@{
            id               = "dt-story-$storyCounter"
            title            = $st.Title
            summary          = $summary
            url              = $st.Url
            source           = $st.Source
            sourceUrl        = $st.SourceHome
            publishedAt      = $st.PubDto.ToString("o")
            publishedDisplay = $pubIst
            relativeAge      = $relAge
        })
        $storyCounter++

        if (-not $sourceRegistry.ContainsKey($st.Source)) {
            $sourceRegistry[$st.Source] = [PSCustomObject]@{
                name  = $st.Source
                url   = $st.SourceHome
                count = 1
            }
        } else {
            $sourceRegistry[$st.Source].count++
        }
    }

    [void]$sectionsOut.Add([PSCustomObject]@{
        id      = $sec.id
        number  = $sec.number
        title   = $sec.title
        kicker  = $sec.kicker
        stories = @($storiesOut.ToArray())
    })
}

# Build Top Lead Stories (top 3 highest-scoring distinct stories across front-page themes)
$leadStories = New-Object System.Collections.ArrayList
$leadSections = @("major-impact", "nifty-market-outlook", "tech-ai-cloud", "core-sectors-listed", "rbi-imf-worldbank")
$leadPick = @($sortedAll | Where-Object { $leadSections -contains $_.BestSection } | Select-Object -First 3)
if ($leadPick.Count -lt 3) {
    $leadPick = @($sortedAll | Select-Object -First 3)
}
foreach ($lp in $leadPick) {
    $secObj = $feedsConfig.sections | Where-Object { $_.id -eq $lp.BestSection } | Select-Object -First 1
    [void]$leadStories.Add([PSCustomObject]@{
        title            = $lp.Title
        summary          = Trim-Summary -Text $lp.Description -Headline $lp.Title -SourceLabel $lp.Source -SectionKicker $secObj.kicker
        url              = $lp.Url
        source           = $lp.Source
        sectionTitle     = $secObj.title
        sectionId        = $secObj.id
        publishedDisplay = Format-IstDisplay $lp.PubDto
        relativeAge      = Format-RelativeAge $lp.PubDto $nowDto
    })
}

# Pick quote deterministically by 12-hour window
$quotes = @($profile.investorQuotes)
$slotIndex = [int]([Math]::Floor($nowDto.ToUnixTimeSeconds() / (12 * 3600))) % $quotes.Count
$chosenQuote = $quotes[$slotIndex]

function Fetch-JsonUrl {
    param([string]$Url)
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = "GET"
    $req.Timeout = 5000
    $req.ReadWriteTimeout = 5000
    $req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    $req.Accept = "application/json, */*"
    $resp = $req.GetResponse()
    $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
    $raw = $sr.ReadToEnd()
    $sr.Close()
    $resp.Close()
    return ($raw | ConvertFrom-Json)
}

function Build-MarketEntry {
    param(
        [string]$Label,
        [string]$Sublabel,
        [double]$Price,
        [double]$PrevClose,
        [string]$Prefix = "",
        [string]$Suffix = "",
        [int]$Decimals = 2
    )
    $chg = $Price - $PrevClose
    $pct = if ($PrevClose -ne 0) { ($chg / $PrevClose) * 100.0 } else { 0.0 }
    $dir = if ($chg -gt 0.0001) { "up" } elseif ($chg -lt -0.0001) { "down" } else { "flat" }
    $fmt = "N$Decimals"
    $sign = if ($chg -gt 0.0001) { "+" } elseif ($chg -lt -0.0001) { "-" } else { "" }
    $absChg = [Math]::Abs($chg).ToString($fmt, [System.Globalization.CultureInfo]::InvariantCulture)
    $absPct = [Math]::Abs($pct).ToString("0.00", [System.Globalization.CultureInfo]::InvariantCulture)
    $priceStr = $Prefix + $Price.ToString($fmt, [System.Globalization.CultureInfo]::InvariantCulture) + $Suffix
    $chgStr = "${sign}${absChg} (${sign}${absPct}%)"
    return [PSCustomObject]@{
        label     = $Label
        sublabel  = $Sublabel
        value     = $priceStr
        change    = $chgStr
        direction = $dir
    }
}

function Fetch-YahooQuote {
    param([string]$Symbol, [string]$Label, [string]$Sublabel, [string]$Prefix = "", [string]$Suffix = "", [int]$Decimals = 2)
    try {
        $j = Fetch-JsonUrl ("https://query1.finance.yahoo.com/v8/finance/chart/" + $Symbol)
        $meta = $j.chart.result[0].meta
        $p = [double]$meta.regularMarketPrice
        $prev = if ($meta.previousClose) { [double]$meta.previousClose } else { [double]$meta.chartPreviousClose }
        return (Build-MarketEntry -Label $Label -Sublabel $Sublabel -Price $p -PrevClose $prev -Prefix $Prefix -Suffix $Suffix -Decimals $Decimals)
    } catch {
        return $null
    }
}

function Get-LiveMarkets {
    $list = New-Object System.Collections.ArrayList

    # 1. Nifty 50 (NSE direct first, Yahoo fallback)
    $niftyAdded = $false
    $bankNifty = $null
    try {
        $nse = Fetch-JsonUrl "https://www.nseindia.com/api/allIndices"
        $n50 = $nse.data | Where-Object { $_.index -eq "NIFTY 50" } | Select-Object -First 1
        if ($n50) {
            $p = [double]$n50.last
            $prev = [double]$n50.previousClose
            [void]$list.Add((Build-MarketEntry -Label "Nifty 50" -Sublabel "NSE Benchmark" -Price $p -PrevClose $prev -Decimals 2))
            $niftyAdded = $true
        }
        $nbk = $nse.data | Where-Object { $_.index -eq "NIFTY BANK" } | Select-Object -First 1
        if ($nbk) {
            $bankNifty = Build-MarketEntry -Label "Bank Nifty" -Sublabel "NSE Banking" -Price ([double]$nbk.last) -PrevClose ([double]$nbk.previousClose) -Decimals 2
        }
    } catch {}

    if (-not $niftyAdded) {
        $yfN = Fetch-YahooQuote -Symbol "%5ENSEI" -Label "Nifty 50" -Sublabel "NSE Benchmark" -Decimals 2
        if ($yfN) { [void]$list.Add($yfN) }
    }

    # 2. BSE Sensex
    $sensex = Fetch-YahooQuote -Symbol "%5EBSESN" -Label "BSE Sensex" -Sublabel "30-Stock Index" -Decimals 2
    if ($sensex) { [void]$list.Add($sensex) }

    if ($bankNifty) { [void]$list.Add($bankNifty) }

    # 3. Gold & Silver (COMEX Spot/Futures)
    $gold = Fetch-YahooQuote -Symbol "GC=F" -Label "Gold (COMEX)" -Sublabel "USD / Troy Oz" -Prefix "$" -Decimals 2
    if ($gold) { [void]$list.Add($gold) }

    $silver = Fetch-YahooQuote -Symbol "SI=F" -Label "Silver (COMEX)" -Sublabel "USD / Troy Oz" -Prefix "$" -Decimals 2
    if ($silver) { [void]$list.Add($silver) }

    # 4. India 10Y G-Sec Bond Yield (CNBC)
    try {
        $cnbc = Fetch-JsonUrl "https://quote.cnbc.com/quote-html-webservice/restQuote/symbolType/symbol?symbols=IN10Y-IN&requestMethod=itv&noform=1&partnerId=2&fund=1&exthrs=1&output=json"
        $q = $cnbc.FormattedQuoteResult.FormattedQuote[0]
        if ($q -and $q.last) {
            $chgVal = [string]$q.change
            $pctVal = [string]$q.change_pct
            $dir = if ($chgVal.StartsWith("+")) { "up" } elseif ($chgVal.StartsWith("-")) { "down" } else { "flat" }
            [void]$list.Add([PSCustomObject]@{
                label     = "India 10Y G-Sec"
                sublabel  = "Sovereign Yield"
                value     = [string]$q.last
                change    = "$chgVal ($pctVal)"
                direction = $dir
            })
        }
    } catch {}

    # 5. US 10Y Treasury Yield
    $us10y = Fetch-YahooQuote -Symbol "%5ETNX" -Label "US 10Y Treasury" -Sublabel "Benchmark Yield" -Suffix "%" -Decimals 3
    if ($us10y) { [void]$list.Add($us10y) }

    # 6. USD / INR
    $usdinr = Fetch-YahooQuote -Symbol "INR=X" -Label "USD / INR" -Sublabel "Spot FX" -Prefix "₹" -Decimals 2
    if ($usdinr) { [void]$list.Add($usdinr) }

    return @($list.ToArray())
}

$liveMarkets = Get-LiveMarkets
$trustedSourcesList = @($sourceRegistry.Values | Sort-Object -Property count -Descending)

# Deterministic daily issue number (Vol. I)
$launchEpoch = [DateTimeOffset]::Parse("2026-12-09T00:00:00+05:30")
$issueNum = [Math]::Max(1, [int][Math]::Floor(($nowIst.Date - $launchEpoch.Date).TotalDays) + 1)
$issueFormatted = "ISSUE NO. " + $issueNum.ToString("000")

$edition = [PSCustomObject]@{
    paperName            = $profile.editionName
    tagline              = "The Intelligence Edition • Filtered Market, Tech, Policy & Capital Brief"
    issueNumber          = $issueFormatted
    volumeLabel          = "VOL. I"
    dateline             = $nowIst.ToString("dddd, dd MMMM yyyy", [System.Globalization.CultureInfo]::InvariantCulture)
    generatedAtIso       = $nowIst.ToString("o")
    generatedAtDisplay   = $nowIst.ToString("dd MMM yyyy, hh:mm tt 'IST'", [System.Globalization.CultureInfo]::InvariantCulture)
    nextRefreshIso       = $nextRefreshIst.ToString("o")
    nextRefreshDisplay   = $nextRefreshIst.ToString("dd MMM yyyy, hh:mm tt 'IST'", [System.Globalization.CultureInfo]::InvariantCulture)
    refreshIntervalHours = [int]$profile.refreshIntervalHours
    totalStories         = ($storyCounter - 1)
    quote                = $chosenQuote
    markets              = $liveMarkets
    leadStories          = @($leadStories.ToArray())
    sections             = @($sectionsOut.ToArray())
    trustedSources       = $trustedSourcesList
    desks                = @($desks.ToArray())
}

# Safety check: if most feeds failed, keep the previous good edition instead of publishing an empty paper.
$okFeedCount = @($feedStats | Where-Object { $_.Status -eq "ok" }).Count
if (($storyCounter - 1) -lt 20) {
    throw ("Only " + ($storyCounter - 1) + " stories from " + $okFeedCount + "/" + $feedStats.Count + " feeds - keeping the previous edition.")
}

# If live market quotes failed this time, reuse the last good ones rather than showing none.
if (@($liveMarkets).Count -eq 0 -and (Test-Path $jsonOutPath)) {
    try {
        $prevEdition = Get-Content -Path $jsonOutPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($prevEdition.markets) { $edition.markets = @($prevEdition.markets) }
    } catch {}
}

$jsonString = $edition | ConvertTo-Json -Depth 8
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($jsonOutPath, $jsonString, $utf8NoBom)

$jsContent = "window.DWAITH_TIMES_EDITION = " + $jsonString + ";"
[System.IO.File]::WriteAllText($jsOutPath, $jsContent, $utf8NoBom)

$okFeeds = ($feedStats | Where-Object { $_.Status -eq "ok" }).Count
$totalFeeds = $feedStats.Count
Write-Output ("REFRESH_OK stories=" + ($storyCounter - 1) + " feeds_ok=" + $okFeeds + "/" + $totalFeeds + " generated=" + $edition.generatedAtDisplay)
