#requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Baseline,
    [Parameter(Mandatory)][string]$Experimental,
    [Parameter(Mandatory)][string]$GameExe,
    [Parameter(Mandatory)][string]$PresentMon,
    [Parameter(Mandatory)][string]$CacheSnapshot,
    [Parameter(Mandatory)][string]$DataSnapshot,
    [Parameter(Mandatory)][string]$InputScript,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$CommonEnvironment,
    [string]$ExperimentalEnvironment,
    [ValidateSet('series-x', 'series-s')][string]$Console = 'series-x',
    [ValidateRange(1, 50)][int]$Pairs = 5,
    [ValidateRange(5, 14400)][int]$WarmupSeconds = 120,
    [ValidateRange(10, 14400)][int]$MeasureSeconds = 180,
    [ValidateRange(0, 3600)][int]$CooldownSeconds = 30,
    [ValidateRange(0, 32)][int]$GpuIndex = 0,
    [string]$Python = 'python'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$IsWindows) { throw 'Live capture requires Windows. Use compare_ab.py for saved captures.' }

function Resolve-LocalPath([string]$Path, [string]$Type) {
    if (!(Test-Path -LiteralPath $Path -PathType $Type)) { throw "Missing path: $Path" }
    (Resolve-Path -LiteralPath $Path).ProviderPath
}

function Read-Settings([string]$Path) {
    if (!$Path) { return @{} }
    $settings = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    if ($settings -isnot [System.Collections.IDictionary]) { throw "Expected a JSON object in $Path" }
    foreach ($key in $settings.Keys) {
        if ($key -cnotmatch '^LARP_[A-Z0-9_]+$' -or
            ($null -ne $settings[$key] -and $settings[$key] -isnot [string])) {
            throw "Use uppercase LARP_ environment names and string or null values in $Path."
        }
        if ($key -in $controlled) { throw "The benchmark controls $key." }
    }
    return $settings
}

function New-ProcessInfo([string]$Exe, [string[]]$Arguments) {
    $info = [Diagnostics.ProcessStartInfo]::new($Exe)
    $info.UseShellExecute = $false
    $info.WorkingDirectory = Split-Path -Parent $Exe
    foreach ($arg in $Arguments) { $info.ArgumentList.Add($arg) }
    return $info
}

function Start-LoggedProcess($Info, [string]$LogBase) {
    $Info.RedirectStandardOutput = $true
    $Info.RedirectStandardError = $true
    $stdout = [IO.File]::Create("$LogBase.stdout.log")
    $stderr = [IO.File]::Create("$LogBase.stderr.log")
    try {
        $process = [Diagnostics.Process]::Start($Info)
        return @{
            Process = $process
            StartQpc = [Diagnostics.Stopwatch]::GetTimestamp()
            Files = @($stdout, $stderr)
            Copies = @($process.StandardOutput.BaseStream.CopyToAsync($stdout),
                       $process.StandardError.BaseStream.CopyToAsync($stderr))
        }
    } catch {
        $stdout.Dispose()
        $stderr.Dispose()
        throw
    }
}

function Close-LoggedProcess($State, [bool]$Graceful) {
    if ($null -eq $State) { return $null }
    $process = $State.Process
    $forced = $false
    try {
        if (!$process.HasExited -and $Graceful) {
            $null = $process.CloseMainWindow()
            $null = $process.WaitForExit(5000)
        }
        if (!$process.HasExited) {
            $process.Kill($true)
            $null = $process.WaitForExit(5000)
            $forced = $true
        }
        $null = [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]$State.Copies, 5000)
        return @{ exit_code = if ($process.HasExited) { $process.ExitCode }; forced_stop = $forced }
    } finally {
        foreach ($file in $State.Files) { $file.Dispose() }
        $process.Dispose()
    }
}

function Read-GpuSample {
    if (!$smi) { return }
    $info = New-ProcessInfo $smi @('-i', "$GpuIndex",
        '--query-gpu=power.draw,temperature.gpu,utilization.gpu,fan.speed', '--format=csv,noheader,nounits')
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(1500)) {
            $process.Kill()
            return
        }
        $null = $errors.GetAwaiter().GetResult()
        if ($process.ExitCode -eq 0) {
            $values = $output.GetAwaiter().GetResult().Trim() -split '\s*,\s*'
            if ($values.Count -eq 4) { return ,$values }
        }
    } finally { $process.Dispose() }
}

