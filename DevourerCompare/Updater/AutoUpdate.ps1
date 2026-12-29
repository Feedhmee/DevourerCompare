# Turns the daily automatic update on or off, using Windows Task Scheduler.
param([string]$StateDir = '')
$ErrorActionPreference = 'Stop'
$Name = 'Devourer Compare log update'
if (-not $StateDir) { $StateDir = Join-Path $env:LOCALAPPDATA 'DevourerCompare' }

try {
    if (Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue) {
        Write-Host 'Automatic update is ON.' -ForegroundColor Green
        if ((Read-Host 'Turn it off? (y/n)').Trim() -eq 'y') {
            Unregister-ScheduledTask -TaskName $Name -Confirm:$false
            Write-Host 'Automatic update is now OFF.' -ForegroundColor Yellow
        } else {
            Write-Host 'Nothing changed.'
        }
        exit 0
    }

    Write-Host 'Automatic update is OFF.' -ForegroundColor Yellow
    if (-not (Test-Path (Join-Path $StateDir 'client.txt'))) {
        Write-Host 'Run Update.bat once first, so your Warcraft Logs key is saved.'
        exit 1
    }
    $at = [DateTime]::MinValue
    while ($true) {
        $text = (Read-Host 'Daily time, for example 18:00 (press Enter for 18:00, n to cancel)').Trim()
        if ($text -eq 'n') { Write-Host 'Nothing changed.'; exit 0 }
        if (-not $text) { $text = '18:00' }
        if ([DateTime]::TryParseExact($text, [string[]]@('H:mm', 'HH:mm'), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$at)) { break }
        Write-Host 'Please type the time like 18:00.' -ForegroundColor Red
    }
    $script = Join-Path $PSScriptRoot 'Update.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`" -Auto"
    $trigger = New-ScheduledTaskTrigger -Daily -At $at
    # If the PC was off at that time, it runs once the PC is back on.
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 12)
    [void](Register-ScheduledTask -TaskName $Name -Action $action -Trigger $trigger -Settings $settings -Description 'Downloads new Warcraft Logs data for the Devourer Compare addon.')
    Write-Host "Automatic update is now ON, every day at $text." -ForegroundColor Green
    Write-Host 'Run this file again to turn it off.'
} catch {
    Write-Host "Could not change the setting: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
