# real-caffeinate: blocks all sleep (including lid close) until Ctrl-C
#   -t <seconds>  stop after that long
#   -p            power-conscious mode: stop by itself after 5 minutes unplugged
function Invoke-RealCaffeinate {
    param(
        [Alias('t')][int]$Seconds = 0,
        [Alias('p')][switch]$PowerConscious
    )

    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $coffee  = [char]::ConvertFromUtf32(0x2615)
    $sleepy  = [char]::ConvertFromUtf32(0x1F634)
    $grimace = [char]::ConvertFromUtf32(0x1F62C)
    $plug    = [char]::ConvertFromUtf32(0x1F50C)
    $battery = [char]::ConvertFromUtf32(0x1F50B)

    # -p: how long it may run unplugged before it stops itself.
    $UnpluggedLimit = 300
    if ($PowerConscious) {
        # Not added to Caff.Power below: a shell that already loaded the old type keeps it.
        Add-Type -AssemblyName System.Windows.Forms
    }
    # 'Unknown' counts as plugged in: only a definite "on battery" stops the run.
    $unplugged = { [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -eq 'Offline' }

    $sig = '[DllImport("kernel32.dll", SetLastError = true)] public static extern uint SetThreadExecutionState(uint esFlags);'
    $p = if ('Caff.Power' -as [type]) { 'Caff.Power' -as [type] }
         else { Add-Type -MemberDefinition $sig -Name Power -Namespace Caff -PassThru }

    # No ES_DISPLAY_REQUIRED: the screen still turns off on its normal timeout.
    $KEEP_AWAKE = [uint32]2147483648 -bor 0x00000001                  # CONTINUOUS | SYSTEM
    $RELEASE    = [uint32]2147483648                                  # CONTINUOUS

    # A second instance would read the first one's "Do nothing" as the original value and
    # restore that, leaving lid close disabled for good.
    $lock = Join-Path $env:TEMP 'real-caffeinate.lock'
    if ((Test-Path $lock) -and (Get-Process -Id (Get-Content $lock) -ErrorAction SilentlyContinue)) {
        Write-Host "$grimace real-caffeinate is already running (PID $(Get-Content $lock))."
        return
    }

    # Power-plan settings held for the run. SetThreadExecutionState alone isn't enough:
    # lid close ignores it, and vendor power utilities can let an idle sleep through anyway --
    # after which "hibernate after" turns a short nap into a full hibernate.
    $settings = @(
        @{ Name = 'lid close';       Sub = '4f971e89-eebd-4455-a8de-9e59040e7347'; Set = '5ca83367-6e45-459f-a27b-476b1d01c936'; Target = 0 }  # LIDACTION -> Do nothing
        @{ Name = 'sleep button';    Sub = '4f971e89-eebd-4455-a8de-9e59040e7347'; Set = '96996bc0-ad50-47ec-923b-6f41874dd9eb'; Target = 4 }  # SBUTTONACTION -> Turn off the display
        @{ Name = 'sleep after';     Sub = '238c9fa8-0aad-41ed-83f4-97be242c8f20'; Set = '29f6c1db-86da-48c5-9fdb-f2b67b1f44da'; Target = 0 }  # STANDBYIDLE -> Never
        @{ Name = 'hibernate after'; Sub = '238c9fa8-0aad-41ed-83f4-97be242c8f20'; Set = '9d7815a6-7ee4-497e-8888-515a05f02364'; Target = 0 }  # HIBERNATEIDLE -> Never
    )

    # Lid close is a hidden setting on many laptops, so `powercfg /query` leaves it out
    # entirely -- `/qh` includes hidden settings.
    $scheme = [regex]::Match((powercfg /getactivescheme), '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}').Value
    foreach ($s in $settings) {
        $q = (powercfg /qh $scheme $s.Sub $s.Set) -join "`n"
        $s.AC  = if ($q -match 'Current AC[^:]*:\s*(0x[0-9a-f]+)') { $Matches[1] }
        $s.DC  = if ($q -match 'Current DC[^:]*:\s*(0x[0-9a-f]+)') { $Matches[1] }
        $s.Key = "HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\$scheme\$($s.Sub)\$($s.Set)"
    }

    # Only touch a setting if we know what to put back.
    $held    = @($settings | Where-Object { $scheme -and $_.AC -and $_.DC })
    $skipped = @($settings | Where-Object { $held -notcontains $_ } | ForEach-Object { $_.Name })

    $restore = (@($held | ForEach-Object {
        "powercfg /setacvalueindex $scheme $($_.Sub) $($_.Set) $($_.AC); powercfg /setdcvalueindex $scheme $($_.Sub) $($_.Set) $($_.DC)"
    }) + "powercfg /setactive $scheme") -join '; '

    $apply = {
        $ok = $true
        foreach ($s in $held) {
            powercfg /setacvalueindex $scheme $s.Sub $s.Set $s.Target | Out-Null; $ok = $ok -and $LASTEXITCODE -eq 0
            powercfg /setdcvalueindex $scheme $s.Sub $s.Set $s.Target | Out-Null; $ok = $ok -and $LASTEXITCODE -eq 0
        }
        powercfg /setactive $scheme | Out-Null
        $ok
    }

    # Reads the plan straight from the registry, so polling doesn't spawn a powercfg each time.
    $drifted = {
        foreach ($s in $held) {
            $v = Get-ItemProperty $s.Key -ErrorAction SilentlyContinue
            if (-not $v -or $v.ACSettingIndex -ne $s.Target -or $v.DCSettingIndex -ne $s.Target) { return $true }
        }
        $false
    }

    $watchdog = $null

    Set-Content -Path $lock -Value $PID
    try {
        $ok = $false
        if ($held) {
            $ok = & $apply

            # Restores the plan if this shell dies without running `finally`
            # (window closed, process killed).
            $wd  = "Wait-Process -Id $PID -ErrorAction SilentlyContinue; $restore; Remove-Item '$lock' -ErrorAction SilentlyContinue"
            $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wd))
            $watchdog = Start-Process powershell -WindowStyle Hidden -PassThru -ArgumentList '-NoProfile', '-EncodedCommand', $enc
        }

        $mode = if ($PowerConscious) { " Power-conscious mode: stops by itself after $($UnpluggedLimit / 60) minutes unplugged." }
        if ($ok -and -not $skipped) {
            Write-Host "$coffee Sleep fully disabled (lid-close too; the sleep button just turns off the screen).$mode Press Ctrl-C to stop."
        } else {
            Write-Host "$grimace Awake, but couldn't change: $(if ($skipped) { $skipped -join ', ' } else { 'some power-plan settings' }).$mode Press Ctrl-C to stop."
        }

        # A Stopwatch, not the clock: a clock change can't stretch or cut the unplugged time.
        $offFor = $null
        if ($PowerConscious -and (& $unplugged)) {
            $offFor = [Diagnostics.Stopwatch]::StartNew()
            Write-Host "$plug Not plugged in: stopping at $((Get-Date).AddSeconds($UnpluggedLimit).ToString('HH:mm:ss')) unless it's plugged in by then."
        }

        [void]$p::SetThreadExecutionState($KEEP_AWAKE)
        $end  = if ($Seconds -gt 0) { (Get-Date).AddSeconds($Seconds) }
        $tick = 0
        while (-not $end -or (Get-Date) -lt $end) {
            Start-Sleep -Seconds 1

            # Vendor power utilities (Acer Quick Access, for one) re-apply the power plan every
            # few minutes, undoing the settings above -- so check every 5 s and put them back.
            $tick++
            if ($tick % 5) { continue }
            [void]$p::SetThreadExecutionState($KEEP_AWAKE)
            if ($held -and (& $drifted)) {
                [void](& $apply)
                Write-Host "$grimace $(Get-Date -Format HH:mm:ss) Something changed the power plan - put it back."
            }

            if ($PowerConscious) {
                if (& $unplugged) {
                    if (-not $offFor) {
                        $offFor = [Diagnostics.Stopwatch]::StartNew()
                        Write-Host "$plug $(Get-Date -Format HH:mm:ss) Unplugged: stopping at $((Get-Date).AddSeconds($UnpluggedLimit).ToString('HH:mm:ss')) unless it's plugged back in."
                    } elseif ($offFor.Elapsed.TotalSeconds -ge $UnpluggedLimit) {
                        Write-Host "$battery $(Get-Date -Format HH:mm:ss) Unplugged for $($UnpluggedLimit / 60) minutes: stopping."
                        break
                    }
                } elseif ($offFor) {
                    $offFor = $null
                    Write-Host "$plug $(Get-Date -Format HH:mm:ss) Plugged back in: staying awake."
                }
            }
        }
    }
    finally {
        [void]$p::SetThreadExecutionState($RELEASE)
        if ($held) { Invoke-Expression $restore }
        if ($watchdog) { Stop-Process -Id $watchdog.Id -ErrorAction SilentlyContinue }
        Remove-Item $lock -ErrorAction SilentlyContinue
        Write-Host "$sleepy Sleep re-enabled."
    }
}
Set-Alias real-caffeinate Invoke-RealCaffeinate
