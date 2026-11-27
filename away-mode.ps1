# away-mode: keep this PC awake and reachable while nobody is at it. Stricter than real-caffeinate,
# which lives in one terminal window: this runs as a startup task under SYSTEM, so it survives
# restarts, sign-outs and closed windows, and it follows the power plan if something switches it.
# It also holds Windows Update off (its two services switched off, and switched off again whenever
# Windows turns them back on), so no update restart takes the PC offline while you are away.
#   away-mode on       turn it on (one administrator prompt)
#   away-mode off      turn it off and put every power setting back (one administrator prompt)
#   away-mode status   what is on, and whether this PC can be reached from another computer
# "on" copies this file to C:\Program Files\AwayMode, where only administrators can change it:
# the task runs that copy, never this one, because this folder is writable without elevation.
# Keep it ASCII: Windows PowerShell 5.1 reads a script without a BOM in the ANSI code page.
param(
    [Parameter(Position = 0)][ValidateSet('on', 'off', 'status', 'daemon')][string]$Mode = 'status',
    [string]$OutFile
)

$InstallDir  = Join-Path $env:ProgramFiles 'AwayMode'
$DaemonPath  = Join-Path $InstallDir 'away-mode.ps1'
$StatePath   = Join-Path $InstallDir 'state.json'       # the settings as they were before "on"
$BeatPath    = Join-Path $InstallDir 'heartbeat.json'   # written by the task every 30 s
$LogPath     = Join-Path $InstallDir 'away-mode.log'
$TaskName    = 'AwayMode keep-awake'
$PollSeconds = 5
$GuidRx      = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'

$UpdateStatePath = Join-Path $InstallDir 'updates-state.json'   # Windows Update as it was before "on"
$DefenderCmd     = Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe'
# Start and Delayed are Windows' defaults: what "off" puts back if the record is lost. Never "disabled".
$HeldServices = @(
    @{ Name = 'wuauserv'; Label = 'Windows Update';      Start = 3; Delayed = 0 }
    @{ Name = 'UsoSvc';   Label = 'Update Orchestrator'; Start = 2; Delayed = 1 }
)

$SubButtons = '4f971e89-eebd-4455-a8de-9e59040e7347'
$SubSleep   = '238c9fa8-0aad-41ed-83f4-97be242c8f20'
$SubWifi    = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'

# Held on mains and on battery alike, on whichever power plan is active.
$Settings = @(
    @{ Name = 'lid close';         Sub = $SubButtons; Set = '5ca83367-6e45-459f-a27b-476b1d01c936'; Target = 0; Label = 'do nothing' }
    @{ Name = 'sleep button';      Sub = $SubButtons; Set = '96996bc0-ad50-47ec-923b-6f41874dd9eb'; Target = 4; Label = 'turn off the display' }
    @{ Name = 'power button';      Sub = $SubButtons; Set = '7648efa3-dd9c-4e3e-b566-50f929386280'; Target = 4; Label = 'turn off the display' }
    @{ Name = 'sleep after';       Sub = $SubSleep;   Set = '29f6c1db-86da-48c5-9fdb-f2b67b1f44da'; Target = 0; Label = 'never' }
    @{ Name = 'hibernate after';   Sub = $SubSleep;   Set = '9d7815a6-7ee4-497e-8888-515a05f02364'; Target = 0; Label = 'never' }
    # After a wake nobody caused, Windows goes back to sleep after this many seconds (120 by default).
    @{ Name = 'unattended sleep';  Sub = $SubSleep;   Set = '7bc4a2f9-d8fc-4469-b07b-33eb785aaca0'; Target = 0; Label = 'off' }
    # Lets the task's 30-minute timer wake the PC if it ends up asleep or hibernated anyway.
    @{ Name = 'wake timers';       Sub = $SubSleep;   Set = 'bd3b718a-0680-4d9d-8ab2-e1d2b4ac806d'; Target = 1; Label = 'enabled' }
    @{ Name = 'Wi-Fi power saving'; Sub = $SubWifi;   Set = '12bbebe6-58d6-4636-95bb-3217ef867c1a'; Target = 0; Label = 'maximum performance' }
)

