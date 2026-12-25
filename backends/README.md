# Backends

Jede `*.toml`-Datei hier wird beim Start als Rechen-Backend geladen. HoloFlat startet das Programm,
übergibt einen Datensatz und erwartet eine Splat-PLY. Ein Wechsel zwischen CUDA, Vulkan und ROCm
braucht deshalb keine Änderung am PC-Programm. `preview` ist fest eingebaut und läuft auf der CPU.

```toml
id = "mein-trainer"
label = "Anzeigename"
compute = "cuda"            # nur Anzeige: cuda, vulkan, rocm, cpu
program = "C:/Pfad/trainer.exe"
args = ["{dataset}", "--out", "{out}", "--splats", "{max_splats}", "--steps", "{steps}"]
result = "scan.ply"         # relativ zu {out}
probe_args = ["--help"]     # muss mit Exit-Code 0 enden, wenn das Backend benutzbar ist
env = { NAME = "Wert" }     # optional: Umgebungsvariablen für die Berechnung
step_prefix = "Step "       # optional: Text direkt vor der Nummer des fertigen Schritts
```

`{dataset}` enthält `transforms.json` (nerfstudio), `images/` und, wenn Tiefendaten vorliegen,
`init.ply` als Startpunktwolke. Die PLY muss im selben Koordinatensystem bleiben. Fortschritt meldet das Programm
mit Zeilen der Form `HOLO_PROGRESS 0.42 Text`, oder HoloFlat liest ihn über `step_prefix` aus der Ausgabe.

`transforms_val.json` enthält eine winzige zusätzliche Ansicht, die nicht ins Training gehört. Brush
wertet sie alle paar Schritte aus und wartet dabei auf die Grafikkarte. Ohne diese Pausen friert
Windows während der Berechnung immer wieder für Sekunden ein. Ein neues Backend, das den Bildschirm
einfriert, braucht etwas Vergleichbares.
