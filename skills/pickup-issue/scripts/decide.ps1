function Get-PickupStateDir([string] $OS = (Get-ThisMachineOS)) {
    # Spelled out on macOS: .NET's LocalApplicationData there moved between versions (~/.local/share, then Application Support).
    if ($OS -eq 'macOS') { Join-Path $HOME 'Library/Application Support/pickup-issue' }
    else { Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'pickup-issue' }
}

function Start-PollWatchdog([timespan] $After) {
    # A timer thread has no runspace to run a script block, so the callback is compiled C#.
    if (-not ('PickupWatchdog' -as [type])) {
        Add-Type -TypeDefinition @'
public static class PickupWatchdog {
    static System.Threading.Timer timer;
    public static void Arm(System.TimeSpan after) {
        timer = new System.Threading.Timer(_ => {
            System.Console.Error.WriteLine("pickup poll still running after " + after + "; ended so the next poll can run.");
            // The hang is usually in a child (gh, claude), which would outlive this exit; a session claude --bg
            // started belongs to the background service, not to this process, so it is not among them.
            foreach (var signal in new[] { "-TERM", "-KILL" }) {
                try { System.Diagnostics.Process.Start("pkill", signal + " -P " + System.Environment.ProcessId).WaitForExit(5000); } catch { }
                System.Threading.Thread.Sleep(5000);
            }
            System.Environment.Exit(124);
        }, null, after, System.Threading.Timeout.InfiniteTimeSpan);
    }
}
'@
    }
    [PickupWatchdog]::Arm($After)
}

# The folder name as it is: mapping characters away would give two checkouts one label, and the second registration would replace the first.
function Get-LaunchdLabel([string] $Name) { "pickup-issue.$Name" }

function Get-LaunchdPlist([string] $Label, [string[]] $Arguments, [string] $WorkingDirectory, [int] $IntervalSeconds, [string] $Path, [string] $Log, [string] $DotnetRoot) {
    $x = { [Security.SecurityElement]::Escape([string]$args[0]) }
    $argXml = ($Arguments | ForEach-Object { "        <string>$(& $x $_)</string>" }) -join "`n"
    # PATH: launchd hands agents a bare system PATH, so claude, gh and git resolve only from the registering shell's.
    # DOTNET_ROOT: Homebrew's pwsh is a wrapper that sets it; the binary the job runs cannot find .NET without it.
    $dotnet = if ($DotnetRoot) { "`n        <key>DOTNET_ROOT</key>`n        <string>$(& $x $DotnetRoot)</string>" } else { '' }
    # AbandonProcessGroup: launchd otherwise kills what the poll leaves running when it exits, which can be the session it just started.
    @"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$(& $x $Label)</string>
    <key>ProgramArguments</key>
    <array>
$argXml
    </array>
    <key>WorkingDirectory</key>
    <string>$(& $x $WorkingDirectory)</string>
    <key>StartInterval</key>
    <integer>$IntervalSeconds</integer>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>$(& $x $Path)</string>$dotnet
    </dict>
    <key>AbandonProcessGroup</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$(& $x $Log)</string>
    <key>StandardErrorPath</key>
    <string>$(& $x $Log)</string>
</dict>
</plist>
"@
}

function Read-RateLimits([string] $StateDir) {
    try { Get-Content -LiteralPath (Join-Path $StateDir 'usage.json') -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $null }
}

function ConvertFrom-RateLimitEvent([string[]] $Lines) {
    $line = $Lines | Where-Object { $_ -match '"type"\s*:\s*"rate_limit_event"' } | Select-Object -Last 1
    if (-not $line) { return $null }
    $windows = try { ($line | ConvertFrom-Json).rate_limit_info.unifiedWindows } catch { $null }
    if (-not $windows) { return $null }
    $out = [ordered]@{}
    foreach ($w in $windows.PSObject.Properties) {
        # A window without a figure would read as 0%, so it is left out and keeps its saved reading.
        if ($null -eq $w.Value -or $null -eq $w.Value.PSObject.Properties['utilization'] -or $null -eq $w.Value.utilization) { continue }
        $out[$w.Name] = [ordered]@{ used_percentage = [math]::Round([double]$w.Value.utilization * 100); resets_at = $w.Value.resetsAt }
    }
    if (-not $out.Count) { return $null }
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
    # The headless event reports only seven_day, so a five_hour the status line saved is kept until that window resets.
    $saved = Read-RateLimits $StateDir
    $epoch = [DateTimeOffset]::new($Now).ToUnixTimeSeconds()
    if ($saved) {
        foreach ($w in $saved.PSObject.Properties) {
            if ($rl.PSObject.Properties[$w.Name] -or $null -eq $w.Value) { continue }
            $resets = $w.Value.PSObject.Properties['resets_at']
            if ($resets -and [double]$resets.Value -le $epoch) { continue }
            $rl | Add-Member -NotePropertyName $w.Name -NotePropertyValue $w.Value
        }
    }
    $rl | ConvertTo-Json -Compress | Set-Content -LiteralPath $file
}

