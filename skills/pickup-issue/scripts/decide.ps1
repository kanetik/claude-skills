function Get-PickupStateDir { Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'pickup-issue' }

function Read-RateLimits([string] $StateDir) {
    try { Get-Content -LiteralPath (Join-Path $StateDir 'usage.json') -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $null }
}

function ConvertFrom-RateLimitEvent([string[]] $Lines) {
    $line = $Lines | Where-Object { $_ -match '"type"\s*:\s*"rate_limit_event"' } | Select-Object -Last 1
    if (-not $line) { return $null }
    $windows = try { ($line | ConvertFrom-Json).rate_limit_info.unifiedWindows } catch { $null }
    if (-not $windows) { return $null }
    $out = [ordered]@{}
    foreach ($w in $windows.PSObject.Properties) { $out[$w.Name] = [ordered]@{ used_percentage = [math]::Round([double]$w.Value.utilization * 100); resets_at = $w.Value.resetsAt } }
    [pscustomobject]$out
}

# The status line writes usage.json only while an interactive session is open, so an unattended
# night would otherwise judge usage by whatever it read last.
function Update-RateLimits([string] $StateDir, [datetime] $Now, [timespan] $MaxAge = [TimeSpan]::FromMinutes(10),
    [scriptblock] $Fetch = {
        if (-not (Get-Command claude -CommandType Application -ErrorAction SilentlyContinue)) { return }
        'Reply with: ok' | claude -p --model haiku --output-format stream-json --verbose --strict-mcp-config '--tools=' 2>$null
    }) {
    $file = Join-Path $StateDir 'usage.json'
    $item = Get-Item -LiteralPath $file -ErrorAction SilentlyContinue
    if ($env:PICKUP_USAGE_REFRESH -eq 'off' -or ($item -and ($Now - $item.LastWriteTime) -lt $MaxAge)) { return }
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    # Run from the state folder so no project's hooks or instructions load.
    Push-Location $StateDir
    try { $rl = ConvertFrom-RateLimitEvent (& $Fetch) } catch { $rl = $null } finally { Pop-Location }
    if (-not $rl) { return }
    # The event can leave a window out while it is in use (seen with five_hour), so a window it omits keeps its saved
    # reading, marked carried because that reading is no longer current; one already past its reset is dropped.
    $saved = Read-RateLimits $StateDir
    $epoch = [DateTimeOffset]::new($Now).ToUnixTimeSeconds()
    if ($saved) {
        foreach ($w in $saved.PSObject.Properties) {
            if ($rl.PSObject.Properties[$w.Name] -or $null -eq $w.Value) { continue }
            $resets = $w.Value.PSObject.Properties['resets_at']
            if ($resets -and [double]$resets.Value -le $epoch) { continue }
            $w.Value | Add-Member -NotePropertyName carried -NotePropertyValue $true -Force
            $rl | Add-Member -NotePropertyName $w.Name -NotePropertyValue $w.Value
        }
    }
    $rl | ConvertTo-Json -Compress | Set-Content -LiteralPath $file
}

# Checks the saved reading first, so a launch it already holds spends no refresh call.
function Get-UsageHold([string] $StateDir, [datetime] $Now, [timespan] $MaxAge = [TimeSpan]::FromMinutes(10), [switch] $Launch) {
    $hold = Get-QuotaHold -Now $Now -RateLimits (Read-RateLimits $StateDir)
    if ($hold) { return $hold }
    Update-RateLimits $StateDir $Now $MaxAge
    $rl = Read-RateLimits $StateDir
    $hold = Get-QuotaHold -Now $Now -RateLimits $rl
    if ($hold) { return $hold }
    # The burn spends up to the reserve, so it stops rather than trust a reading it could not refresh.
    $item = Get-Item -LiteralPath (Join-Path $StateDir 'usage.json') -ErrorAction SilentlyContinue
    if ((Test-BurnWindow $Now $rl) -and ($Now - $item.LastWriteTime) -ge $MaxAge) { return 'usage reading could not be refreshed in the burn window' }
    # A five-hour reading the refresh did not carry is unknown, not zero, once a pickup has run inside the window.
    # Only a new launch checks this: a running pickup's own launch is always recent, so its checkpoints would stop it.
    if (-not $Launch) { return $null }
    $five = if ($rl) { $rl.PSObject.Properties['five_hour'] }
    $unread = -not $five -or $null -eq $five.Value -or $five.Value.PSObject.Properties['carried']
    $recent = Get-ChildItem -LiteralPath $StateDir -Filter '*.last-launch' -ErrorAction SilentlyContinue | Where-Object {
        $at = try { [datetime]::Parse((Get-Content -LiteralPath $_.FullName -Raw).Trim()) } catch { $null }
        $at -and ($Now - $at) -lt [TimeSpan]::FromHours(5)
    }
    if ((Test-BurnWindow $Now $rl) -and $unread -and $recent) { return 'five-hour usage not refreshed since a recent launch in the burn window' }
    $null
}

