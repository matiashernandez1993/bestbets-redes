# BESTBETS -> Telegram and Instagram. Runs on GitHub Actions (pwsh) and on Windows PowerShell 5.1.
#   -Mode telegram    posts to Telegram only when PUBLISH=true
#   -Mode ig-prepare  writes Instagram cards (SVG) and captions to out/ig
#   -Mode ig-publish  checks the Instagram key; posts only when PUBLISH_INSTAGRAM=true
# Without the switch on, nothing is published and nothing is recorded.
# Keep this file ASCII-only: PowerShell 5.1 misreads accents and emoji in files without BOM.
param(
    [ValidateSet('telegram', 'ig-prepare', 'ig-publish')]
    [string]$Mode = 'telegram'
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Net.Http

$Live      = if ($Mode -eq 'telegram') { $env:PUBLISH -eq 'true' } else { $env:PUBLISH_INSTAGRAM -eq 'true' }
$Site      = 'https://bestbets.pro'
$SeoApi    = 'https://efgfwlauyacjgdxjlbas.supabase.co/functions/v1/seo-page'
$Graph     = 'https://graph.facebook.com'
$StateFile = Join-Path $PSScriptRoot 'state.tsv'
$IgDir     = Join-Path $PSScriptRoot 'out/ig'
$LookbackDays = 10          # how long a pick may stay pending before we stop checking it
$MinMinutesBeforeKickoff = 20
$Now   = if ($env:FAKE_NOW) { [DateTimeOffset]::Parse($env:FAKE_NOW, [Globalization.CultureInfo]::InvariantCulture) } else { [DateTimeOffset]::UtcNow }
$Today = $Now.ToString('yyyy-MM-dd')
$Inv   = [Globalization.CultureInfo]::InvariantCulture
$Tab   = [string][char]9

$Http = New-Object System.Net.Http.HttpClient
$Http.Timeout = [TimeSpan]::FromSeconds(40)
$SiteHttp = New-Object System.Net.Http.HttpClient   # short limit: a slow site must not use up the whole run
$SiteHttp.Timeout = [TimeSpan]::FromSeconds(20)

function Get-Emoji([int]$Code) { [char]::ConvertFromUtf32($Code) }
$Ball = Get-Emoji 0x26BD; $Chart = Get-Emoji 0x1F4CA; $Target = Get-Emoji 0x1F3AF; $Clock = Get-Emoji 0x1F552
$Won = Get-Emoji 0x2705; $Lost = Get-Emoji 0x274C; $Void = Get-Emoji 0x26AA
$Dot = [string][char]0x00B7; $Dash = [string][char]0x2013

function Get-Text([string]$Url) {
    for ($i = 1; $i -le 3; $i++) {
        try {
            $bytes = $SiteHttp.GetByteArrayAsync($Url).GetAwaiter().GetResult()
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
    $p = $p -replace '^Gana (.+)$', '$1 to win' -replace '^(.+)(?<! to) win$', '$1 to win'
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

# The site may list one match under two dates, so matches are compared by their id: /partido/<date>/<id>/<name>
function Get-MatchKey([string]$Key) { $Key -replace '^/partido/\d{4}-\d{2}-\d{2}/(\d+)/[^|]*', '$1' }

# True when this match was already posted on an earlier day.
function Test-Repeated($State, [string]$Kind, [string]$Path) {
    $id = Get-MatchKey $Path
    [bool]($State | Where-Object { $_.Kind -eq $Kind -and (Get-MatchKey $_.Key) -eq $id })
}

function Test-Posted($State, [string]$Kind) { [bool]($State | Where-Object { $_.Kind -eq $Kind -and $_.Date -eq $Today }) }

function Write-Summary([string]$Title, [string]$Body) {
    if (-not $env:GITHUB_STEP_SUMMARY) { return }
    $mode = if ($Live) { 'live' } else { 'TEST, not published' }
    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value ("### $Title ($mode)`n" + '```' + "`n$Body`n" + '```' + "`n")
}

# ---------- Data shared by both channels ----------

# Reads the picks table of a match page: pick, odds, result.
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

# The free pick shown on the home page, or $null. Says why when there is none to post.
function Get-FreePick([string]$HomeHtml) {
    $m = [regex]::Match($HomeHtml, "free pick</h2><p><a href=""https://bestbets\.pro(/partido/[^""?]+)[^""]*"">(.*?)</a>(.*?)</p><p>Pick: (.*?)</p>")
    if (-not $m.Success) { Write-Host 'Pick: the site shows no free pick right now.'; return $null }
    $path = $m.Groups[1].Value
    $page = Get-Page $path
    $k = [regex]::Match($page.Raw, '"startDate":"([^"]+)"')
    if (-not $k.Success) { Write-Host 'Pick: no kickoff time, skipped.'; return $null }
    $kickoff = [DateTimeOffset]::Parse($k.Groups[1].Value, $Inv).ToUniversalTime()
    $minutes = ($kickoff - $Now).TotalMinutes
    if ($minutes -gt 36 * 60) { Write-Host 'Pick: the match is too far away, skipped.'; return $null }
    $note = ''
    if ($minutes -lt $MinMinutesBeforeKickoff) {
        if ($Live) { Write-Host 'Pick: the match has started or is about to, skipped.'; return $null }
        $note = ' (sample: match already started, it would NOT be posted)'
    }
    $pick = ConvertTo-English (ConvertFrom-Html $m.Groups[4].Value)
    $odds = Get-Settlements $page.Data.html | Where-Object { (ConvertTo-English $_.Pick) -eq $pick } | Select-Object -First 1
    [pscustomobject]@{
        Path = $path; Match = ConvertFrom-Html $m.Groups[2].Value
        League = (ConvertFrom-Html $m.Groups[3].Value) -replace '^[^\w]+', ''
        Kickoff = $kickoff; Pick = $pick; Odds = $(if ($odds) { $odds.Odds } else { '' }); Note = $note
    }
}

# Results recorded in the last 7 days plus all-time figures from the site, or $null.
function Get-WeeklyStats($State, [string]$HomeHtml) {
    $from = $Now.AddDays(-7).ToString('yyyy-MM-dd')
    $week = @($State | Where-Object { $_.Kind -eq 'result' -and $_.Units -ne '' -and $_.Date -gt $from })
    if ($week.Count -lt 5) { Write-Host "Weekly: only $($week.Count) results recorded, skipped."; return $null }
    $total = 0.0; $week | ForEach-Object { $total += [double]::Parse($_.Units, $Inv) }
    $stat = { param($n) [regex]::Match($HomeHtml, "<li>$n`: ([^<]+)</li>").Groups[1].Value }
    [pscustomobject]@{
        Won = @($week | Where-Object Result -eq 'Won').Count; Lost = @($week | Where-Object Result -eq 'Lost').Count
        Units = $total; Picks = & $stat 'Picks'; WinRate = & $stat 'Win rate'; Roi = & $stat 'ROI'
        Range = $Now.AddDays(-7).ToString('d MMM', $Inv) + " $Dash " + $Now.AddDays(-1).ToString('d MMM yyyy', $Inv)
    }
}

function Test-WeeklyDay { $Now.DayOfWeek -eq 'Monday' -or -not $Live }

# ---------- Telegram ----------

$Footer = '18+ | Bet responsibly'

# Sends (or only shows) a message. State is written right after a successful send, never in test mode.
function Publish-Message([string]$Title, [string]$Html, [object[]]$Rows) {
    Write-Host "----- $Title -----"
    Write-Host $Html
    Write-Host ''
    Write-Summary $Title $Html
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

function Publish-FreePick($State, $HomeHtml) {
    if ($Live -and (Test-Posted $State 'pick')) { Write-Host 'Pick: already posted today.'; return }
    $p = Get-FreePick $HomeHtml
    if (-not $p) { return }
    if ($Live -and (Test-Repeated $State 'pick' $p.Path)) { Write-Host 'Pick: this match was already posted.'; return }
    $line = "$Target <b>" + (ConvertTo-Safe $p.Pick) + '</b>'
    if ($p.Odds) { $line += " @ $($p.Odds)" }
    $text = @(
        "$Ball <b>FREE PICK OF THE DAY</b>", ''
        '<b>' + (ConvertTo-Safe $p.Match) + '</b>'
        (ConvertTo-Safe $p.League)
        ("$Clock " + $p.Kickoff.ToString('ddd d MMM, HH:mm', $Inv) + ' UTC'), ''
        $line, ''
        "<a href=""$Site/?lang=en&amp;utm_source=telegram&amp;utm_medium=social&amp;utm_campaign=free_pick"">More picks at bestbets.pro</a>", ''
        $Footer
    ) -join "`n"
    Publish-Message "Free pick$($p.Note)" $text @(New-Row 'pick' $p.Path)
}

# "Fulham vs Arsenal" -> "fulham-arsenal", the same form the site uses in match addresses.
function Get-Slug([string]$Match) {
    $plain = -join ($Match.Replace([string][char]0x0131, 'i').Normalize([Text.NormalizationForm]::FormD).ToCharArray() |
        Where-Object { [Globalization.CharUnicodeInfo]::GetUnicodeCategory($_) -ne 'NonSpacingMark' })
    (($plain.ToLowerInvariant() -replace '\s+vs\s+', '-') -replace '[^a-z0-9]+', '-').Trim('-')
}

# Reads the site's history page: it is always current and holds only official picks.
# The sitemap is not used because the site rebuilds it only when it is published again.
function Publish-Results($State, [bool]$FirstRun) {
    # Recorded results by match and pick, with their dates: the site may move a match by a day or two.
    $seen = @{}
    $State | Where-Object { $_.Kind -eq 'result' } | ForEach-Object {
        $k = [regex]::Match($_.Key, '^/partido/(\d{4}-\d{2}-\d{2})/(?:\d+/)?([^|]+)\|(.+)$')
        if ($k.Success) { $seen["$($k.Groups[2].Value)|$($k.Groups[3].Value)"] += @([datetime]$k.Groups[1].Value) }
    }
    $from = $Now.AddDays(-$LookbackDays).ToString('yyyy-MM-dd')
    $html = (Get-Page '/history').Data.html
    $rows = [regex]::Matches($html, '<tr><td>(\d{4}-\d{2}-\d{2}) \S (.*?)</td>(<td>.*?</td><td>.*?</td><td>.*?</td>)</tr>')
    if ($rows.Count -eq 0) { throw 'The history page shows no picks: the site is failing or its format changed.' }
    Write-Host "Results: read $($rows.Count) picks from the history page."

    $items = @()
    for ($n = $rows.Count - 1; $n -ge 0; $n--) {
        $g = $rows[$n].Groups
        $date = $g[1].Value
        if ($date -lt $from) { continue }
        $name = ((ConvertFrom-Html $g[2].Value) -split " $Dot ")[0]
        foreach ($s in (Get-Settlements "<tr><td></td>$($g[3].Value)</tr>")) {
            $units = switch ($s.Result) { 'Won' { $s.OddsValue - 1 } 'Lost' { -1.0 } 'Void' { 0.0 } default { $null } }
            if ($null -eq $units) { continue }
            $slug = Get-Slug $name; $id = "$slug|$($s.Pick)"; $day = [datetime]$date
            if ($seen[$id] | Where-Object { [Math]::Abs(($_ - $day).TotalDays) -le 4 }) { continue }
            $seen[$id] += @($day)
            $items += [pscustomobject]@{ Match = $name; Pick = ConvertTo-English $s.Pick; Odds = $s.Odds; Units = [double]$units; Result = $s.Result; Key = "/partido/$date/$slug|$($s.Pick)" }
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
            "<a href=""$Site/?lang=en&amp;utm_source=telegram&amp;utm_medium=social&amp;utm_campaign=results"">Full track record at bestbets.pro</a>", '', $Footer) -join "`n"
        Publish-Message 'Results' $text @($part | ForEach-Object { & $rowOf $_ })
    }
}

function Publish-Weekly($HomeHtml) {
    if (-not (Test-WeeklyDay)) { return }
    $state = @(Read-State)
    if ($Live -and (Test-Posted $state 'weekly')) { return }
    $s = Get-WeeklyStats $state $HomeHtml
    if (-not $s) { return }
    $text = @("$Chart <b>WEEKLY RECAP</b>", '', "Settled in the last 7 days: $($s.Won) won, $($s.Lost) lost", "Units: <b>$(Format-Signed $s.Units)u</b>", '',
        "All time: $($s.Picks) picks, $($s.WinRate) hit rate, $($s.Roi) ROI",
        "<a href=""$Site/?lang=en&amp;utm_source=telegram&amp;utm_medium=social&amp;utm_campaign=weekly"">See every pick at bestbets.pro</a>", '',
        'Past results do not guarantee future results.', $Footer) -join "`n"
    Publish-Message 'Weekly recap' $text @(New-Row 'weekly' $Today)
}

# ---------- Instagram cards ----------

$Green = '#00ff87'; $Font = "font-family=""DejaVu Sans, Arial, sans-serif"""

function ConvertTo-Xml([string]$Text) { (ConvertTo-Safe $Text).Replace('"', '&quot;') }

# Largest font size (up to $Max) that fits $Text in $Width pixels. DejaVu Sans, used on GitHub, is wide: bold ~0.72 em per character, regular ~0.62.
function Get-FitSize([string]$Text, [int]$Width, [int]$Max, [double]$Em = 0.72) { [Math]::Min($Max, [int]($Width / ($Em * [Math]::Max(1, $Text.Length)))) }

function New-Text([int]$X, [int]$Y, [int]$Size, [string]$Fill, [string]$Text, [string]$Extra = '') {
    "<text x=""$X"" y=""$Y"" $Font font-size=""$Size"" fill=""$Fill"" $Extra>$(ConvertTo-Xml $Text)</text>"
}

$Disclaimer = "18+ $Dot Bet responsibly $Dot Past results do not guarantee future results"

function New-Card([string[]]$Body) {
    @(
        '<svg xmlns="http://www.w3.org/2000/svg" width="1080" height="1350" viewBox="0 0 1080 1350">'
        '<rect width="1080" height="1350" fill="#0a0a0a"/>'
        "<rect width=""1080"" height=""14"" fill=""$Green""/>"
        "<text x=""80"" y=""150"" $Font font-size=""60"" font-weight=""bold"" fill=""#ffffff"" letter-spacing=""4"">BEST<tspan fill=""$Green"">BETS</tspan></text>"
    ) + $Body + @(
        (New-Text 80 1150 34 '#ffffff' 'Full analysis and audited track record')
        (New-Text 80 1205 40 $Green 'bestbets.pro' 'font-weight="bold"')
        "<line x1=""80"" y1=""1250"" x2=""1000"" y2=""1250"" stroke=""#262626"" stroke-width=""2""/>"
        (New-Text 80 1300 (Get-FitSize $Disclaimer 920 26 0.6) '#8a8a8a' $Disclaimer)
        '</svg>'
    ) -join "`n"
}

function New-PickCard($P) {
    $teams = $P.Match -split '\s+vs\.?\s+', 2
    if ($teams.Count -lt 2) { $teams = @($P.Match, '') }
    $teamSize = [Math]::Min((Get-FitSize $teams[0] 920 100), (Get-FitSize $teams[1] 920 100))
    $odds = if ($P.Odds) { "@ $($P.Odds)" } else { '' }
    $when = "$($P.League) $Dot " + $P.Kickoff.ToString('ddd d MMM, HH:mm', $Inv) + ' UTC'
    New-Card @(
        (New-Text 80 265 40 $Green 'FREE PICK OF THE DAY' 'font-weight="bold" letter-spacing="3"')
        (New-Text 80 330 (Get-FitSize $when 920 32 0.6) '#9a9a9a' $when)
        "<line x1=""80"" y1=""385"" x2=""1000"" y2=""385"" stroke=""#262626"" stroke-width=""2""/>"
        (New-Text 80 525 $teamSize '#ffffff' $teams[0] 'font-weight="bold"')
        (New-Text 80 605 40 '#6a6a6a' 'vs')
        (New-Text 80 715 $teamSize '#ffffff' $teams[1] 'font-weight="bold"')
        "<rect x=""80"" y=""790"" width=""920"" height=""230"" rx=""28"" fill=""$Green""/>"
        (New-Text 125 860 32 '#0a0a0a' 'OUR PICK' 'font-weight="bold" letter-spacing="3"')
        (New-Text 955 860 48 '#0a0a0a' $odds 'font-weight="bold" text-anchor="end"')
        (New-Text 125 975 (Get-FitSize $P.Pick 830 84) '#0a0a0a' $P.Pick 'font-weight="bold"')
    )
}

function New-WeeklyCard($S) {
    $color = if ($S.Units -lt 0) { '#ff5a5a' } else { $Green }
    $allTime = "All time: $($S.Picks) picks $Dot $($S.WinRate) hit rate $Dot $($S.Roi) ROI"
    New-Card @(
        (New-Text 80 265 40 $Green 'WEEKLY RECAP' 'font-weight="bold" letter-spacing="3"')
        (New-Text 80 330 32 '#9a9a9a' $S.Range)
        "<line x1=""80"" y1=""385"" x2=""1000"" y2=""385"" stroke=""#262626"" stroke-width=""2""/>"
        (New-Text 80 540 120 '#ffffff' "$($S.Won) W  $Dot  $($S.Lost) L" 'font-weight="bold"')
        (New-Text 80 610 34 '#9a9a9a' 'Picks settled in the last 7 days')
        (New-Text 80 790 140 $color "$(Format-Signed $S.Units)u" 'font-weight="bold"')
        (New-Text 80 860 34 '#9a9a9a' 'Units won or lost this week')
        "<rect x=""80"" y=""930"" width=""920"" height=""130"" rx=""24"" fill=""#161616"" stroke=""#262626"" stroke-width=""2""/>"
        (New-Text 120 1010 (Get-FitSize $allTime 840 36 0.6) '#ffffff' $allTime)
    )
}

function Get-Hashtag([string]$Text) { '#' + (($Text -replace '[^\p{L}\p{Nd}]', '').ToLowerInvariant()) }

function Add-IgPost([string]$Kind, [string]$Key, [string]$Name, [string]$Svg, [string]$Caption, [string]$Title) {
    New-Item -ItemType Directory -Force $IgDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $IgDir "$Name.svg"), $Svg, (New-Object Text.UTF8Encoding $false))
    $pendingFile = Join-Path $IgDir 'pending.tsv'
    $capFile = "$Name.txt"
    [IO.File]::WriteAllText((Join-Path $IgDir $capFile), $Caption, (New-Object Text.UTF8Encoding $false))
    [IO.File]::AppendAllLines($pendingFile, [string[]]@(($Kind, $Key, "$Name.jpg", $capFile) -join $Tab), (New-Object Text.UTF8Encoding $false))
    Write-Host "----- Instagram: $Title -----"; Write-Host $Caption; Write-Host ''
    Write-Summary "Instagram: $Title" $Caption
}

function Invoke-IgPrepare {
    $state = @(Read-State)
    $homeHtml = (Get-Page '/').Data.html
    if (-not ($Live -and (Test-Posted $state 'igpick'))) {
        $p = Get-FreePick $homeHtml
        if ($p -and $Live -and (Test-Repeated $state 'igpick' $p.Path)) { Write-Host 'Instagram pick: this match was already posted.'; $p = $null }
        if ($p) {
            $odds = if ($p.Odds) { " @ $($p.Odds)" } else { '' }
            $caption = @(
                "$Ball Free pick of the day$($p.Note)", ''
                $p.Match
                ("$($p.League) $Dot " + $p.Kickoff.ToString('ddd d MMM, HH:mm', $Inv) + ' UTC')
                "$Target $($p.Pick)$odds", ''
                'Full analysis and our public, audited track record (losses included): link in bio.', ''
                '18+ | Bet responsibly. Past results do not guarantee future results.', ''
                "#football #footballpredictions #soccer $(Get-Hashtag $p.League)"
            ) -join "`n"
            Add-IgPost 'igpick' $p.Path "$Today-pick" (New-PickCard $p) $caption 'free pick'
            if (-not $Live) {
                # Test mode only: a card with very long names, to check that text never overflows.
                $long = $p.PSObject.Copy(); $long.Match = 'Borussia Monchengladbach vs Wolverhampton Wanderers'
                $long.League = 'UEFA Europa Conference League'; $long.Pick = 'Both teams to score: No'
                [IO.File]::WriteAllText((Join-Path $IgDir 'sample-long-names.svg'), (New-PickCard $long), (New-Object Text.UTF8Encoding $false))
            }
        }
    } else { Write-Host 'Instagram pick: already posted today.' }

    if ((Test-WeeklyDay) -and -not ($Live -and (Test-Posted $state 'igweekly'))) {
        $s = Get-WeeklyStats $state $homeHtml
        if ($s) {
            $caption = @(
                "$Chart Weekly recap $Dot $($s.Range)", ''
                "$($s.Won) won, $($s.Lost) lost $Dot $(Format-Signed $s.Units) units"
                "All time: $($s.Picks) picks, $($s.WinRate) hit rate, $($s.Roi) ROI", ''
                'Every pick is logged before kickoff. Full record: link in bio.', ''
                '18+ | Bet responsibly. Past results do not guarantee future results.', ''
                '#football #footballpredictions #soccer'
            ) -join "`n"
            Add-IgPost 'igweekly' $Today "$Today-weekly" (New-WeeklyCard $s) $caption 'weekly recap'
        }
    }
}

# ---------- Instagram publishing ----------

# Calls the Graph API without ever printing the token.
function Invoke-Graph([string]$Method, [string]$Path, [hashtable]$Fields = @{}) {
    $Fields['access_token'] = $env:IG_ACCESS_TOKEN
    $form = New-Object 'System.Collections.Generic.Dictionary[string,string]'
    foreach ($k in $Fields.Keys) { $form[$k] = [string]$Fields[$k] }
    try {
        if ($Method -eq 'GET') {
            $query = ($form.GetEnumerator() | ForEach-Object { $_.Key + '=' + [Uri]::EscapeDataString($_.Value) }) -join '&'
            $r = $Http.GetAsync("$Graph/$Path`?$query").GetAwaiter().GetResult()
        } else {
            $r = $Http.PostAsync("$Graph/$Path", (New-Object System.Net.Http.FormUrlEncodedContent($form))).GetAwaiter().GetResult()
        }
    } catch { throw "Instagram could not be reached ($Path)." }
    $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    if (-not $r.IsSuccessStatusCode) {
        $msg = [regex]::Match($body, '"message":"([^"]*)"').Groups[1].Value
        throw "Instagram rejected the request ($Path): $msg"
    }
    $body | ConvertFrom-Json
}

function Wait-Url([string]$Url) {
    for ($i = 1; $i -le 12; $i++) {
        try {
            $r = $Http.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            if ($r.IsSuccessStatusCode) { return }
        } catch { }
        Start-Sleep -Seconds 5
    }
    throw "The image is not online yet: $Url"
}

function Invoke-IgPublish {
    if (-not $env:IG_ACCESS_TOKEN -or -not $env:IG_USER_ID) { throw 'Missing IG_ACCESS_TOKEN or IG_USER_ID.' }
    $me = Invoke-Graph 'GET' $env:IG_USER_ID @{ fields = 'username' }
    Write-Host "Instagram key works for @$($me.username)."
    $pendingFile = Join-Path $IgDir 'pending.tsv'
    if (-not (Test-Path $pendingFile)) { Write-Host 'Instagram: nothing to post.'; return }
    $items = @([IO.File]::ReadAllLines($pendingFile, [Text.Encoding]::UTF8) | Where-Object { $_ })
    if (-not $Live) { Write-Host "Instagram: TEST mode, $($items.Count) post(s) prepared and not published."; return }
    if (-not $env:IMAGE_BASE) { throw 'Missing IMAGE_BASE.' }

    $failed = $false
    foreach ($line in $items) {
        $kind, $key, $file, $capFile = $line.Split([char]9)
        try {
            $url = $env:IMAGE_BASE + $file
            Wait-Url $url
            $caption = [IO.File]::ReadAllText((Join-Path $IgDir $capFile), [Text.Encoding]::UTF8)
            $container = Invoke-Graph 'POST' "$($env:IG_USER_ID)/media" @{ image_url = $url; caption = $caption }
            $status = ''
            for ($i = 1; $i -le 24 -and $status -ne 'FINISHED'; $i++) {
                Start-Sleep -Seconds 5
                $status = (Invoke-Graph 'GET' $container.id @{ fields = 'status_code' }).status_code
                if ($status -eq 'ERROR' -or $status -eq 'EXPIRED') { throw "Instagram could not process the image ($status)." }
            }
            if ($status -ne 'FINISHED') { throw 'Instagram took too long to process the image.' }
            $post = Invoke-Graph 'POST' "$($env:IG_USER_ID)/media_publish" @{ creation_id = $container.id }
            Add-State @(New-Row $kind $key $post.id)
            Write-Host "Instagram: published $file."
        } catch { $failed = $true; Write-Host "ERROR: $($_.Exception.Message)" }
    }
    if ($failed) { exit 1 }
}

# ---------- Run ----------

if ($Mode -eq 'ig-prepare') { Invoke-IgPrepare; return }
if ($Mode -eq 'ig-publish') { Invoke-IgPublish; return }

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
