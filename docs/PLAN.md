# Plan: sharper scans, less drift

Working document. Tick things off here as they are done, so the work can be continued at any point.
Started 2026-12-26. Nothing is committed yet; everything lives in the working tree.

## Findings

| # | Finding | Where |
| --- | --- | --- |
| F1 | The pose correction is never used. Training runs on the raw headset poses. | `lib.rs` `process`, `backend.rs` `run` |
| F2 | Photos are allowed at up to 35°/s. With 15 ms exposure that smears about 8 pixels. | `recorder.gd` `MAX_TURN` |
| F3 | Movement is checked when the photo is requested, not when it is exposed. | `recorder.gd` |
| F4 | The pose is taken for the start of the exposure, not its middle. | `recorder.gd` `_on_image` |
| F5 | Brush adds splats until step 15,000, which is also the last step. Nothing is left to refine them. (Measured: matters only beyond 200,000 splats.) | `backends/brush.toml` |
| F6 | The headset draws at most 200,000 splats. A scan with 300,000 loses a third there, chosen by size and opacity only. More splats alone would make the headset picture worse. | `main.gd` `BUDGET_HEADSET` |
| F7 | Exposure and white balance change from photo to photo, and Brush cannot compensate for that. | - |
| F8 | Horizon OS v209 offers 1728x1728 photos and the exposure time of each photo. | Meta docs |
| F9 | Depth maps cannot see sideways slipping along bare walls. Only the photos can. | `align.rs` |

## Decisions

- Vulkan only on this PC (Intel Iris Xe). COLMAP is used in its build without CUDA, on the CPU.
- Every correction has to prove itself on the recording. If it does not make things better, the
  poses from before are kept. A failed correction never costs the scan.
- COLMAP is optional, like Brush: `tools/colmap`. Without it only the depth correction runs.
- Brush stays at the released 0.3.0. The development version has no release and hangs on forks of
  several libraries.
- No real recording exists on this PC. Everything is measured on an artificial recording with known
  truth (drift, exposure changes), so the numbers show direction, not the exact gain.

## Steps

### 1. Measure first
- [x] Brush 0.3.0 in `tools/brush`, COLMAP without CUDA in `tools/colmap`
- [x] Artificial recording with texture, drift and exposure changes (`holoflat demo --rough`)
- [x] `holoflat process --holdout 8`: keeps every 8th photo back and compares the scan with it (`score.rs`)
- [x] `examples/poses.rs` (positions against truth), `examples/compare.rs` (training settings)
- [x] Baseline numbers and speed on the Iris Xe

### 2. Poses (F1, F9)
- [x] `process` prepares the recording once and hands it to the backend
- [x] Depth correction runs by default, with a check that it helped
- [x] Refinement from the photos with COLMAP, same check
- [x] Progress and result are visible in the window

### 3. Colours (F7)
- [x] Even out exposure and white balance between photos before training

### 4. Training (F5, F6)
- [x] Splat growth stops after 60% of the steps (no gain up to 200,000 splats, a small one beyond)
- [x] Quality choice in the PC window, used when the headset does not ask for anything specific
- [x] Limit for the splats (up to 10 million) and steps by hand, below the qualities (asked for on 2026-12-28, mainly for
      a PC with an RTX 5070 Ti). Brush 0.3.0 also ran with 5 million on the Iris Xe, tried for 60 steps only
- [x] The headset version (200,000 splats, `lite` in the `.holo`) is computed first, the PC version grows
      from it

### 5. Recording on the headset (F2, F3, F4, F8)
- [x] Reject photos by the blur during their real exposure
- [x] Pose for the middle of the exposure
- [x] Short exposure (60 Hz), fixed white balance
- [x] 1728x1728 where the calibration is certain, otherwise 1280x1280 as before
- [x] Store exposure, sensitivity and lens distortion with each photo

### 6. Finish
- [x] Tests, README, FORMAT.md
- [x] List of what has to be tried on the real headset

### 6b. Coverage display and new interface (asked for on 2026-12-26)

Coverage: while recording, small coloured dots on the real surfaces show where photos are missing.
- [x] `viewer/coverage.gd`: the depth map of every accepted photo is sorted into cells of about 15 cm in a
      worker thread. Per cell: the directions it was photographed from, not only how often.
- [x] Red = seen once, yellow = several times but from nearly the same direction, gone = done
- [x] When a cell counts as done is measured on the real recording with 360 photos
      (`examples/coverage.rs`: error in kept back photos against number and spread of directions)
