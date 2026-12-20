# BESTBETS -> Telegram. Runs on GitHub Actions (pwsh) and on Windows PowerShell 5.1.
# Publishes only when PUBLISH=true. Otherwise it prints the messages and changes nothing.
# Keep this file ASCII-only: PowerShell 5.1 misreads accents and emoji in files without BOM.

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Net.Http

$Live      = $env:PUBLISH -eq 'true'
$Site      = 'https://bestbets.pro'
$SeoApi    = 'https://efgfwlauyacjgdxjlbas.supabase.co/functions/v1/seo-page'
$StateFile = Join-Path $PSScriptRoot 'state.tsv'
$LookbackDays = 10          # how long a pick may stay pending before we stop checking it
$MinMinutesBeforeKickoff = 20
$Now   = [DateTimeOffset]::UtcNow
$Today = $Now.ToString('yyyy-MM-dd')
$Inv   = [Globalization.CultureInfo]::InvariantCulture
$Tab   = [string][char]9

$Http = New-Object System.Net.Http.HttpClient
$Http.Timeout = [TimeSpan]::FromSeconds(40)

function Get-Emoji([int]$Code) { [char]::ConvertFromUtf32($Code) }
$Ball = Get-Emoji 0x26BD; $Chart = Get-Emoji 0x1F4CA; $Target = Get-Emoji 0x1F3AF; $Clock = Get-Emoji 0x1F552
$Won = Get-Emoji 0x2705; $Lost = Get-Emoji 0x274C; $Void = Get-Emoji 0x26AA

function Get-Text([string]$Url) {
    for ($i = 1; $i -le 3; $i++) {
        try {
            $bytes = $Http.GetByteArrayAsync($Url).GetAwaiter().GetResult()
            return [Text.Encoding]::UTF8.GetString($bytes)
        } catch {
            if ($i -eq 3) { throw "Could not read $Url" }
            Start-Sleep -Seconds (2 * $i)
        }
    }
}

# Returns the raw JSON (for dates, which pwsh 7 would convert) and the parsed object.
function Get-Page([string]$Path) {
    $raw = Get-Text ($SeoApi + '?lang=en&path=' + [Uri]::EscapeDataString($Path))
    [pscustomobject]@{ Raw = $raw; Data = ($raw | ConvertFrom-Json) }
}

