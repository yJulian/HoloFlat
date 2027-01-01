class_name Settings
extends RefCounted
## What can be chosen in the viewer on the PC, and the little there is on the headset. Kept in a file, so it is the same
## the next time.

signal changed(name: String)

## Everything there is to choose and what it is at first. desktop_ui.gd shows them, desktop.gd and
## desktop_controls.gd use them.
const DEFAULTS := {
	"fov": 65.0, # degrees from top to bottom
	"sharpness": 1.0, # share of the pixels of the window in each direction
	"fluent": true, # fewer pixels while moving, if the graphics card is slow
	"splats": 1_000_000, # 0: all
	"brightness": 1.0,
	"fixer": false, # repair the picture with NVIDIA Fixer, see fixer.gd
	"vsync": true,
	"max_fps": 0, # 0: no limit
	"draw_when_needed": true,
	"slow_in_background": true,
	"show_fps": false,
	"fullscreen": false,
	"speed": 1.8, # metres per second
	"eye_height": 1.6,
	"mouse": 1.0,
	"pull": true, # the left button pulls the picture along, instead of turning the head
	"invert": false,
	"ui_size": 1.0,
	"hide_ui": true,
	"window": Rect2i(), # not on the page, like the rest
	"maximized": false,
	"recent": [],
	"headset_splats": -1, # only on the headset, like the next one. -1: as many as it draws smoothly, 0: all
	"headset_fps": 72, # pictures per second that Automatic wants
	"follow_floor": true, # the height follows the floor of the scan while walking
	"automatic": {}, # what Automatic found out on this headset, for each kind of scan
}
const RANGES := { # least, most, step
	"fov": [40.0, 100.0, 1.0],
	"sharpness": [0.4, 1.5, 0.05],
	"brightness": [0.5, 2.5, 0.05],
	"speed": [0.4, 8.0, 0.1],
	"eye_height": [0.3, 2.4, 0.05],
	"mouse": [0.2, 3.0, 0.05],
	"ui_size": [0.7, 1.8, 0.1],
}
const CHOICES := {
	"splats": [200_000, 500_000, 1_000_000, 2_000_000, 0],
	"headset_splats": [-1, 200_000, 300_000, 500_000, 1_000_000, 0],
	"headset_fps": [45, 72, 90],
	"max_fps": [30, 40, 50, 60, 75, 90, 100, 120, 144, 165, 180, 240, 0],
}
const NOT_ON_PAGE: Array[String] = ["window", "maximized", "recent", "headset_splats", "headset_fps", "follow_floor", "automatic"]

var _values := DEFAULTS.duplicate(true)
var _file := ""
var _unsaved: Array[String] = []


## Without a file nothing is kept, for tests.
func _init(file := "") -> void:
	_file = file
	read()


## Again after a while, because on the headset the window and the room are two processes with the same file.
func read() -> void:
	var c := ConfigFile.new()
	if _file == "" or c.load(_file) != OK:
		return
	for name_: String in DEFAULTS:
		_values[name_] = _valid(name_, c.get_value("viewer", name_, DEFAULTS[name_]))


func of(name_: String) -> Variant:
	return _values[name_]


func put(name_: String, value: Variant) -> void:
	value = _valid(name_, value)
	if value == _values[name_]:
		return
	_values[name_] = value
	if not _unsaved.has(name_):
		_unsaved.push_back(name_)
	changed.emit(name_)


func reset() -> void:
	for name_: String in DEFAULTS:
		if not NOT_ON_PAGE.has(name_):
			put(name_, DEFAULTS[name_])


## Does nothing if nothing has changed. Everything else in the file stays, another process may have written it.
func save() -> void:
	if _unsaved.is_empty() or _file == "":
		return
	var c := ConfigFile.new()
	c.load(_file)
	for name_ in _unsaved:
		# Without what is as at first, so that better defaults of a later version count.
		c.set_value("viewer", name_, null if _values[name_] == DEFAULTS[name_] else _values[name_])
	_unsaved.clear()
	c.save(_file)


## The file can be changed by hand or come from another version.
static func _valid(name_: String, value: Variant) -> Variant:
	var normal: Variant = DEFAULTS[name_]
	if typeof(normal) == TYPE_FLOAT and typeof(value) == TYPE_INT:
		value = float(value)
	if typeof(value) != typeof(normal):
		return normal
	if RANGES.has(name_):
		return snappedf(clampf(value, RANGES[name_][0], RANGES[name_][1]), RANGES[name_][2] / 10.0)
	if CHOICES.has(name_) and not CHOICES[name_].has(value):
		return normal
	return value
