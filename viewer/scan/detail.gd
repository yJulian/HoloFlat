class_name Detail
extends Node
## How many splats the headset or the phone shows: the number the person chose, or as many as it draws smoothly, see
## automatic.gd. Also writes into the log how fast that is.

signal changed # budget() may be another one

const RATE := 72.0 # of a Quest 3, in case the display does not tell
const LOG_EVERY := 10.0 # seconds

var fixed_rate := 0.0 # frames per second that are wanted without a headset, 0: nothing is measured then
var automatic: Automatic # for the scan that is open
var _choices: Settings
var _xr: OpenXRInterface # null without a headset, then nothing is measured
var _scan := {} # what the scan tells about itself
var _before := [{}, null] # the same two for the scan before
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
	automatic = Automatic.new(HoloFile.offers(_scan), _choices.of("automatic").get(_kind(), {}))


## 0: all.
func budget() -> int:
	var n: int = _choices.of("headset_splats")
	return n if n >= 0 else automatic.budget


func _kind() -> String:
	return str(_scan.get("kind", "room")) # an object fills less of the view, so it can have more splats


func _on_choice(name_: String) -> void:
	if name_ == "automatic" and _choices.of("automatic").is_empty(): # it was told to forget everything
		_before[1] = null
		_renew()
	elif name_ != "headset_splats":
		return
	changed.emit()


## The window may have changed something, it is another process.
func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_RESUMED:
		var before: Dictionary = _choices.of("automatic")
		_choices.read()
		if _choices.of("automatic") != before:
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
	var wanted := fixed_rate
	if _xr:
		wanted = _xr.display_refresh_rate if _xr.display_refresh_rate > 0.0 else RATE
	var drawn := _frames - 1 # the first one only started the clock
	_frames = 1
	_since = now
	_logged = [_logged[0] + drawn, _logged[1] + seconds]
	if _logged[1] >= LOG_EVERY:
		print("HoloFlat drawing: %.1f of %.0f fps, sorting %.0f ms" % [_logged[0] / _logged[1], wanted, cloud.last_sort_ms])
		_logged = [0, 0.0]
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