function Say([string]$text = '') {
    Write-Host $text
    if ($OutFile) { Add-Content -Path $OutFile -Value $text -Encoding UTF8 }
}

function Write-Log([string]$text) {
    try {
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 512KB) {
            Move-Item $LogPath "$LogPath.old" -Force
        }
        Add-Content -Path $LogPath -Value ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $text) -Encoding ASCII
    } catch { }
}

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-ActiveScheme {
    # The registry copy, so the task's 5-second check does not start a powercfg each time.
    $v = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' -ErrorAction SilentlyContinue).ActivePowerScheme
    if ($v -and $v -match $GuidRx) { return $v.ToLower() }
    $m = [regex]::Match((powercfg /getactivescheme | Out-String), '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}')
    if ($m.Success) { return $m.Value.ToLower() }
    return $null
}

function Get-SchemeName([string]$scheme) {
    $line = powercfg /list | Where-Object { $_ -match [regex]::Escape($scheme) } | Select-Object -First 1
    if ($line -and $line -match '\(([^)]+)\)') { return $Matches[1] }
    return $scheme
}

# The value of one setting on one plan, or $null if this PC does not have the setting.
# /qh, not /query: lid close and unattended sleep are hidden settings.
function Read-Setting([string]$scheme, $s) {
    $q = (powercfg /qh $scheme $s.Sub $s.Set) -join "`n"
    if ($q -notmatch 'Current AC[^:]*:\s*0x([0-9a-fA-F]+)') { return $null }
    $ac = [Convert]::ToInt32($Matches[1], 16)
    if ($q -notmatch 'Current DC[^:]*:\s*0x([0-9a-fA-F]+)') { return $null }
    $dc = [Convert]::ToInt32($Matches[1], 16)
    return @{ AC = $ac; DC = $dc }
}

function Read-State {
    if (-not (Test-Path $StatePath)) { return @() }
    try { $x = Get-Content $StatePath -Raw | ConvertFrom-Json } catch { return @() }
    return @($x)
}

function Save-State($records) {
    ConvertTo-Json -InputObject @($records) | Set-Content -Path $StatePath -Encoding ASCII
}

# Records of a plan's settings as they are now; a setting this PC lacks is left out, and
# away-mode then never touches it ("only change what we know how to put back").
function Get-Originals([string]$scheme) {
    $out = @()
    foreach ($s in $Settings) {
        $v = Read-Setting $scheme $s
        if ($v) { $out += [pscustomobject]@{ scheme = $scheme; sub = $s.Sub; set = $s.Set; name = $s.Name; ac = $v.AC; dc = $v.DC } }
    }
    return $out
}

function Get-Held([string]$scheme, $state) {
    $have = @($state | Where-Object { $_.scheme -eq $scheme } | ForEach-Object { $_.set })
    return @($Settings | Where-Object { $have -contains $_.Set })
}

function Set-Targets([string]$scheme, $held) {
    foreach ($s in $held) {
        powercfg /setacvalueindex $scheme $s.Sub $s.Set $s.Target | Out-Null
        powercfg /setdcvalueindex $scheme $s.Sub $s.Set $s.Target | Out-Null
    }
    powercfg /setactive $scheme | Out-Null
}

function Get-Drifted([string]$scheme, $held) {
    $out = @()
    foreach ($s in $held) {
        $key = "HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\$scheme\$($s.Sub)\$($s.Set)"
        $v = Get-ItemProperty $key -ErrorAction SilentlyContinue
        if (-not $v -or $v.ACSettingIndex -ne $s.Target -or $v.DCSettingIndex -ne $s.Target) { $out += $s }
    }
    return $out
}

