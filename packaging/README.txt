HoloFlat for Windows, portable
==============================

1. Unpack the whole folder to a place where you may write, for example the desktop or an external drive.
2. Double-click holoflat.exe. If Windows warns about an unknown program: "More info", then "Run anyway".
3. Allow access in private networks when the firewall asks, so that the headset finds this PC.

Nothing is installed. Recordings and scans are in the folder "data" beside the program, so the folder can be moved
as a whole. To remove HoloFlat, delete it.

Needed: Windows 10 or 11 with 64 bits and a graphics card with a current driver (NVIDIA, AMD or Intel). With an NVIDIA
card and driver 580 or newer, comparing the photos is faster as well.

Recordings from another PC: "Recordings" > "Import" adds a .holoraw file, "Compute" starts the computation.

Only looking at a scan: viewer\HoloFlat-Viewer.exe is a program of its own. Copy it and a file from data\scans to any PC
and drop the scan on it. Mouse to look around, WASD to walk, wheel to zoom, Esc gives the mouse back. H shows all keys,
and the settings are at the upper right. They are kept in %APPDATA%\Godot\app_userdata\HoloFlat.

"Repair with NVIDIA Fixer" in these settings needs an NVIDIA card with at least 6 GB. It is not part of this folder: when it
is turned on for the first time, HoloFlat asks and loads about 8 GB into the folder "fixer" beside "data". Delete that
folder to remove it.

Update: unpack the new version and move your folders "data" and "fixer" into it.

"holoflat --help" in a terminal lists the commands. The folder "licenses" holds the licences of the parts: HoloFlat,
Brush (https://github.com/ArthurBrussee/brush), COLMAP (https://github.com/colmap/colmap) and
Godot (https://godotengine.org).
