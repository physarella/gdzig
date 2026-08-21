param(
    [string]$ZigExe = 'C:\Users\ksnoopy\.copilot\session-state\3afc942e-77b8-4a59-9f8f-f071de53a895\files\zig-x86_64-windows-0.16.0\zig.exe',
    [string]$GodotExe = 'C:\Godot\Godot_v4.7.2-stable_win64\Godot_v4.7.2-stable_win64_console.exe'
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $ZigExe -PathType Leaf)) {
    throw "Zig executable not found: $ZigExe"
}
if (-not (Test-Path -LiteralPath $GodotExe -PathType Leaf)) {
    throw "Godot executable not found: $GodotExe"
}

$zigVersion = (& $ZigExe version).Trim()
if ($LASTEXITCODE -ne 0) {
    throw "Failed to run Zig: $ZigExe"
}
if ($zigVersion -ne '0.16.0') {
    throw "Expected Zig 0.16.0, but $ZigExe is $zigVersion"
}

Push-Location $PSScriptRoot
try {
    Write-Host "Zig:   $ZigExe ($zigVersion)"
    Write-Host "Godot: $GodotExe"
    Write-Host 'Running gdzig test suite...'

    & $ZigExe build test -j1 "-Dgodot-path=$GodotExe" --summary all
    if ($LASTEXITCODE -ne 0) {
        throw "gdzig test suite failed with exit code $LASTEXITCODE"
    }
} finally {
    Pop-Location
}
