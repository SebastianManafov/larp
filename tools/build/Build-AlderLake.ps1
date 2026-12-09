#requires -Version 7.2
[CmdletBinding()]
param(
    [ValidateSet('Release', 'Instrument', 'Optimize')]
    [string]$Mode = 'Release',
    [string]$ProfileDirectory,
    [string]$OutputRoot,
    [ValidateSet('thin', 'fat')]
    [string]$Lto = 'thin',
    [ValidateRange(1, 256)]
    [int]$CodegenUnits
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
    throw 'Build on native Windows x64 with the MSVC toolchain and Windows SDK.'
}
$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../..')).ProviderPath
if (!$OutputRoot) { $OutputRoot = Join-Path $root 'target/alderlake' }
$OutputRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot)
$target = 'x86_64-pc-windows-msvc'

function Assert-NativeSuccess([string]$Step) {
    if ($LASTEXITCODE -ne 0) { throw "$Step failed with exit code $LASTEXITCODE." }
}

$previous = @{}
$overrides = @('CARGO_ENCODED_RUSTFLAGS', 'CARGO_TARGET_DIR',
    'CARGO_PROFILE_RELEASE_LTO', 'CARGO_PROFILE_RELEASE_CODEGEN_UNITS')
foreach ($name in $overrides) {
    $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
Push-Location -LiteralPath $root
try {
    $cpuList = & rustc --print target-cpus --target $target
    Assert-NativeSuccess 'Rust target CPU query'
    if (!(@($cpuList) -match '^\s+alderlake(?:\s|$)')) {
        throw 'The selected Rust toolchain does not report alderlake support.'
    }

    $flags = @('-Ctarget-cpu=alderlake')
    if ($Mode -in 'Instrument', 'Optimize') {
        if (!$ProfileDirectory) { throw 'Specify a writable -ProfileDirectory for PGO.' }
        $ProfileDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ProfileDirectory)
        $null = New-Item -ItemType Directory -Force -Path $ProfileDirectory
        $profiles = @(Get-ChildItem -LiteralPath $ProfileDirectory -Filter '*.profraw' -File)
        if ($Mode -eq 'Instrument') {
            if ($profiles.Count) { throw 'Use an empty profile directory to record a new experiment.' }
            $flags += "-Cprofile-generate=$ProfileDirectory"
        } else {
            if (!$profiles.Count) { throw 'No .profraw files were collected in this directory.' }
            $sysroot = & rustc --print sysroot
            Assert-NativeSuccess 'Rust sysroot query'
            $profdata = Join-Path $sysroot "lib/rustlib/$target/bin/llvm-profdata.exe"
            if (!(Test-Path -LiteralPath $profdata -PathType Leaf)) {
                throw 'Install llvm-tools-preview for the repository toolchain before merging profiles.'
            }
            $merged = Join-Path $ProfileDirectory 'merged.profdata'
            & $profdata merge --failure-mode=any -o $merged $profiles.FullName
            Assert-NativeSuccess 'LLVM profile merge'
            $flags += "-Cprofile-use=$merged"
        }
    }

    # Cargo's encoded form preserves paths with spaces as a single rustc argument.
    $env:CARGO_ENCODED_RUSTFLAGS = $flags -join [char]31
    $env:CARGO_TARGET_DIR = Join-Path $OutputRoot $Mode.ToLowerInvariant()
    $env:CARGO_PROFILE_RELEASE_LTO = $Lto
    if ($PSBoundParameters.ContainsKey('CodegenUnits')) {
        $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "$CodegenUnits"
    } else {
        Remove-Item Env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS -ErrorAction SilentlyContinue
    }
    & cargo build --locked --release --target $target -p larp
    Assert-NativeSuccess "Alder Lake $Mode build"
    $exe = Join-Path $env:CARGO_TARGET_DIR "$target/release/larp.exe"
    if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw "Missing built executable: $exe" }
    Write-Output $exe
    if ($Mode -eq 'Instrument') {
        Write-Host ('Set LLVM_PROFILE_FILE before gameplay to ' +
            (Join-Path $ProfileDirectory 'larp-%p-%m.profraw') +
            ' and close Larp normally to flush the profile.')
    }
} finally {
    foreach ($name in $overrides) {
        [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
    }
    Pop-Location
}
