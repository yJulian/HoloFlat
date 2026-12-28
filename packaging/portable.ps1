# Builds the portable version for Windows: one folder that runs without installing anything.
#
#   pwsh packaging/portable.ps1 -Version 0.1.0
#
# Needs Rust and the current Visual C++ runtime (https://aka.ms/vs/18/release/vc_redist.x64.exe). Everything else is
# downloaded once and checked. Results: dist/HoloFlat-<version>-windows-x64.zip with everything, and
# dist/HoloFlat-Viewer.exe, which only shows scans.
param(
    [string]$Version = 'dev',
    [string]$Out = 'dist',
    # Keeps the downloads for the next time.
    [string]$Cache = 'target/portable',
    # Folder of cargo for the build.
    [string]$Target = 'target/portable/cargo'
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue' # otherwise downloads take many times as long
Set-Location (Split-Path $PSScriptRoot)

function Invoke-Checked([string]$What, [scriptblock]$Command) {
    & $Command
    if ($LASTEXITCODE -ne 0) { throw "$What failed ($LASTEXITCODE)" }
}

function Get-Unpacked([string]$Name, [string]$Url, [string]$Sha256) {
    $zip = "$Cache/$Name.zip"
    if (-not (Test-Path $zip) -or (Get-FileHash $zip).Hash -ne $Sha256) {
        Write-Host "Downloading $Name"
        Invoke-WebRequest $Url -OutFile $zip
        if ((Get-FileHash $zip).Hash -ne $Sha256) { Remove-Item $zip; throw "$Url is not the expected file" }
    }
    $folder = "$Cache/$Name-$($Sha256.Substring(0, 8))"
    if (-not (Test-Path $folder)) {
        Expand-Archive $zip "$folder.part" -Force
        Move-Item "$folder.part" $folder
    }
    $folder
}

New-Item -ItemType Directory -Force $Cache, $Out | Out-Null
$brush = Get-Unpacked 'brush' 'https://github.com/ArthurBrussee/brush/releases/download/v0.3.0/brush-app-x86_64-pc-windows-msvc.zip' 'b68e3e9cf052d51bf3ee30776fa5a364de7f2ba13b58443128ff797bb7bcfcd6'
$colmap = Get-Unpacked 'colmap' 'https://github.com/colmap/colmap/releases/download/4.2.1/colmap-x64-windows-cuda.zip' 'e9c5cbd84c2ea986d2e970a2473fc2d2e6b34a2cdcf5d3df2765c319a63af881'
$godot = Get-Unpacked 'godot' 'https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_win64.exe.zip' '731980f9608d61333e5baf54a2ef17210acc7a538446c0cb9969f002aca1e953'

# Of the templates only one file is needed, but they are 1.3 GB. With _sc_ beside it, Godot keeps to its own folder.
$template = "$Cache/template.exe"
if (-not (Test-Path $template)) {
    Write-Host 'Downloading the templates of Godot'
    $tpz = "$Cache/templates.tpz"
    if (-not (Test-Path $tpz)) {
        Invoke-WebRequest 'https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_export_templates.tpz' -OutFile $tpz
    }
    if ((Get-FileHash $tpz).Hash -ne 'f298490b8d44d934be425a5a65a51bf15f422428b229a06a6e11d9ffea248011') { Remove-Item $tpz; throw 'the templates are not the expected file' }
    Invoke-Checked 'unpacking' { & "$env:SystemRoot/System32/tar.exe" -x -f $tpz -C $Cache --strip-components 1 templates/windows_release_x86_64.exe }
    Move-Item "$Cache/windows_release_x86_64.exe" $template
    Remove-Item $tpz
}
$templates = "$godot/editor_data/export_templates/4.7.2.stable"
New-Item -ItemType Directory -Force $templates | Out-Null
Copy-Item $template "$templates/windows_release_x86_64.exe"
New-Item -ItemType File -Force "$godot/_sc_" | Out-Null

$name = "HoloFlat-$Version-windows-x64"
$app = "$Cache/$name"
if (Test-Path $app) { Remove-Item -Recurse -Force $app }
New-Item -ItemType Directory -Force "$app/backends", "$app/viewer", "$app/licenses", "$app/tools/brush", "$app/tools/colmap/bin" | Out-Null

# The C runtime becomes part of the program, so no other PC needs the one from Microsoft for it.
$env:RUSTFLAGS = '-C target-feature=+crt-static'
Invoke-Checked 'cargo' { cargo build --release --locked --bin holoflat --target-dir $Target }
Copy-Item "$Target/release/holoflat.exe" $app
Copy-Item backends/*.toml "$app/backends"

# A copy, because the import changes files of the project.
$project = "$Cache/viewer"
if (Test-Path $project) { Remove-Item -Recurse -Force $project }
$files = git ls-files --cached --others --exclude-standard viewer
foreach ($f in $files | Where-Object { Test-Path $_ }) {
    $to = "$Cache/$f"
    New-Item -ItemType Directory -Force (Split-Path $to) | Out-Null
    Copy-Item $f $to
}
$run = (Get-ChildItem $godot -Filter '*_console.exe' | Select-Object -First 1).FullName
Invoke-Checked 'import' { & $run --headless --path $project --import | Out-Null }
$viewer = Join-Path (Resolve-Path "$app/viewer") 'HoloFlat-Viewer.exe'
Invoke-Checked 'export' { & $run --headless --path $project --export-release PC $viewer | Out-Null }
if (-not (Test-Path $viewer)) { throw 'the viewer was not exported' }
Copy-Item $viewer $Out

Copy-Item (Get-ChildItem $brush -Recurse -Filter 'brush_app.exe' | Select-Object -First 1).FullName "$app/tools/brush"
# More than a hundred test programs come with COLMAP, and its window is not needed either. The version with CUDA also runs
# without an NVIDIA card. It differs only in colmap.exe and in the CUDA part of the ONNX Runtime. That one is 336 MB, and
# only details found by neural networks need it.
$bin = Split-Path (Get-ChildItem $colmap -Recurse -Filter 'colmap.exe' | Select-Object -First 1).FullName
Copy-Item "$bin/colmap.exe", "$bin/*.dll" "$app/tools/colmap/bin" -Exclude 'onnxruntime_providers_cuda.dll'
# COLMAP was built with Visual C++ 14.5x and does not run with an older runtime.
$runtime = "$env:SystemRoot/System32"
$have = [version](Get-Item "$runtime/msvcp140.dll").VersionInfo.FileVersionRaw
if ($have -lt [version]'14.50') { throw "The Visual C++ runtime $have is too old, see the top of this file" }
foreach ($dll in 'concrt140', 'msvcp140', 'msvcp140_1', 'msvcp140_2', 'msvcp140_atomic_wait', 'vcomp140', 'vcruntime140', 'vcruntime140_1') {
    Copy-Item "$runtime/$dll.dll" "$app/tools/colmap/bin"
}

Copy-Item LICENSE "$app/licenses/HoloFlat.txt"
Copy-Item (Get-ChildItem $brush -Recurse -Filter 'LICENSE*' | Select-Object -First 1).FullName "$app/licenses/Brush.txt"
foreach ($l in @(
        @('COLMAP.txt', 'https://raw.githubusercontent.com/colmap/colmap/4.2.1/COPYING.txt'),
        @('SiftGPU.txt', 'https://raw.githubusercontent.com/colmap/colmap/4.2.1/src/thirdparty/SiftGPU/LICENSE'),
        @('Godot.txt', 'https://raw.githubusercontent.com/godotengine/godot/4.7.2-stable/LICENSE.txt'),
        @('Godot-parts.txt', 'https://raw.githubusercontent.com/godotengine/godot/4.7.2-stable/COPYRIGHT.txt'))) {
    Invoke-WebRequest $l[1] -OutFile "$app/licenses/$($l[0])"
}
Copy-Item packaging/README.txt $app

$zip = Join-Path (Resolve-Path $Out) "$name.zip"
if (Test-Path $zip) { Remove-Item $zip }
Invoke-Checked 'zip' { & "$env:SystemRoot/System32/tar.exe" -a -c -f $zip -C $Cache $name }
$size = [math]::Round((Get-ChildItem $app -Recurse -File | Measure-Object Length -Sum).Sum / 1MB)
Write-Host ("{0}: {1} MB, unpacked {2} MB" -f $zip, [math]::Round((Get-Item $zip).Length / 1MB), $size)
