# Formats and interface, version 1

Units are metres. Coordinates are right-handed with +Y up, and cameras look along their local -Z axis
(OpenXR). Numbers are little-endian, quaternions are stored as x, y, z, w.

## `.holo`

A ZIP whose entries are uncompressed. Any part can therefore be read by byte range, and the file can be
opened without HoloFlat.

- `mimetype`: `application/x-holoflat`, always the first entry
- `manifest.json`: title, kind (`room` or `object`), bounds, starting point, walkable floor cells,
  list of chunks. `floor_measured` is `true` if the heights of these cells come from the recording, and missing if they were guessed in whole
  storeys
- `splats/NNNNN.hsp`: one cube with an edge length of 2 m each
- `lite/NNNNN.hsp`: optional, the same scan with fewer splats for devices that cannot draw all of them.
  `lite` in the manifest holds its `splat_count` and `chunks`
- `levels/N/NNNNN.hsp`: optional, single cubes with fewer splats, see below

Readers reject files with a higher `version` and ignore unknown fields and entries.

### Levels

In a scan with more splats than a headset draws at once, every entry of `chunks` in the manifest may hold the same cube with fewer
splats, the finest first:

```json
{"file":"splats/00000.hsp","count":4936,"min":[0,0,0],"max":[2,2,2],"levels":[{"file":"levels/1/00000.hsp","count":2468},{"file":"levels/2/00000.hsp","count":1234},{"file":"levels/3/00000.hsp","count":617}]}
```

Entry n, counted from 1, has about 1/2^n of the splats of the cube and at least one. They are made by merging similar neighbours, so
together they cover the same surfaces. All cubes of a file have the same number of levels (HoloFlat writes three) or none, so a reader can
take one level for the whole scan or another for each cube, but never two for the same cube. The files are ordinary chunks. The
chunks of `lite` have no levels. Files without `levels` are as valid as before.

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

The app for phones writes `"cam":"phone"`, with one set of lens values for all photos, and depth maps that are smaller and wider than
high. Each has the `pos` and `rot` of its own moment. A recording without depth maps is possible as well.

`phone/*.jpg` are photos of the same room that a phone added later. Nothing tells where they were taken, the PC finds that
out. They are used in the order of their names. Programs that do not know them can ignore them.

## `.holoraw`

A ZIP with one or more recordings, to compute them on another PC. Each lies in a folder named after its id (16
hexadecimal digits), exactly as described above: `<id>/session.json`, `<id>/images/...`, `<id>/depth/...`,
`<id>/phone/...` if there are any, `<id>/frames.jsonl`. HoloFlat stores without compression, but reads compressed entries as well. The time of the entries
is when the recording arrived, in UTC.

Folders around the ids and all other entries are ignored. A recording whose id already exists is not touched,
except that photos in `phone/` that it does not have yet are added.

## Interface of the PC program

