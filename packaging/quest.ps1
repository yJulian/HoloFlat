# Builds the app for the headset, on Windows or Linux.
#
#   pwsh packaging/quest.ps1
#
# Needs Java 17 (JAVA_HOME) and the Android SDK (ANDROID_HOME) with platforms/android-36 and build-tools/36.1.0. Everything
# else is downloaded once and checked. Result: dist/HoloFlat-Quest.apk
#
# The headset only takes an update that was signed with the same key as the app it has. So give the key of the app:
# QUEST_KEYSTORE is the content of the file in base64, with the user "androiddebugkey" and the password in
# QUEST_KEYSTORE_PASSWORD. Without them a new key is made for this one build, good enough to try it.
#
# With an app.json from `holo-meet new-key` the app gets into that meeting server, and no other app does. The result is then
# dist/HoloFlat-Quest-with-key.apk. Do not publish it: whoever has this app has the key.
param(
    [string]$Out = 'dist',
    [string]$MeetKey = 'packaging/meet/key/app.json',
    # Keeps the downloads for the next time.
    [string]$Cache = 'target/portable'
)
. "$PSScriptRoot/common.ps1"

foreach ($v in 'JAVA_HOME', 'ANDROID_HOME') {
    if (-not [Environment]::GetEnvironmentVariable($v)) { throw "$v is not set" }
}
New-Item -ItemType Directory -Force $Cache, $Out | Out-Null
$godot = Get-Godot 'android_source.zip'
$vendors = Get-Unpacked 'openxr' 'https://github.com/GodotVR/godot_openxr_vendors/releases/download/5.2.1-stable/godotopenxrvendorsaddon.zip' 'feeac18cae3274b007607ddd032bdf4aaf3f1f60cba13619b7d7e02019dee2f8'
$webrtc = Get-Unpacked 'webrtc' 'https://github.com/godotengine/webrtc-native/releases/download/1.2.2-stable/godot-extension-webrtc_native.zip' '98e9446921740d995bd9ca1be48798dc3c2ceed51e044a25ce18b3cff11f56e5'

# With a daemon that stays, the export would not return for hours.
$env:GRADLE_OPTS = '-Dorg.gradle.daemon=false'
$gradle = $IsWindows ? 'quest-plugin/gradlew.bat' : 'quest-plugin/gradlew'
Invoke-Checked 'the Android library' { & $gradle -p quest-plugin --quiet assembleRelease | Out-Host }

$project = "$Cache/quest"
Copy-Viewer $project
Copy-Item quest-plugin/build/outputs/aar/*-release.aar "$project/addons/holoflat_quest/holoflat-quest.aar"
foreach ($a in @($vendors, 'godotopenxrvendors'), @($webrtc, 'webrtc_native')) {
    $addon = Get-ChildItem $a[0] -Recurse -Directory -Filter $a[1] | Select-Object -First 1
    Copy-Item $addon.FullName "$project/addons" -Recurse -Force # some of the libraries are in a hidden folder
}
$withKey = Test-Path $MeetKey
if ($withKey) {
    if ($env:CI) { throw 'an app with a key must not be built here' } # everything built there is published
    Copy-Item $MeetKey "$project/meet_key.json"
    Write-Host "With the key for the meeting server $((Get-Content $MeetKey -Raw | ConvertFrom-Json).server)"
}

# It would stop the adb of the whole PC at the end, and the headset asks again whether this PC may connect.
$path = { param($p) $p.Replace('\', '/') }
@"
[gd_resource type="EditorSettings" format=3]

[resource]
export/android/java_sdk_path = "$(& $path $env:JAVA_HOME)"
export/android/android_sdk_path = "$(& $path $env:ANDROID_HOME)"
export/android/shutdown_adb_on_exit = false
"@ | Set-Content "$(Split-Path $godot)/editor_data/editor_settings-4.7.tres"

$key = Join-Path (Resolve-Path $Cache) 'quest.keystore'
if (Test-Path $key) { Remove-Item $key }
$apk = Join-Path (Resolve-Path $Out) ($withKey ? 'HoloFlat-Quest-with-key.apk' : 'HoloFlat-Quest.apk')
if (Test-Path $apk) { Remove-Item $apk }
try {
    $env:GODOT_ANDROID_KEYSTORE_DEBUG_PATH = $key
    $env:GODOT_ANDROID_KEYSTORE_DEBUG_USER = 'androiddebugkey'
    $env:GODOT_ANDROID_KEYSTORE_DEBUG_PASSWORD = 'android'
    if ($env:QUEST_KEYSTORE) {
        [IO.File]::WriteAllBytes($key, [Convert]::FromBase64String($env:QUEST_KEYSTORE))
        if ($env:QUEST_KEYSTORE_PASSWORD) { $env:GODOT_ANDROID_KEYSTORE_DEBUG_PASSWORD = $env:QUEST_KEYSTORE_PASSWORD }
    } else {
        Write-Host 'No key given: this app cannot update one that is on a headset already'
        Invoke-Checked 'making a key' {
            & "$env:JAVA_HOME/bin/keytool" -genkeypair -keystore $key -storepass android -keypass android -alias androiddebugkey `
                -keyalg RSA -keysize 2048 -validity 10000 -dname 'CN=HoloFlat test' | Out-Host
        }
    }
    Invoke-Checked 'import' { & $godot --headless --path $project --import | Out-Null }
    Invoke-Checked 'export' { & $godot --headless --path $project --install-android-build-template --export-debug Quest $apk | Out-Host }
} finally {
    Remove-Item $key -ErrorAction SilentlyContinue
}

# Godot also ends without an error if a part is missing. Then the app would start without cameras or in a window for good.
if (-not (Test-Path $apk)) { throw 'the app was not exported' }
$tools = "$env:ANDROID_HOME/build-tools/36.1.0"
Invoke-Checked 'checking the signature' { & "$tools/$($IsWindows ? 'apksigner.bat' : 'apksigner')" verify --print-certs $apk | Out-Host }
$zip = [IO.Compression.ZipFile]::OpenRead($apk)
$parts = $zip.Entries.FullName
$code = foreach ($e in $zip.Entries | Where-Object Name -Like 'classes*.dex') {
    $r = [IO.StreamReader]::new($e.Open(), [Text.Encoding]::Latin1)
    $r.ReadToEnd()
    $r.Dispose()
}
$zip.Dispose()
foreach ($p in 'libgodot_android', 'libopenxr_loader', 'libgodotopenxrvendors', 'libwebrtc_native') {
    if (-not ($parts -like "lib/arm64-v8a/$p*")) { throw "$p is missing in the app" }
}
if (($parts -contains 'assets/meet_key.json') -ne $withKey) { throw 'the key for the meeting server is not where it belongs' }
if (-not ($code -match 'de/holoflat/quest/HeadsetCameras')) { throw 'the Android library is missing in the app' }
Write-Host "$apk, $([math]::Round((Get-Item $apk).Length / 1MB)) MB"