# While real-caffeinate runs, four settings already sit at its values, not their own. Its
# watchdog process carries the true ones on its command line, so "on" takes them from there.
function Get-CaffeinateOriginals {
    $found = @{}
    $lock = Join-Path $env:TEMP 'real-caffeinate.lock'
    if (-not (Test-Path $lock)) { return $found }
    $lockPid = "$(Get-Content $lock | Select-Object -First 1)".Trim()
    if ($lockPid -notmatch '^\d+$' -or -not (Get-Process -Id $lockPid -ErrorAction SilentlyContinue)) { return $found }
    foreach ($proc in Get-CimInstance Win32_Process -Filter "Name='powershell.exe'") {
        if ("$($proc.CommandLine)" -notmatch '-EncodedCommand\s+"?([A-Za-z0-9+/=]+)') { continue }
        try { $text = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Matches[1])) } catch { continue }
        if ($text -notmatch "Wait-Process -Id $lockPid\b") { continue }
        foreach ($m in [regex]::Matches($text, 'powercfg /set(ac|dc)valueindex (\S+) (\S+) (\S+) 0x([0-9a-fA-F]+)')) {
            $k = "$($m.Groups[2].Value.ToLower())|$($m.Groups[4].Value.ToLower())"
            if (-not $found.ContainsKey($k)) { $found[$k] = @{} }
            $found[$k][$m.Groups[1].Value] = [Convert]::ToInt32($m.Groups[5].Value, 16)
        }
    }
    return $found
}

function Read-Beat {
    if (-not (Test-Path $BeatPath)) { return $null }
    try { return (Get-Content $BeatPath -Raw | ConvertFrom-Json) } catch { return $null }
}

function Test-DaemonAlive {
    $b = Read-Beat
    if (-not $b) { return $false }
    return (((Get-Date) - [datetime]$b.lastTick).TotalSeconds -lt 120)
}

# ---------------------------------------------------------------------------------------------
# Windows Update hold: its two services switched off, and kept off. (Writing the pause the
# Settings app shows was tried on 2026-11-25: the update engine never reported it paused.)
# ---------------------------------------------------------------------------------------------
function Get-ServiceStart([string]$name) {
    $k = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$name" -ErrorAction SilentlyContinue
    if (-not $k -or $null -eq $k.Start) { return $null }
    return @{ Start = [int]$k.Start; Delayed = [int]($k.DelayedAutostart -eq 1) }
}

