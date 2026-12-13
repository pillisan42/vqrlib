<#
.SYNOPSIS
    Builds every Rust artifact vqrlib needs, for every target we ship.

.DESCRIPTION
    Produces:
      desktop (host)   : vqrlib_ffi.dll / vqrlib_jni.dll        -> Java, JavaFX, Flutter desktop
      android arm64    : libvqrlib_ffi.so / libvqrlib_jni.so    -> Flutter Android, Android Java
      android armv7    : (same)
      android x86_64   : (same, for the emulator)

    Android builds pass --no-default-features on purpose: the `capture` feature
    pulls in nokhwa / xcap / arboard, none of which target Android. On Android the
    camera is owned by Kotlin/Dart and frames are pushed in with
    vqr_receiver_push_gray.

    Requires: Rust, and the Android NDK. The NDK is located automatically
    ($env:ANDROID_NDK_HOME, $env:ANDROID_HOME\ndk\*, or the usual install
    locations) and core/.cargo/config.toml is generated from
    core/.cargo/config.toml.example - no machine-specific paths are stored
    in the repository.

.EXAMPLE
    ./build-rust.ps1              # host + all Android ABIs
    ./build-rust.ps1 -HostOnly    # host only
    ./build-rust.ps1 -Check       # cargo check only, no codegen
#>
param(
    [switch]$HostOnly,
    [switch]$Check
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Push-Location (Join-Path $root "core")

try {
    $cmd = if ($Check) { "check" } else { "build" }

    Write-Host "`n==> HOST (desktop: Windows/macOS/Linux)" -ForegroundColor Cyan
    if ($Check) {
        cargo check --workspace --all-targets
    } else {
        cargo build --workspace --release
    }

    if (-not $HostOnly) {
        # Locate the NDK and (re)generate the machine-specific cargo config.
        $ndk = $null
        if ($env:ANDROID_NDK_HOME -and (Test-Path $env:ANDROID_NDK_HOME)) { $ndk = $env:ANDROID_NDK_HOME }
        # Prefer numeric-versioned NDK dirs (newest first): legacy
        # "android-ndk-rNN" names sort ahead of digits with a plain string
        # sort, and r23c cannot link fast_qr's cdylib on Windows.
        function Select-Ndk([string]$path) {
            $all = Get-ChildItem $path -Directory -ErrorAction SilentlyContinue
            $pick = $all | Where-Object { $_.Name -match '^\d' } |
                    Sort-Object Name -Descending | Select-Object -First 1
            if (-not $pick) { $pick = $all | Sort-Object Name -Descending | Select-Object -First 1 }
            if ($pick) { $pick.FullName }
        }
        if (-not $ndk -and $env:ANDROID_HOME) {
            $ndk = Select-Ndk "$env:ANDROID_HOME\ndk"
        }
        if (-not $ndk) {
            # Usual per-user install location, any user on this machine.
            $ndk = Select-Ndk "C:\Users\*\AppData\Local\Android\Sdk\ndk"
        }
        if (-not $ndk) { throw "Android NDK not found. Set `$env:ANDROID_NDK_HOME (or ANDROID_HOME)." }
        if ($env:OS -eq "Windows_NT") { $hostDir = "windows-x86_64"; $exe = ".cmd" }
        elseif ($IsMacOS) { $hostDir = "darwin-x86_64"; $exe = "" }
        else { $hostDir = "linux-x86_64"; $exe = "" }
        $example = Get-Content (Join-Path $root "core\.cargo\config.toml.example") -Raw
        $example = $example.Replace("__NDK__", $ndk.Replace("\", "/")).Replace("__HOST__", $hostDir).Replace("__EXE__", $exe)
        Set-Content -Path (Join-Path $root "core\.cargo\config.toml") -Value $example -NoNewline
        Write-Host "cargo config generated (NDK: $ndk)" -ForegroundColor Green

        foreach ($target in @("aarch64-linux-android", "armv7-linux-androideabi", "x86_64-linux-android")) {
            Write-Host "`n==> ANDROID $target" -ForegroundColor Cyan
            cargo $cmd -p vqrlib-ffi -p vqrlib-jni -p vqrlib-camera --no-default-features --release --target $target
        }

        Write-Host "`n==> Android artifacts" -ForegroundColor Green
        foreach ($t in @("aarch64-linux-android", "armv7-linux-androideabi", "x86_64-linux-android")) {
            Get-ChildItem "target/$t/release/*.so" -ErrorAction SilentlyContinue |
                ForEach-Object { "  {0,-28} {1:N1} MB" -f $_.Name, ($_.Length / 1MB) }
        }
    }

    Write-Host "`n==> Host artifacts" -ForegroundColor Green
    Get-ChildItem "target/release/vqrlib_*.dll" -ErrorAction SilentlyContinue |
        ForEach-Object { "  {0,-28} {1:N1} MB" -f $_.Name, ($_.Length / 1MB) }

    Write-Host "`nBuild complete." -ForegroundColor Green
}
finally {
    Pop-Location
}