HTTP on port 47110. Every request except `/api/pair`, those of a meeting and those of a phone needs `Authorization: Bearer <key>`. The PC answers
the UDP text `HOLOFLAT_DISCOVER` on the same port with `{"service":"holoflat","version":1,"port":47110}`. A
[server for several people](#server-for-several-people) differs in a few points.

| Request | Purpose |
| --- | --- |
| `GET /phone` | The page on which a phone chooses photos. The QR code in the window opens it with a key behind the `#` |
| `GET /api/phone` | With the key of the QR code: `{"title":"...","photos":3,"most":200}`; 401 once the code is closed |
| `POST /api/phone` | With the same key: adds a JPEG of up to 32 MB to the recording of the QR code; 201, 200 if it was there already, 409 if there are too many, 422 with `{"error":"..."}` if it is not usable |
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
| `DELETE /api/scans/{id}` | Delete a scan. Its recording stays; 204, or 404 if there is no such scan |
| `POST /api/meetings` | Open a meeting in a scan, `{"scan":"<id>"}`, or get the one that is open there. Answer: `code`, `key`, `scan`, `title`, `bytes` |

### Server for several people

With `holoflat serve --users` every key belongs to one person. Recordings and scans of others answer 404, like those that do not
exist. The rest is as above, except:

- `POST /api/pair` takes a code with 12 digits, `{"code":"123456789012"}`, without spaces. It works once and for a week. The answer
  also holds the name of the person: `{"key":"...","name":"Ada"}`. 401 if the code is wrong, used or too old, and 429 after 10
  wrong ones within a minute from one address (with IPv6, one /64 network) or 300 from all together
- A key works until the person is signed out or removed. Then every request answers 401
- `POST /api/recordings` and `PUT /api/recordings/{id}/files/{file}` answer 507 with `{"error":"..."}` if the space of the person is full
- `max_splats` and `steps` of a job are lowered to what the server allows
- The codes of meetings have 12 digits. All are refused after 300 wrong ones within a minute
- `/phone` and `/api/phone` do not exist there

Over the internet all of this has to go through a proxy with HTTPS.

### Meetings

These need no access key. `POST /api/meetings/join` takes `{"code":"123456"}` and gives the same answer as above; after 10 wrong
codes within a minute all are refused with 429. The other two want the `key` of that answer as `Authorization: Bearer <key>`.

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

### Meetings over the internet

The meeting point is `cloudflare/worker.js` or `crates/holo-meet`, at `wss://<server>/meet`, or `ws://` with an IP address. A server
with a key (`MEET_KEY`) is always at `wss://`. It has a certificate for the name `holoflat` that only its own app knows, and answers
403 without the header `Authorization: Bearer <token>`. Its codes have 4 digits, all others 9.

Every message is JSON. The first one of the headset says what it wants, within 15 seconds:

| First message | Meaning |
| --- | --- |
| `{"do":"open","password":"...","name":"Ada","color":"5b8def"}` | A new meeting |
| `{"do":"join","code":"123456789","name":"Bo","color":"7bd86b"}` | Knock. The answer is `{"waiting":true}` |
| `{"do":"back","code":"...","token":"...","fresh":true}` | Take the own place again after a gap. `fresh`: the app started again and has no connections any more |

Whoever is in gets `{"you":2,"code":"...","token":"...","ice":[...],"people":[...]}`. `ice` holds the servers for WebRTC, with a
password for TURN that is good for 12 hours. Whoever is not gets `{"error":"...","why":"..."}` (`password`, `code`, `later`, `no`, `over`
or `version`) and hangs up. Afterwards:

- To the headsets: `{"people":[{"id":1,"name":"Ada","color":"5b8def","session":1}]}` whenever that changes,
  `{"knock":{"id":3,"name":"Cy","color":"..."}}`, `{"answered":3}` once that is settled, `{"from":2,"signal":...}`
- From the headsets: `{"do":"answer","to":3,"welcome":true}`, `{"do":"signal","to":2,"data":...}`, `{"do":"leave"}` and at least every
  25 seconds anything, for example `{"do":"alive"}`

A place is kept for 30 seconds without the others noticing. After that it can still be taken again until the meeting is over,
30 minutes after the last person left. 8 people, 32 kilobytes and 60 messages per second at most; 10 wrong tries per minute from
one address.

Whoever comes calls all others. `data` is `{"try":<number>,"type":"offer","sdp":"..."}`, the same with `answer`, or
`{"try":<number>,"mid":"0","index":0,"candidate":"..."}`; `try` tells apart several attempts. Between two headsets there are two data
channels, made on both sides (`negotiated`):

- 1, `live`: not ordered, nothing is sent again. The messages of the table above, without the number of the sender
- 2, `sure`: the scan. `{"ask":"scan"}` is answered with `{"scan":{"id":"...","title":"...","bytes":4001805,"sha":"<SHA-256>"}}` by those
  who have it, `{"ask":"file"}` with the file in binary pieces
