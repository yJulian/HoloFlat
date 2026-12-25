# HoloFlat

Räume mit der Quest 3 scannen, auf dem PC fotorealistisch berechnen und in der Quest begehen.

| Ordner | Inhalt |
| --- | --- |
| `crates/holo-format` | Dateiformat `.holo` und Splat-PLY |
| `crates/holo-pc` | PC-Programm `holoflat`: Server, Backends, Befehle |
| `backends` | Beschreibungen externer Rechen-Backends |
| `viewer` | Godot-Projekt des Viewers (Desktop; Quest-Export folgt) |
| `docs/FORMAT.md` | Dateiformat, Aufnahmeformat und Schnittstelle |

## Ausprobieren ohne Quest

```powershell
cargo run -- demo demo/rec
cargo run -- process demo/rec demo/room.holo
godot --path viewer -- (Resolve-Path demo/room.holo)
```

Im Fenster: WASD laufen, rechte Maustaste umsehen, Linksklick teleportieren.

## Server

`cargo run -- serve` zeigt den Kopplungscode an und legt alles unter `data` ab. Die Verbindung
ist unverschlüsselt, der Server gehört deshalb nur ins eigene Heimnetz.

## Tests

`cargo test --workspace`
