# real-caffeinate: blocks all sleep (including lid close) until Ctrl-C
function Invoke-RealCaffeinate {
    param([Alias('t')][int]$Seconds = 0)

    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $coffee  = [char]::ConvertFromUtf32(0x2615)
    $sleepy  = [char]::ConvertFromUtf32(0x1F634)
    $grimace = [char]::ConvertFromUtf32(0x1F62C)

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

    # Lid close action. It's a hidden setting on many laptops, so `powercfg /query` leaves it
    # out entirely -- `/qh` includes hidden settings.
    $sub = '4f971e89-eebd-4455-a8de-9e59040e7347'
    $set = '5ca83367-6e45-459f-a27b-476b1d01c936'
    $scheme = [regex]::Match((powercfg /getactivescheme), '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}').Value
    $q  = (powercfg /qh $scheme $sub $set) -join "`n"
    $ac = if ($q -match 'Current AC[^:]*:\s*(0x[0-9a-f]+)') { $Matches[1] }
    $dc = if ($q -match 'Current DC[^:]*:\s*(0x[0-9a-f]+)') { $Matches[1] }

    $restore  = "powercfg /setacvalueindex $scheme $sub $set $ac; powercfg /setdcvalueindex $scheme $sub $set $dc; powercfg /setactive $scheme"
    $lid      = $false
    $watchdog = $null

    Set-Content -Path $lock -Value $PID
    try {
        # Only touch the lid setting if we know what to put back.
        if ($scheme -and $ac -and $dc) {
            powercfg /setacvalueindex $scheme $sub $set 0
            $ok = $LASTEXITCODE -eq 0
            powercfg /setdcvalueindex $scheme $sub $set 0
            $ok = $ok -and $LASTEXITCODE -eq 0
            powercfg /setactive $scheme
            $lid = $true

            # Restores the lid setting if this shell dies without running `finally`
            # (window closed, process killed).
            $wd  = "Wait-Process -Id $PID -ErrorAction SilentlyContinue; $restore; Remove-Item '$lock' -ErrorAction SilentlyContinue"
            $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wd))
            $watchdog = Start-Process powershell -WindowStyle Hidden -PassThru -ArgumentList '-NoProfile', '-EncodedCommand', $enc
        }

        if ($lid -and $ok) {
            Write-Host "$coffee Sleep fully disabled (lid-close too). Press Ctrl-C to stop."
        } else {
            Write-Host "$grimace Couldn't change the lid-close action - awake, but lid close will still sleep. Press Ctrl-C to stop."
        }

        [void]$p::SetThreadExecutionState($KEEP_AWAKE)
        if ($Seconds -gt 0) { Start-Sleep -Seconds $Seconds }
        else { while ($true) { Start-Sleep -Seconds 1 } }
    }
    finally {
        [void]$p::SetThreadExecutionState($RELEASE)
        if ($lid) { Invoke-Expression $restore }
        if ($watchdog) { Stop-Process -Id $watchdog.Id -ErrorAction SilentlyContinue }
        Remove-Item $lock -ErrorAction SilentlyContinue
        Write-Host "$sleepy Sleep re-enabled."
    }
}
Set-Alias real-caffeinate Invoke-RealCaffeinate
