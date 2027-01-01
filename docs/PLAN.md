# Plan: sharper scans, less drift

Working document. Tick things off here as they are done, so the work can be continued at any point.
Started 2026-12-26. Files that were moved on 2027-01-01 have their new paths here.

## Findings

| # | Finding | Where |
| --- | --- | --- |
| F1 | The pose correction is never used. Training runs on the raw headset poses. | `lib.rs` `process`, `backend.rs` `run` |
| F2 | Photos are allowed at up to 35°/s. With 15 ms exposure that smears about 8 pixels. | `recorder.gd` `MAX_TURN` |
| F3 | Movement is checked when the photo is requested, not when it is exposed. | `recorder.gd` |
| F4 | The pose is taken for the start of the exposure, not its middle. | `recorder.gd` `_on_image` |
| F5 | Brush adds splats until step 15,000, which is also the last step. Nothing is left to refine them. (Measured: matters only beyond 200,000 splats.) | `backends/brush.toml` |
| F6 | The headset draws at most 200,000 splats. A scan with 300,000 loses a third there, chosen by size and opacity only. More splats alone would make the headset picture worse. (Since 6n it chooses among merged levels.) | `holo_file.gd` `choose` |
| F7 | Exposure and white balance change from photo to photo, and Brush cannot compensate for that. | - |
| F8 | Horizon OS v209 offers 1728x1728 photos and the exposure time of each photo. | Meta docs |
| F9 | Depth maps cannot see sideways slipping along bare walls. Only the photos can. | `align.rs`, removed since (6h) |

## Decisions

- Vulkan only on this PC (Intel Iris Xe). COLMAP is used in its build without CUDA, on the CPU.
- Every correction has to prove itself on the recording. If it does not make things better, the
  poses from before are kept. A failed correction never costs the scan.
