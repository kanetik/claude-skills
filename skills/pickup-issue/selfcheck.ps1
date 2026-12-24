#Requires -Version 7
# Self-check for scripts/pickup.ps1, scripts/quota.ps1 and scripts/decide.ps1. Run it directly: pwsh selfcheck.ps1
# Every pickup.ps1 case uses -DryRun, so nothing is registered and no session starts.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$script = Join-Path $PSScriptRoot 'scripts/pickup.ps1'
$quota = Join-Path $PSScriptRoot 'scripts/quota.ps1'
. (Join-Path $PSScriptRoot 'scripts/decide.ps1')
$fails = 0
# Keeps Update-RateLimits from calling the real claude, so no case spends usage or rewrites the real usage.json.
$env:PICKUP_USAGE_REFRESH = 'off'
function Check([string] $label, [bool] $ok, [string] $detail = '') {
    if ($ok) { "ok   $label" } else { "FAIL $label`n     $detail"; $script:fails++ }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) "pickup-selfcheck-$PID"
$repo = Join-Path $tmp 'demo-repo'
New-Item -ItemType Directory -Force -Path (Join-Path $repo '.git') | Out-Null
try {
    foreach ($f in $script, $quota, (Join-Path $PSScriptRoot 'scripts/decide.ps1')) {
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$errs)
        Check "parses: $(Split-Path -Leaf $f)" ($errs.Count -eq 0) ($errs -join '; ')
    }

    $out = (& $script -RepoDir $repo -Register -NightlyAt '03:00' -DryRun) -join "`n"
    Check 'register makes exactly one task, named after the repo folder' (([regex]::Matches($out, 'register ')).Count -eq 1 -and $out -match 'demo-repo pickup') $out
    Check 'the task carries the nightly time' ($out -match '-NightlyAt 03:00') $out
    $src = Get-Content $script -Raw
    Check 'a due launch checks the CLI sign-in before choosing or launching' ($src.IndexOf('Assert-SignedIn') -gt 0 -and $src.IndexOf('Assert-SignedIn') -lt $src.IndexOf('choose-only') -and $src -match 'Resolve-Launch [^\r\n]*-AssertSignedIn \$assertSignedIn') 'a signed-out CLI registers a session that dies on its first turn'
    Check 'the task is never registered elevated' ((Get-Content $script -Raw) -notmatch 'RunLevel\s+Highest') 'an elevated task runs user-writable scripts with admin rights'

    # macOS: a per-user launchd agent, built here whatever this machine is.
    Check 'macOS state lives in Application Support' ((Get-PickupStateDir 'macOS') -eq (Join-Path $HOME 'Library/Application Support/pickup-issue'))
    Check 'Windows state stays in LocalApplicationData' ((Get-PickupStateDir 'Windows') -eq (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'pickup-issue'))
    Check 'checkouts whose folder names differ only in punctuation get different launchd labels' ((Get-LaunchdLabel 'my app') -ne (Get-LaunchdLabel 'my-app'))
    $pl = [xml](Get-LaunchdPlist 'pickup-issue.demo' @('/opt/pwsh', '-File', '/a&b/pickup.ps1', '-NightlyAt', '03:00') '/repo' 900 '/opt/homebrew/bin:/usr/bin' '/s/demo.launchd.log')
    $kv = @{}; $keys = $pl.DocumentElement.dict.ChildNodes; for ($i = 0; $i -lt $keys.Count; $i += 2) { $kv[$keys[$i].InnerText] = $keys[$i + 1] }
    Check 'the plist parses and carries the label' ($kv['Label'].InnerText -eq 'pickup-issue.demo')
    Check 'the plist polls on the interval in seconds' ($kv['StartInterval'].InnerText -eq '900')
    Check 'the plist escapes its arguments and keeps them in order' ((@($kv['ProgramArguments'].string) -join ' ') -eq '/opt/pwsh -File /a&b/pickup.ps1 -NightlyAt 03:00')
    $penv = $kv['EnvironmentVariables']
    Check 'the plist hands the job the registering PATH, which launchd does not' ((@($penv.key) -join ',') -eq 'PATH' -and $penv.string -eq '/opt/homebrew/bin:/usr/bin')
    $denv = ([xml](Get-LaunchdPlist 'pickup-issue.demo' @('/opt/pwsh') '/repo' 900 '/usr/bin' '/s/l.log' '/opt/homebrew/opt/dotnet/libexec')).DocumentElement.dict.dict
    Check 'the plist hands the job the registering DOTNET_ROOT, which the Homebrew pwsh wrapper sets' (($denv.key -join ',') -eq 'PATH,DOTNET_ROOT' -and $denv.string[1] -eq '/opt/homebrew/opt/dotnet/libexec')
    Check 'registration passes its DOTNET_ROOT to the plist' ((Get-Content $script -Raw) -match 'launchd\.log"\) \$env:DOTNET_ROOT\)')
    Check 'the plist leaves the started session running when the poll exits' ($kv['AbandonProcessGroup'].Name -eq 'true')
    Check 'the plist runs in the checkout and logs what the poll throws' ($kv['WorkingDirectory'].InnerText -eq '/repo' -and $kv['StandardErrorPath'].InnerText -eq '/s/demo.launchd.log')
    $launcherText = Get-Content $script -Raw
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & pwsh -NoProfile -Command ". '$(Join-Path $PSScriptRoot 'scripts/decide.ps1')'; Start-PollWatchdog ([TimeSpan]::FromSeconds(1)); Start-Sleep 20" 2>$null
    Check 'the poll watchdog ends a hung poll' ($LASTEXITCODE -eq 124 -and $sw.Elapsed.TotalSeconds -lt 25) "exit $LASTEXITCODE after $($sw.Elapsed.TotalSeconds)s"
    Check 'a macOS poll arms the watchdog before anything can hang' ($launcherText -match '(?s)if \(\$IsMacOS -and -not \$DryRun\) \{ Start-PollWatchdog \(\[TimeSpan\]::FromMinutes\(30\)\) \}\r?\n\$claude = Get-Exe')
    Check 'macOS registration passes PATH and the poll interval in seconds' ($launcherText -match [regex]::Escape('$RepoDir ($PollMinutes * 60) $env:PATH'))
    Check 'macOS registration loads into the user GUI domain, replacing any earlier load' ($launcherText -match 'launchctl bootout "\$domain/\$label"' -and $launcherText -match 'launchctl bootstrap \$domain \$plist')

    $out = (& $script -RepoDir $repo -Unregister -DryRun) -join "`n"
    Check 'unregister names the task' ($out -match 'demo-repo pickup') $out

    if (Get-Command claude -ErrorAction SilentlyContinue) {
        $out = (& $script -RepoDir $repo -DryRun) -join "`n"
        Check 'launch is a background auto-mode pickup' ($out -match '--bg --permission-mode auto --name demo-repo pickup \(nightly, .+\) /pickup-issue') $out
    } else { 'skip launch case: claude not on PATH' }

    $notRepo = Join-Path $tmp 'plain'
    New-Item -ItemType Directory -Force -Path $notRepo | Out-Null
    $msg = ''
    try { & $script -RepoDir $notRepo -Unregister -DryRun | Out-Null } catch { $msg = "$_" }
    Check 'refuses a folder that is not a git checkout' ($msg -match 'not a git checkout') $msg

    # Get-LaunchReason
    $at = [timespan]'01:00'
    $no = { $false }; $yes = { $true }
    $boom = { throw 'go query must not run' }
    $d = [datetime]'2026-10-25 01:07'
    Check 'nightly due after the time, not yet run today' ((Get-LaunchReason -Now $d -NightlyAt $at -LastNightlyDate '2026-10-24' -HasGoIssue $boom) -eq 'nightly')
    Check 'nightly not repeated the same day' ($null -eq (Get-LaunchReason -Now $d -NightlyAt $at -LastNightlyDate '2026-10-25' -HasGoIssue $no))
    Check 'nightly not due before the time' ($null -eq (Get-LaunchReason -Now ([datetime]'2026-10-25 00:52') -NightlyAt $at -LastNightlyDate '2026-10-24' -HasGoIssue $no))
    Check 'agent-go launches when nightly is not due' ((Get-LaunchReason -Now ([datetime]'2026-10-25 00:52') -NightlyAt $at -LastNightlyDate '2026-10-24' -HasGoIssue $yes) -eq 'go')
    Check 'nothing within 30 minutes of the last launch' ($null -eq (Get-LaunchReason -Now $d -NightlyAt $at -LastNightlyDate '2026-10-24' -LastLaunch ([datetime]'2026-10-25 00:52') -HasGoIssue $boom))
    Check 'a nightly suppressed by the guard runs on a later poll' ((Get-LaunchReason -Now ([datetime]'2026-10-25 01:22') -NightlyAt $at -LastNightlyDate '2026-10-24' -LastLaunch ([datetime]'2026-10-25 00:52') -HasGoIssue $no) -eq 'nightly')

    # Get-FiveHourCap / Get-QuotaHold. 2026-10-26 is a Monday, 2026-10-24 a Saturday.
    $mon = [datetime]'2026-10-26 10:00'; $monLate = [datetime]'2026-10-26 19:00'; $monEarly = [datetime]'2026-10-26 00:30'; $sat = [datetime]'2026-10-24 10:00'
    Check 'weekday daytime cap is 30' ((Get-FiveHourCap $mon) -eq 30)
    Check 'weekday evening cap is 50' ((Get-FiveHourCap $monLate) -eq 50)
    Check 'weekday before 01:00 cap is 50' ((Get-FiveHourCap $monEarly) -eq 50)
    Check 'weekend cap is 50' ((Get-FiveHourCap $sat) -eq 50)
    $future = [DateTimeOffset]::new($mon).AddHours(2).ToUnixTimeSeconds()
    $past = [DateTimeOffset]::new($mon).AddHours(-1).ToUnixTimeSeconds()
    # A weekly reset within 18 hours is the burn window, so the weekly window in these cases resets days away.
    $week = [DateTimeOffset]::new($mon).AddDays(5).ToUnixTimeSeconds()
    $rl = { param($fh, $fhr, $sd, $sdr) [pscustomobject]@{ five_hour = [pscustomobject]@{ used_percentage = $fh; resets_at = $fhr }; seven_day = [pscustomobject]@{ used_percentage = $sd; resets_at = $sdr } } }
    Check 'no reading allows a launch' ($null -eq (Get-QuotaHold -Now $mon -RateLimits $null))
    Check 'weekday 35% five-hour holds' ($null -ne (Get-QuotaHold -Now $mon -RateLimits (& $rl 35 $future 10 $week)))
    Check 'evening 35% five-hour allows' ($null -eq (Get-QuotaHold -Now $monLate -RateLimits (& $rl 35 ([DateTimeOffset]::new($monLate).AddHours(2).ToUnixTimeSeconds()) 10 $week)))
    Check 'weekly 70% holds' ($null -ne (Get-QuotaHold -Now $mon -RateLimits (& $rl 5 $future 70 $week)))
    Check 'a window past its reset does not hold' ($null -eq (Get-QuotaHold -Now $mon -RateLimits (& $rl 90 $past 10 $week)))
    # Resolve-Launch: the composed decision pickup.ps1 runs, against a scratch state directory.
    $state = Join-Path $tmp 'state'
    $over = (& $rl 40 $future 10 $week) | ConvertTo-Json -Compress
    New-Item -ItemType Directory -Force -Path $state | Out-Null
    Set-Content (Join-Path $state 'usage.json') $over
    $old = Join-Path $tmp 'old'
    New-Item -ItemType Directory -Force -Path $old | Out-Null
    Set-Content (Join-Path $old 'usage.json') $over
    (Get-Item (Join-Path $old 'usage.json')).LastWriteTime = $mon.AddHours(-8)
    Check 'an old reading over the cap still holds the launch until its window resets' ($null -eq (Resolve-Launch -Now $mon -StateDir $old -Name demo -NightlyAt $at -HasGoIssue $no))
    Set-Content (Join-Path $old 'usage.json') ((& $rl 40 $past 10 $week) | ConvertTo-Json -Compress)
    Check 'an old reading whose over-cap window has reset does not hold' ((Resolve-Launch -Now $mon -StateDir $old -Name demo -NightlyAt $at -HasGoIssue $no) -eq 'nightly')
    Check 'over the cap: no launch' ($null -eq (Resolve-Launch -Now $mon -StateDir $state -Name demo -NightlyAt $at -HasGoIssue $no))
    Check 'a held nightly writes no stamps' (-not (Test-Path (Join-Path $state 'demo.last-nightly')) -and -not (Test-Path (Join-Path $state 'demo.last-launch')))
    Remove-Item (Join-Path $state 'usage.json')
    Check 'no usage file: nightly launches' ((Resolve-Launch -Now $mon -StateDir $state -Name demo -NightlyAt $at -HasGoIssue $no) -eq 'nightly')
    Check 'deciding to launch does not mark the nightly done' (-not (Test-Path (Join-Path $state 'demo.last-nightly')))
    Check 'a nightly whose launch failed is retried after the guard' ((Resolve-Launch -Now $mon.AddMinutes(31) -StateDir $state -Name demo -NightlyAt $at -HasGoIssue $no) -eq 'nightly')
    Complete-Launch -Now $mon -StateDir $state -Name demo -Reason 'go'
    Check 'a completed agent-go launch does not mark the nightly done' (-not (Test-Path (Join-Path $state 'demo.last-nightly')))
    Complete-Launch -Now $mon -StateDir $state -Name demo -Reason 'nightly'
    Check 'a completed nightly launch stamps the date' ((Get-Content (Join-Path $state 'demo.last-nightly') -Raw).Trim() -eq '2026-10-26')
    Check 'a completed nightly is not repeated the same day' ($null -eq (Resolve-Launch -Now $mon.AddMinutes(62) -StateDir $state -Name demo -NightlyAt $at -HasGoIssue $no))
    $agents = '[{"pid":1,"kind":"interactive","name":"other"},{"id":"ab12","kind":"background","name":"app pickup (nightly, Oct 26 01:00)"},{"pid":2,"kind":"interactive"}]'
    Check 'the launched session is found by name' (Test-SessionStarted $agents 'app pickup (nightly, Oct 26 01:00)')
    Check 'a session that never registered is a failed launch' (-not (Test-SessionStarted $agents 'app pickup (nightly, Oct 27 01:00)'))
    Check 'unreadable agents output is a failed launch' (-not (Test-SessionStarted 'not json' 'x'))
    $unreachable = "Starting background service…`nCouldn't reach the background service (background service did not become reachable within 45s)"
    Check 'an unreachable background service gets a hint' ((Get-LaunchFailureHint $unreachable 'Windows') -match 'elevated process')
    Check 'the elevated-service hint is Windows only' ($null -eq (Get-LaunchFailureHint $unreachable 'macOS'))
    Check 'other launch failures get no hint' ($null -eq (Get-LaunchFailureHint 'Workspace not trusted.'))
    Set-Content (Join-Path $state 'demo.last-launch') ''
    Check 'an empty launch stamp does not stop the decision' ($null -ne (Resolve-Launch -Now $mon.AddDays(1) -StateDir $state -Name demo -NightlyAt $at -HasGoIssue $no))
    Check 'a second poll within 30 minutes does not launch' ($null -eq (Resolve-Launch -Now $mon.AddMinutes(15) -StateDir $state -Name demo -NightlyAt $at -HasGoIssue $yes))
    Check 'session name says which trigger launched it' ((Get-SessionName 'app' 'go' ([datetime]'2026-10-25 21:30')) -eq 'app pickup (agent-go, Oct 25 21:30)')
    Check 'session name for a nightly run' ((Get-SessionName 'app' 'nightly' ([datetime]'2026-10-26 01:15')) -eq 'app pickup (nightly, Oct 26 01:15)')
    $pick = Read-ChosenIssue @('Checked 12 issues.', 'PICKUP #142 fix crash on resume!')
    Check 'reads the chosen issue from the last PICKUP line' ($pick.Number -eq 142 -and $pick.Title -eq 'fix crash on resume') "$pick"
    Check 'session name carries the chosen issue' ((Get-SessionName 'app' 'nightly' ([datetime]'2026-10-26 01:15') $pick) -eq 'app #142 fix crash on resume (nightly, Oct 26 01:15)')
    Check 'PICKUP none means nothing to launch' ((Read-ChosenIssue @('PICKUP none')).Number -eq 0)
    Check 'an issue number too large for an int falls back instead of throwing' ($null -eq (Read-ChosenIssue @('PICKUP 99999999999 x')))
    # The choosing pass reads issue text written by other people, so it gets no tool it could be talked into using.
    $launcher = Get-Content -Raw $script
    $choose = @([regex]::Matches($launcher, '(?m)^.*-p --model haiku.*$').Value)
    Check 'there is exactly one choosing pass' ($choose.Count -eq 1) ($choose -join "`n")
    Check 'the choosing pass gets no tools, in the = form so the flag cannot swallow the prompt' ($choose[0] -match " '--tools=' '/pickup-issue choose-only'") $choose[0]
    Check 'the choosing pass loads no MCP server, which --tools= does not cover' ($choose[0] -match '--strict-mcp-config' -and $choose[0] -notmatch '--mcp-config') $choose[0]
    Check 'the choosing pass refuses anything not allowed instead of judging it' ($choose[0] -match '--permission-mode dontAsk' -and $choose[0] -notmatch 'auto|bypassPermissions|allowedTools|Bash') $choose[0]
    Check 'the state carries the time, which the 24-hour claim rule needs and a tool-less pass cannot look up' ($launcher -match "now_utc = \(Get-Date\)\.ToUniversalTime\(\)\.ToString\('o'\)")
    Check 'the date handed to the pass is Gregorian ISO whatever the culture' ($launcher -match "today = \(Get-Date\)\.ToString\('yyyy-MM-dd', \[cultureinfo\]::InvariantCulture\)")
    Check 'a choosing pass that exits nonzero is logged, not silently replaced by a plain launch' ($launcher -match '(?m)^.*-p --model haiku.*\r?\n\s*if \(-not \$chooseError -and \$LASTEXITCODE\) \{ \$chooseError = [^}]*; \$chosen = \$null \}')
    Check 'an agent PR with no body does not fail the state fetch' ($launcher -match [regex]::Escape('.body |= ((. // "") | split'))
    Check 'the choosing pass reads the repository state from standard input' ($choose[0] -match '\(& \$repoState\) \| & \$claude') $choose[0]
    Check 'PICKUP none completes the launch, so the nightly is not re-run all night' ($launcher -match '(?s)Number -eq 0\) \{[^}]*Complete-Launch[^}]*return')
    Check 'a paused review makes the choosing pass print PICKUP cleanup' ((Get-Content (Join-Path $PSScriptRoot 'SKILL.md') -Raw) -match 'open agent PR is labelled `agent-paused` and its issue is not another machine''s, the last line is `PICKUP cleanup` or `PICKUP <n>`, never `PICKUP none`')
    Check 'the choosing pass is handed the agent PRs'' labels, so it can see a paused review' ($launcher -match 'body,labels --jq')
    Check 'the state names this machine''s OS, which Machine labels need and a tool-less pass cannot look up' ($launcher -match 'os = Get-ThisMachineOS')
    Check 'the agent-go poll leaves out issues only another machine can build' ($launcher -match 'Test-GoIssueHere \$go @\(Get-OtherMachineLabels \$triageMd \(Get-ThisMachineOS\)\)')
    $md = "# Labels`n`n| Label | Meaning |`n| --- | --- |`n| ``bug`` | x |`n`n## Machine labels`n`n| Label | Systems |`n| ----- | ------- |`n| ``iOS`` | macOS |`n| ``Desktop`` | macOS, Windows |`n| ``Prose`` | macOS or Windows |`n| Bare | Linux`n`n## No machine labels here`n`n| ``nope`` | Linux |`n`n## Later`n`n| ``late`` | Linux |"
    Check 'machine labels come from their own section only, rows in another shape skipped' ((@(Get-OtherMachineLabels $md 'Windows') -join ',') -eq 'iOS,Bare') (@(Get-OtherMachineLabels $md 'Windows') -join ',')
    Check 'a label listing several systems is not another machine''s on any of them' ((@(Get-OtherMachineLabels $md 'macOS') -join ',') -eq 'Bare')
    Check 'no triage file means no machine labels' (@(Get-OtherMachineLabels $null 'Windows').Count -eq 0)
    $iosGo = [pscustomobject]@{ labels = @('agent-go', 'iOS') }; $plainGo = [pscustomobject]@{ labels = @('agent-go', 'bug') }
    Check 'an agent-go issue only another machine can build launches nothing here' (-not (Test-GoIssueHere @($iosGo) @('iOS')))
    Check 'an agent-go issue this machine can build still launches' (Test-GoIssueHere @($iosGo, $plainGo) @('iOS'))
    Check 'with no machine labels every agent-go issue launches' (Test-GoIssueHere @($iosGo) @())
    Check 'an issue for another machine keeps its agent-go for that machine' ((Get-Content (Join-Path $PSScriptRoot 'SKILL.md') -Raw) -match 'excluded only for being another machine''s: leave its `agent-go`')
    Check 'a paused review for another machine is left for that machine, in the run and the choosing pass' (((Get-Content (Join-Path $PSScriptRoot 'SKILL.md') -Raw) | Select-String -AllMatches 'agent-paused`( and its issue is| whose issue is) not another machine''s').Matches.Count -eq 2)
    Check 'PICKUP cleanup falls back to a plain launch' ($null -eq (Read-ChosenIssue @('PICKUP none', 'PICKUP cleanup')))
    Check 'no PICKUP line falls back to a plain launch' ($null -eq (Read-ChosenIssue @('error: something broke')))
    Check 'no output at all falls back to a plain launch' ($null -eq (Read-ChosenIssue @()))
    Check 'the title is cut to 40 characters and stripped of quotes and flags' ((Read-ChosenIssue @("PICKUP 7 `"--model`" $('x' * 60)")).Title.Length -le 40 -and (Read-ChosenIssue @('PICKUP 7 "a" `b`')).Title -eq 'a b')
    Check 'a missing window does not hold' ($null -eq (Get-QuotaHold -Now $mon -RateLimits ([pscustomobject]@{ seven_day = [pscustomobject]@{ used_percentage = 10; resets_at = $future } })))

    # Burn window: 2026-10-25 is a Sunday; the weekly window resets there at 13:00.
    $reset = [DateTimeOffset]::new([datetime]'2026-10-25 13:00').ToUnixTimeSeconds()
    $wk = { param($sd, $fh = 10) [pscustomobject]@{ five_hour = [pscustomobject]@{ used_percentage = $fh; resets_at = $reset }; seven_day = [pscustomobject]@{ used_percentage = $sd; resets_at = $reset } } }
    $sun2 = [datetime]'2026-10-25 02:00'
    Check 'burn window: 11 hours before the weekly reset' (Test-BurnWindow $sun2 (& $wk 75))
    Check 'burn window: not 2 days before the reset' (-not (Test-BurnWindow ([datetime]'2026-10-23 13:00') (& $wk 75)))
    Check 'burn window: not once the reset has passed' (-not (Test-BurnWindow ([datetime]'2026-10-25 14:00') (& $wk 75)))
    Check 'burn window: not without a reading' (-not (Test-BurnWindow $sun2 $null))
    Check 'burn: weekly 75% does not hold, though it holds outside the window' ($null -eq (Get-QuotaHold -Now $sun2 -RateLimits (& $wk 75)) -and $null -ne (Get-QuotaHold -Now $mon -RateLimits (& $rl 5 $future 75 $week)))
    Check 'burn: weekly 90% holds, keeping the rest for the owner' ($null -ne (Get-QuotaHold -Now $sun2 -RateLimits (& $wk 90)))
    Check 'burn: five-hour 60% does not hold, 75% does' ($null -eq (Get-QuotaHold -Now $sun2 -RateLimits (& $wk 75 60)) -and $null -ne (Get-QuotaHold -Now $sun2 -RateLimits (& $wk 75 75)))
    Check 'burn: launches when no pickup is running, even with tonight''s nightly done' ((Get-LaunchReason -Now $sun2 -NightlyAt $at -LastNightlyDate '2026-10-25' -HasGoIssue $boom -Burn) -eq 'burn')
    Check 'burn: no second run while one is running' ($null -eq (Get-LaunchReason -Now $sun2 -NightlyAt $at -LastNightlyDate '2026-10-24' -HasGoIssue $no -Burn -PickupRunning $yes))
    Check 'burn: agent-go still launches while one is running' ((Get-LaunchReason -Now $sun2 -NightlyAt $at -LastNightlyDate '2026-10-24' -HasGoIssue $yes -Burn -PickupRunning $yes) -eq 'go')
    Check 'burn: the guard still spaces launches' ($null -eq (Get-LaunchReason -Now $sun2 -NightlyAt $at -LastLaunch $sun2.AddMinutes(-10) -HasGoIssue $boom -Burn))
    $bstate = Join-Path $tmp 'burn'
    New-Item -ItemType Directory -Force -Path $bstate | Out-Null
    Set-Content (Join-Path $bstate 'usage.json') ((& $wk 75) | ConvertTo-Json -Compress)
    Check 'burn: Resolve-Launch picks it from the reading' ((Resolve-Launch -Now $sun2 -StateDir $bstate -Name demo -NightlyAt $at -HasGoIssue $no) -eq 'burn')
    Set-Content (Join-Path $bstate 'usage.json') ((& $wk 60) | ConvertTo-Json -Compress)
    (Get-Item (Join-Path $bstate 'usage.json')).LastWriteTime = $sun2.AddMinutes(-20)
    Check 'burn: a reading that could not be refreshed holds the burn' ($null -ne (Get-UsageHold $bstate $sun2))
    Check 'burn: the same stale reading outside the window does not hold' ($null -eq (Get-UsageHold $bstate ([datetime]'2026-10-23 02:00')))
    $nosign = Join-Path $tmp 'burn-signed-out'
    New-Item -ItemType Directory -Force -Path $nosign | Out-Null
    Copy-Item (Join-Path $bstate 'usage.json') $nosign
    (Get-Item (Join-Path $nosign 'usage.json')).LastWriteTime = $sun2.AddMinutes(-20)
    $signedOut = try { Resolve-Launch -Now $sun2 -StateDir $nosign -Name demo -NightlyAt $at -HasGoIssue $no -AssertSignedIn { param($r) throw "signed out ($r)" }; 'no error' } catch { "$_" }
    Check 'burn: a signed-out poll reports it, not the stale reading the failed refresh leaves' ($signedOut -eq 'signed out (burn window)') "$signedOut"
    Check 'a signed-out poll writes no launch stamp, so the next poll can retry' (-not (Test-Path (Join-Path $nosign 'demo.last-launch')))
    Check 'burn: a signed-out poll does not mark tonight''s nightly handled' (-not (Test-Path (Join-Path $nosign 'demo.last-nightly')))
    $signedOut = try { Resolve-Launch -Now $sun2 -StateDir $nosign -Name demo -NightlyAt $at -HasGoIssue $no -PickupRunning $yes -AssertSignedIn { param($r) throw "signed out ($r)" }; 'no error' } catch { "$_" }
    Check 'burn: a signed-out poll reports it even when the listing reads as running' ($signedOut -eq 'signed out (burn window)') "$signedOut"
    $fresh = Join-Path $tmp 'no-state-yet'
    $global:notified = 0
    $notify = { $global:notified++; $global:LASTEXITCODE = 7 }
    $noNotifier = { $global:LASTEXITCODE = 7; throw 'no notifier' }
    $signedOut = try { Assert-SignedIn { $global:LASTEXITCODE = 1 } $fresh demo $sun2 'nightly' $noNotifier 3>$null; 'no error' } catch { "$_" }
    Check 'signed out on a first poll: the state folder is made and NOT SIGNED IN logged before the poll fails' ($signedOut -match 'not signed in' -and (Get-Content (Join-Path $fresh 'demo.log') -Raw -ErrorAction SilentlyContinue) -match 'nightly NOT SIGNED IN') "$signedOut"
    Check 'signed out: a failed notification does not replace the sign-in error or its exit code' ($signedOut -match 'auth status exit 1\)') "$signedOut"
    try { Assert-SignedIn { $global:LASTEXITCODE = 1 } $fresh demo $sun2 'nightly' $notify } catch { }
    Check 'signed out: a failed notification is tried again on the next poll' ($global:notified -eq 1) "$global:notified"
    if ($IsMacOS) {
        $refused = Join-Path $tmp 'osascript-refused'
        function osascript { $global:LASTEXITCODE = 1 }
        try { Assert-SignedIn { $global:LASTEXITCODE = 1 } $refused demo $sun2 'nightly' 3>$null } catch { }
        Remove-Item Function:osascript
        Check 'signed out: osascript exiting non-zero counts as a failed notification' ((Test-Path (Join-Path $refused 'demo.log')) -and -not (Test-Path (Join-Path $refused 'signed-out-notified')))
    }
    try { Assert-SignedIn { $global:LASTEXITCODE = 1 } $fresh other $sun2 'nightly' $notify } catch { }
    Check 'signed out: one notification a day, whichever repo polls' ($global:notified -eq 1) "$global:notified"
    try { Assert-SignedIn { $global:LASTEXITCODE = 1 } $fresh demo $sun2.AddDays(1) 'nightly' $notify } catch { }
    Check 'signed out: it notifies again the next day' ($global:notified -eq 2) "$global:notified"
    $signedIn = Join-Path $tmp 'signed-in'
    Assert-SignedIn { $global:authArgs = $args -join ' '; $global:LASTEXITCODE = 0 } $signedIn demo $sun2 'nightly' $notify
    Check 'signed in: the check passes, writes nothing and notifies nobody' (-not (Test-Path $signedIn) -and $global:notified -eq 2)
    Check 'the sign-in check asks claude auth status' ($global:authArgs -eq 'auth status') "$global:authArgs"
    Check 'burn: a burn-window poll stands in for the nightly' ((Get-Content (Join-Path $bstate 'demo.last-nightly') -Raw).Trim() -eq '2026-10-25')
    $held = Join-Path $tmp 'burn-held'
    New-Item -ItemType Directory -Force -Path $held | Out-Null
    Set-Content (Join-Path $held 'usage.json') ((& $wk 95) | ConvertTo-Json -Compress)
    Check 'burn: a held burn-window poll still stands in for the nightly, so the reset does not start one' ($null -eq (Resolve-Launch -Now $sun2 -StateDir $held -Name demo -NightlyAt $at -HasGoIssue $no) -and (Get-Content (Join-Path $held 'demo.last-nightly') -Raw).Trim() -eq '2026-10-25')
    $early = Join-Path $tmp 'burn-early'
    New-Item -ItemType Directory -Force -Path $early | Out-Null
    $reset0130 = [DateTimeOffset]::new([datetime]'2026-10-25 01:30').ToUnixTimeSeconds()
    Set-Content (Join-Path $early 'usage.json') ([pscustomobject]@{ five_hour = [pscustomobject]@{ used_percentage = 10; resets_at = $reset0130 }; seven_day = [pscustomobject]@{ used_percentage = 50; resets_at = $reset0130 } } | ConvertTo-Json -Compress)
    $three = [timespan]'03:00'
    Check 'burn: a poll before the nightly time does not stand in for it when the reset comes first' ((Resolve-Launch -Now ([datetime]'2026-10-25 00:30') -StateDir $early -Name demo -NightlyAt $three -HasGoIssue $no) -eq 'burn' -and -not (Test-Path (Join-Path $early 'demo.last-nightly')))
    Set-Content (Join-Path $early 'demo.last-launch') ([datetime]'2026-10-25 01:00').ToString('o')
    Check 'burn: so the new week''s nightly still runs after an early reset' ((Resolve-Launch -Now ([datetime]'2026-10-25 03:00') -StateDir $early -Name demo -NightlyAt $three -HasGoIssue $no) -eq 'nightly')
    Check 'burn: after the reset, the stamped day starts no nightly' ($null -eq (Get-LaunchReason -Now ([datetime]'2026-10-25 13:15') -NightlyAt $at -LastNightlyDate '2026-10-25' -HasGoIssue $no))
    $running = '[{"name":"app #3 fix x (burn, Oct 25 02:00)","state":"working"},{"name":"app #1 old (nightly, Oct 24 01:00)","state":"done"},{"name":"wakey pickup (burn, Oct 25 02:00)","state":"working"},{"name":"app notes","state":"working"}]'
    Check 'running pickup: a working session of this repo counts' (Test-PickupRunning $running 'app')
    $ms = { param($h) [DateTimeOffset]::new($sun2.AddHours(-$h)).ToUnixTimeMilliseconds() }
    Check 'running pickup: done, failed and blocked sessions started over 4 hours ago, other repos and other sessions do not' (-not (Test-PickupRunning -Transcripts (Join-Path $tmp 'no-transcripts') -AgentsJson "[{`"name`":`"app #1 old (nightly, Oct 24 01:00)`",`"state`":`"done`",`"startedAt`":$(& $ms 25)},{`"name`":`"app #2 gave up (burn, Oct 25 01:30)`",`"state`":`"failed`",`"status`":`"idle`",`"startedAt`":$(& $ms 0.5)},{`"name`":`"app #4 asked (nightly, Oct 23 01:00)`",`"state`":`"blocked`",`"status`":`"idle`",`"startedAt`":$(& $ms 49)},{`"name`":`"wakey pickup (burn, Oct 25 02:00)`",`"state`":`"working`"},{`"name`":`"app notes`",`"state`":`"working`"}]" 'app' $sun2))
    $none = Join-Path $tmp 'no-transcripts'
    Check 'running pickup: with no transcript, a recent session idle between review-loop wakes counts' (Test-PickupRunning "[{`"name`":`"app #5 fix y (burn, Oct 25 00:30)`",`"state`":`"done`",`"status`":`"idle`",`"startedAt`":$(& $ms 1.5)}]" 'app' $sun2 $none)
    $tr = Join-Path $tmp 'transcripts'
    New-Item -ItemType Directory -Force -Path (Join-Path $tr 'C--work-app') | Out-Null
    foreach ($id in 'parked', 'ended') { Set-Content (Join-Path $tr "C--work-app/$id.jsonl") '{}' }
    (Get-Item (Join-Path $tr 'C--work-app/parked.jsonl')).LastWriteTime = $sun2.AddMinutes(-6)
    (Get-Item (Join-Path $tr 'C--work-app/ended.jsonl')).LastWriteTime = $sun2.AddMinutes(-50)
    $listed = { param($id) "[{`"name`":`"app #5 fix y (burn, Oct 25 01:00)`",`"state`":`"done`",`"status`":`"idle`",`"cwd`":`"C:\\work\\app`",`"sessionId`":`"$id`",`"startedAt`":$(& $ms 1)}]" }
    Check 'running pickup: a done session whose transcript was written minutes ago is waiting on a wake, so it counts' (Test-PickupRunning (& $listed 'parked') 'app' $sun2 $tr)
    Check 'running pickup: a done session whose transcript went quiet has ended, however recently it started' (-not (Test-PickupRunning (& $listed 'ended') 'app' $sun2 $tr))
    Check 'running pickup: unreadable agents output counts as running' (Test-PickupRunning 'not json' 'app')
    Check 'the burn launch passes burn to the run and to the choosing pass' ($launcher -match [regex]::Escape("if (`$reason -eq 'burn') { `$prompt += ' burn' }") -and $launcher -match [regex]::Escape('burn = $reason -eq ''burn'''))
    # A line as claude -p --output-format stream-json --verbose prints it.
    $event = '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1796580000,"rateLimitType":"seven_day","unifiedWindows":{"seven_day":{"utilization":0.63,"resetsAt":1796580000,"status":"allowed"}}}}'
    $parsed = ConvertFrom-RateLimitEvent @('{"type":"system"}', $event, '{"type":"result"}')
    Check 'reads usage from the headless rate-limit event' ($parsed.seven_day.used_percentage -eq 63 -and $parsed.seven_day.resets_at -eq 1796580000) ($parsed | ConvertTo-Json -Compress)
    $merge = Join-Path $tmp 'refresh-merge'
    New-Item -ItemType Directory -Force -Path $merge | Out-Null
    Set-Content (Join-Path $merge 'usage.json') ((& $wk 50 80) | ConvertTo-Json -Compress)
    (Get-Item (Join-Path $merge 'usage.json')).LastWriteTime = $sun2.AddMinutes(-20)
    $env:PICKUP_USAGE_REFRESH = $null
    try { Update-RateLimits $merge $sun2 -Fetch { "{`"type`":`"rate_limit_event`",`"rate_limit_info`":{`"unifiedWindows`":{`"seven_day`":{`"utilization`":0.6,`"resetsAt`":$reset}}}}" } } finally { $env:PICKUP_USAGE_REFRESH = 'off' }
    $merged = Read-RateLimits $merge
    Check 'a refresh that omits the five-hour window keeps its saved reading, so the burn still holds at 80%' ($merged.seven_day.used_percentage -eq 60 -and $merged.PSObject.Properties['five_hour'] -and $merged.five_hour.used_percentage -eq 80 -and $null -ne (Get-UsageHold $merge $sun2)) ($merged | ConvertTo-Json -Compress)
    $carry = Join-Path $tmp 'refresh-carry'
    New-Item -ItemType Directory -Force -Path $carry | Out-Null
    $sevenOnly = { "{`"type`":`"rate_limit_event`",`"rate_limit_info`":{`"unifiedWindows`":{`"seven_day`":{`"utilization`":0.6,`"resetsAt`":$reset}}}}" }
    $refresh = { param($at) $env:PICKUP_USAGE_REFRESH = $null; try { Update-RateLimits $carry $at -Fetch $sevenOnly } finally { $env:PICKUP_USAGE_REFRESH = 'off' } }
    Set-Content (Join-Path $carry 'usage.json') ((& $wk 50 20) | ConvertTo-Json -Compress)
    (Get-Item (Join-Path $carry 'usage.json')).LastWriteTime = $sun2.AddMinutes(-20)
    & $refresh $sun2
    Check 'burn: a kept five-hour reading under the cap does not hold' ($null -eq (Get-UsageHold $carry $sun2))
    $past = [DateTimeOffset]::new($sun2.AddMinutes(-5)).ToUnixTimeSeconds()
    Set-Content (Join-Path $carry 'usage.json') ([pscustomobject]@{ five_hour = [pscustomobject]@{ used_percentage = 20; resets_at = $past }; seven_day = [pscustomobject]@{ used_percentage = 50; resets_at = $reset } } | ConvertTo-Json -Compress)
    (Get-Item (Join-Path $carry 'usage.json')).LastWriteTime = $sun2.AddMinutes(-20)
    & $refresh $sun2
    Check 'a refresh drops a left-out window already past its reset' (-not (Read-RateLimits $carry).PSObject.Properties['five_hour'])
    Check 'no rate-limit event reads as nothing' ($null -eq (ConvertFrom-RateLimitEvent @('{"type":"result"}')))
    $partial = ConvertFrom-RateLimitEvent @('{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":null,"resetsAt":1},"seven_day":{"utilization":0.4,"resetsAt":2}}}}')
    Check 'a window with no utilization is left out rather than read as 0%' ($partial.seven_day.used_percentage -eq 40 -and -not $partial.PSObject.Properties['five_hour'])

    $qdir = Join-Path $tmp 'quota'
    New-Item -ItemType Directory -Force -Path $qdir | Out-Null
    $out = & pwsh -NoProfile -File $quota -StateDir $qdir
    Check 'quota: no usage file does not hold, and says usage was not checked' ($LASTEXITCODE -eq 0 -and "$out" -match 'usage not checked') "exit $LASTEXITCODE $out"
    $soon = [DateTimeOffset]::Now.AddHours(2).ToUnixTimeSeconds()
    Set-Content (Join-Path $qdir 'usage.json') ((& $rl 99 $soon 10 $soon) | ConvertTo-Json -Compress)
    (Get-Item (Join-Path $qdir 'usage.json')).LastWriteTime = (Get-Date).AddHours(-8)
    $out = & pwsh -NoProfile -File $quota -StateDir $qdir
    Check 'quota: over the cap exits non-zero and names the window' ($LASTEXITCODE -eq 1 -and "$out" -match 'five_hour at 99%') "exit $LASTEXITCODE $out"
    Set-Content (Join-Path $qdir 'usage.json') ((& $rl 1 $soon 1 $soon) | ConvertTo-Json -Compress)
    $out = & pwsh -NoProfile -File $quota -StateDir $qdir
    Check 'quota: under the cap does not hold' ($LASTEXITCODE -eq 0 -and -not $out) "exit $LASTEXITCODE $out"
    $named = [regex]::Matches((Get-Content (Join-Path $PSScriptRoot 'SKILL.md') -Raw), 'scripts/(\w+\.ps1)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    Check 'SKILL.md names quota.ps1, and every script it names exists' ('quota.ps1' -in $named -and -not ($named | Where-Object { -not (Test-Path (Join-Path $PSScriptRoot "scripts/$_")) })) ($named -join ', ')
    Check 'quota and the scheduler read the same state directory' ((Get-Content $script -Raw) -match 'stateDir = Get-PickupStateDir')
} finally {
    Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
}
if ($fails) { "$fails failed"; exit 1 } else { 'all passed' }
