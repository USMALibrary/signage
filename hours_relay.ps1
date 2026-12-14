<#
Fetches library hours from LibCal and pushes them to the data branch.

Replaces the "Fetch Library Hours" GitHub Actions workflow. That workflow was
scheduled '*/15 * * * *' but GitHub honoured roughly two runs a day: on
2026-12-14 the run list showed ages of 11 hours, 1 day, 2 days, 2 days, 3 days
against an expected 96 runs/day. Every run that did fire succeeded, so nothing
ever failed loudly; hours edited in LibCal simply took up to half a day to
reach the signs. During TEE week that meant the sign advertised Saturday as
Closed after the hours had already been extended.

The relays on this laptop logged 147 (PaperCut) and 98 (visitor) commits in the
same 24 hours with no drops, so the fetch moves here for a deterministic
cadence.

All git work goes through feed_git.ps1, which handles stale locks, stuck
rebases, cross-feed mutual exclusion, timeouts and logging.

IMPORTANT - single writer only. The GitHub Actions schedule must be disabled
before this is scheduled. Both writers emit different JSON formatting for the
same data (this script preserves LibCal's bytes; the workflow re-serialises via
python), so running both makes each see the other's output as a change and the
two fight, committing on every pass.

Setup:
  1. Use the existing data-branch clone the other feeds push from.
  2. Make sure this script and feed_git.ps1 sit at the clone root.
  3. Schedule every 15 minutes via run-hidden-hours.vbs, running only when the
     user is logged on, matching the other feeds.

No OneDrive freshness probe here: the source is LibCal over HTTPS, not a synced
folder, so a failed fetch fails loudly on its own.
#>
param(
    [string]$RepoPath = $PSScriptRoot,
    [string]$TodayUrl  = 'https://usma.libcal.com/api_hours_today.php?iid=4846&lid=0&format=json&systemTime=0',
    [string]$WeeklyUrl = 'https://usma.libcal.com/api_hours_grid.php?iid=4846&lid=0&format=json&weeks=1&systemTime=0',

    # Rewrite on any content change, and otherwise at most this often, so
    # fetched_at stays a usable liveness signal for the signs without
    # committing on all 96 runs a day.
    [int]$HeartbeatHours = 3
)

. (Join-Path $PSScriptRoot 'feed_git.ps1')

# PowerShell 5.1 still negotiates TLS 1.0 by default against some hosts.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

function Get-LibCalJson {
    param([string]$Url, [string]$Label)

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 30
            $text = $r.Content
            if ($text -is [byte[]]) { $text = [Text.Encoding]::UTF8.GetString($text) }
            $text = $text.Trim()

            # Guard: an error page, a login redirect or a truncated response
            # must never overwrite a known-good feed.
            if (-not $text.StartsWith('{'))  { throw "response is not a JSON object" }
            if ($text -notmatch '"locations"') { throw "no locations in response" }
            return $text
        } catch {
            if ($attempt -eq 3) {
                Exit-Feed -Code 1 -Result 'error' -Detail "$Label fetch failed after 3 attempts: $($_.Exception.Message)"
            }
            Start-Sleep -Seconds 5
        }
    }
}

# fetched_at is written as the FIRST key so this regex can strip it back off
# for comparison. Keep the two in step if the shape ever changes.
function Remove-Stamp {
    param([string]$Json)
    return ($Json -replace '^\{\s*"fetched_at"\s*:\s*"[^"]*"\s*,', '{').Trim()
}

function Get-StoredStamp {
    param([string]$Json)
    if ($Json -match '"fetched_at"\s*:\s*"([^"]*)"') { return $Matches[1] }
    return $null
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    # Set-Content -Encoding utf8 emits a BOM on PS 5.1, which is harmless to the
    # signs but breaks naive parsers (see kiosk-requests.json).
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

Start-Feed -Name 'hours' -RepoPath $RepoPath

# Phase 1: fetch and validate BOTH payloads before writing either, so a failure
# on the second cannot leave the first rewritten.
$payloads = @{
    'hours-today'  = Get-LibCalJson -Url $TodayUrl  -Label 'hours-today'
    'hours-weekly' = Get-LibCalJson -Url $WeeklyUrl -Label 'hours-weekly'
}

Invoke-GitOrFail -Arguments @('pull', '--rebase', 'origin', 'data') | Out-Null

# Phase 2: write.
$written = @()
foreach ($name in @('hours-today', 'hours-weekly')) {
    $fresh = $payloads[$name]
    $path  = Join-Path $RepoPath ("data\{0}.json" -f $name)

    $current = ''
    if (Test-Path -LiteralPath $path) {
        $current = (Get-Content -LiteralPath $path -Raw)
        if ($null -eq $current) { $current = '' }
    }

    $contentChanged = (Remove-Stamp $current) -ne $fresh

    $due = $true
    $stored = Get-StoredStamp $current
    if ($stored) {
        try {
            $prev = [datetime]::ParseExact($stored, 'yyyy-MM-ddTHH:mm:ssZ',
                        [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::AssumeUniversal -bor
                        [Globalization.DateTimeStyles]::AdjustToUniversal)
            $due = ((Get-Date).ToUniversalTime() - $prev).TotalHours -ge $HeartbeatHours
        } catch {
            $due = $true
        }
    }

    if (-not ($contentChanged -or $due)) { continue }

    # Prepend rather than parse and re-serialise: ConvertTo-Json on PS 5.1
    # mangles nesting past -Depth 2 and would reorder LibCal's payload.
    $stamped = '{"fetched_at":"' + $stamp + '",' + $fresh.Substring(1)
    Write-Utf8NoBom -Path $path -Text $stamped
    $written += "${name}(changed=$contentChanged,heartbeat=$due)"
}

if ($written.Count -eq 0) {
    Exit-Feed -Code 0 -Result 'nochange'
}

Invoke-GitOrFail -Arguments @('add', 'data/hours-today.json', 'data/hours-weekly.json') | Out-Null

if ((Invoke-Git -Arguments @('diff', '--cached', '--quiet')).ExitCode -eq 0) {
    Exit-Feed -Code 0 -Result 'nochange'
}

Invoke-GitOrFail -Arguments @('commit', '-m', "Update hours data $(Get-Date -Format 'yyyy-MM-dd HH:mm')") | Out-Null

Invoke-FeedPush

$hash = (Invoke-Git -Arguments @('rev-parse', '--short', 'HEAD')).Output.Trim()
Exit-Feed -Code 0 -Result 'pushed' -Detail "$hash $($written -join ' ')"
