# Formats and interface, version 1

Units are metres. Coordinates are right-handed with +Y up, and cameras look along their local -Z axis
(OpenXR). Numbers are little-endian, quaternions are stored as x, y, z, w.

## `.holo`

A ZIP whose entries are uncompressed. Any part can therefore be read by byte range, and the file can be
opened without HoloFlat.

- `mimetype`: `application/x-holoflat`, always the first entry
- `manifest.json`: title, kind (`room` or `object`), bounds, starting point, walkable floor cells,
  list of chunks
- `splats/NNNNN.hsp`: one cube with an edge length of 2 m each
- `lite/NNNNN.hsp`: optional, the same scan with fewer splats for devices that cannot draw all of them.
  `lite` in the manifest holds its `splat_count` and `chunks`

Readers reject files with a higher `version` and ignore unknown fields and entries.

### Chunk (HSP1)

| Byte | Content |
| --- | --- |
| 0 | `HSP1` |
| 4 | Count, u32 |
| 8, 20 | Smallest and largest position, 3 x f32 each |
| 32, 36 | Smallest and largest logarithm of the scale, f32 |
| 40 | Splats of 20 bytes each |

| Byte in the splat | Content |
| --- | --- |
| 0 | Position, 3 x u16, linear between the bounds |
| 6 | Rotation, 48 bits: index of the largest component (bits 45 to 46), then the other three with 15 bits each between -√½ and √½ |
| 12 | Colour RGB, sRGB, 3 x u8 |
| 15 | Opacity, u8 |
| 16 | Scale, 3 x u8, logarithmic between the bounds |
| 19 | 0 |

The splats are sorted by visual importance. Every prefix of a chunk is therefore a coarser version of
it, and a device reads only as much as it can draw.

View-dependent colours (higher spherical harmonics) are not included in version 1.

## Recording

A folder with `session.json` (`version`, `title`, `kind`), `images/*.jpg`, `depth/*.bin` and
`frames.jsonl`, which holds one picture per line:

```json
{"type":"image","file":"images/000001.jpg","t_ns":0,"cam":"left","w":1280,"h":1280,"fx":0,"fy":0,"cx":0,"cy":0,"pos":[0,0,0],"rot":[0,0,0,1]}
{"type":"depth","file":"depth/000001.bin","t_ns":0,"w":320,"h":320,"tan":[-1,1,1,-1],"pos":[0,0,0],"rot":[0,0,0,1]}
```

Depth is u16 in millimetres along the viewing axis, top row first, 0 means no measurement. `tan` holds
the tangents of the left, right, top and bottom edges of the picture. The floor is at y = 0. The sizes
in the examples can be chosen freely.

`t_ns` is the moment the pose belongs to, for photos the middle of the exposure. Photos may also carry
`exposure_ns`, `iso`, `skew_ns` (time from the first to the last row) and `distortion` (as in Android's
`LENS_DISTORTION`), if the headset reports them. The PC does not need them; they help to track down
blurred or shifted pictures.

## `.holoraw`

A ZIP with one or more recordings, to compute them on another PC. Each lies in a folder named after its id (16
hexadecimal digits), exactly as described above: `<id>/session.json`, `<id>/images/...`, `<id>/depth/...`,
`<id>/frames.jsonl`. HoloFlat stores without compression, but reads compressed entries as well. The time of the entries
is when the recording arrived, in UTC.

Folders around the ids and all other entries are ignored. A recording whose id already exists is not touched.

## Interface of the PC program

HTTP on port 47110. Every request except `/api/pair` and those of a meeting needs `Authorization: Bearer <key>`. The PC answers
the UDP text `HOLOFLAT_DISCOVER` on the same port with `{"service":"holoflat","version":1,"port":47110}`.

| Request | Purpose |
| --- | --- |
| `POST /api/pair` | Exchange `{"code":"123456"}` for `{"key":"..."}`; after 5 wrong attempts a new code applies |
| `GET /api/backends` | Backends and whether they are ready |
| `POST /api/recordings` | Create a recording, body as in `session.json`; optional `?files=N` with the number of files that follow, so the PC can show the progress |
| `GET /api/recordings/{id}/files` | Names of the files that have already arrived, to continue a transfer |
| `DELETE /api/recordings/{id}` | Delete a discarded recording |
| `PUT /api/recordings/{id}/files/{file}` | Upload a file, already during the recording if it was created with `?live=true`; `frames.jsonl` last |
| `POST /api/recordings/{id}/job` | Compute: `backend`, optional `max_splats`, `steps`; without them the quality chosen on the PC applies |
| `GET`, `DELETE /api/recordings/{id}/job` | Query the state, cancel |
| `GET /api/scans` | Finished scans |
| `GET /api/scans/{id}` | Load a `.holo`, also in byte ranges |
| `POST /api/meetings` | Open a meeting in a scan, `{"scan":"<id>"}`, or get the one that is open there. Answer: `code`, `key`, `scan`, `title`, `bytes` |

### Meetings

These need no access key. `POST /api/meetings/join` takes `{"code":"123456"}` and gives the same answer as above; after 10 wrong
codes within a minute all are refused. The other two want the `key` of that answer as `Authorization: Bearer <key>`.

- `GET /api/meetings/scan`: the `.holo` of the meeting
- `GET /api/meetings/live`: WebSocket. The first message is `{"name":"Ada","color":"5b8def"}`. The PC answers with
  `{"you":1,"people":[{"id":1,"name":"Ada","color":"5b8def"}]}` and sends `people` again whenever somebody comes or leaves, or
  `{"error":"..."}` if this is not possible

Everything else is binary, up to 4096 bytes and 100 messages per second. The PC puts the number of the sender (1 byte) before it
and passes it on to all others without looking into it. Whoever sends nothing for 15 seconds is taken out.

| First byte | Content |
| --- | --- |
| 1 | Head in the coordinates of the scan: position 3 x f32, rotation 4 x i16 (divided by 32767), 20 times per second |
| 2 | 40 ms of speech: 640 samples, 16,000 per second, 8 bits each with mu-law (sign in the highest bit, then the amount, not inverted) |