function Add-TelemetrySample($App, $Samples) {
    if ($App.HasExited) { return }
    $App.Refresh()
    $sample = @{
        cpu_qpc = [Diagnostics.Stopwatch]::GetTimestamp()
        cpu_seconds = $App.TotalProcessorTime.TotalSeconds
        working_set_bytes = $App.WorkingSet64
        private_bytes = $App.PrivateMemorySize64
    }
    $gpu = $null
    try { $gpu = Read-GpuSample } catch { Write-Verbose "GPU sample unavailable: $_" }
    if ($null -ne $gpu) {
        $end = [Diagnostics.Stopwatch]::GetTimestamp()
        $sample.gpu_qpc = $sample.cpu_qpc + [long](($end - $sample.cpu_qpc) / 2)
        $sample.power_w, $sample.temperature_c, $sample.utilization_pct, $sample.fan_pct = $gpu
    }
    $Samples.Add($sample)
}

function Restore-Snapshot([string]$Source, [string]$Destination) {
    # Destination is dedicated scratch space in a newly created output directory.
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Recurse -Force }
    & robocopy.exe $Source $Destination /E /COPY:DAT /DCOPY:DAT /XJ /R:0 /W:0 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Snapshot restore failed with robocopy exit code $LASTEXITCODE." }
}

$controlled = @('LARP_CACHE_DIR', 'LARP_PIPELINE_CACHE_DIR', 'LARP_DATA_DIR', 'LARP_GAME_DIR',
    'LARP_INPUT_SCRIPT', 'LARP_GPU_TIMING', 'LARP_FRAME_GENERATION', 'LARP_MFG_UNLOCKER', 'LARP_PRELOAD',
    'LARP_NO_MODS')
