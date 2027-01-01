class_name Detail
extends Node
## How many splats the headset or the phone shows: the number the person chose, or as many as it draws smoothly, see
## automatic.gd. If the scan has levels, Automatic takes the finest near the eyes and fewer splats further away. Also writes into the log how fast that is.

signal changed # budget() may be another one

## What the display does for the pictures per second that somebody can choose. It has no 45, but shows each picture twice then.
## Others between 45 and 72 do not fit into what a Quest can show, and judder.
const DISPLAY := { 45: 90.0, 72: 72.0, 90: 90.0 }
const LOG_EVERY := 10.0 # seconds

var fixed_rate := 0.0 # frames per second that are wanted without a headset, 0: nothing is measured then
var automatic: Automatic # for the scan that is open
var _choices: Settings
var _xr: OpenXRInterface # null without a headset, then nothing is measured
var _scan := {} # what the scan tells about itself
var _before := [{}, null] # the same two for the scan before
var _asked_for := 0.0 # Hz
var _frames := 0
var _since := 0
var _logged := [0, 0.0] # frames and seconds since the last line in the log


func _init(choices: Settings) -> void:
	_choices = choices
	choices.changed.connect(_on_choice)
	var xr := XRServer.find_interface("OpenXR")
	_xr = xr as OpenXRInterface if xr != null and xr.is_initialized() else null


## A scan is about to be opened, `about` is from HoloFile.about(). Returns how many splats to load.
func begin(about: Dictionary) -> int:
	_before = [_scan, automatic]
	_scan = about
	_renew()
	return budget()


## It could not be opened, so the one before is still there.
func undo() -> void:
	var renewed: bool = _before[1] == null
	_scan = _before[0]
	automatic = _before[1]
	if renewed:
		_renew()


## Goes by what the settings know about this headset.
func _renew() -> void:
	var known: Dictionary = _choices.of("automatic").get(_kind(), {})
	automatic = Automatic.by_distance(known) if HoloFile.has_levels(_scan) else Automatic.new(HoloFile.offers(_scan), known)


## 0: all.
func budget() -> int:
	var n: int = _choices.of("headset_splats")
	if n >= 0:
		return n
	return HoloFile.BY_DISTANCE if HoloFile.has_levels(_scan) else automatic.budget


## For SplatCloud.budget.
func wanted_splats() -> int:
	return automatic.budget


## Pictures per second.
func wanted_rate() -> float:
	if _xr == null:
		return fixed_rate
	var chosen: int = _choices.of("headset_fps")
	var shown := _xr.display_refresh_rate
	return minf(chosen, shown) if shown > 0.0 else float(chosen)


## Does nothing if the display is right already, or cannot do it.
func _set_display() -> void:
	var rate: float = DISPLAY[_choices.of("headset_fps")]
	if _asked_for == rate or _xr.display_refresh_rate <= 0.0:
		return
	_asked_for = rate
	if absf(_xr.display_refresh_rate - rate) > 0.5 and _xr.get_available_display_refresh_rates().any(func(r: float) -> bool: return absf(r - rate) < 0.5):
		_xr.display_refresh_rate = rate
	print("HoloFlat display: %.0f Hz wanted, can do %s" % [rate, _xr.get_available_display_refresh_rates()])


func _kind() -> String:
	var kind := str(_scan.get("kind", "room")) # an object fills less of the view, so it can have more splats
	if HoloFile.has_levels(_scan):
		kind += " with levels"
	var fps: int = _choices.of("headset_fps")
	return kind if fps == Settings.DEFAULTS.headset_fps else "%s at %d" % [kind, fps]


func _on_choice(name_: String) -> void:
	if name_ == "automatic" and _choices.of("automatic").is_empty(): # it was told to forget everything
		_before[1] = null
		_renew()
	elif name_ == "headset_fps": # what is known is about another one
		_before[1] = null
		_renew()
	elif name_ != "headset_splats":
		return
	changed.emit()


## The window may have changed something, it is another process.
func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_RESUMED:
		var before := [_choices.of("automatic"), _choices.of("headset_fps")]
		_choices.read()
		if [_choices.of("automatic"), _choices.of("headset_fps")] != before:
			_before[1] = null
			_renew()
		changed.emit()


## Every frame, with the splats while they are all there is to see, otherwise with null.
func update(cloud: SplatCloud) -> void:
	if _xr == null and fixed_rate == 0.0:
		return
	if cloud == null or _xr and _xr.get_session_state() != OpenXRInterface.SESSION_STATE_FOCUSED:
		_frames = 0
		_logged = [0, 0.0]
		if automatic:
			automatic.wait()
		return
	var now := Time.get_ticks_usec()
	if _frames == 0:
		_since = now
	_frames += 1
	var seconds := (now - _since) / 1e6
	if seconds < 1.0:
		return
	if _xr:
		_set_display()
	var wanted := wanted_rate()
	var drawn := _frames - 1 # the first one only started the clock
	_frames = 1
	_since = now
	_logged = [_logged[0] + drawn, _logged[1] + seconds]
	if _logged[1] >= LOG_EVERY:
		print("HoloFlat drawing: %.1f of %.0f fps, %d splats%s, sorting %.0f ms" % [_logged[0] / _logged[1], wanted, cloud.shown,
				", reach %.1f m" % cloud.reach if budget() == HoloFile.BY_DISTANCE else "", cloud.last_sort_ms])
		_logged = [0, 0.0]
	automatic.enough = budget() == HoloFile.BY_DISTANCE and cloud.is_finest
	automatic.least = budget() == HoloFile.BY_DISTANCE and cloud.reach <= SplatCloud.LEAST
	take(seconds, drawn / seconds, wanted)


func tell(file: HoloFile, seconds: float) -> void:
	if _xr or fixed_rate > 0.0:
		print("HoloFlat scan: %d of %d splats (%s%s), loaded in %.1f s" % [file.positions.size(), file.manifest.splat_count,
				file.version.name, ", some left out" if file.version.share < 1.0 else "", seconds])


## What update() has measured.
func take(seconds: float, fps: float, wanted: float) -> void:
	if _choices.of("headset_splats") >= 0:
		return
	var before := automatic.budget
	var other := automatic.feed(seconds, fps, wanted)
	var all: Dictionary = _choices.of("automatic").duplicate()
	all[_kind()] = automatic.known()
	_choices.put("automatic", all)
	if other:
		print("HoloFlat automatic: %d instead of %d splats, after %.0f of %.0f fps" % [automatic.budget, before, fps, wanted])
		changed.emit()