- [x] Photos are preferred where unfinished cells are in view
- [x] The strip while recording shows the finished share

Done after 3 photos (`ENOUGH`) from 2 directions (`NEED`) at least 8 degrees apart (`APART`). Measured on the
360 photos: done spots lose 43% of the detail in kept back photos, missing ones 74%. The share reaches 55%
after 82 s and 61% after 2 minutes. Not proven: that directions count beyond the number of photos, because the
photo of the other eye always stays in the training. Cell size, range and the photo trigger are estimates.

Interface: hybrid app (the user wants a real 2D window, a short start in between is fine, but no question).
- [x] The app starts as a 2D window of Horizon OS and opens the room for recording and for looking at a scan
- [x] `HoloQuest.show()` names the target exactly. `switch_mode()` of the vendor addon looks for a category that
      two manifest entries have, so the headset asked which app to use. It also ends the old side first, and
      Godot crashed while cleaning up the room, so the window never came back.
- [x] Both sides stay open, each in its own process. Tasks go over as `user://task-room.json` and
      `user://task-window.json`, read at the start and when the app comes to the front.
- [x] Tried on the headset on 2026-12-26: opens without a question, comes back, second opening in 0.1 s without a
      new start. Not tried yet: recording with the new thresholds.
- [x] Finishing with fewer than 10 photos asks (keep recording or discard). Until now the app threw such a
      recording away with only a short note, which went unnoticed.
- [x] The photo of a recording in 3D: each eye gets the photo of its own camera, turned into a common view with
      the stored positions (`stereo_photo.gd`). Both photos are 55 to 70 ms apart, so a moving person is not in the
      same place for both eyes.
- [x] In the room the page itself shows it, also right after a recording.
- [x] In the 2D window an extra surface over the page shows it (`StereoWindow.kt`). Horizon OS can do that since
      SDK 207 (`metavr.view.SurfaceViewExt.setStereoComposition`, called by name, so no library of Meta is needed).
      On older systems the window has the button "View in 3D" instead, which opens the room.
- [ ] See both in the headset. In the window the photo was flat at first, because the plugin got a `user://` path it
      cannot read. Fixed, but not confirmed yet.
- [x] Look: navigation at the side, Inter as font, pictures of the recordings, readable dates

### 6c. CLI alone and Docker (asked for on 2026-12-26)
- [x] Cargo feature `ui` (on by default). Without it no graphical library is needed; 7 instead of 14 MB
- [x] Runs in any folder: the descriptions of the backends are part of the program, Brush and COLMAP are also
      found next to it and in the path
- [x] `serve` prints what the window shows (address, code, activity, progress) and takes `--quality`; Ctrl+C and
      `docker stop` end it and the running computation at once
- [x] `Dockerfile`: Ubuntu 26.04, COLMAP 4.2.1 built for the processor (Ubuntu only has 3.12, whose database does
      not fit `photos.rs`), a small OpenImageIO (that of Ubuntu brings 800 MB along), Brush 0.3.0. 262 MB to download.
- [x] `.github/workflows/pc.yml`: tests with and without the window, builds the image, computes a small scan with
      it, publishes to ghcr.io from `main` and version tags
- [x] Tried in WSL: preview, Brush without a graphics card, COLMAP, server, `docker stop`
- [x] The workflow on GitHub builds, tests and publishes the image
- [ ] Not tried: Brush in the container on a real graphics card

### 6d. After the first tests with the headset (2026-12-26)
- [x] Right after its start the app sometimes got no depth maps: the headset refuses the sensor
      (`XR_ERROR_RUNTIME_FAILURE`), and the vendor plugin only prints that. No dots, 0%, and 500 photos were "not
      enough". The recorder now watches the maps, starts the sensor again and says so if none come
- [x] Finishing before half is done asks first, dark rooms give a hint
- [x] `viewer/directions.gd`: ring and arrow for parts of the room that nobody has looked at. The dots only lie on
      surfaces that were seen. A dark cloud in one scan was a hole of this kind: 97% of it was in no photo
- [x] The app writes its log to `files/logs` on the headset (`adb shell run-as de.holoflat.app`)
- [x] `clean.rs`: splats that float in the air are removed before the last 30% of the steps (see 6g and Results)
- [x] `.holoraw`: export and import of recordings in the window and as commands, computing without the headset
- [x] One steady percentage while the photos are compared, instead of one for each step of COLMAP