function Set-ServiceStart([string]$name, [int]$start, [int]$delayed) {
    $mode = switch ($start) { 2 { if ($delayed) { 'delayed-auto' } else { 'auto' } } 3 { 'demand' } 4 { 'disabled' } }
    if (-not $mode) { return $false }
    sc.exe config $name start= $mode | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Get-StartLabel($s) {
    if (-not $s) { return 'not installed' }
    switch ($s.Start) {
        2 { if ($s.Delayed) { return 'automatic (delayed)' } else { return 'automatic' } }
        3 { return 'manual' }
        4 { return 'DISABLED' }
    }
    return "start type $($s.Start)"
}

function Test-RestartPending {
    return ((Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
        (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'))
}

function Read-UpdateState {
    if (-not (Test-Path $UpdateStatePath)) { return $null }
    try { return (Get-Content $UpdateStatePath -Raw | ConvertFrom-Json) } catch { return $null }
}

# Switches both services off and stops them; returns the ones that had to change.
function Set-UpdateServicesHeld {
    $fixed = @()
    foreach ($h in $HeldServices) {
        $cur = Get-ServiceStart $h.Name
        if (-not $cur) { continue }
        $changed = $false
        if ($cur.Start -ne 4) { [void](Set-ServiceStart $h.Name 4 0); $changed = $true }
        $svc = Get-Service $h.Name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -notin 'Stopped', 'StopPending') {
            Stop-Service $h.Name -Force -ErrorAction SilentlyContinue -WarningAction SilentlyContinue
            $changed = $true
        }
        if ($changed) { $fixed += $h.Label }
    }
    return $fixed
}

# Returns the lines "on" prints about it.
function Enable-UpdateHold {
    if (-not (Read-UpdateState)) {
        if (Test-RestartPending) {
            return @('  Windows Update NOT held: Windows is already waiting for a restart to finish an update.',
                     '  Restart now, while you are at the keyboard, then run "away-mode on" again.')
        }
        $services = @()
        foreach ($h in $HeldServices) {
            $cur = Get-ServiceStart $h.Name
            # Never record "disabled" as the value to put back: use Windows' default instead.
            if ($cur -and ($cur.Start -eq 2 -or $cur.Start -eq 3)) { $start = $cur.Start; $delayed = $cur.Delayed }
            else { $start = $h.Start; $delayed = $h.Delayed }
            $services += [pscustomobject]@{ name = $h.Name; start = $start; delayed = $delayed }
        }
        $u = [pscustomobject]@{ since = (Get-Date).ToString('o'); services = $services }
        ConvertTo-Json -InputObject $u -Depth 4 | Set-Content -Path $UpdateStatePath -Encoding ASCII
    }
    [void](Set-UpdateServicesHeld)
    return @(
        '  Windows Update held until "away-mode off": no updates install, so no update restarts.',
        '    Its two services (Windows Update, Update Orchestrator) are switched off, and the task',
        '    switches them off again within 5 s whenever Windows turns them back on. Defender',
        '    still gets new definitions every 4 hours, from Microsoft''s fallback server.')
}

# Puts both services and the pause back; returns the lines "off" prints.
function Disable-UpdateHold {
    $u = Read-UpdateState
    $lines = @()
    foreach ($h in $HeldServices) {
        $cur = Get-ServiceStart $h.Name
        if (-not $cur) { continue }
        # Nothing recorded and not switched off: not away-mode's doing, so leave it alone.
        if (-not $u -and $cur.Start -ne 4) { continue }
        $start = $h.Start; $delayed = $h.Delayed
        $rec = $null
        if ($u) { $rec = @($u.services) | Where-Object { $_.name -eq $h.Name } | Select-Object -First 1 }
        if ($rec -and "$($rec.start)" -match '^[23]$') { $start = [int]"$($rec.start)"; $delayed = [int]("$($rec.delayed)" -eq '1') }
        $ok = Set-ServiceStart $h.Name $start $delayed
        if ($start -eq 2) { Start-Service $h.Name -ErrorAction SilentlyContinue -WarningAction SilentlyContinue }
        $label = Get-StartLabel @{ Start = $start; Delayed = $delayed }
        $msg = if ($ok) { "  $($h.Label) service: back to $label" } else { "  $($h.Label) service: COULD NOT SET IT BACK to $label" }
        $lines += $msg
    }
    Remove-Item $UpdateStatePath -ErrorAction SilentlyContinue
    if (-not $lines.Count) { $lines += '  Windows Update was not held: nothing to put back.' }
    return $lines
}

# ---------------------------------------------------------------------------------------------
# daemon: what the startup task runs, as SYSTEM
# ---------------------------------------------------------------------------------------------
function Invoke-Daemon {
    $created = $false
    $mutex = New-Object System.Threading.Mutex($true, 'Global\AwayModeDaemon', [ref]$created)
    if (-not $created) { return }   # one is already running (the 30-minute trigger lands here)

    $sig = '[DllImport("kernel32.dll", SetLastError = true)] public static extern uint SetThreadExecutionState(uint esFlags);'
    $power = Add-Type -MemberDefinition $sig -Name Power -Namespace AwayMode -PassThru
    # No ES_DISPLAY_REQUIRED: the screen still turns off on its normal timeout.
    $KEEP_AWAKE = [uint32]2147483648 -bor 0x00000001                  # CONTINUOUS | SYSTEM
    $RELEASE    = [uint32]2147483648                                  # CONTINUOUS

    $started      = Get-Date
    $fixes        = 0
    $tick         = 0
    $unverifiable = @{}
    $state        = @(Read-State)
    $upd          = Read-UpdateState
    $updFixes     = 0
    $defsProc     = $null
    $nextDefs     = (Get-Date).AddMinutes(1)
    Write-Log "task started (pid $PID)$(if ($upd) { ', holding Windows Update' })"
    try {
        while ($true) {
            [void]$power::SetThreadExecutionState($KEEP_AWAKE)
            $scheme = $null
            try {
                $scheme = Get-ActiveScheme
                if ($scheme) {
                    if (-not ($state | Where-Object { $_.scheme -eq $scheme })) {
                        # Something switched the power plan (Acer's utility has its own): remember
                        # this plan's settings before changing them, so "off" can put them back.
                        $state = @($state) + @(Get-Originals $scheme)
                        Save-State $state
                        Write-Log "power plan $scheme became active: recorded its settings"
                    }
                    $held = @(Get-Held $scheme $state)
                    $bad  = @(Get-Drifted $scheme $held | Where-Object { -not $unverifiable["$scheme|$($_.Set)"] })
                    if ($bad.Count) {
                        Set-Targets $scheme $held
                        $still = @(Get-Drifted $scheme $bad)
                        foreach ($s in $still) {
                            $unverifiable["$scheme|$($s.Set)"] = $true
                            Write-Log "cannot confirm '$($s.Name)' on plan $scheme after setting it; no longer checking it"
                        }
                        $fixed = @($bad | Where-Object { $still -notcontains $_ } | ForEach-Object { $_.Name })
                        if ($fixed.Count) {
                            $fixes++
                            Write-Log "power plan changed ($($fixed -join ', ')): put back"
                        }
                    }
                }
            } catch { Write-Log "error: $($_.Exception.Message)" }

            if ($upd) {
                try {
                    # Windows' own repair service turns the update services back on now and then.
                    $what = @(Set-UpdateServicesHeld)
                    if ($what.Count) {
                        $updFixes++
                        Write-Log "Windows turned updates back on ($($what -join ', ')): switched off again"
                    }
                    # With Windows Update off, Defender's usual route reported "no updates needed"
                    # while its fallback server (MMPC) had newer definitions, so ask MMPC directly:
                    # a minute after start, then every 4 hours.
                    if ($defsProc -and $defsProc.HasExited) {
                        Write-Log "Defender definitions from the fallback server: exit code $($defsProc.ExitCode)"
                        $defsProc = $null
                    }
                    if (-not $defsProc -and (Get-Date) -ge $nextDefs -and (Test-Path $DefenderCmd)) {
                        $defsProc = Start-Process $DefenderCmd -ArgumentList '-SignatureUpdate', '-MMPC' -WindowStyle Hidden -PassThru
                        [void]$defsProc.Handle   # keeps ExitCode readable once it exits
                        $nextDefs = (Get-Date).AddHours(4)
                    }
                } catch { Write-Log "update hold error: $($_.Exception.Message)" }
            }

            if ($tick % 6 -eq 0) {
                try {
                    [pscustomobject]@{
                        pid = $PID; started = $started.ToString('o'); lastTick = (Get-Date).ToString('o')
                        scheme = $scheme; fixes = $fixes; updateFixes = $updFixes
                    } | ConvertTo-Json | Set-Content -Path $BeatPath -Encoding ASCII
                } catch { }
            }
            $tick++
            Start-Sleep -Seconds $PollSeconds
        }
    }
    finally {
        [void]$power::SetThreadExecutionState($RELEASE)
        Write-Log 'task stopped'
        $mutex.ReleaseMutex()
    }
}

# ---------------------------------------------------------------------------------------------
# on / off (elevated)
# ---------------------------------------------------------------------------------------------
function Invoke-On {
    $scheme = Get-ActiveScheme
    if (-not $scheme) { Say 'Could not read the active power plan: nothing changed.'; return 1 }

    New-Item -ItemType Directory -Force $InstallDir | Out-Null
    if ($PSCommandPath -ne $DaemonPath) { Copy-Item $PSCommandPath $DaemonPath -Force }

    # Already on: keep the settings recorded the first time, never the held ones.
    $state = @(Read-State)
    if (-not ($state | Where-Object { $_.scheme -eq $scheme })) {
        $orig = @(Get-Originals $scheme)
        $caff = Get-CaffeinateOriginals
        foreach ($r in $orig) {
            $k = "$($r.scheme)|$($r.set)"
            if ($caff.ContainsKey($k)) {
                if ($caff[$k].ContainsKey('ac')) { $r.ac = $caff[$k]['ac'] }
                if ($caff[$k].ContainsKey('dc')) { $r.dc = $caff[$k]['dc'] }
            }
        }
        $state = @($state) + $orig
        Save-State $state
    }
    $held    = @(Get-Held $scheme $state)
    $skipped = @($Settings | Where-Object { $held -notcontains $_ } | ForEach-Object { $_.Name })
    Set-Targets $scheme $held
    $updateLines = @(Enable-UpdateHold)

    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $ps `
        -Argument "-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -WindowStyle Hidden -File `"$DaemonPath`" daemon"
    # At startup, and again every 30 minutes: a second copy exits at once if the first is alive,
    # so the repeat only matters after a crash -- and, with WakeToRun, as a timer that can wake
    # the PC if it ended up asleep or hibernated (an empty battery during a power cut).
    $boot   = New-ScheduledTaskTrigger -AtStartup
    $repeat = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 30)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    # The defaults would stop the task on battery and after 72 hours.
    $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -StartWhenAvailable -WakeToRun -MultipleInstances IgnoreNew

    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    Remove-Item $BeatPath -ErrorAction SilentlyContinue
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $boot, $repeat -Principal $principal `
        -Settings $taskSettings -Force `
        -Description 'away-mode: keeps this PC awake and holds its power settings until "away-mode off". See https://github.com/jgoetzmann/real-caffeinate' | Out-Null
    Start-ScheduledTask -TaskName $TaskName

    $deadline = (Get-Date).AddSeconds(30)
    while (-not (Test-DaemonAlive) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 1 }
    if (-not (Test-DaemonAlive)) {
        Say "The power settings are set, but the keep-awake task did not report in. Look at $LogPath."
        return 1
    }
    Say 'away-mode is ON. It stays on through restarts and sign-outs until "away-mode off".'
    Say "  Held on the '$(Get-SchemeName $scheme)' power plan, on mains and on battery:"
    foreach ($s in $held) { Say ("    {0,-20} {1}" -f $s.Name, $s.Label) }
    if ($skipped.Count) { Say "  Not on this PC, so left alone: $($skipped -join ', ')" }
    foreach ($l in $updateLines) { Say $l }
    Say '  Run "away-mode status" for the remote-access check.'
    return 0
}

function Invoke-Off {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Start-Sleep -Seconds 2
    }
    $state = @(Read-State)
    $done = 0
    foreach ($r in $state) {
        # The file sits where only administrators can write, and is still checked before it
        # reaches a command line.
        if ("$($r.scheme)" -notmatch $GuidRx -or "$($r.sub)" -notmatch $GuidRx -or "$($r.set)" -notmatch $GuidRx) { continue }
        if ("$($r.ac)" -notmatch '^\d{1,10}$' -or "$($r.dc)" -notmatch '^\d{1,10}$') { continue }
        powercfg /setacvalueindex $r.scheme $r.sub $r.set $r.ac | Out-Null
        powercfg /setdcvalueindex $r.scheme $r.sub $r.set $r.dc | Out-Null
        $done++
    }
    $scheme = Get-ActiveScheme
    if ($scheme) { powercfg /setactive $scheme | Out-Null }
    $updateLines = @(Disable-UpdateHold)
    Remove-Item $StatePath, $BeatPath, $DaemonPath -ErrorAction SilentlyContinue
    Write-Log "turned off: $done settings put back, Windows Update released"
    Say "away-mode is OFF. $done power settings are back to what they were before."
    foreach ($l in $updateLines) { Say $l }
    return 0
}

# ---------------------------------------------------------------------------------------------
# status (no elevation)
# ---------------------------------------------------------------------------------------------
function Get-ServiceLine([string]$name) {
    $svc = Get-Service $name -ErrorAction SilentlyContinue
    if (-not $svc) { return 'NOT INSTALLED' }
    $auto = if ($svc.StartType -eq 'Automatic') { 'starts with Windows' } else { "start type $($svc.StartType)" }
    return "$($svc.Status), $auto"
}

function Invoke-Status {
    $problems = @()
    $beat = Read-Beat
    Say 'AWAY MODE'
    if (Test-DaemonAlive) {
        $since = ([datetime]$beat.started).ToString('yyyy-MM-dd HH:mm')
        $uf = if ($beat.updateFixes) { $beat.updateFixes } else { 0 }
        Say "  ON: the keep-awake task has been running since $since ($($beat.fixes) power-plan changes put back, Windows Update switched off again $uf times)."
    } elseif (Test-Path $StatePath) {
        Say "  ON, BUT THE TASK IS NOT RUNNING. Run ""away-mode on"" again; the log is $LogPath."
        $problems += 'away-mode is on but its task is not running.'
    } else {
        Say '  OFF. "away-mode on" turns it on.'
    }

    $scheme = Get-ActiveScheme
    Say ''
    Say "POWER PLAN: $(Get-SchemeName $scheme)"
    Say ("  {0,-20} {1,-8} {2,-9} {3}" -f 'setting', 'mains', 'battery', 'away-mode wants')
    foreach ($s in $Settings) {
        $v = Read-Setting $scheme $s
        if (-not $v) { Say ("  {0,-20} not on this PC" -f $s.Name); continue }
        $mark = if ($v.AC -eq $s.Target -and $v.DC -eq $s.Target) { 'ok' } else { 'DIFFERENT' }
        Say ("  {0,-20} {1,-8} {2,-9} {3} ({4})  {5}" -f $s.Name, $v.AC, $v.DC, $s.Target, $s.Label, $mark)
    }

    Say ''
    Say 'POWER'
    $bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($bat) {
        $onAc = $bat.BatteryStatus -ne 1
        Say "  $(if ($onAc) { 'Plugged in' } else { 'ON BATTERY' }), battery $($bat.EstimatedChargeRemaining)%."
        if (-not $onAc) { $problems += 'Running on battery: it will hibernate when the battery is nearly empty.' }
    } else { Say '  No battery (mains only).' }
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    Say "  Last restart: $($boot.ToString('yyyy-MM-dd HH:mm'))."

    Say ''
    Say 'WINDOWS UPDATE'
    $u = Read-UpdateState
    if ($u) {
        $held = ([datetime]$u.since).ToString('yyyy-MM-dd HH:mm')
        Say "  HELD since $($held): no updates install and no update restarts until ""away-mode off""."
        Say '  When you are back: away-mode off, so updates install again.'
    } else {
        Say '  Not held: Windows Update runs as normal.'
    }
    foreach ($h in $HeldServices) {
        $svc = Get-Service $h.Name -ErrorAction SilentlyContinue
        $run = if ($svc) { "$($svc.Status)".ToLower() } else { '-' }
        Say ("  {0,-21} {1}, {2}" -f "$($h.Label):", (Get-StartLabel (Get-ServiceStart $h.Name)), $run)
    }
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        Say ("  {0,-21} version {1}, dated {2}" -f 'Defender definitions:', $mp.AntivirusSignatureVersion,
            $mp.AntivirusSignatureLastUpdated.ToString('yyyy-MM-dd HH:mm'))
        if (((Get-Date) - $mp.AntivirusSignatureLastUpdated).TotalDays -gt 3) {
            $problems += 'Defender definitions are more than 3 days old.'
        }
    } catch { }
    if (-not $u -and @($HeldServices | Where-Object { $c = Get-ServiceStart $_.Name; $c -and $c.Start -eq 4 }).Count) {
        $problems += 'The Windows Update services are switched off but away-mode is not holding them, so no updates install. "away-mode off" switches them back on.'
    }
    if (Test-RestartPending) {
        $problems += 'Windows is waiting for a restart to finish an update. Restart while you are at the keyboard.'
    }

    Say ''
    Say 'REMOTE ACCESS'
    $tsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    $ip = $null
    if (Test-Path $tsExe) {
        $ip = "$(& $tsExe ip -4 | Select-Object -First 1)".Trim()
        $unattended = (& $tsExe debug prefs | Out-String) -match '"ForceDaemon":\s*true'
        Say "  Tailscale  $(Get-ServiceLine 'Tailscale'); address $ip; run unattended: $(if ($unattended) { 'yes' } else { 'NO' })"
        if ($ip -notmatch '^100\.') { $problems += 'Tailscale has no address: sign in from its tray icon.' }
        if (-not $unattended) { $problems += 'Tailscale is not set to run unattended: tailscale set --unattended' }
    } else {
        Say '  Tailscale  NOT INSTALLED'
        $problems += 'Tailscale is not installed.'
    }
    $ports = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | ForEach-Object { $_.LocalPort })
    $rd = if ($ports -contains 21118) { 'direct IP port 21118 open' } else { 'DIRECT IP PORT 21118 NOT OPEN' }
    $sh = if ($ports -contains 22) { 'port 22 open' } else { 'PORT 22 NOT OPEN' }
    Say "  RustDesk   $(Get-ServiceLine 'RustDesk'); $rd"
    Say "  SSH        $(Get-ServiceLine 'sshd'); $sh"
    if ($ports -notcontains 21118) { $problems += 'RustDesk is not listening for direct IP connections.' }
    if ($ip -match '^100\.') {
        Say "  From the other computer: RustDesk to $ip, or ssh $env:USERNAME@$ip"
    }

    # A Wi-Fi network that signs in with the user's own account cannot reconnect before sign-in.
    $wifi = (netsh wlan show interfaces) -join "`n"
    if ($wifi -match '(?m)^\s*Profile\s*:\s*(.+?)\s*$') {
        $profileName = $Matches[1]
        $prof = (netsh wlan show profile name="$profileName") -join "`n"
        if ($prof -match '802\.1X auth credential\s*:\s*User credential') {
            $cause = if ($u) { 'Update restarts are held off; a power cut longer than the battery lasts, or a crash, would still cause one.' }
                     else { 'Run "away-mode on" to hold off update restarts.' }
            $problems += "Wi-Fi '$profileName' signs in with your user account, so after a restart this PC stays offline until someone signs in at the keyboard. $cause Ethernet avoids this."
        }
    }

    Say ''
    if ($problems.Count) {
        Say 'WATCH OUT'
        foreach ($p in $problems) { Say "  - $p" }
    } else {
        Say 'Nothing to watch out for.'
    }
    return 0
}

# ---------------------------------------------------------------------------------------------
if ($Mode -eq 'daemon') { Invoke-Daemon; exit 0 }
if ($Mode -eq 'status') { exit (Invoke-Status) }

if (-not (Test-Admin)) {
    Write-Host "away-mode $Mode needs administrator rights: approve the Windows prompt."
    $out = Join-Path $env:TEMP "away-mode-$Mode.out.txt"
    Remove-Item $out -ErrorAction SilentlyContinue
    try {
        $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList `
            '-NoProfile', '-ExecutionPolicy', 'RemoteSigned', '-File', "`"$PSCommandPath`"", $Mode, '-OutFile', "`"$out`""
    } catch {
        Write-Host 'Not approved: nothing changed.'
        exit 1
    }
    if (Test-Path $out) { Get-Content $out -Encoding UTF8; Remove-Item $out -ErrorAction SilentlyContinue }
    exit $p.ExitCode
}

if ($Mode -eq 'on') { exit (Invoke-On) }
exit (Invoke-Off)