function Test-BurnWindow([datetime] $Now, $RateLimits, [int] $Hours = 18) {
    $w = if ($RateLimits) { $RateLimits.PSObject.Properties['seven_day'] }
    if (-not $w -or $null -eq $w.Value -or -not $w.Value.PSObject.Properties['resets_at']) { return $false }
    $left = [double]$w.Value.resets_at - [DateTimeOffset]::new($Now).ToUnixTimeSeconds()
    $left -gt 0 -and $left -le $Hours * 3600
}

function Test-PickupRunning([string] $AgentsJson, [string] $Name) {
    $sessions = try { @($AgentsJson | ConvertFrom-Json) } catch { @() }
    $pattern = '^' + [regex]::Escape("$Name ") + '.*\((nightly|agent-go|burn), [A-Z][a-z]{2} \d{1,2} \d\d:\d\d\)$'
    # Only `working` is live: `done`, `failed` and `blocked` sessions stay listed after they stop, and would hold the burn for good.
    [bool]($sessions | Where-Object { $_.PSObject.Properties['name'] -and $_.name -match $pattern -and $_.PSObject.Properties['state'] -and $_.state -eq 'working' })
}

function Get-LaunchReason {
    param(
        [Parameter(Mandatory)][datetime] $Now,
        [Parameter(Mandatory)][timespan] $NightlyAt,
        [string] $LastNightlyDate,
        [Nullable[datetime]] $LastLaunch,
        [timespan] $Guard = [TimeSpan]::FromMinutes(30),
        [Parameter(Mandatory)][scriptblock] $HasGoIssue,
        [switch] $Burn,
        [scriptblock] $PickupRunning = { $false }
    )
    if ($null -ne $LastLaunch -and ($Now - $LastLaunch) -lt $Guard) { return $null }
    # In the burn window a new run starts whenever the last one has ended, in place of the nightly run.
    if ($Burn -and -not (& $PickupRunning)) { return 'burn' }
    if (-not $Burn -and $Now.TimeOfDay -ge $NightlyAt -and $LastNightlyDate -ne $Now.ToString('yyyy-MM-dd')) { return 'nightly' }
    if (& $HasGoIssue) { return 'go' }
    $null
}

function Resolve-Launch {
    param(
        [Parameter(Mandatory)][datetime] $Now,
        [Parameter(Mandatory)][string] $StateDir,
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][timespan] $NightlyAt,
        [Parameter(Mandatory)][scriptblock] $HasGoIssue,
        [scriptblock] $PickupRunning = { $false }
    )
    $launchStamp = Join-Path $StateDir "$Name.last-launch"
    $nightlyStamp = Join-Path $StateDir "$Name.last-nightly"
    $lastLaunch = try { [datetime]::Parse((Get-Content -LiteralPath $launchStamp -Raw -ErrorAction Stop).Trim()) } catch { $null }
    $lastNightly = try { (Get-Content -LiteralPath $nightlyStamp -Raw -ErrorAction Stop).Trim() } catch { '' }
    $burn = Test-BurnWindow $Now (Read-RateLimits $StateDir)
    # The burn stands in for every nightly run inside its window, launched or held, so the reset itself does not start one.
    # Before today's nightly time the window has not reached it yet: a reset that comes first leaves that nightly to the new week.
    if ($burn -and $Now.TimeOfDay -ge $NightlyAt) {
        New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
        Set-Content -LiteralPath $nightlyStamp -Value ($Now.ToString('yyyy-MM-dd'))
    }
    $reason = Get-LaunchReason -Now $Now -NightlyAt $NightlyAt -LastNightlyDate $lastNightly -LastLaunch $lastLaunch -HasGoIssue $HasGoIssue -Burn:$burn -PickupRunning $PickupRunning
    if (-not $reason) { return $null }
    if (Get-UsageHold $StateDir $Now -Launch) { return $null }
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    Set-Content -LiteralPath $launchStamp -Value ($Now.ToString('o'))
    $reason
}

