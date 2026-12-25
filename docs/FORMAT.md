# Formate und Schnittstelle, Version 1

Einheiten sind Meter. Koordinaten sind rechtshändig mit +Y nach oben, Kameras blicken entlang
ihrer lokalen -Z-Achse (OpenXR). Zahlen sind little-endian, Quaternionen stehen als x, y, z, w.

## `.holo`

Ein ZIP, dessen Einträge unkomprimiert sind. So lässt sich jeder Teil per Byte-Bereich lesen, und
die Datei bleibt auch ohne HoloFlat zu öffnen.

- `mimetype`: `application/x-holoflat`, immer der erste Eintrag
- `manifest.json`: Titel, Art (`room` oder `object`), Grenzen, Startpunkt, begehbare Bodenzellen,
  Liste der Blöcke
- `splats/NNNNN.hsp`: je ein Würfel von 2 m Kantenlänge

Leser lehnen Dateien mit höherer `version` ab und ignorieren unbekannte Felder und Einträge.

### Block (HSP1)

| Byte | Inhalt |
| --- | --- |
| 0 | `HSP1` |
| 4 | Anzahl, u32 |
| 8, 20 | kleinste und größte Position, je 3 x f32 |
| 32, 36 | kleinster und größter Logarithmus der Größe, f32 |
| 40 | Splats zu je 20 Byte |

| Byte im Splat | Inhalt |
| --- | --- |
| 0 | Position, 3 x u16, linear zwischen den Grenzen |
| 6 | Rotation, 48 Bit: Index der größten Komponente (Bit 45 bis 46), dann die übrigen drei zu je 15 Bit zwischen -√½ und √½ |
| 12 | Farbe RGB, sRGB, 3 x u8 |
| 15 | Deckkraft, u8 |
| 16 | Größe, 3 x u8, logarithmisch zwischen den Grenzen |
| 19 | 0 |

Die Splats stehen nach sichtbarer Wirkung sortiert. Jeder Anfang eines Blocks ist damit eine
gröbere Fassung, und ein Gerät liest nur so viel, wie es darstellen kann.

Blickabhängige Glanzfarben (höhere Kugelflächenfunktionen) sind in Version 1 nicht enthalten.

## Aufnahme

Ordner mit `session.json` (`version`, `title`, `kind`), `images/*.jpg`, `depth/*.bin` und
`frames.jsonl`. Darin steht je Zeile ein Bild:

```json
{"type":"image","file":"images/000001.jpg","t_ns":0,"cam":"left","w":1280,"h":1280,"fx":0,"fy":0,"cx":0,"cy":0,"pos":[0,0,0],"rot":[0,0,0,1]}
{"type":"depth","file":"depth/000001.bin","t_ns":0,"w":320,"h":320,"tan":[-1,1,1,-1],"pos":[0,0,0],"rot":[0,0,0,1]}
```

Tiefe ist u16 in Millimetern entlang der Blickachse, oberste Zeile zuerst, 0 heißt keine Messung.
`tan` sind die Tangenten der Bildränder links, rechts, oben, unten. Der Boden liegt bei y = 0.
Die Größen in den Beispielen sind frei wählbar.

## Schnittstelle des PC-Programms

HTTP auf Port 47110, jede Anfrage außer `/api/pair` mit `Authorization: Bearer <Schlüssel>`. Auf den UDP-Text
`HOLOFLAT_DISCOVER` am selben Port antwortet der PC mit `{"service":"holoflat","version":1,"port":47110}`.

| Aufruf | Zweck |
| --- | --- |
| `POST /api/pair` | `{"code":"123456"}` gegen `{"key":"..."}` tauschen, nach 5 Fehlversuchen gilt ein neuer Code |
| `GET /api/backends` | Backends und ob sie bereit sind |
| `POST /api/recordings` | Aufnahme anlegen, Inhalt wie `session.json`; optional `?files=N` mit der Zahl der folgenden Dateien, damit der PC den Fortschritt zeigen kann |
| `GET /api/recordings/{id}/files` | Namen der schon angekommenen Dateien, um eine Übertragung fortzusetzen |
| `DELETE /api/recordings/{id}` | verworfene Aufnahme löschen |
| `PUT /api/recordings/{id}/files/{datei}` | Datei hochladen, bei einer mit `?live=true` angelegten Aufnahme schon während des Aufnehmens; `frames.jsonl` zuletzt |
| `POST /api/recordings/{id}/job` | berechnen: `backend`, optional `max_splats`, `steps` |
| `GET`, `DELETE /api/recordings/{id}/job` | Stand abfragen, abbrechen |
| `GET /api/scans` | fertige Scans |
| `GET /api/scans/{id}` | `.holo` laden, auch in Byte-Bereichen |
