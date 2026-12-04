# Ensure long-running scheduled tasks are never killed by Task Scheduler.
#
# A task created with defaults gets "Stop the task if it runs longer than 3 days"
# (ExecutionTimeLimit PT72H). For a server that means a silent TerminateProcess
# exactly 72h after each start (seen on the flow dashboard, 2026-11-15 and 11-18).
#
# Exit codes: 0 = all fine, 10 = at least one task changed (caller should restart
# the services so the running instances are replaced), 1 = could not check/change.
#
# It also keeps the updater task windowless (see Set-UpdateTaskWindowless below).
param(
    [string[]]$TaskName = @("ProductionHubApi", "ProductionHubPortal", "ProductionHubWatcher"),
    [string]$UpdateTaskName = "ProductionHubUpdate"
)

function Set-UpdateTaskWindowless([string]$Name) {
    # The updater runs with highest privileges on the logged-on desktop. Started as
    # "powershell.exe -WindowStyle Hidden" its console window is created first and hidden
    # afterwards, and takes the foreground until the run ends; a normal-privilege program
    # (the ERP automation) cannot move the mouse meanwhile (seen 2026-12-04).
    # wscript.exe + run-hidden.js creates no window at all. This is the one place that
    # defines the updater's action; the install script calls this file too.
    # It never affects the exit code (no service restart is needed for it) and applies
    # from the task's next run.
    $launcher = Join-Path $PSScriptRoot "run-hidden.js"
    $script = Join-Path $PSScriptRoot "ops-update.ps1"
    $wscript = Join-Path $env:SystemRoot "System32\wscript.exe"
    foreach ($f in @($launcher, $script, $wscript)) {
        if (-not (Test-Path -LiteralPath $f)) { return }
    }
    $task = Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    if (-not $task) { return }

    $switches = '//B //Nologo //E:JScript "{0}" "{1}"'
    $arguments = $switches -f $launcher, $script
    $actions = @($task.Actions)
    if ($actions.Count -eq 1 -and
        ([string]$actions[0].Execute).Trim('"') -ieq $wscript -and
        [string]$actions[0].Arguments -eq $arguments) {
        return
    }

    # Self-test before switching: a broken launcher (Windows Script Host disabled, ...)
    # would stop the updater for good, and then no push could repair this PC.
    $probe = Join-Path $env:TEMP ("run-hidden-probe-{0}.ps1" -f $PID)
    $code = "not run"
    try {
        Set-Content -LiteralPath $probe -Value "exit 7" -Encoding ASCII
        $p = Start-Process -FilePath $wscript -ArgumentList ($switches -f $launcher, $probe) -PassThru
        $null = $p.Handle   # keeps ExitCode readable after WaitForExit(timeout)
        if ($p.WaitForExit(60000)) {
            $code = $p.ExitCode
        } else {
            Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
            $code = "timeout"
        }
    } catch {
        $code = "error: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
    }
    if ("$code" -ne "7") {
        Write-Output "ensure-task-settings: windowless launcher self-test failed ($code) - ${Name} action left unchanged"
        return
    }

    $old = (@($actions | ForEach-Object { "$($_.Execute) $($_.Arguments)".Trim() }) -join " ; ")
    try {
        $root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
        $action = New-ScheduledTaskAction -Execute $wscript -Argument $arguments -WorkingDirectory $root
        Set-ScheduledTask -TaskName $Name -TaskPath $task.TaskPath -Action $action -ErrorAction Stop | Out-Null
        Write-Output "ensure-task-settings: ${Name} action set to windowless launcher (was: $old)"
    } catch {
        Write-Output "ensure-task-settings: could not change ${Name} action: $($_.Exception.Message)"
    }
}

Set-UpdateTaskWindowless $UpdateTaskName

$changedAny = $false
$failed = $false

foreach ($name in $TaskName) {
    try {
        $task = Get-ScheduledTask -TaskName $name -ErrorAction Stop
    } catch {
        Write-Output "ensure-task-settings: cannot read task ${name}: $($_.Exception.Message)"
        $failed = $true
        continue
    }

    $s = $task.Settings
    $changes = @()
    if ($s.ExecutionTimeLimit -ne "PT0S") {
        $changes += "ExecutionTimeLimit $($s.ExecutionTimeLimit) -> PT0S"
        $s.ExecutionTimeLimit = "PT0S"
    }
    if ($s.StopIfGoingOnBatteries) {
        $changes += "StopIfGoingOnBatteries -> False"
        $s.StopIfGoingOnBatteries = $false
    }
    if ($s.DisallowStartIfOnBatteries) {
        $changes += "DisallowStartIfOnBatteries -> False"
        $s.DisallowStartIfOnBatteries = $false
    }
    if ($changes.Count -eq 0) { continue }

    try {
        Set-ScheduledTask -InputObject $task -ErrorAction Stop | Out-Null
    } catch {
        Write-Output "ensure-task-settings: update ${name} failed: $($_.Exception.Message)"
        $failed = $true
        continue
    }
    Write-Output "ensure-task-settings: ${name} updated: $($changes -join '; ')"
    $changedAny = $true
}

if ($changedAny) { exit 10 }
if ($failed) { exit 1 }
exit 0
