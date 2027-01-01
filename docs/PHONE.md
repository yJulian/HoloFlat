# Phone app: where it stands

As of 2027-01-01, version 0.4.0. The app is a **beta** and rests for now. It needs many changes before it is more than that,
and which ones is still to be decided. This page is where to start again.

## What is there

| | Tried in the emulator | Tried on a Galaxy S26 |
| --- | --- | --- |
| Install, start, menu | yes | yes |
| Update that keeps recordings | no | installs, not yet tried with recordings |
| Record with ARCore: photos, dots, arrow | yes, without depth maps | no |
| Connect to a PC or server, upload, compute | yes, until the computation began | no |
| Look at a scan by touch | yes | no |
| Take part in a meeting, only listening | no, only on the desktop | no |

On the desktop, `viewer/tests/phone.gd` and `viewer/tests/touch.gd` go through all of it with a made-up room in place of ARCore. A
recording from there computes to a room of the right size.

## What nobody knows yet

These need a real recording of 1 to 2 minutes:

- How well ARCore follows the way, and whether COLMAP makes up for the rest
- Whether the depth maps are good enough for the dots, and for the scan
- Whether photos are sharp while walking. `SHARPEST` in `phone.gd` and the limits in `phone_recorder.gd` are guesses
- Frame rate and heat with a real scan, how many splats are right for a phone
- How looking, walking and going somewhere feel with the fingers

## Known limits

- Recording needs ARCore. Phones without a depth API give no dots and a worse scan
- In a meeting a phone cannot speak, as its loudspeaker would send everybody their own voice back
- The pages are those of the headset, only arranged for a narrow screen
- The app is not in the Play Store. It is installed as an APK

## Learned the hard way

- Graphics cards of phones may have no textures with 32 bits (Xclipse 960 in the S26). Godot then makes 16 bits of them and only
  writes a warning. Numbers above 2048 are wrong after that. `run.gd` checks that splats need none
- ARCore makes a new buffer at each access to `plane.buffer`. Get it once, or every line of a photo is the first
- The camera may deliver another size than the lens values are for. `ArCamera.kt` compares them
- `SCREEN_UV` is upside down if 3D is drawn smaller than the screen. `camera_picture.gdshader` goes through the projection
- The emulator needs version 35.4.9 with the image of Android 12, see section 6o in [PLAN.md](PLAN.md). It has no depth, and its
  positions are useless

## Where things are

- `viewer/phone`: everything only the phone has. `phone.gd` is the start, `phone_recorder.gd` records, `touch_controls.gd` are the
  fingers, `phone_ui.gd` the pages
- `android/phone`: ARCore (`ArCamera.kt`) and the connection to Godot (`HoloPhone.kt`)
- Build: `pwsh packaging/app.ps1 -For Phone`, for the emulator with `-Emulator`
- Put it on a phone: `adb install -r dist/HoloFlat-Phone-with-key.apk`. Builds of one PC have the same key
  (`~/.android/holoflat.keystore`), so recordings stay. An app with another key has to be removed first, and its recordings go with it
- Read what was recorded: `adb exec-out run-as de.holoflat.phone tar c files/recordings > recordings.tar`

## Next, when it goes on

1. Record one room on the S26, compute it, and look at it on the phone
2. Record the same room with the Quest and compare
3. Then decide what to change, and only after that leave the beta