function Complete-Launch {
    param(
        [Parameter(Mandatory)][datetime] $Now,
        [Parameter(Mandatory)][string] $StateDir,
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][string] $Reason
    )
    if ($Reason -eq 'nightly') { Set-Content -LiteralPath (Join-Path $StateDir "$Name.last-nightly") -Value ($Now.ToString('yyyy-MM-dd')) }
}

function Test-SessionStarted([string] $AgentsJson, [string] $SessionName) {
    $sessions = try { @($AgentsJson | ConvertFrom-Json) } catch { @() }
    [bool]($sessions | Where-Object { $_.PSObject.Properties['name'] -and $_.name -eq $SessionName })
}

function Get-LaunchFailureHint([string] $Output) {
    if ($Output -match 'reach the background service') { 'An elevated process probably owns the Claude background service; see "Unattended runs" in the pickup-issue SKILL.md.' }
}

function Get-SessionName([string] $Name, [string] $Reason, [datetime] $Now, $Chosen) {
    $label = if ($Reason -eq 'go') { 'agent-go' } else { $Reason }
    $subject = if ($Chosen) { "#$($Chosen.Number) $($Chosen.Title)" } else { 'pickup' }
    "$Name $subject ($label, $($Now.ToString('MMM d HH:mm', [cultureinfo]::InvariantCulture)))"
}

function Read-ChosenIssue([string[]] $Lines) {
    $line = $Lines | Where-Object { $_ -match '^\s*PICKUP\s+(none|cleanup|#?\d{1,9}\s+\S.*)\s*$' } | Select-Object -Last 1
    if (-not $line -or $line -match '^\s*PICKUP\s+cleanup') { return $null }
    if ($line -match '^\s*PICKUP\s+none') { return [pscustomobject]@{ Number = 0; Title = '' } }
    $null = $line -match '^\s*PICKUP\s+#?(\d{1,9})\s+(.+?)\s*$'
    # Model-written from outside issue text.
    $title = (($Matches[2] -replace '[^\p{L}\p{N} \-]', ' ') -replace '\s+', ' ').Trim()
    if ($title.Length -gt 40) { $title = $title.Substring(0, 40).Trim() }
    [pscustomobject]@{ Number = [int]$Matches[1]; Title = $title }
}

function Get-FiveHourCap([datetime] $Now, [int] $Workday = 30, [int] $Otherwise = 50) {
    $weekday = $Now.DayOfWeek -notin 'Saturday', 'Sunday'
    if ($weekday -and $Now.Hour -ge 1 -and $Now.Hour -lt 18) { $Workday } else { $Otherwise }
}

function Get-QuotaHold {
    param(
        [Parameter(Mandatory)][datetime] $Now,
        $RateLimits,
        [int] $WeeklyCap = 70,
        [int] $BurnFiveHourCap = 75,
        [int] $BurnWeeklyCap = 90
    )
    if ($null -eq $RateLimits) { return $null }
    $epoch = [DateTimeOffset]::new($Now).ToUnixTimeSeconds()
    # The burn caps spend what the week would otherwise lose, keeping the rest for the owner.
    $caps = if (Test-BurnWindow $Now $RateLimits) { @{ five_hour = $BurnFiveHourCap; seven_day = $BurnWeeklyCap } } else { @{ five_hour = (Get-FiveHourCap $Now); seven_day = $WeeklyCap } }
    foreach ($window in 'five_hour', 'seven_day') {
        $w = $RateLimits.PSObject.Properties[$window]
        if (-not $w -or $null -eq $w.Value) { continue }
        $resets = $w.Value.PSObject.Properties['resets_at']
        if ($resets -and [double]$resets.Value -le $epoch) { continue }
        $used = $w.Value.PSObject.Properties['used_percentage']
        if ($used -and [double]$used.Value -ge $caps[$window]) { return "$window at $([double]$used.Value)% (cap $($caps[$window])%)" }
    }
    $null
}