### 6e. Portable version (asked for on 2026-12-26)
- [x] `packaging/portable.ps1`: one ZIP with the program, Brush, COLMAP without its test programs, the C++ runtime for
      COLMAP and the viewer. 178 MB, unpacked 421 MB. All downloads are pinned by their checksum
- [x] The program itself needs no C++ runtime any more (`crt-static`)
- [x] The viewer is a single file of 110 MB made with the template of Godot (`HoloFlat-Viewer.exe`). It also runs alone:
      opens a scan that is dropped on its icon and lists those beside it
- [x] Tried in another folder with nothing but Windows in the path: COLMAP, Brush, viewer
- [x] Job `portable` in `pc.yml` publishes it under Releases
- [ ] Not tried: the job on GitHub, and a PC that never had development tools

### 6f. Viewer on the PC (asked for on 2026-12-26)
- [x] Look of the headset app: `ui_parts.gd` holds what both share, `desktop_ui.gd` the pages, `desktop_controls.gd` the
      movement, `settings.gd` the settings, `desktop.gd` joins them. `library.gd` only reads lists now
- [x] First page with pictures. They are taken when a scan is opened for the first time, until then it is a photo of the
      recording
- [x] Walk, fly, overview. In the overview everything above 1.9 m is hidden (`ceiling` in `splat.gdshader`)
- [x] Clicks find the surface below the mouse (`HoloFile.distance_along`, about 17 ms). Free floor is only where somebody
      walked during the recording, so a click goes to the closest such place up to 1.5 m away
- [x] Walking like in a game (asked for on 2026-12-28): the mouse always looks around, Esc gives it back, a click takes it
      again, the wheel zooms up to 5 times. Flying and the overview still work with a free mouse
- [x] Measuring, pictures, full screen, gamepad (not tried with a real one)
- [x] V-Sync, frame limit, resolution, splats, brightness and more. Nothing is drawn while nothing moves
- [x] Coarser picture while moving: at 2256x1504 on the Iris Xe a real scan ran at 33 frames per second, now at 60 with 60%
      of the resolution in each direction. At rest it is always sharp. Probably measured while another computation ran on
      the same graphics card, so alone it should be faster
- [ ] `coverage.gd` sets `now` in every frame, so the 2D window on the headset is drawn all the time although
      `low_processor_usage_mode` is on. The PC switches the recorder off instead. On the headset it is not changed,
      because it has to be tried there (does the window still show everything after it was in the background?)

### 6g. Haze (2026-12-27)
The scan of a whole flat (753 photos, 40 square metres, 7,000 steps) looked fine from the places of the photos and was
full of haze from everywhere else.
- [x] `draw.rs`: draws like the viewer, for `score.rs` and `clean.rs`. The old drawing in `score.rs` made splats beside the
      camera cover the whole picture, so older PSNR values below are not comparable with new ones
- [x] The depth maps have points in the air, mostly at the edges of leaves. They were part of the start of every
      computation. Now a point needs more depth maps that see a surface there than look through it
- [x] `clean.rs` asks how much light a splat takes in the air and how much at surfaces, instead of where its centre is
- [x] Holes that the haze leaves in bare walls are filled from the depth maps before the last steps
- [ ] COLMAP does not find the same positions every time. Two goes of the small recording are 5 mm apart (median), a
      third one 77 mm. So scans can only be compared with the positions of their own go

### 7. Still open
- [x] Build the app on this PC (see README)
- [x] Install it on the headset (2026-12-26, over Wi-Fi)
- [ ] Go through the list below with a real recording
- [ ] Lens distortion: only stored so far. If the log shows values other than 0, hand them to COLMAP
      (`OPENCV` instead of `PINHOLE`) and straighten the photos before training
- [ ] Poses for past moments straight from OpenXR (`xrLocateSpace`) instead of the stored predictions.
      Needs native code, and COLMAP already removes this error
- [ ] Update Brush once a version after 0.3.0 is released (Mip-Splatting, better growth). Its option
      `--total-steps` is called `--total-train-iters` there

## To try on the real headset

First installation from this PC: the app is signed with the debug key of this PC. If the headset still has
the app from another PC, `adb install -r` refuses with `INSTALL_FAILED_UPDATE_INCOMPATIBLE`. Uninstalling
deletes recordings that are only on the headset, so copy those first (`adb shell run-as de.holoflat.app`).

Seen on 2026-12-26 with Horizon OS 210 (log and 36 photos in daylight, dim room):