# Checks the saved reading first, so a launch it already holds spends no refresh call.
function Get-UsageHold([string] $StateDir, [datetime] $Now, [timespan] $MaxAge = [TimeSpan]::FromMinutes(10)) {
    $hold = Get-QuotaHold -Now $Now -RateLimits (Read-RateLimits $StateDir)
    if ($hold) { return $hold }
    Update-RateLimits $StateDir $Now $MaxAge
    $rl = Read-RateLimits $StateDir
    $hold = Get-QuotaHold -Now $Now -RateLimits $rl
    if ($hold) { return $hold }
    # The burn spends up to the reserve, so it stops rather than trust a reading it could not refresh.
    $item = Get-Item -LiteralPath (Join-Path $StateDir 'usage.json') -ErrorAction SilentlyContinue
    if ((Test-BurnWindow $Now $rl) -and ($Now - $item.LastWriteTime) -ge $MaxAge) { return 'usage reading could not be refreshed in the burn window' }
    $null
}

function Test-BurnWindow([datetime] $Now, $RateLimits, [int] $Hours = 18) {
    $w = if ($RateLimits) { $RateLimits.PSObject.Properties['seven_day'] }
    if (-not $w -or $null -eq $w.Value -or -not $w.Value.PSObject.Properties['resets_at']) { return $false }
    $left = [double]$w.Value.resets_at - [DateTimeOffset]::new($Now).ToUnixTimeSeconds()
    $left -gt 0 -and $left -le $Hours * 3600
}

function Test-PickupRunning([string] $AgentsJson, [string] $Name, [datetime] $Now = (Get-Date),
    [string] $Transcripts = (Join-Path ($env:CLAUDE_CONFIG_DIR ?? (Join-Path $HOME '.claude')) 'projects')) {
    # A listing it cannot read counts as running, so a broken listing holds the burn rather than stacking runs.
    $sessions = try { @($AgentsJson | ConvertFrom-Json -ErrorAction Stop) } catch { return $true }
    $pattern = '^' + [regex]::Escape("$Name ") + '.*\((nightly|agent-go|burn), [A-Z][a-z]{2} \d{1,2} \d\d:\d\d\)$'
    [bool]($sessions | Where-Object {
        if (-not ($_.PSObject.Properties['name'] -and $_.name -match $pattern -and $_.PSObject.Properties['state'])) { return $false }
        if ($_.state -eq 'working') { return $true }
        if ($_.state -eq 'failed') { return $false }
        # A pickup waiting on a review-loop wake lists as `done` or `blocked`, like one that has ended, and its process stays alive
        # either way. A waiting one still writes its transcript at every wake, minutes apart, so a recent write means it is alive.
        $log = if ($_.PSObject.Properties['cwd'] -and $_.PSObject.Properties['sessionId']) {
            Get-Item -LiteralPath (Join-Path $Transcripts (($_.cwd -replace '[^A-Za-z0-9]', '-') + '/' + $_.sessionId + '.jsonl')) -ErrorAction SilentlyContinue
        }
        if ($log) { return ($Now - $log.LastWriteTime) -lt [TimeSpan]::FromMinutes(30) }
        # shortcut: with no transcript to read, a session started in the last 4 hours counts; a longer run can get a second beside it.
        $_.PSObject.Properties['startedAt'] -and [double]$_.startedAt -ge [DateTimeOffset]::new($Now.AddHours(-4)).ToUnixTimeMilliseconds()
    })
}

function Get-ThisMachineOS { if ($IsMacOS) { 'macOS' } elseif ($IsLinux) { 'Linux' } else { 'Windows' } }

# The labels in triage-labels.md's "Machine labels" section whose systems leave $OS out.
function Get-OtherMachineLabels([string] $TriageMd, [string] $OS) {
    $in = $false
    foreach ($line in "$TriageMd" -split '\r?\n') {
        if ($line -match '^#+\s') { $in = $line -match '^#+\s+Machine labels\s*$'; continue }
        if (-not $in -or $line -notmatch '^\s*\|\s*`?([^|`]+?)`?\s*\|\s*([^|]+?)\s*(\||$)') { continue }
        $label = $Matches[1]; $systems = @($Matches[2] -split '\s*,\s*')
        # A row naming anything but these three (the header, the separator, systems written as prose) is skipped,
        # so a table the script cannot read leaves the poll counting the issue rather than never counting it.
        if (@($systems | Where-Object { $_ -cnotin 'macOS', 'Windows', 'Linux' }).Count) { continue }
        if ($systems -notcontains $OS) { $label }
    }
}