- COLMAP is optional, like Brush: `tools/colmap`. Without it the positions stay as the headset recorded them (6h).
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
- [x] Depth correction runs by default, with a check that it helped (removed on 2026-12-27, see 6h)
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
- [x] `viewer/record/coverage.gd`: the depth map of every accepted photo is sorted into cells of about 15 cm in a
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
- [x] `packaging/server/Dockerfile`: Ubuntu 26.04, COLMAP 4.2.1 built for the processor (Ubuntu only has 3.12, whose database does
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
- [x] `viewer/record/directions.gd`: ring and arrow for parts of the room that nobody has looked at. The dots only lie on
      surfaces that were seen. A dark cloud in one scan was a hole of this kind: 97% of it was in no photo
- [x] The app writes its log to `files/logs` on the headset (`adb shell run-as de.holoflat.app`)
- [x] `clean.rs`: splats that float in the air are removed before the last 30% of the steps (see 6g and Results)
- [x] `.holoraw`: export and import of recordings in the window and as commands, computing without the headset
- [x] One steady percentage while the photos are compared, instead of one for each step of COLMAP

### 6e. Portable version (asked for on 2026-12-26)
- [x] `packaging/portable.ps1`: one ZIP with the program, Brush, COLMAP without its test programs, the C++ runtime for
      COLMAP and the viewer. 191 MB, unpacked 438 MB. All downloads are pinned by their checksum
- [x] The program itself needs no C++ runtime any more (`crt-static`)
- [x] `packaging/app.ps1` builds the app for the headset, also on GitHub (asked for on 2026-12-28). Its manifest and
      libraries are the same as in the app that was built by hand. It is a debug build like that one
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
- [x] COLMAP does not find the same positions every time. Two goes of the small recording are 5 mm apart (median), a
      third one 77 mm. So scans can only be compared with the positions of their own go. The reason was a jump of the
      tracking, see 6h

### 6h. White walls (asked for on 2026-12-27)
Bare walls came out blotchy, with clouds in front of them. Measured on two real recordings, "small" (91 photos) and
"flat" (753 photos), and checked on a third one, "night" (360 photos). What was wrong, and what is done about it:
- [x] `align.rs` laid the depth maps onto each other before COLMAP. It is removed: beyond 1.5 m the sensor makes up walls,
      and the positions followed those. In the flat, matched details lay 6.2 instead of 2.5 pixels beside each other
      afterwards. It only helped on the artificial recording, whose sensor is perfect. COLMAP now starts at the recorded
      positions
- [x] Jumps of the tracking. In the small recording the headset is 14 to 22 cm and 4 degrees off for 5 seconds, and again
      from second 37 on. COLMAP got each part right, but not how they belong together: 17 photos ended up turned by 12
      degrees, or the correction was thrown away altogether. `join` in `photos.rs` finds the details that both parts have
      in common, lays the parts together and lets COLMAP start again from there. Also tried with an artificial jump of
      50 cm. Seven goes are 1 to 7 mm apart now (median), it was up to 77 mm
- [x] Photos that share nothing with the rest. COLMAP only holds where they are, not where they look, and turned four
      photos of the flat by 8 to 38 degrees. Each such group now goes where the headset saw it
- [x] Size of the room. The distance between the two cameras is known exactly, so it is a better ruler than the way the
      headset believes to have walked. The small room is 2% larger, the flat 0.9%, the night 0.4%. The depth sensor is no
      good ruler, it says 2.2% for the night
- [x] `depth.rs`: the depth maps vote on each other, 5 to 7% of the measurements go
- [x] `colors.rs`: the lenses let 11 to 15% less light through in the corners. Evened out together with the brightness
- [ ] One colour for each spot of a bare wall, averaged over all photos. In a try it gave the cleanest walls of all, but
      bright spots around the ceiling lamp. It has to leave out overexposed places

### 6i. NVIDIA Fixer in the viewer (asked for on 2026-12-28)
- [x] `viewer/desktop/fixer.gd` looks for a card with `nvidia-smi`, loads Python, PyTorch and the model after a question, and hands
      pictures to `viewer/fixer/server.py` through pipes. Everything is pinned by checksums and stays in one folder. The
      switch is grey where it cannot work
- [x] Runs on Windows although NVIDIA only names Linux. Three packages that do not exist there are replaced by a few lines
      of PyTorch. Compared with NVIDIA's own script the result differs by 0.009 of 255 on average, by 1 at most
- [x] `viewer/desktop/repair.gd` lays only the difference over the picture. Fixer was trained with 1024x576 pixels and shifts the
      brightness of whole areas by 1 to 5%. So the window keeps its own pixels, and areas of 64 pixels their tone
- [x] Measured at 1728x960 on photos that the scans never saw, before and after. LPIPS says how different a picture looks
      to people, less is better: flat 0.415 and 0.369, small recording 0.286 and 0.257. PSNR loses 0.3 and 0.1 dB
- [x] The complete way was tried on the Iris Xe PC, with the processor instead of a card (`HOLOFLAT_FIXER_CPU=1`): loading in
      5 minutes, 8.6 GB on the disk, 20 to 35 seconds for a picture, also with the exported viewer
- [x] The first try on the RTX 5070 Ti failed: `padding_mask` had 32 bits, the network 16. With everything in 16 bits the
      processor showed the same error, and it is gone now
- [x] The files are in the folder `fixer` beside `data` instead of `%LOCALAPPDATA%`, and the folder can be moved
- [ ] Not tried since: a real NVIDIA card. Unknown are the time for a picture on the RTX 5070 Ti (NVIDIA names 27 ms for an
      H100 and 88 ms for an L40) and the memory it takes. The limit of 6 GB is a guess
- [ ] Repairing while the camera moves. It would need a few milliseconds and pictures that do not flicker
- Looked at instead: Difix is older, slower and not for commercial use, and its page recommends Fixer
- [ ] The viewer sorts splats on the processor: 0.04 s for 200,000, 0.27 s for a million, 0.77 s for 3 million (Iris Xe PC,
      busy). With many millions the order lags behind while walking. Sorting on the graphics card would solve that

**Fixer in the computation of a scan** (asked for on 2026-12-28, off at first)
- [x] `beside.rs` draws views 0.3 to 0.7 m beside the photos, one for four photos: only where depth maps looked through the
      air with the room of a head around it, where no photo looks the same way, and where at least 70% of the picture was
      seen by the depth sensor. `fixer.rs` repairs them with the program of the viewer and ends it before Brush goes on
- [x] As in the viewer only the repair counts, without the tone of large areas. Brush multiplies the error of a pixel with a
      grey picture in `masks`: 0.3 for repaired pixels, 0 for holes, their edges and what nobody saw
- [x] If anything fails, the scan is finished without it and the list of activities says so. Held-back photos stay out
- [x] Measured on the small recording (91 photos, 200,000 splats, 7,000 steps). Held back were three stretches of the way, 19
      photos and on average 0.3 to 0.7 m from the next one left ("beside"), and every 8th of the rest ("on the way", 9
      photos). All runs go on from the same state. 15 views took the processor 4 to 5 minutes:

      | last 2,100 steps | beside: dB, LPIPS | on the way: dB, LPIPS |
      | --- | --- | --- |
      | without | 23.19, 0.450 | 34.83, 0.267 |
      | views right after removing haze | 23.41, 0.453 | 34.88, 0.269 |
      | 1,400 without, then 700 without | 23.12, 0.447 | 34.91, 0.267 |
      | 1,400 without, then 700 with views | 23.16, 0.451 | 34.87, 0.268 |
      | the same, views count as much as photos | 23.31, 0.450 | 34.81, 0.269 |

- **It does not help measurably.** PSNR gains 0.0 to 0.2 dB beside the way, LPIPS gets worse by 0.003. The two runs without
  views differ by 0.1 dB and 0.002 as well. By eye the floor beside the way is a little calmer and softer. Repairing the
  finished picture in the viewer does far more: there LPIPS gets better by 0.03 to 0.05
- Right after removing haze is the worst moment: the photos close the holes better than Fixer, and dark spots that it left
  stay in the scan. An earlier pair (every 8th of all photos held back) lost 0.2 dB. So the views are drawn after two
  thirds of these steps, which costs one more start of Brush
- Growing beyond 200,000 splats goes on without the views. With them (2,000 steps, 246,000 splats) it lost 0.26 dB on the
  way and won 0.12 dB beside it. So a scan of a million splats has even less of Fixer
- [ ] Not tried: a real NVIDIA card, a large recording. More views, several rounds or views at other places could do more

### 6j. Comparing the photos faster (asked for on 2026-12-28)
- [x] COLMAP finds and compares details with CUDA if there is an NVIDIA card with driver 580 or newer. Otherwise, or if that
      fails, crashes or finds too little, it does so on the processor. The list of activities says which it was
- [x] Moving the photos stays on the processor, the official builds of COLMAP cannot do it on the card. It now stops once
      a step makes the errors smaller by less than 1e-6: 5.1 instead of 26.9 minutes with 1493 photos (PC with the Iris
      Xe). Old and new are both 1.31 mm (median) away from a run with 200 more steps
- [x] The portable version brings COLMAP with CUDA, without its part for neural networks
- [ ] Not tried: CUDA on a real card. With the 1493 photos the two steps took 24 minutes on the processor
- [ ] Licence: the part of COLMAP that works on the card (SiftGPU) is free only for education, research and non-profit use
- [ ] The Docker image still has COLMAP without CUDA

### 6k. Photos from the phone (built on 2026-12-30, benefit not proven yet)
Add 20 to 100 photos from a phone to a recording that is on the PC already, for places that the headset saw badly. A web
page instead of an app: nothing to install, the same for Android and iPhone, and the server with its upload is there. The
person takes the photos with the normal camera app and picks them all at once on the page. A live camera in the browser
would need HTTPS. An app could use the same upload later.

**Finding the places (`phone.rs`)**
- [x] Turned as EXIF says, at most 2160 pixels, focal length from EXIF as a first guess. Also works without EXIF
- [x] After `photos::refine`: each photo is compared with up to 400 from all over the recording, then with the neighbours of
      the three that fit best. `mapper` of COLMAP adds them with `--Mapper.fix_existing_frames 1`, the headset stays
- [x] A lens of its own for each picture size and focal length (`SIMPLE_RADIAL`), straightened by HoloFlat itself
- [x] Left out: fewer than 40 details in common, more than 3 m outside of the way of the headset, a lens that cannot be
- [x] Left out: places that only fit the wallpaper. Its pattern repeats, so one of 30 photos landed exactly one repeat (1.08 m)
      away, with 234 details that fitted. What stands in front of the wall did not. So each part of the picture has to
      agree: 45% spoke against that place, at most 12% against the 24 right ones, the limit is 25%
- [x] Colours: a curve for each photo (all three channels and a bend), held near the one of all photos together
- [x] A list of their own in `Recording`, joined in `write_dataset`. Each is listed up to three times
- [x] Tried with 30 stand-ins: photos of the headset with another lens, format, contrast and colours, without all headset
      photos within 2 seconds of them. 24 were placed within 1.4 cm and 0.3 degrees, 5 not, 1 wrong (now left out). The
      colours differed by 8% instead of 32%
- [x] Measured with these stand-ins, Brush with 5000 steps and 200,000 splats, where the headset photos around them were
      missing: held-back photos of the headset 27.87 dB without and 27.81 dB with them, 5 held-back stand-ins 23.27 dB
      without and 23.38 dB with them. One of these 5 is the one at the wrong place, which pulls both numbers down.
      **So no clear gain so far**, less than what can be seen, and the goal "clearly better" is not reached. Whether real photos
      from close up do more is open
- [ ] **Real photos of a phone:** 20 to 30 of a room that is scanned already. `holoflat process <recording> out.holo --backend
      brush --holdout 10 --photos <folder>`, and the same with an empty folder. Held-back photos of the headset must not
      get worse, and the places in question have to look better

**With the recording**
- [x] `phone/*.jpg` in its folder and in `.holoraw`. An import adds new ones to a recording that is there already
- [x] The list shows how many there are. "Add photos" beside a recording can also remove them

**The page (`phone_page.rs`, `phone.html`)**
- [x] A QR code with the address of the PC and a key behind the `#`, which browsers do not send along. The key only allows
      adding photos to this one recording and ends when the code is closed
- [x] Progress for each photo, continues after an interruption, and a photo that is sent twice is kept once
- [x] The PC gives the names and only takes JPEG up to 32 MB and 64 megapixels, 200 for a recording
- [ ] iPhones store HEIC. Safari should hand over JPEG if the page only accepts that, to be tried on a real one

**Known limits:** the connection is not encrypted, like that of the headset, so only in the own network. Things that were
moved between scan and photos become blurred.

### 6l. Controllers and hands in the scan (asked for on 2026-12-28)
- [x] `viewer/headset/hands.gd` shows the controllers with the model of the headset (`XR_FB_render_model`), and bare hands with their
      fingers (`XR_FB_hand_tracking_mesh`). Menus and recording show the real room, so there it is not needed
- [x] Bare hands can do everything but turn: pinch to click, to pull a list and to jump, left palm to the face and pinch
      for the menu. They arrive at the same nodes as the controllers through `XR_EXT_hand_interaction`
- [x] `viewer/tests/hands.gd` uses the app with trackers that are made up
- [ ] On the headset: do both models appear and fit, does changing between hands and controllers work, are 0.25 seconds
      right for the shortest pinch, is the frame rate the same

### 6m. Meeting others in a scan (asked for on 2026-12-28)
Wanted: hand out the `.holo` and meet in it with the Meta avatars. Meta's Avatars SDK exists only for Unity, and version
40.0.1 is its last one. There is no way into Godot and no export of the own avatar. So everybody is an egg for now.

- [x] The PC passes on poses and voices (`crates/holo-pc/src/server/meeting.rs`) and hands out the scan. A code opens this one scan
      and this one meeting, not the access key
- [x] `viewer/meet/meeting.gd` (connection), `viewer/meet/egg.gd` (the others), `viewer/meet/voice.gd` (microphone, mu-law, 128 kbit/s, only while
      somebody speaks)
- [x] Colour and name, chosen in the headset
- [x] `viewer/tests/meeting.gd` lets two people meet over a real connection
- [ ] On two headsets: is the microphone allowed and loud enough, is there an echo from the loudspeakers, how late is the
      voice, does the frame rate stay
- [ ] Hands of the others, umlauts in names
- [ ] In the same real room: put everybody where they really stand, with shared anchors (`OpenXRMetaColocationDiscoveryExtension`)
- [x] Over the internet, directly between the headsets (`viewer/meet/direct_meeting.gd`, WebRTC with the plugin webrtc-native). No PC
      has to run, the scan comes from whoever has it. A guest knocks and somebody inside opens
- [x] The meeting point on Cloudflare (`cloudflare/worker.js`), and the same for an own server (`crates/holo-meet`,
      `packaging/meet`). One test for both
- [x] `viewer/tests/direct.gd`: three people, broken connections, and all of it over a TURN server (coturn)
- [x] A deployed Worker, tested from the PC
- [x] The own server as one container with one port: the relay is part of `crates/holo-meet` now, coturn is not needed any more
- [x] A key for one server and one app (`holo-meet new-key`): encrypted without a domain, and no other app gets in
- [ ] On two headsets in two networks, with the TURN server of Cloudflare, with the container on a rented server
- [ ] Networks without UDP: the library knows TURN only over UDP
- [ ] The viewer for the PC over the internet: it is one file, and the plugin would have to lie beside it

### 6n. Drawing on the headset, floor and teleport (steps 1, 3 and 4 built on 2026-12-29)
Wanted: more splats on the headset, with a choice as on the PC; near things in more detail than distant ones; the right floor
height on stairs; a way down from a higher place. Nothing of this was tried on a headset yet. "Artificial" is a made-up stair.
Steps 5 and 6 wait for the measurements of step 2.

**Causes**
- Floor: `Recording::walkable` guesses whole storeys (0, 2.7, 5.4 m) from the height of the head, and knows nothing below 0. On
  the artificial stairs 59.6% of the way is off by more than 10 cm, up to 1.33 m
- Teleport: `Teleport.aim` ends at the first level it crosses, also where nobody may stand. From above that is always the own one
- Height while walking: the origin changes only with a jump, so really walking up the stairs leaves it wrong
- Splats: `HoloFile.read` takes `lite` for every budget below the full count. With a million splats, 500,000 chosen shows
  200,000, on the PC as well. Simply thinning the full scan instead is no way out, that costs more than it brings (see Results, F6)

**Step 1: small fixes in the app**
- [x] `teleport.gd` `aim`: fly on if standing there is not allowed. Helps scans that exist already, but only a little: 82 of 2,520
      artificial arcs from above land below, before 0
- [x] "Back to the start" in `scan_menu` and `_show_meeting`
- [x] Quads of 2.24 instead of 2.8 sigma in `splat.gdshader`: 36% less to fill, 46 to 48 dB the same picture
- [x] Foveation, `xr/openxr/foveation_level` and dynamic. It is off without these
- [x] Frame rate, sorting and loading time in the log, so that the next steps can be measured: `HoloFlat scan`, `HoloFlat
      drawing` and `HoloFlat automatic` in `adb logcat`

**Step 2: measure on the headset** (before anything bigger, see the list at the end of this section)

**Step 3: floor**
- [x] `teleport.gd`: heights per cell instead of a few levels, snap to free cells within 0.4 m, land on steps, otherwise go on to
      the next free floor below. `level_below` needs the place as well (`desktop_controls.gd`)
- [x] `floor.rs`: height from the depth maps below the way, one height for large flat floors, no cells over an abyss. 0.4% of
      the way is off by more than 10 cm on the artificial stairs, and all 14 real flat recordings have one single height. Without
      depth maps, or with fewer than one for four photos, stairs stay wrong (57%), flat rooms are right
- [x] Part of `holoflat optimize`: does the same for finished scans whose recording is still there. From the splats alone 38% of
      the cells were off by more than 10 cm, so not without the recording
- [x] The height follows the floor while walking, only while the head moves sideways, can be switched off. The same on the PC
- [x] `holoflat demo --stairs` with stairs, a gallery and a part below 0, for the tests
- The app must be updated before or together with the PC program: older ones find even fewer places among many heights
- `walkable` stays as it is in the format

**Step 4: optimised files and the choice of splats**
- [x] `lod.rs`: levels with 1/2, 1/4 and 1/8 of the splats per chunk, merged instead of left out. In the format as optional
      `levels` per chunk, version stays 1. About 88% more bytes, so meetings should perhaps send the file without them
- [x] At the end of a computation, on import, and as `holoflat optimize` and a button for finished scans. No training needed:
      0.4 s for the flat, 6 s for 2.95 million splats
- [x] `holo_file.gd` takes the best that fits the budget, `lite` or a level. A level replaces `lite` from 1.25 times as many
      splats, see the second table. One recording and one run, so not certain for much larger scans
- [ ] Meetings send the larger file now. Perhaps without the levels
- [x] The choice in the window and in the menu of the scan: automatic, 200,000, 300,000, 500,000, 1 million, everything.
      Automatic holds the frame rate, first with the resolution, then with the level. A number that was too much is tried again
      after 3 calm minutes, and each time four times later
- On a Quest 3 (2027-01-01) the yard ran at 71 of 72 fps with 200,000 splats, sorting took 43 ms. With all 1,000,000 it was 20 to
  35 fps and 220 ms, loading 4.3 s. It still looked smooth to the user and sharper, as the headset makes up for turning the head.
  So the eye does not tell, only the log does
- [x] Both processes read the setting again when they come to the front, and a change keeps place and meeting

**Step 5: native code** (needed from about 400,000)
- [ ] Rust GDExtension with `crates/holo-format` for reading and sorting. On this PC with about a million splats 11.5 instead of
      118 ms for sorting; reading 197,000 takes 19 instead of 303 ms. Needs the Android NDK and the Rust target for Android
- [ ] 128 quads per instance, packed textures, leave out chunks that are out of sight

**Step 6: detail by distance** (wanted by the user and built on 2027-01-01, before step 2 was done)
- [x] Automatic shows scans with levels this way: everything up to some distance (`reach`) from the eyes in full, and half as many
      splats for each further ring of that width, down to 1/8. Chosen for each splat in the sort thread and not for each chunk, as
      these are cubes of 2 m. Where two rings meet both are there, and then one fades
- First with the same reach everywhere, starting with 1 m. On the Quest 3 in the yard it went up to 3 m and back to 1 m again and
  again, because 3 m were 272,000 splats in one place and 554,000 in another. Up to 230,000 splats gave 69 of 72 fps, 270,000 to
  355,000 gave 66 to 69 with drops to 52, 400,000 to 550,000 gave 53 to 64. Loading took 7.3 to 7.6 s instead of 0.9 s
- [x] So Automatic looks for a number of splats now, and `reach` follows from it at each place, from 0.5 m to everything. 10,000
      samples tell how many are how far away. In the yard 200,000 are met to 0.5%, with 0.8 to 2.4 m
- [x] The person chooses what Automatic aims for: 45, 72 or 90 fps. 45 is each picture twice on a display with 90 Hz; 48 would fit
      into none that a Quest can show. What it found out is kept for each of them
- [x] All levels are loaded at once, 1.9 times as many splats, up to 3 million. Of larger scans the finest levels are left out
- Numbers that are chosen by hand, scans without levels and the PC stay as they were
- Likeness to the whole scan at 16 places in the yard: 200,000 splats 29.4 dB (`lite` with as many 24.0), 320,000 31.5, 500,000
  35.5 (half of all everywhere 34.1)
- [ ] Measure on the headset where the three aims come to rest, and whether 45 fps are steady
- [ ] For a jump: choose and sort for the target first, then go there

**Measured:** similarity to the full scan, 16 real camera positions, flat (196,566 splats) and single room (135,002)

| Splats | left out | merged | merged, by distance |
| --- | --- | --- | --- |
| 1/2, flat | 29.7 dB | 38.7 dB | 41.1 dB |
| 1/4, flat | 24.2 dB | 32.1 dB | 33.4 dB |
| 1/2, room | 29.6 dB | 37.6 dB | 35.2 dB |
| 1/4, room | 23.7 dB | 31.8 dB | 30.1 dB |

Trained against merged, 11 photos that were not used, half resolution, scan with 162,828 splats: full 34.72, `lite` with 100,000
34.24, merged to 100,000 34.07, to 110,000 34.24, to 81,401 33.53 and to 40,687 31.48 dB.

Against real photos of the flat: full 28.99, merged half 28.48, half left out 26.78 dB. By distance is better in the flat and worse
in the room; 95% of the splats of the flat are within 8 m. Half the splats still fill each pixel 54 instead of 59 times, so if
filling is the limit, only smaller quads, foveation and resolution help.

**On a real scan with stairs** (yard with spiral stairs outside, 1,000,000 splats, 728 chunks, 1,289 photos, 674 depth maps):
- The file from before knows only the heights 0 (1,858 cells) and 2.7 m (71 cells, all on the stairs). In the splats the drive
  rises by about 0.3 m
- From none of the 71 cells an arc came down before, now from all of them
- `holoflat optimize` with the recording finds the steps, 1.00, 1.21, 1.39, 1.56, 1.75, 1.92, 2.09, 2.28, 2.45 and 2.63 m, the
  drive at 0.34 m and a deck at 0.87 m. In the splats the deck is 9 cm lower, probably since the scan was computed with corrected
  positions and the floor afterwards without them. A new computation uses the corrected ones
- Along the recorded way the height of the feet is 5 cm off in the middle and below 14 cm for 90%, higher up 6 and 16 cm. Before
  it stayed at 0. For that a step of 0.6 instead of 0.45 m has to be allowed while walking (`CLIMB`)
- Somebody who walks the same way in the place itself climbs real stairs, so the scan has to stay. It is 4 cm off in the middle
  and below 11 cm for 90% of the way (`is_climbing`), and was up to 2.7 m off before
- Against all splats, mean of 6 views: 24.3 dB with `lite` (200,000), 31.0 dB with the first level (499,944)
- `ZIPReader` of Godot goes through the list of entries for each file. With levels the list has 3,305 entries, and 500,000
  splats took 16.7 s to load on this PC. `stored_zip.gd` reads it once: 0.8 s, and 0.3 instead of 3.8 s for `lite`

**To find out on the headset**, same scan and spot, 60 s each, without the cable: `adb logcat -s VrApi` (FPS, App, GPU%, Fov)
- [ ] Render size 1.0 and 0.7: if `App` falls by about half, filling is the limit
- [ ] Quads 2.8 and 2.24, foveation off and on, each alone. Are the edges of the picture good enough?
- [ ] 200,000, 300,000 and 500,000 of a scan with more. Guess: 300,000 to 400,000 at 72 Hz
- [ ] A real recording with stairs: do the coordinates stay the same between storeys, does the sensor see the steps?

### 6o. Order, server for several people, app for phones (asked for on 2026-12-31, built on 2027-01-01)

- [x] Order: `viewer` is sorted into `scan`, `record`, `headset`, `phone`, `desktop`, `meet` and `shared`, the server into
      `crates/holo-pc/src/server`. `android` holds the libraries of both apps. `recorder.gd` is what both ways to record share,
      `headset_recorder.gd` and `phone_recorder.gd` are the rest. `main.gd` was split:
      `meet/meeting_pages.gd`, `shared/pc_pages.gd` and `record/recording_pages.gd` have the pages for these, and what they share
      stays in `main.gd`
- [x] `serve --users`: each person has an `App` and a folder of their own, and a request gets the one that belongs to its key
      (`people.rs`). Codes with 12 digits work once; only hashes are stored (`access.rs`). One worker for all, by turns
- [x] A review found 10 things, all fixed: among them wrong codes of one address that locked out everybody, a limit of space that
      many uploads at once got around, and meetings that went on after their person was signed out
- [x] App for phones: ARCore runs in a thread of its own (`ArCamera.kt`), the picture of the camera is drawn by the same projection
      as the dots. Fixed focus and one set of lens values for each recording, because `photos.rs` takes at most 8 lenses
- [x] Tried in the emulator of Android with ARCore: recording, pairing with a code of 12 digits, upload, start of the computation,
      looking at a scan. That found a buffer that ARCore makes anew at each access (all lines of a photo were the same), pictures of
      another size than the lens values say, and a camera picture that was upside down
- [x] The axes of the photos agree with COLMAP. Positions in the emulator are useless, as its sensors and pictures do not fit together
- [x] On a Galaxy S26 it starts. Its graphics card has no textures with 32 bits, and Godot makes 16 of them without an error, so
      splats would have been a few loose spots. `splat_cloud.gd` does without them now
- [ ] The app for phones stays a beta for now, see [PHONE.md](PHONE.md). On a real phone: tracking, depth maps, sharpness of the photos, how touch feels, frame rate, a whole scan
- [ ] The image for the server was never built here (no podman on this PC). GitHub does it. It is for x86-64 only

The emulator: version 35.4.9 (`emulator-windows_x64-13025442.zip`) with the image of Android 12 works. Newer images call the
camera "10" where ARCore wants "0", and emulator 37 gives Android 12 pictures without valid times.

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
well after either of them has an explanation since 2026-12-27: they had been laid onto each other with all their faults
before, see 6h.

When it ends, the Godot export stops the adb server unless `export/android/shutdown_adb_on_exit` is off in the
editor settings. After that the headset asks again whether this PC may connect.

1. `adb logcat -s HoloQuest godot`, start a recording, and note the lines starting with `camera`: picture
   sizes, sensor size, frame rates, `distortion`, `result keys`. Do both cameras run at 1728x1728?
2. The line `HoloFlat clock`: is there an exposure time, and does `image` lie shortly before `newest pose`?
3. Does the hint to move slower come too often? The limits are `WANTED_SMEAR` and `MAX_SMEAR` in
   `recorder.gd`. In dark rooms only about 8 degrees per second pass.
4. Compute the recording with `--holdout 8`, once as is and once with `--raw`. The lines `Photos`,
   `Depth maps` and `Brightness` tell what was corrected. `Photos` should be well below 1 pixel; if it stays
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
