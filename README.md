# HoloFlat

Scan rooms with the Quest 3, compute them photorealistically on the PC and walk through them in the headset.

![Demo room in the viewer](docs/demo-room.png)

The headset records photos, depth maps and its own position while you walk through a room. The PC turns
them into Gaussian splats, and the headset or a desktop window shows the result at full scale.

> **Status:** early development. Developed and tested on Windows 11 with an NVIDIA graphics card and a
> Quest 3. File format and interface may still change.

## Requirements

- [Rust](https://rustup.rs), a current stable version, for the PC program
- [Godot 4.7](https://godotengine.org), available as `godot` in the path, for the viewer
- [Brush](https://github.com/ArthurBrussee/brush) 0.3.0 as `tools/brush/brush_app.exe`, for photorealistic
  results. Without it, only the built-in quick preview is available.
- A Quest 3 for your own scans. The demo below works without one.

## Project layout

| Folder | Content |
| --- | --- |
| `crates/holo-format` | The `.holo` file format and splat PLY |
| `crates/holo-pc` | PC program `holoflat`: server, backends, commands |
| `backends` | Descriptions of external compute backends |
| `viewer` | Godot project: viewer for the PC, Quest app with recording and menu |
| `quest-plugin` | Android library for the cameras and the file picker of the Quest |
| `docs/FORMAT.md` | File format, recording format and HTTP interface |

## Try it without a Quest

```powershell
cargo run -- demo demo/rec
cargo run -- process demo/rec demo/room.holo
cargo run -- view demo/room.holo
```

`cargo run -- view` without a file lists all finished scans from `data/scans` to choose from. This needs
Godot 4.7 in the path.

In the window: WASD to walk, right mouse button to look around, left click to teleport.

## PC program

`cargo run` or a double click on `target/debug/holoflat.exe` opens the window. It runs the server and
shows the IP address, pairing code, transfer, computation, graphics card and finished scans. It has to
stay open as long as the headset needs the PC. `cargo run -- serve` starts the same server without a
window. Only one of the two can run at a time.

Everything is stored under `data`. The connection is not encrypted, so run the server only in your own
home network.

## Build the Quest app

Needed once: Java 17, the Android SDK (`platforms;android-36`, `build-tools;36.1.0`, `platform-tools`),
the Godot 4.7.2 export templates and [`godotopenxrvendors`](https://github.com/GodotVR/godot_openxr_vendors) 5.2.1 in
`viewer/addons`. For the first command, `JAVA_HOME` and `ANDROID_HOME` must point to Java 17 and the SDK.

```powershell
quest-plugin/gradlew.bat -p quest-plugin installToViewer
godot --headless --path viewer --install-android-build-template --export-debug Quest build/HoloFlat.apk
adb install -r viewer/build/HoloFlat.apk
```

## Tests

`cargo test --workspace` and `godot --headless --path viewer --script tests/run.gd`

`viewer/tests/ui_shots.gd` and `viewer/tests/flow.gd` test the headset menu on the desktop. The first
lines of each file say how to start it.

## License

[MIT](LICENSE)