# Whether any agent-go issue is one this machine can build: an issue only another machine can build
# keeps its agent-go for that machine, so counting it would launch runs here that cannot take it.
function Test-GoIssueHere([object[]] $Issues, [string[]] $OtherMachineLabels) {
    foreach ($i in $Issues) { if (-not @($i.labels | Where-Object { $OtherMachineLabels -contains $_ }).Count) { return $true } }
    $false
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
        [scriptblock] $PickupRunning = { $false },
        [scriptblock] $AssertSignedIn = {}
    )
    $launchStamp = Join-Path $StateDir "$Name.last-launch"
    $nightlyStamp = Join-Path $StateDir "$Name.last-nightly"
    $lastLaunch = try { [datetime]::Parse((Get-Content -LiteralPath $launchStamp -Raw -ErrorAction Stop).Trim()) } catch { $null }
    $lastNightly = try { (Get-Content -LiteralPath $nightlyStamp -Raw -ErrorAction Stop).Trim() } catch { '' }
    $burn = Test-BurnWindow $Now (Read-RateLimits $StateDir)
    # Signed out, the session listing and the usage refresh can both fail and hold the burn, hiding the cause,
    # and the nightly stamp below would mark a night handled that nothing could run.
    if ($burn) { & $AssertSignedIn 'burn window' }
    # A signed-in burn poll stands in for every nightly run inside its window, launched or held, so the reset itself does not start one.
    # Before today's nightly time the window has not reached it yet: a reset that comes first leaves that nightly to the new week.
    if ($burn -and $Now.TimeOfDay -ge $NightlyAt) {
        New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
        Set-Content -LiteralPath $nightlyStamp -Value ($Now.ToString('yyyy-MM-dd'))
    }
    $reason = Get-LaunchReason -Now $Now -NightlyAt $NightlyAt -LastNightlyDate $lastNightly -LastLaunch $lastLaunch -HasGoIssue $HasGoIssue -Burn:$burn -PickupRunning $PickupRunning
    if (-not $reason) { return $null }
    # Before the usage hold, which a signed-out CLI's failed refresh would trip.
    if (-not $burn) { & $AssertSignedIn $reason }
    if (Get-UsageHold $StateDir $Now) { return $null }
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    Set-Content -LiteralPath $launchStamp -Value ($Now.ToString('o'))
    $reason
}

# A signed-out CLI still registers a --bg session, which then dies on its first turn, so a session that appears does not show the CLI can run it.
function Assert-SignedIn($Claude, [string] $StateDir, [string] $Name, [datetime] $Now, [string] $Reason,
    [scriptblock] $Notify = {
        if ($IsMacOS) {
            $out = osascript -e 'display notification "Run claude /login in Terminal to start it again." with title "Issue pickup is signed out"' 2>&1
            if ($LASTEXITCODE) { throw "osascript exit ${LASTEXITCODE}: $out" }
        }
    }) {
    & $Claude auth status *> $null
    $exit = $LASTEXITCODE
    if (-not $exit) { return }
    # Resolve-Launch calls this before it creates the state folder, which a first poll may not have yet.
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    Add-Content -LiteralPath (Join-Path $StateDir "$Name.log") -Value "$($Now.ToString('o')) $Reason NOT SIGNED IN: run 'claude /login' in a terminal; no run starts until then.`n"
    # One stamp for every repo: they share the sign-in, and each polls all day while it is out.
    $stamp = Join-Path $StateDir 'signed-out-notified'
    $today = $Now.ToString('yyyy-MM-dd')
    if ((Get-Content -LiteralPath $stamp -ErrorAction SilentlyContinue) -ne $today) {
        # Stamped only once sent, so a failed notification is tried again on the next poll.
        try { & $Notify; Set-Content -LiteralPath $stamp -Value $today } catch { Write-Warning "sign-in notification failed: $_" }
    }
    throw "claude is not signed in (claude auth status exit $exit). Run 'claude /login'."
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

function Get-LaunchFailureHint([string] $Output, [string] $OS = (Get-ThisMachineOS)) {
    if ($OS -eq 'Windows' -and $Output -match 'reach the background service') { 'An elevated process probably owns the Claude background service; see "Unattended runs" in the pickup-issue SKILL.md.' }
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
