# HoloFlat

Scan rooms with the Quest 3 or an Android phone, compute them photorealistically on the PC or a server and walk through them in
the headset, on the phone or on the PC.

![Demo room in the viewer](docs/demo-room.png)

The headset records photos, depth maps and its own position while you walk through a room. The PC turns
them into Gaussian splats, and the headset or a desktop window shows the result at full scale.

> **Status:** early development. Developed and tested on Windows 11 and a Quest 3. The computation runs
> through Vulkan and has been tried on NVIDIA and on integrated Intel graphics, which take longer. File format and
> interface may still change.

## Portable version for Windows

Under [Releases](https://github.com/yJulian/HoloFlat/releases) there is a ZIP with everything the PC needs: the program,
Brush, COLMAP and the viewer. Unpack it and double-click `holoflat.exe`. Nothing is installed, and recordings and scans
stay in the folder `data` beside it. GitHub builds it for every change on `main` ("Newest build") and for version tags.

`HoloFlat-Viewer.exe` is a single file that only shows scans, for example on another PC. Drop a `.holo` file on it or into
its window. Scans that lie beside it are listed. Your scans are in `data/scans`.

`HoloFlat-Quest.apk` is the app for the headset. With the headset connected and
[developer mode](https://developers.meta.com/horizon/documentation/native/android/mobile-device-setup/) on,
`adb install -r HoloFlat-Quest.apk` installs or updates it, or drop the file on the headset in Meta Quest Developer Hub. An
app that you built yourself has another key: remove it first, which also deletes its recordings.

`HoloFlat-Phone.apk` is the app for Android phones, see [Phone app](#phone-app).

`pwsh packaging/portable.ps1` builds the first two on your own computer, in `dist`, and `packaging/app.ps1` the apps.

The rest of this page is for building everything yourself.

## Requirements

- [Rust](https://rustup.rs), a current stable version, for the PC program
- [Godot 4.7](https://godotengine.org), available as `godot` in the path, for the viewer
- [Brush](https://github.com/ArthurBrussee/brush) 0.3.0 as `tools/brush/brush_app.exe` or `brush_app` in the
  path, for photorealistic results. Without it, only the built-in quick preview is available.
- [COLMAP](https://github.com/colmap/colmap/releases) 4.2 unpacked as `tools/colmap`, so that there is a
  `tools/colmap/bin/colmap.exe`. Optional, but without it nothing corrects the drift of the headset, and scans are
  clearly less sharp. With an NVIDIA card (driver 580 or newer) take the version with CUDA, which finds and compares the
  details on the card. Otherwise the version without CUDA is enough. `HOLOFLAT_COLMAP_GPU=0` keeps it on the processor.
  `HOLOFLAT_COLMAP` can name another place, and `colmap` in the path works too.
- A Quest 3 for your own scans. The demo below works without one.

## Project layout

| Folder | Content |
| --- | --- |
| `crates/holo-format` | The `.holo` file format and splat PLY |
| `crates/holo-pc` | PC program `holoflat`: server, backends, commands |
| `crates/holo-meet`, `cloudflare` | The two servers for meetings over the internet |
| `backends` | Descriptions of external compute backends |
| `viewer` | Godot project: viewer for the PC, apps for the Quest and for phones with recording and menu |
| `android` | Android libraries for these apps: `quest` with the cameras and the file picker, `phone` with ARCore, `shared` for both |
| `packaging` | Scripts for the portable version and the apps |
| `packaging/server`, `packaging/meet` | Docker images for the PC program without a window and for the meeting server |
| `docs/FORMAT.md` | File format, recording format and HTTP interface |

## Try it without a Quest

```powershell
cargo run -- demo demo/rec
cargo run -- process demo/rec demo/room.holo
cargo run -- view demo/room.holo
```

`cargo run -- view` without a file lists all finished scans from `data/scans` to choose from. This needs
Godot 4.7 in the path.

## Viewer on the PC

The first page shows all scans with a picture. A file can also be dropped into the window.

Walking is like a game: the mouse looks around all the time, and what is in the middle of the picture counts for a click.
`Esc` gives the mouse back, a click into the picture takes it again.

| | |
| --- | --- |
| WASD or arrows, Shift | Walk, faster |
| Wheel | Zoom |
| Click on the floor or a thing | Go there |
| Q and E | Lower and higher |
| Drag with the left or right button, wheel | While flying: pull the picture along, look around, one step (`F` looks around without a button) |
| 1, 2, 3 | Walk, fly, overview from above with the ceiling cut away. A click in the overview steps into the room |
| M, P | Measure distances, save a picture |
| H, Esc | All keys, back |

A gamepad works as well. The settings (at the upper right) hold V-Sync, a frame limit, field of view, resolution, number
of splats, brightness, speed, eye height, the mouse and more. They are kept in `viewer.cfg` in the user folder of Godot
(`%APPDATA%/Godot/app_userdata/HoloFlat`), like the pictures for the first page.

While nothing moves, nothing is drawn. If the graphics card is too slow for a smooth movement, the viewer draws fewer
pixels while the camera moves and all of them as soon as it stands still.

### Repair the picture with NVIDIA Fixer

[Fixer](https://github.com/nv-tlabs/Fixer) is a neural network that repairs pictures of splats: streaks, blurred edges and
haze, above all beside the places where photos were taken. "Repair with NVIDIA Fixer" in the settings turns it on. The
switch is grey without an NVIDIA graphics card with at least 6 GB.

The first time, the viewer asks and then loads about 8 GB: Python and PyTorch, and the model directly from NVIDIA. Afterwards
it takes about 9 GB in the folder `fixer` beside `data`. Take that folder along to a new version of HoloFlat, and delete it
to remove Fixer. `HOLOFLAT_FIXER` can name another folder. Finished parts are kept if the loading is interrupted. Pictures never leave the PC.

It works while the camera stands still and on saved pictures. A moment after a stop the repair fades in, and the next
movement takes it away. Fixer guesses what is missing, so do not rely on it for details or measurements. The model has
[its own licence](https://www.nvidia.com/en-us/agreements/enterprise-software/nvidia-open-model-license/).

![Overview with settings](docs/overview.png)

#### In new scans

"Repair with NVIDIA Fixer" at "Quality of new scans" > "Adjust" in the window of the PC program, or `process --fixer`, lets
Fixer help with the scan itself. Before the last steps the PC draws views from beside the photos, Fixer repairs them, and
the computation goes on with them as with photos, only that they count less. It is off at first, and an attempt: in tests
floors became a little calmer, but the scans did not come closer to photos they had not seen. If Fixer fails, the scan is
finished without it. The one in the viewer helps more, and both use the same files.

## PC program

`cargo run` or a double click on `target/debug/holoflat.exe` opens the window. It runs the server and
shows the IP address, pairing code, transfer, computation, graphics card and finished scans. It has to
stay open as long as the headset needs the PC. `cargo run -- serve` starts the same server without a
window. Only one of the two can run at a time.

Before each computation the PC repairs the recording. A correction that fails or does not help is left out, and the
activity list says what was done:

- With COLMAP, the photos correct the drift of the headset, also where it lost its place for some seconds.
- The depth maps check each other. Beyond about 1.5 metres the sensor likes to make up bare walls in front of the real
  one. Where most of the others look right through, the measurement is left out.
- Differences in brightness between the photos and the dark corners of the lenses are evened out. Otherwise they become
  clouds in front of white walls.

After 70% of the steps the PC removes haze: splats in the air, where the depth sensor looked right through. From the
places of the photos they are hardly visible, from everywhere else they are a veil. What is missing afterwards, mostly on
bare walls, comes from the depth maps, and the remaining steps work it out. The list says how much of the light the haze
took.

The window offers three qualities for new scans. "Adjust" below them sets the limit for the splats, up to 10 million,
and the steps by hand. Beyond a million, raise "Detail" in the settings of the viewer to see them all.

Scans with more than 200,000 splats also contain versions with fewer: one that was computed for 200,000, and the whole scan with a
half, a quarter and an eighth, for which similar neighbours are merged. The headset takes what it draws smoothly.

"Optimize all" below the finished scans, or `holoflat optimize`, prepares older scans in the same way within seconds,
without computing them again. If the recording is still on the PC, it also corrects the height of the floor on stairs. The
files get up to 90% larger. A scan that is on the headset already has to be loaded again from "On the PC" there.

### Photos from a phone

For places that are blurred in a scan. "Add photos" beside a recording shows a QR code. Scan it with a phone in the same
Wi-Fi: a page opens on which you choose photos that you took with the normal camera app. Nothing has to be installed. The code
is only good for this recording, and only while it is shown.

Take 20 to 100 photos with the main lens (1x) and without flash, in the same light as during the scan and with nothing moved
since. Go close to what is blurred, but keep some of its surroundings in the picture, because the PC finds out by the
surroundings where a photo was taken. "Compute again" then uses them. The activity log tells how many found their place, for
example "Phone: 24 of 30 photos placed". The others are left out. This needs COLMAP.

This is an experiment. It was only tried with photos of the headset that were made to look like those of a phone: most found
their place, but the scan did not get clearly better. Without such photos, everything is computed as before.

### Compute on another PC

The list "Recordings" in the window shows everything that has arrived completely. "Export all", or "Export" beside a
single one, writes a `.holoraw` file, a plain ZIP with all photos and depth maps. On the other PC, "Import" adds them
to its list and "Compute" starts there without a headset. Recordings that are already there only get new
photos from a phone.

The finished scan is `data/scans/<id>.holo`. Copied into the same folder of the first PC, it appears in its list and in
the headset. A `.holoraw` file contains photos of your home, so be careful whom you give it to.

Everything is stored under `data`. The connection is not encrypted, so run the server only in your own
home network. Over the internet it needs a proxy with a certificate, see
[A server for several people](#a-server-for-several-people).

### Without a window

The commands also work alone, for example on a server. Built like this, the program contains no window, needs
no graphical libraries and runs in any folder:

```powershell
cargo build --release --no-default-features
```

- `holoflat serve` receives recordings from the headset and prints the address, the pairing code and what it
  is doing. `--quality fast|good|best` sets the time for a computation.
- `holoflat serve --users` is for several people who see nothing of each other, and `holoflat user` says who they are. See
  [below](#a-server-for-several-people).
- `holoflat process <recording> <scan.holo> --backend brush` computes a single recording. `--photos <folder>`
  adds photos from a phone.
- `holoflat export-raw <file.holoraw>` packs all recordings, or those whose ids follow. `holoflat import-raw <file.holoraw>`
  adds them on another PC and prints their folders.
- `holoflat optimize` prepares all finished scans for the headset, or only the files that follow.
- `holoflat backends` tells whether Brush is found and usable, `holoflat --help` lists the rest.

### Docker

The image contains the program without the window, Brush and COLMAP. GitHub builds it for every change on
`main` and for version tags (`.github/workflows/pc.yml`). Only for x86-64.

```sh
docker run -d --name holoflat --network host --device /dev/dri -v holoflat:/data ghcr.io/yjulian/holoflat
docker logs holoflat        # shows the address and the pairing code
```

- `--device /dev/dri` is for graphics from Intel and AMD. For NVIDIA use `--gpus all` instead, with the
  [Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)
  installed. Without a graphics card Brush computes on the processor, which is very slow.
- With `--network host` the headset finds the program by itself. Otherwise use `-p 47110:47110` and enter the
  address of the computer in the headset, not the one in the log, which is only valid inside of Docker.
- Everything is stored in `/data`. Recordings are photos of your home, so do not share this volume.
- The USB cable only works with the program installed directly.

A single recording in the current folder:

```sh
docker run --rm --device /dev/dri -v "$PWD:/data" ghcr.io/yjulian/holoflat process rec room.holo --backend brush
```

`docker build -t holoflat -f packaging/server/Dockerfile .` builds the image on your own computer.

### A server for several people

One computer with a good graphics card can compute for a family or for friends. Everybody has their own recordings and scans and
sees nothing of the others. Computations run one after the other, and whoever waited longest for a turn comes next. Whoever
runs the server can open all files, so tell the others that.

It needs x86-64 and a graphics card with Vulkan. In Docker on Windows, or in WSL, there is no Vulkan for NVIDIA cards. Start
`holoflat.exe serve --users` directly there.

**At home**, without a proxy:

```sh
docker run -d --name holoflat --network host --restart always --device /dev/dri -v holoflat:/data \
    -e HOLOFLAT_USERS=true -e HOLOFLAT_ROOM=50 ghcr.io/yjulian/holoflat
docker exec holoflat holoflat user add Ada
```

For NVIDIA use `--gpus all` in place of `--device /dev/dri`, as [above](#docker), or `--device nvidia.com/gpu=all` with podman.

**Over the internet** it needs a domain that points to the server, and HTTPS. Without it, others on the way could read the keys
and load all scans. Open the ports 80 and 443 (TCP), but not 47110.

```sh
git clone https://github.com/yJulian/HoloFlat && cd HoloFlat/packaging/server
cp example.env .env && nano .env
nano compose.yaml           # only for NVIDIA: choose the other graphics card
podman-compose up -d        # or: docker compose up -d
podman exec holoflat holoflat user add Ada
```

- The address for the app is then the domain, for example `scan.example.org`.
- Without root, podman may only use the ports 80 and 443 after `sudo sysctl net.ipv4.ip_unprivileged_port_start=80`, and
  `loginctl enable-linger` keeps it running after you log out.
- If the server has a proxy already, leave out the service `proxy` and send the domain to `127.0.0.1:47110`, with WebSockets,
  `X-Forwarded-For` and uploads of up to 32 MB.
- `HOLOFLAT_BEHIND_PROXY=true` takes the address of a visitor from `X-Forwarded-For`. Set it only behind a proxy. Otherwise
  anybody can make up addresses and try more codes.

**People.** These commands work while the server runs, and count at once. In a container, put `docker exec holoflat` or
`podman exec holoflat` in front.

| | |
| --- | --- |
| `holoflat user add Ada` | Add somebody and print the code for their first device |
| `holoflat user code Ada` | Print a code for one more device. An older one that nobody used is no longer good |
| `holoflat user list` | Everybody with their devices and what they store |
| `holoflat user sign-out Ada` | Lock out all devices of somebody, for example after one was lost. Recordings and scans stay |
| `holoflat user remove Ada --yes` | Delete somebody with all recordings and scans |

- A code has 12 digits. It works once and for a week. Apps up to version 0.3 cannot enter it, because they only take 6 digits.
- After 10 wrong codes within a minute, an address has to wait.
- Directly on a computer, `--data <folder>` or `HOLOFLAT_DATA` names the data folder if it is not `data`. It has to be the same
  one for the server and for `holoflat user`.

**Settings**, as an option or in a container as a variable:

| | |
| --- | --- |
| `--users`, `HOLOFLAT_USERS=true` | For several people. The variable only takes `true` and `false`, not `1` |
| `--room 50`, `HOLOFLAT_ROOM=50` | Gigabytes of recordings and scans for each person. When they are full, nothing new can be sent until something is deleted. Without it there is no limit |
| `--quality good`, `HOLOFLAT_QUALITY=good` | The most time a computation may take, whatever a device asks for: `fast`, `good` or `best` |
| `--behind-proxy`, `HOLOFLAT_BEHIND_PROXY=true` | Behind a proxy, see above |

For a backup, copy `/data`. Everything is in there: people, devices, recordings and scans. Keep the copy safe, because it holds
photos of homes.

## Quest app

The app starts as a normal 2D window, so it can stay open beside other apps while the PC computes. The room
opens by itself for recording and for looking at a scan, and the window comes back afterwards.

In a scan you see your controllers, or your hands with their fingers when you put the controllers down:

| | Controllers | Bare hands |
| --- | --- | --- |
| Go somewhere | Push the right stick forward to aim, let go to jump | Pinch and hold to aim, let go to jump |
| Turn | Right stick to the sides | Turn yourself |
| Menu, finish a recording | `Y`, `B` or the menu button | Turn the left palm to your face and pinch |
| Click in the menu | Trigger, `A` or `X` | Pinch |
| Move through a list | Stick | Pinch and pull |

The menu in a scan also leads back to the start and to the settings. "Splats in a scan" there says how many are drawn: 200,000 to
1,000,000, everything, or "Automatic", which looks for as many as the headset draws without juddering. In large scans it shows what is
near in full and distant things with fewer splats. "What Automatic aims for" below it chooses between more splats (45 pictures per
second) and a smoother picture (90). On stairs the height
follows the floor while you walk, which can be switched off. If nobody can stand where you aim, the jump goes to the next
floor below, so a gallery or the top of the stairs is no trap.

Update the app before the PC program, or both together: older apps find fewer places to stand in new scans with stairs.

While recording, dots on the real surfaces show what is missing: red was photographed only once, yellow
needs a look from another side, and finished parts have no dots any more. Every spot needs photos from
several places; turning on the spot is not enough. A ring marks the largest part of the room that nobody has looked at
yet, and an arrow points there while it is out of view. Finishing early or recording in poor light gives a notice.

Photos of a recording appear in 3D, each eye sees the one of its own camera. In the 2D window this needs Horizon OS
with SDK 207 or later; on older systems "View in 3D" opens the photo in the room.

### Meet in a scan

Several people can be in the same scan, see each other as eggs and talk. An egg leans with the head of its person and
bends while they speak. Up to 8 people fit into a meeting.

1. Everybody: choose a colour and a name below **Meet**.
2. One person steps into a scan, opens the menu, chooses **Meet here** and then the way. A code appears.
3. The others choose **Meet**, **Enter the code of a meeting**. The headset loads the scan by itself if it is not there
   yet.

| | Over the internet | Over the PC |
| --- | --- | --- |
| Code | 9 digits (4 on a server [only for your own app](#meetings-over-the-internet)), and somebody inside has to let you in | 6 digits, also in the HoloFlat window on the PC |
| Needs | a [meeting server](#meetings-over-the-internet) once, no PC | the PC with the scan, reached by all: in the same Wi-Fi or through a VPN |
| Heads, voices and the scan go | from headset to headset, encrypted | through the PC, not encrypted. Do not open its port to the internet |

Whoever comes in gets a copy of this one scan and nothing else.

**In the same real room, take care:** the eggs are not where the others really stand, so you can bump into each other.

To look from a PC as well, start `HoloFlat-Viewer.exe -- --server http://<PC>:47110 --meet <code>`. It hears the others but
does not speak.

### Meetings over the internet

The headsets need a place where they find each other. It only learns names, colours, the IP addresses of the headsets and
who is in a meeting. Everything else goes directly between them. In some networks that is not possible, then a relay (TURN)
passes on the encrypted data. People in a meeting can find out each other's IP address.

**On Cloudflare**, without a server of your own. The free plan is enough: one object holds all meetings and cannot use up
the free time even if it never stops, and [1,000 GB per month](https://developers.cloudflare.com/realtime/turn/faq/) of the
relay are free. Needed: an account there and [Node](https://nodejs.org).

```powershell
cd cloudflare
npm ci                                       # puts wrangler, the tool of Cloudflare, into this folder
npx wrangler login
npx wrangler deploy                          # shows the address: meet.<your name there>.workers.dev
npx wrangler secret put MEET_PASSWORD        # letters (no umlauts), digits, dots and hyphens
```

That already works for most networks. For the relay, create a TURN key in the
[dashboard](https://developers.cloudflare.com/realtime/turn/generate-credentials/) (Realtime) and store both parts:

```powershell
npx wrangler secret put TURN_KEY_ID
npx wrangler secret put TURN_KEY_API_TOKEN
```

Everybody types the address in once, below **Meet**, **Meeting server**. Only who opens meetings needs the password; the
headset asks for it.

**On your own server**, one container for everything, with the relay in it. For x86 and ARM, with podman or docker:

```sh
podman run -d --name holoflat-meet --network host --restart always -e MEET_PASSWORD=<password> ghcr.io/yjulian/holoflat-meet
```

- Open port 47120 in the firewall, for **TCP and UDP**. `-e MEET_PORT=...` changes it.
- On the headsets, enter `<IP address>:47120` as the meeting server. Everybody who knows the password can open meetings
  there and bring a scan along, up to 200 at the same time.
- Without root, run `loginctl enable-linger` once, or podman stops it as soon as you log out. With
  `systemctl --user enable podman-restart` it also comes back after a restart of the server.
- `podman build -t holoflat-meet -f packaging/meet/Dockerfile https://github.com/yJulian/HoloFlat.git` builds the image on
  the server itself.

Like this the connection to the server is not encrypted: others on the way, for example in a public Wi-Fi, can read the password,
the names and the codes. Scans, heads and voices are always encrypted, but somebody who can also change the traffic could get in
between. So take a password that you use nowhere else, or one of the two ways below.

**Only for your own app**, encrypted and without a password. This makes a key with two parts, in `packaging/meet/key`:

```powershell
cargo run --release -p holo-meet -- new-key <address of the server>:47120
$env:QUEST_KEYSTORE = ...       # see "Build the Quest app"
pwsh packaging/app.ps1          # makes dist/HoloFlat-Quest-with-key.apk
```

- `server.env` belongs on the server: start the container with `--env-file server.env` instead of `-e MEET_PASSWORD=...`.
- `app.json` is built into the app. It then knows the address and the certificate of the server, and nobody has to type in
  anything but the code of a meeting, which only has 4 digits there. This app only uses this server, and every other app,
  also the one from Releases, does not get in.
- Whoever has this app has the key. So give it only to those who may come, and do not publish it. To lock everybody out again,
  delete the folder, make a new key and build the app anew.

**With a domain** that points to the server, it gets a certificate that every app accepts. Open the ports 80 and 443 (TCP) and
47120 (UDP).

```sh
git clone https://github.com/yJulian/HoloFlat && cd HoloFlat/packaging/meet
cp example.env .env && nano .env
podman-compose up -d        # or: docker compose up -d
```

Without root, podman may only use the ports 80 and 443 after `sudo sysctl net.ipv4.ip_unprivileged_port_start=80`. If the
server has a proxy already, leave out the service `proxy` and send the domain to `127.0.0.1:47120`, with WebSockets and
`X-Forwarded-For`.

## Phone app

**Beta.** It works, but much will still change. What is known and what is missing is in [docs/PHONE.md](docs/PHONE.md).

The app for Android phones (Android 8 or newer) records rooms, sends them to the PC or a server and shows scans. Everybody can
look at scans. Recording needs a phone with [ARCore](https://developers.google.com/ar/devices), which Google provides as
"Google Play Services for AR". The app offers to install it.

Recording works as with the headset: hold the phone upright, show it the floor first, then walk slowly and look at everything
from two or three places. Dots on the walls show what is missing, and an arrow points to where nobody has looked yet. Photos
are taken on their own.

- Phones with a depth API record depth maps as well. Without them there are no dots, and the scan gets worse.
- The position of a phone is less exact than that of the headset, so COLMAP on the PC matters more.
- The PC must be in the same Wi-Fi, or choose "Use a server" and enter the address and the code you got for it
  ([A server for several people](#a-server-for-several-people)).

In a scan, one finger looks around and a tap goes somewhere. Two fingers walk. The button at the top shows the scan from above.
On a phone you can take part in meetings as well, but only listen.

## Build the Quest app
Needed once: Java 17, the Android SDK, Godot 4.7.2 with its export templates and the OpenXR addon. With
[scoop](https://scoop.sh) on Windows (the last command asks to accept the licence of the Android SDK):

```powershell
scoop bucket add java; scoop bucket add extras
scoop install java/temurin17-jdk main/android-clt extras/godot@4.7.2; scoop hold godot
android sdk install platforms/android-36 build-tools/36.1.0 platform-tools
```

- Open a new terminal afterwards, so that `JAVA_HOME` and `ANDROID_HOME` are set.
- In Godot, install the export templates (Editor > Manage Export Templates) and enter the folders of
  Java and the Android SDK (Editor Settings > Export > Android).
- Unpack [`godotopenxrvendors`](https://github.com/GodotVR/godot_openxr_vendors/releases) 5.2.1 and
  [`webrtc_native`](https://github.com/godotengine/webrtc-native/releases) 1.2.2 into `viewer/addons`.

Then, from the main folder:

```powershell
$env:GRADLE_OPTS = "-Dorg.gradle.daemon=false"  # otherwise the export does not return for hours
android/gradlew.bat -p android :quest:installToViewer
godot --headless --path viewer --install-android-build-template --export-debug Quest build/HoloFlat.apk
adb install -r viewer/build/HoloFlat.apk
```

The app for phones is built in the same way:

```powershell
android/gradlew.bat -p android :phone:installToViewer
godot --headless --path viewer --install-android-build-template --export-debug Phone build/HoloFlat-Phone.apk
```

`pwsh packaging/app.ps1` does all of this by itself and only needs Java and the Android SDK. With `-For Phone` it builds the
app for phones. GitHub uses it as well. It signs both with the key in the secret `QUEST_KEYSTORE` (a keystore in base64),
because a device only takes updates with the same key.

## Measure quality

```powershell
cargo run --release -- process <recording> out.holo --backend brush --holdout 8
```

`--holdout 8` keeps every 8th photo out of the computation and then tells how closely the scan matches
it, in decibels. More is better, and 1 dB is visible. `--raw` leaves out all corrections, for comparison.
`holoflat demo <folder> --rough` creates a recording with drift, noise and changing brightness, and
`cargo run --release --example poses -- <folder>` shows how much of the drift the corrections remove. With `--stairs` it has
stairs, a gallery and a part below the start instead.

## Tests

`cargo test --workspace`, `godot --headless --path viewer --script tests/run.gd` and, for the number of splats on the headset,
`godot --headless --path viewer --script tests/detail.gd -- --headset-ui`

`viewer/tests/phone.gd` uses the app for phones on the desktop, with a made-up room in place of ARCore. `viewer/tests/touch.gd` and
`viewer/tests/link.gd` test the fingers and the connection to PCs and servers, without a window.

`viewer/tests/ui_shots.gd`, `viewer/tests/flow.gd`, `viewer/tests/hands.gd`, `viewer/tests/meeting.gd` and
`viewer/tests/direct.gd` test the headset app on the desktop, `viewer/tests/desktop.gd` uses the viewer on the PC with
mouse and keyboard. The first lines of each file say how to start it.

The Worker has to pass the same test as the server. In one terminal, from `cloudflare` after `npm ci`:
`npx wrangler dev --port 47122 --var MEET_PASSWORD:pass`. In another one, with `MEET_TEST_PORT` set to `47122`:
`cargo test -p holo-meet`.

## License

[MIT](LICENSE). The font [Inter](https://github.com/rsms/inter) in `viewer/fonts` has its own licence, the
[SIL Open Font License](viewer/fonts/LICENSE.txt). The app for the headset contains
[webrtc-native](https://github.com/godotengine/webrtc-native) (MIT) with libdatachannel and libjuice (MPL 2.0), Mbed TLS,
usrsctp, libsrtp and plog. Their sources and licences are linked there. The app for phones also contains the
[ARCore SDK](https://github.com/google-ar/arcore-android-sdk/blob/main/LICENSE) of Google.