$common = Read-Settings $CommonEnvironment
$experiment = Read-Settings $ExperimentalEnvironment
$builds = @{
    baseline = Resolve-LocalPath $Baseline Leaf
    experimental = Resolve-LocalPath $Experimental Leaf
}
$GameExe = Resolve-LocalPath $GameExe Leaf
$PresentMon = Resolve-LocalPath $PresentMon Leaf
$CacheSnapshot = Resolve-LocalPath $CacheSnapshot Container
$DataSnapshot = Resolve-LocalPath $DataSnapshot Container
$InputScript = Resolve-LocalPath $InputScript Leaf
$root = [IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $root) { throw 'Specify a new output directory.' }
foreach ($source in @($CacheSnapshot, $DataSnapshot)) {
    $prefix = $source.TrimEnd('\') + '\'
    if ($root.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output directory must be outside both snapshot folders.'
    }
    if ((Get-Item -LiteralPath $source).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -or
        (Get-ChildItem -LiteralPath $source -Force -Recurse -Attributes ReparsePoint | Select-Object -First 1)) {
        throw "Snapshots must be plain directory trees: $source"
    }
}
$smiCommand = Get-Command nvidia-smi.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$smi = if ($smiCommand) { $smiCommand.Source }
$null = New-Item -ItemType Directory -Path $root
$inputCopy = Join-Path $root 'input.txt'
Copy-Item -LiteralPath $InputScript -Destination $inputCopy
$cache = Join-Path $root 'working-cache'
$data = Join-Path $root 'working-data'
$frequency = [Diagnostics.Stopwatch]::Frequency
$labels = @('baseline', 'experimental')
@{
    pairs = $Pairs; console = $Console; warmup_seconds = $WarmupSeconds
    measure_seconds = $MeasureSeconds; cooldown_seconds = $CooldownSeconds
    input_sha256 = (Get-FileHash -LiteralPath $inputCopy).Hash
    presentmon_sha256 = (Get-FileHash -LiteralPath $PresentMon).Hash
    baseline_sha256 = (Get-FileHash -LiteralPath $builds.baseline).Hash
    experimental_sha256 = (Get-FileHash -LiteralPath $builds.experimental).Hash
    gpu_index = $GpuIndex; logical_processors = [Environment]::ProcessorCount
    windows_version = [Environment]::OSVersion.Version.ToString()
    game_sha256 = (Get-FileHash -LiteralPath $GameExe).Hash
    common_environment = $common; experimental_environment = $experiment
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $root 'series.json') -Encoding utf8

for ($pair = 1; $pair -le $Pairs; $pair++) {
    for ($slot = 0; $slot -lt 2; $slot++) {
        $label = $labels[($pair - 1 + $slot) % 2]
        $run = Join-Path $root ('{0:D2}-{1}' -f $pair, $label)
        $null = New-Item -ItemType Directory -Path $run
        $samples = [Collections.Generic.List[object]]::new()
        $app = $pm = $null
        $restored = $false
        $record = @{ pair = $pair; arm = $label; qpc_frequency = $frequency }
        try {
            Restore-Snapshot $CacheSnapshot $cache
            Restore-Snapshot $DataSnapshot $data
            # Exclude old crash evidence from the restored save tree.
            Get-ChildItem -LiteralPath $data -Recurse -File -Filter crashes.log |
                Remove-Item -Force
            $restored = $true
            $info = New-ProcessInfo $builds[$label] @('run', $GameExe, '--execute', '--console', $Console)
            # Strip inherited LARP switches so the JSON files describe the experiment.
            foreach ($key in @($info.Environment.Keys)) {
                if ($key -like 'LARP_*') { $null = $info.Environment.Remove($key) }
            }
            $settings = @{} + $common
            if ($label -eq 'experimental') {
                foreach ($key in $experiment.Keys) { $settings[$key] = $experiment[$key] }
            }
            foreach ($key in $settings.Keys) {
                if ($null -ne $settings[$key]) { $info.Environment[$key] = $settings[$key] }
            }
            $info.Environment['LARP_CACHE_DIR'] = $cache
            $info.Environment['LARP_PIPELINE_CACHE_DIR'] = Join-Path $cache 'pipelines'
            $info.Environment['LARP_DATA_DIR'] = $data
            $info.Environment['LARP_INPUT_SCRIPT'] = $inputCopy
            $info.Environment['LARP_GPU_TIMING'] = '0'
            $info.Environment['LARP_FRAME_GENERATION'] = 'off'
            $info.Environment['LARP_MFG_UNLOCKER'] = '0'
            $info.Environment['LARP_NO_MODS'] = '1'
            $info.Environment['LARP_PRELOAD'] = '0'
            $app = Start-LoggedProcess $info (Join-Path $run 'larp')
            $record.pid = $app.Process.Id
            Write-Host "Pair $pair, $label, PID $($record.pid)"
            $record.start_qpc = $app.StartQpc + $WarmupSeconds * $frequency
            $record.end_qpc = $record.start_qpc + $MeasureSeconds * $frequency
            if ($app.Process.WaitForExit(($WarmupSeconds - 3) * 1000)) { throw 'Larp exited during warmup.' }

            $pmInfo = New-ProcessInfo $PresentMon @('--process_id', "$($record.pid)", '--v1_metrics',
                '--qpc_time', '--no_console_stats', '--timed', "$($MeasureSeconds + 8)",
                '--terminate_after_timed', '--session_name', "LarpAB-$PID-$pair-$label",
                '--output_file', (Join-Path $run 'presentmon.csv'))
            $pm = Start-LoggedProcess $pmInfo (Join-Path $run 'presentmon')
            Add-TelemetrySample $app.Process $samples
            while ([Diagnostics.Stopwatch]::GetTimestamp() -lt $record.end_qpc) {
                if ($app.Process.WaitForExit(1000)) { throw 'Larp exited during measurement.' }
                if ($pm.Process.HasExited) { throw 'PresentMon exited during measurement.' }
                Add-TelemetrySample $app.Process $samples
            }
            # Ensure GPU query midpoints bracket the end after a slow sample.
            Add-TelemetrySample $app.Process $samples
            if (!$pm.Process.WaitForExit(15000)) { throw 'PresentMon did not finish its timed capture.' }
        } catch {
            $record.error = $_.Exception.Message
            Write-Warning "Pair $pair, $($label): $($record.error)"
        } finally {
            $record.app_exited_before_cleanup = $null -ne $app -and $app.Process.HasExited
            try { $record.presentmon = Close-LoggedProcess $pm $false }
            finally { $record.app = Close-LoggedProcess $app $true }
            if ($restored) {
                $logs = @(Get-ChildItem -LiteralPath $data -Recurse -File -Filter crashes.log)
                for ($i = 0; $i -lt $logs.Count; $i++) {
                    Copy-Item -LiteralPath $logs[$i].FullName -Destination (Join-Path $run "crashes-$i.log")
                }
            }
            $record | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $run 'run.json') -Encoding utf8
            ConvertTo-Json -InputObject ($samples.ToArray()) -Depth 4 |
                Set-Content -LiteralPath (Join-Path $run 'telemetry.json') -Encoding utf8
        }
        if ($CooldownSeconds -gt 0 -and !($pair -eq $Pairs -and $slot -eq 1)) {
            Start-Sleep -Seconds $CooldownSeconds
        }
    }
}

& $Python (Join-Path $PSScriptRoot 'compare_ab.py') $root
exit $LASTEXITCODE
