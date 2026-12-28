# What portable.ps1 and quest.ps1 have in common. Expects the folder for downloads in $Cache.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue' # otherwise downloads take many times as long
Set-Location (Split-Path $PSScriptRoot)

function Invoke-Checked([string]$What, [scriptblock]$Command) {
    & $Command
    if ($LASTEXITCODE -ne 0) { throw "$What failed ($LASTEXITCODE)" }
}

function Get-Checked([string]$File, [string]$Url, [string]$Sha256) {
    if (-not (Test-Path $File) -or (Get-FileHash $File).Hash -ne $Sha256) {
        Write-Host "Downloading $(Split-Path $File -Leaf)"
        Invoke-WebRequest $Url -OutFile $File
        if ((Get-FileHash $File).Hash -ne $Sha256) { Remove-Item $File; throw "$Url is not the expected file" }
    }
}

function Get-Unpacked([string]$Name, [string]$Url, [string]$Sha256) {
    Get-Checked "$Cache/$Name.zip" $Url $Sha256
    $folder = "$Cache/$Name-$($Sha256.Substring(0, 8))"
    if (-not (Test-Path $folder)) {
        Expand-Archive "$Cache/$Name.zip" "$folder.part" -Force
        Move-Item "$folder.part" $folder
    }
    $folder
}

# The program that exports the viewer, with one file of its templates. All of them together are 1.3 GB.
function Get-Godot([string]$Template) {
    $url = 'https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable'
    if (-not (Test-Path "$Cache/$Template")) {
        $tpz = "$Cache/templates.tpz"
        Get-Checked $tpz "${url}_export_templates.tpz" 'f298490b8d44d934be425a5a65a51bf15f422428b229a06a6e11d9ffea248011'
        $zip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path $tpz))
        try {
            $part = Join-Path (Resolve-Path $Cache) "$Template.part"
            [IO.Compression.ZipFileExtensions]::ExtractToFile($zip.GetEntry("templates/$Template"), $part, $true)
        } finally { $zip.Dispose() }
        Move-Item $part "$Cache/$Template"
        Remove-Item $tpz
    }
    $folder = if ($IsWindows) {
        Get-Unpacked 'godot' "${url}_win64.exe.zip" '731980f9608d61333e5baf54a2ef17210acc7a538446c0cb9969f002aca1e953'
    } else {
        Get-Unpacked 'godot-linux' "${url}_linux.x86_64.zip" 'cadd3204e728a35d3f13adb7fd0d7902636b79f6b95c40c265eb73b6c35329e4'
    }
    $templates = "$folder/editor_data/export_templates/4.7.2.stable"
    New-Item -ItemType Directory -Force $templates | Out-Null
    Copy-Item "$Cache/$Template" $templates
    New-Item -ItemType File -Force "$folder/_sc_" | Out-Null # makes Godot keep to its own folder
    $run = (Get-ChildItem $folder -File | Where-Object Name -Match '_console\.exe$|\.x86_64$' | Select-Object -First 1).FullName
    if (-not $IsWindows) { chmod +x $run }
    $run
}

# A copy of the viewer, because the import changes files of the project.
function Copy-Viewer([string]$To) {
    if (Test-Path $To) { Remove-Item -Recurse -Force $To }
    foreach ($f in git ls-files --cached --others --exclude-standard viewer | Where-Object { Test-Path $_ }) {
        $file = Join-Path $To ($f -replace '^viewer/')
        New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null
        Copy-Item $f $file
    }
}
