<#
.SYNOPSIS
    Builds the single-file vqrlib web receiver (web/receiver.html).

.DESCRIPTION
    Compiles core/vqrlib-wasm to wasm32-unknown-unknown (if cargo + the target
    are available; otherwise reuses an existing build), then injects the wasm
    as base64 into web/receiver.template.html, producing one self-contained
    HTML file. Open web/receiver.html directly in a browser (file:// is a
    secure context, so the camera works) — no server needed.

.EXAMPLE
    ./scripts/build-web-receiver.ps1
    ./scripts/build-web-receiver.ps1 -WasmPath core\target\wasm32-unknown-unknown\release\vqrlib_wasm.wasm
#>
param(
    [string]$WasmPath,
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$template = Join-Path $root "web\receiver.template.html"
$outFile = Join-Path $root "web\receiver.html"
$defaultWasm = Join-Path $root "core\target\wasm32-unknown-unknown\release\vqrlib_wasm.wasm"

if (-not $SkipBuild -and -not $WasmPath) {
    Write-Host "==> building vqrlib-wasm (wasm32-unknown-unknown, release)" -ForegroundColor Cyan
    Push-Location (Join-Path $root "core")
    try {
        # --message-format=short works around a rustc diagnostic-renderer ICE
        # that some toolchain versions hit on ordinary warnings.
        cargo build -p vqrlib-wasm --release --target wasm32-unknown-unknown --message-format=short
        if ($LASTEXITCODE) { throw "cargo build failed" }
    } finally { Pop-Location }
}

if (-not $WasmPath) { $WasmPath = $defaultWasm }
if (-not (Test-Path $WasmPath)) {
    throw "wasm not found: $WasmPath (build it first, or pass -WasmPath)"
}

Write-Host "==> embedding $((Get-Item $WasmPath).Length / 1KB -as [int]) KB wasm into $outFile" -ForegroundColor Cyan
$b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($WasmPath))
$html = (Get-Content $template -Raw).Replace("__WASM_B64__", $b64)
if ($html.Contains("__WASM_B64__")) { throw "template placeholder not replaced" }
Set-Content -Path $outFile -Value $html -NoNewline -Encoding utf8

Write-Host "Done: $outFile ($([math]::Round((Get-Item $outFile).Length / 1KB)) KB)" -ForegroundColor Green
Write-Host "Open it directly in a browser, or serve the folder:  python -m http.server"