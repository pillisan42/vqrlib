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

    Requires: Rust, and the Android NDK (path set in core/.cargo/config.toml).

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
        foreach ($target in @("aarch64-linux-android", "armv7-linux-androideabi", "x86_64-linux-android")) {
            Write-Host "`n==> ANDROID $target" -ForegroundColor Cyan
            cargo $cmd -p vqrlib-ffi -p vqrlib-jni --no-default-features --release --target $target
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