- Both cameras run at 1728x1728 and 60 frames per second. Exposure 5.4 to 8.0 ms at ISO 288 to 1881, no
  visible blur. There is no value for the lens distortion and none for the rolling shutter (`skew` 0).
- The white balance cannot be locked (`awb lock false`), so only the PC evens it out.
- With 20 degrees per second as a hard limit only 0.6 photos per second and eye were taken (1.5 before),
  with gaps of up to 79 degrees. Now the limits give way before a gap appears (`SLACK`). Not tried yet.
- The PC program reaches the headset through adb over Wi-Fi as well (`adb tcpip 5555`, until it restarts).
  Windows treats the Wi-Fi here as public, so its firewall blocks the search without adb.

Also seen on 2026-12-26, first recording with the dots: they sit correctly on ceiling, walls and furniture,
72 frames per second, all files on the PC while recording. After 44 photos from a chair 0% was finished.

Nothing held the positions in COLMAP's bundle adjustment, so each run of the same recording bent the room in its own
way (scale 0.80 to 0.96, up to 43 cm), and one of four was thrown away. Now the recorded positions are anchors
with 5 cm of play (`pose_prior_mapper`). Three runs each on the 360 photos:

| | bundle adjustment alone | with anchors |
| --- | --- | --- |
| largest shift | 13.9 to 27.5 cm | up to 11 cm |
| difference between two runs, mean | 14 to 59 mm | 2 to 3 mm |
| ... of a single photo at most | 526 mm | 16 mm |
| details off | 0.61 px | 0.63 px |
| depth maps apart afterwards (4.7 mm before) | 11.2 to 11.6 mm | 11.6 to 12.2 mm |

On the artificial recording both are equal (0.8 and 0.9 mm from the true positions). That the depth maps fit less
well after either of them is not explained yet.

When it ends, the Godot export stops the adb server unless `export/android/shutdown_adb_on_exit` is off in the
editor settings. After that the headset asks again whether this PC may connect.

1. `adb logcat -s HoloQuest godot`, start a recording, and note the lines starting with `camera`: picture
   sizes, sensor size, frame rates, `distortion`, `result keys`. Do both cameras run at 1728x1728?
2. The line `HoloFlat clock`: is there an exposure time, and does `image` lie shortly before `newest pose`?
3. Does the hint to move slower come too often? The limits are `WANTED_SMEAR` and `MAX_SMEAR` in
   `recorder.gd`. In dark rooms only about 8 degrees per second pass.
4. Compute the recording with `--holdout 8`, once as is and once with `--raw`. The lines `Depth maps`,
   `Photos` and `Brightness` tell what was corrected. `Photos` should be well below 1 pixel; if it stays
   above, suspect lens distortion or the time stamps.

## Results

Artificial recording (`holoflat demo demo/rough --rough --frames 120`), 240 photos of 800x800, true positions known:

| Positions | Error | In the picture |
| --- | --- | --- |
| as recorded | 37.3 mm | 3.5 px |
| after the depth maps | 4.1 mm | 1.0 px |
| after the photos (COLMAP) | 0.7 mm | 0.2 px |

Similarity to photos that were kept back (PSNR, more is better), 5,000 steps, 200,000 splats:

| Corrections | PSNR |
| --- | --- |
| none, as before | 25.26 dB |
| depth maps | 26.52 dB |
| depth maps and photos | 28.13 dB |
| depth maps, photos and brightness | 36.47 dB |

The jump from the brightness is that large because the artificial camera changes nothing but brightness
and tint. A real camera also bends contrast, so expect less.

With all corrections, 5,000 steps:

| Splats | PSNR |
| --- | --- |
| 200,000, growth until the end | 36.47 dB |
| 200,000, growth for 60% of the steps | 36.44 dB |
| 300,000, the old default | 36.82 dB |
| ... thinned to 200,000, as the headset showed it until now | 29.63 dB |
| 459,000 (limit 500,000) | 38.01 dB |
| ... thinned to 200,000 | 22.87 dB |
| ... thinned, then 25% more steps | 32.45 dB |
| **200,000, then grown to 315,000 in 50% more steps** (chosen) | 36.43 dB, then 37.48 dB |
| the same with growth until the end, 429,000 | 36.30 dB, then 37.15 dB |

First real recording (2026-12-25T23-04-51, old app, 360 photos of 1280x1280 at night, 5,000 steps, every
8th photo kept back):