function ConvertFrom-Html([string]$Text) { [Net.WebUtility]::HtmlDecode(($Text -replace '<[^>]+>', '')).Trim() }
function ConvertTo-Safe([string]$Text) { $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;') }

function ConvertTo-English([string]$Pick) {
    $p = $Pick
    $p = $p -replace '^M.s de\s+', 'Over ' -replace '^Menos de\s+', 'Under '
    $p = $p -replace '\bgoles\b', 'Goals' -replace '\bgoals\b', 'Goals'
    $p = $p -replace '^Ambos (equipos )?no marcan', 'Both teams to score: No' -replace '^Ambos (equipos )?marcan', 'Both teams to score'
    $p = $p -replace '^Empate$', 'Draw'
    $p = $p -replace '^Gana (.+)$', '$1 to win' -replace '^(.+) win$', '$1 to win'
    $p = $p -replace '\bH.ndicap\b', 'Handicap'
    $p
}

function Format-Signed([double]$Value) { $Value.ToString('+0.00;-0.00;0.00', $Inv) }

function Read-State {
    if (-not (Test-Path $StateFile)) { return @() }
    @([IO.File]::ReadAllLines($StateFile, [Text.Encoding]::UTF8) | Where-Object { $_ } | ForEach-Object {
        $c = $_.Split([char]9)
        [pscustomobject]@{ Kind = $c[0]; Date = $c[1]; Key = $c[2]; Units = $c[3]; Result = $c[4] }
    })
}

function Add-State([object[]]$Rows) {
    $lines = [string[]]@($Rows | ForEach-Object { $_.Kind, $_.Date, $_.Key, $_.Units, $_.Result -join $Tab })
    [IO.File]::AppendAllLines($StateFile, $lines, (New-Object Text.UTF8Encoding $false))
}

function New-Row($Kind, $Key, $Units = '', $Result = '') {
    [pscustomobject]@{ Kind = $Kind; Date = $Today; Key = $Key; Units = $Units; Result = $Result }
}

# Sends (or only shows) a message. State is written right after a successful send, never in test mode.
function Publish-Message([string]$Title, [string]$Html, [object[]]$Rows) {
    Write-Host "----- $Title -----"
    Write-Host $Html
    Write-Host ''
    if ($env:GITHUB_STEP_SUMMARY) {
        $mode = if ($Live) { 'published' } else { 'TEST, not published' }
        Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value ("### $Title ($mode)`n" + '```' + "`n$Html`n" + '```' + "`n")
    }
    if (-not $Live) { return }
    $body = @{
        chat_id = $env:TELEGRAM_CHANNEL; text = $Html; parse_mode = 'HTML'
        link_preview_options = @{ is_disabled = $true }
    } | ConvertTo-Json -Compress
    $content = New-Object System.Net.Http.StringContent($body, [Text.Encoding]::UTF8, 'application/json')
    # The URL carries the token, so errors never print it.
    try {
        $r = $Http.PostAsync("https://api.telegram.org/bot$($env:TELEGRAM_BOT_TOKEN)/sendMessage", $content).GetAwaiter().GetResult()
    } catch { throw 'Telegram could not be reached.' }
    if (-not $r.IsSuccessStatusCode) {
        $why = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        throw "Telegram rejected the message: $why"
    }
    Add-State $Rows
}

$Footer = '18+ | Bet responsibly'

function Publish-FreePick($State, $HomeHtml) {
    if ($State | Where-Object { $_.Kind -eq 'pick' -and $_.Date -eq $Today }) { Write-Host 'Pick: already posted today.'; return }
    $m = [regex]::Match($HomeHtml, "free pick</h2><p><a href=""https://bestbets\.pro(/partido/[^""?]+)[^""]*"">(.*?)</a>(.*?)</p><p>Pick: (.*?)</p>")
    if (-not $m.Success) { Write-Host 'Pick: the site shows no free pick right now.'; return }
    $path = $m.Groups[1].Value
    $page = Get-Page $path
    $k = [regex]::Match($page.Raw, '"startDate":"([^"]+)"')
    if (-not $k.Success) { Write-Host 'Pick: no kickoff time, skipped.'; return }
    $kickoff = [DateTimeOffset]::Parse($k.Groups[1].Value, $Inv).ToUniversalTime()
    $minutes = ($kickoff - $Now).TotalMinutes
    if ($Live -and $minutes -lt $MinMinutesBeforeKickoff) { Write-Host 'Pick: the match has started or is about to, skipped.'; return }
    if ($minutes -gt 36 * 60) { Write-Host 'Pick: the match is too far away, skipped.'; return }
    $note = if ($minutes -lt $MinMinutesBeforeKickoff) { ' (sample: match already started, it would NOT be posted)' } else { '' }

    $pick = ConvertFrom-Html $m.Groups[4].Value
    $odds = Get-Settlements $page.Data.html | Where-Object { (ConvertTo-English $_.Pick) -eq (ConvertTo-English $pick) } | Select-Object -First 1
    $line = "$Target <b>" + (ConvertTo-Safe (ConvertTo-English $pick)) + '</b>'
    if ($odds) { $line += " @ $($odds.Odds)" }
    $league = (ConvertFrom-Html $m.Groups[3].Value) -replace '^[^\w]+', ''
    $text = @(
        "$Ball <b>FREE PICK OF THE DAY</b>", ''
        '<b>' + (ConvertTo-Safe (ConvertFrom-Html $m.Groups[2].Value)) + '</b>'
        (ConvertTo-Safe $league)
        ("$Clock " + $kickoff.ToString('ddd d MMM, HH:mm', $Inv) + ' UTC'), ''
        $line, ''
        "<a href=""$Site$path`?lang=en&amp;utm_source=telegram&amp;utm_medium=social&amp;utm_campaign=free_pick"">Full match analysis</a>", ''
        $Footer
    ) -join "`n"
    Publish-Message "Free pick$note" $text @(New-Row 'pick' $path)
}

# Reads the picks table of a match page: date / match / league, pick, odds, result.
function Get-Settlements([string]$Html) {
    foreach ($r in [regex]::Matches($Html, '<tr><td>(.*?)</td><td>(.*?)</td><td>(.*?)</td><td>(.*?)</td></tr>')) {
        $odds = 0.0
        $oddsText = ConvertFrom-Html $r.Groups[3].Value
        if (-not [double]::TryParse($oddsText, [Globalization.NumberStyles]::Float, $Inv, [ref]$odds)) { continue }
        [pscustomobject]@{
            Pick = ConvertFrom-Html $r.Groups[2].Value; Odds = $oddsText; OddsValue = $odds
            Result = ConvertFrom-Html $r.Groups[4].Value
        }
    }
}

function Publish-Results($State, [bool]$FirstRun) {
    $seen = @{}
    $State | Where-Object { $_.Kind -eq 'result' } | ForEach-Object { $seen[$_.Key] = $true }
    $from = $Now.AddDays(-$LookbackDays).ToString('yyyy-MM-dd')
    $xml = Get-Text "$Site/sitemap-matches.xml"
    $paths = [regex]::Matches($xml, '<loc>https://bestbets\.pro(/partido/(\d{4}-\d{2}-\d{2})/[^<?]+)</loc>') |
        Where-Object { $_.Groups[2].Value -ge $from -and $_.Groups[2].Value -le $Today } |
        ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique

    $items = @()
    foreach ($path in $paths) {
        try { $data = (Get-Page $path).Data } catch { Write-Host "Results: could not read $path, next run will retry."; continue }
        if ($data.status -ne 200) { continue }
        $name = ConvertFrom-Html ([regex]::Match($data.html, '<h1>(.*?)</h1>').Groups[1].Value)
        foreach ($s in (Get-Settlements $data.html)) {
            $key = "$path|$($s.Pick)"
            if ($seen[$key]) { continue }
            $units = switch ($s.Result) { 'Won' { $s.OddsValue - 1 } 'Lost' { -1.0 } 'Void' { 0.0 } default { $null } }
            if ($null -eq $units) { continue }
            $seen[$key] = $true
            $items += [pscustomobject]@{ Path = $path; Match = $name; Pick = ConvertTo-English $s.Pick; Odds = $s.Odds; Units = [double]$units; Result = $s.Result; Key = $key }
        }
    }
    if (-not $items) { Write-Host 'Results: nothing new.'; return }

    $rowOf = { param($i) New-Row 'result' $i.Key $i.Units.ToString('0.00', $Inv) $i.Result }
    if ($FirstRun -and $Live) {
        Add-State @($items | ForEach-Object { New-Row 'result' $_.Key '' 'before-launch' })
        Write-Host "Results: first run, $($items.Count) older results marked as known and not posted."
        return
    }

    # Telegram allows 4096 characters per message.
    for ($n = 0; $n -lt $items.Count; $n += 15) {
        $part = @($items[$n..([Math]::Min($n + 14, $items.Count - 1))])
        $lines = foreach ($i in $part) {
            $icon = switch ($i.Result) { 'Won' { $Won } 'Lost' { $Lost } default { $Void } }
            "$icon <b>$(ConvertTo-Safe $i.Match)</b>`n$(ConvertTo-Safe $i.Pick) @ $($i.Odds) ($(Format-Signed $i.Units)u)"
        }
        $w = @($part | Where-Object Result -eq 'Won').Count; $l = @($part | Where-Object Result -eq 'Lost').Count
        $sum = ($part | Measure-Object Units -Sum).Sum
        $text = @("$Chart <b>RESULTS</b>", '', ($lines -join "`n`n"), '', "<b>$w won, $l lost | $(Format-Signed $sum)u</b>",
            "<a href=""$Site/history?lang=en&amp;utm_source=telegram&amp;utm_medium=social&amp;utm_campaign=results"">Full track record, losses included</a>", '', $Footer) -join "`n"
        Publish-Message 'Results' $text @($part | ForEach-Object { & $rowOf $_ })
    }
}

function Publish-Weekly($HomeHtml) {
    if ($Now.DayOfWeek -ne 'Monday' -and $Live) { return }
    $state = @(Read-State)
    if ($state | Where-Object { $_.Kind -eq 'weekly' -and $_.Date -eq $Today }) { return }
    $from = $Now.AddDays(-7).ToString('yyyy-MM-dd')
    $week = @($state | Where-Object { $_.Kind -eq 'result' -and $_.Units -ne '' -and $_.Date -gt $from })
    if ($week.Count -lt 5) { Write-Host "Weekly: only $($week.Count) results recorded, skipped."; return }
    $total = 0.0; $week | ForEach-Object { $total += [double]::Parse($_.Units, $Inv) }
    $w = @($week | Where-Object Result -eq 'Won').Count; $l = @($week | Where-Object Result -eq 'Lost').Count
    $stat = { param($n) [regex]::Match($HomeHtml, "<li>$n`: ([^<]+)</li>").Groups[1].Value }
    $text = @("$Chart <b>WEEKLY RECAP</b>", '', "Settled in the last 7 days: $w won, $l lost", "Units: <b>$(Format-Signed $total)u</b>", '',
        "All time: $(& $stat 'Picks') picks, $(& $stat 'Win rate') hit rate, $(& $stat 'ROI') ROI",
        "<a href=""$Site/history?lang=en&amp;utm_source=telegram&amp;utm_medium=social&amp;utm_campaign=weekly"">See every pick</a>", '',
        'Past results do not guarantee future results.', $Footer) -join "`n"
    Publish-Message 'Weekly recap' $text @(New-Row 'weekly' $Today)
}

if ($Live -and (-not $env:TELEGRAM_BOT_TOKEN -or -not $env:TELEGRAM_CHANNEL)) { throw 'Missing TELEGRAM_BOT_TOKEN or TELEGRAM_CHANNEL.' }
Write-Host ("Mode: " + $(if ($Live) { 'LIVE' } else { 'TEST (nothing is published)' }))

$firstRun = -not (Test-Path $StateFile)
$state    = @(Read-State)
$homeHtml = (Get-Page '/').Data.html

# One failing part must not block the others, but the run still ends in error so GitHub sends an email.
$failed = $false
foreach ($job in { Publish-Results $state $firstRun }, { Publish-FreePick $state $homeHtml }, { Publish-Weekly $homeHtml }) {
    try { & $job } catch { $failed = $true; Write-Host "ERROR: $($_.Exception.Message)" }
}
if ($failed) { exit 1 }
