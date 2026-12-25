# HoloFlat

Räume mit der Quest 3 scannen, auf dem PC fotorealistisch berechnen und in der Quest begehen.

| Ordner | Inhalt |
| --- | --- |
| `crates/holo-format` | Dateiformat `.holo` und Splat-PLY |
| `crates/holo-pc` | PC-Programm `holoflat`: Server, Backends, Befehle |
| `backends` | Beschreibungen externer Rechen-Backends |
| `viewer` | Godot-Projekt: Viewer für den PC, Quest-App mit Aufnahme und Menü |
| `quest-plugin` | Android-Baustein für die Kameras und die Dateiauswahl der Quest |
| `docs/FORMAT.md` | Dateiformat, Aufnahmeformat und Schnittstelle |

## Ausprobieren ohne Quest

```powershell
cargo run -- demo demo/rec
cargo run -- process demo/rec demo/room.holo
cargo run -- view demo/room.holo
```

`cargo run -- view` ohne Datei zeigt alle fertigen Scans aus `data/scans` zur Auswahl. Das braucht Godot 4.7 im Pfad.

Im Fenster: WASD laufen, rechte Maustaste umsehen, Linksklick teleportieren.

## PC-Programm

`cargo run` oder ein Doppelklick auf `target/debug/holoflat.exe` öffnet das Fenster. Es führt den
Server aus und zeigt IP-Adresse, Kopplungscode, Übertragung, Berechnung, Grafikkarte und fertige
Scans. Solange die Brille den PC braucht, muss es offen bleiben. `cargo run -- serve` startet
denselben Server ohne Fenster. Es kann immer nur einer von beiden laufen.

Alles liegt unter `data`. Die Verbindung
ist unverschlüsselt, der Server gehört deshalb nur ins eigene Heimnetz.

## Quest-App bauen

Einmalig nötig: Java 17, Android SDK (`platforms;android-36`, `build-tools;36.1.0`, `platform-tools`),
die Godot-Exportvorlagen 4.7.2 und `godotopenxrvendors` 5.2.1 unter `viewer/addons`. Brush gehört nach
`tools/brush`. `JAVA_HOME` und `ANDROID_HOME` müssen beim ersten Befehl auf Java 17 und das SDK zeigen.

```powershell
quest-plugin/gradlew.bat -p quest-plugin installToViewer
godot --headless --path viewer --install-android-build-template --export-debug Quest build/HoloFlat.apk
adb install -r viewer/build/HoloFlat.apk
```

## Tests

`cargo test --workspace` und `godot --headless --path viewer --script tests/run.gd`