- Depth maps: positions moved by up to 13.1 cm, surfaces 0.47 instead of 1.34 cm apart
- Photos: 327 of 360 moved by up to 12.1 cm, 40,898 details 0.61 px off
- Brightness: photos of the same spot differ by 13.9% instead of 20.3%
- 96,984 splats, 27.10 dB. The same without corrections (`--raw`): 26.36 dB. That is a much smaller gain
  than with the artificial recording; night, few photos per spot and smear are still in the pictures.

Later runs of the same recording: 26.72 dB with the anchored positions, 26.78 dB without anchors. The anchors make the
result repeatable, not sharper.

One or two cameras (same recording, whole pairs kept back, 5,000 steps):

| | photos | PSNR |
| --- | --- | --- |
| both cameras | 315 | 25.5 dB |
| both, half of the places | 180 | 25.4 dB |
| only the left one | 158 | 25.2 dB |

Removing what floats in the air (`clean.rs`), same recording. Floating means that at least 3 depth maps look through a
splat, and at least 4 times as many as find a surface there:

| | PSNR | floating afterwards |
| --- | --- | --- |
| 5,000 steps | 26.65 dB | not counted |
| ... then removed, nothing else | 26.00 dB | 0 |
| ... then 1,500 more steps, nothing removed | 27.38 dB | 17,732 |
| ... then removed and 1,500 more steps | 27.66 dB | 788 |
| **3,500 steps, removed, 1,500 more steps** (chosen) | 26.93 dB | 649 |

A second recording (80 photos, 5,000 steps in total). The two goes without removing are the same computation, so PSNR
varies by about 0.05 dB by itself:

| | PSNR | floating afterwards |
| --- | --- | --- |
| nothing removed | 32.77 dB | 1,413 |
| nothing removed, once more | 32.82 dB | 1,471 |
| **3,500 steps, removed, 1,500 more steps** (chosen) | 32.59 dB | 164 |
| 2,500 steps, removed, 2,500 more steps | 32.52 dB | 261 |

Removing after 2,500 steps gave the first recording 27.18 dB, but left 1,156 floating. So it stays at 3,500 steps, the
last 30%: about 0.2 dB less than without removing, and by far the fewest splats in the air.

Haze (`clean.rs` since 2026-12-27) is the light that is lost before it reaches the surface a depth map measured. Large
splats on a floor seen at a flat angle count as well, so a perfect scan does not get 0%.

| | haze | PSNR |
| --- | --- | --- |
| small recording, 5,000 steps, 11 unseen photos: nothing removed | 36.9% | 32.07 dB |
| ... centres in the air removed after 2,500 steps, as before | 36.7% | 31.66 dB |
| ... **clean start, haze removed after 3,500 steps, holes filled** | 16.9% | 32.09 dB |
| flat, as computed with 7,000 steps, 30 of its own photos | 48.3% | 28.62 dB |
| ... centres in the air removed, 3,000 more steps | 40.6% | 29.48 dB |
| ... **haze removed, holes filled**, 3,000 more steps | 22.4% | 29.30 dB |

A scan with more than 200,000 splats grows from the one for the headset. On the small recording, 2,500 steps of growing
left 20.5% haze and gave 32.39 dB. With the haze removed once more before that it is 18.5% and 32.46 dB. That is hardly
more than chance, but takes only seconds.

The points from the depth maps alone, which every computation starts with, went from 17.03 to 21.22 dB in the flat.

Scans made before this change should be computed again: the headset still has to thin those out.

Pictures of before and after: `demo/compare.png` (photo, before, after; not in git).

The Iris Xe manages 10 to 12 steps per second with these pictures. The corrections take 2 to 4 minutes,
nearly all of it COLMAP.

## Tools on this PC

- `C:\Program Files\Meta VR Developer Hub\resources\bin` has `adb.exe` and `metavr.exe` (logs, files,
  screenshots, Perfetto, MCP server). Neither Node.js nor an Android SDK is needed for those.
- `tools` (not in git): `brush`, `colmap`.
- With scoop: Java 17 (`temurin17-jdk`), Android SDK (`android-clt`, licence accepted, platform 36, build
  tools 36.1.0), Godot 4.7.2 (held at this version, only the Android export templates). Its settings and
  templates are in `~/scoop/persist/godot/editor_data`, not in `AppData`.
- `viewer/addons/godotopenxrvendors` 5.2.1 (not in git). The app is built with the commands in the README
  in about 40 seconds: `viewer/build/HoloFlat.apk`.
