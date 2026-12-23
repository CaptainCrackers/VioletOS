# Native Windows tests for the Violet companion. No handset or cloud account needed.
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
$manifest = Join-Path $PSScriptRoot 'Cargo.toml'
$relayScript = Join-Path $repo 'tools\chariot-relay\relay.py'
$python = (Get-Command python -ErrorAction Stop).Source

cargo test --locked --manifest-path $manifest --features desktop
if ($LASTEXITCODE -ne 0) { throw 'Rust tests failed' }
Push-Location -LiteralPath $PSScriptRoot
try {
    & $python -B -m unittest test_build_python test_windows_qemu test_embedded_emulator test_pc_audio test_prepare_python_runtime test_generate_app test_debug_app test_build_native test_update_windows
    if ($LASTEXITCODE -ne 0) { throw 'Python host tests failed' }
} finally { Pop-Location }

$oldBundle = $env:VIOLET_WINDOWS_TEST_BUNDLE
if ($env:VIOLET_WINDOWS_TEST_PYTHON_RUNTIME -eq '1') {
    $env:VIOLET_WINDOWS_TEST_BUNDLE = Join-Path $PSScriptRoot 'target/test-guest-bundle.vbdl'
    & $python -B (Join-Path $PSScriptRoot 'build_python.py') (Join-Path $PSScriptRoot 'tests/guest_bundle') $env:VIOLET_WINDOWS_TEST_BUNDLE --bundle --check
    if ($LASTEXITCODE -ne 0) { throw 'Test bundle preparation failed' }
}
$oldRelay = $env:VIOLET_WINDOWS_TEST_RELAY
try {
    foreach ($mode in @('websocket','poll')) {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        $listener.Stop()
        $arguments = @('"' + $relayScript + '"', '--host', '127.0.0.1', '--port', "$port")
        if ($mode -eq 'poll') { $arguments += '--poll-only' }
        $relay = Start-Process -FilePath $python -ArgumentList $arguments -WindowStyle Hidden -PassThru
        try {
            $env:VIOLET_WINDOWS_TEST_RELAY = "http://127.0.0.1:$port"
            $ready = $false
            for ($attempt = 0; $attempt -lt 40 -and !$relay.HasExited; $attempt++) {
                try {
                    $ready = (Invoke-WebRequest -UseBasicParsing -Uri "$env:VIOLET_WINDOWS_TEST_RELAY/health" -TimeoutSec 1).StatusCode -eq 200
                    if ($ready) { break }
                } catch { Start-Sleep -Milliseconds 250 }
            }
            if (!$ready -or $relay.HasExited) { throw "Local $mode relay failed to start" }
            Write-Host "Testing $mode relay"
            cargo test --locked --manifest-path $manifest relay_round_trip -- --ignored
            if ($LASTEXITCODE -ne 0) { throw "$mode encrypted relay test failed" }
            cargo test --locked --manifest-path $manifest paired_chat_and_install_round_trip -- --ignored
            if ($LASTEXITCODE -ne 0) { throw "$mode handset workflow test failed" }
            cargo test --locked --manifest-path $manifest direct_path_then_relay_fallback -- --ignored
            if ($LASTEXITCODE -ne 0) { throw "$mode direct transport fallback test failed" }
            if ($env:VIOLET_WINDOWS_TEST_PYTHON_RUNTIME -eq '1') {
                cargo test --locked --manifest-path $manifest python_runtime_precedes_app_install -- --ignored
                if ($LASTEXITCODE -ne 0) { throw "$mode Python runtime provisioning test failed" }
            }
        } finally {
            if (!$relay.HasExited) { Stop-Process -Id $relay.Id }
        }
    }
} finally {
    $env:VIOLET_WINDOWS_TEST_RELAY = $oldRelay
    $env:VIOLET_WINDOWS_TEST_BUNDLE = $oldBundle
}
