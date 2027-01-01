class_name PhoneRecorder
extends Recorder
## Records with the camera of a phone. ARCore tells where it is and, on most phones, how far away things are, see
## ArCamera.kt. Its world starts somewhere, so the recording first looks for the floor, which belongs at the height 0.

signal shown(frame: Dictionary) # a new picture for the screen, see ArCamera.show()

const TOLERANCE := 1.6 # phones expose longer than the headset, so with its limits there would hardly be a photo
const FLOOR_PATIENCE := 12.0 # seconds to look for the floor, then its height is guessed
const USUAL_HEIGHT := 1.35 # metres from the floor to a phone in the hand
const SAME_LENS := 0.005 # smaller differences between the lens values of two photos are noise

var _plugin: Object
var _ground := NAN # the floor in the world of ARCore
var _waited := 0.0
var _tracking := false
var _problem_now := ""
var _lenses: Array[PackedFloat64Array] = [] # of this recording


func setup(camera: XRCamera3D) -> void:
	super(camera)
	tolerance = TOLERANCE
	if Engine.has_singleton("HoloPhone"):
		_plugin = Engine.get_singleton("HoloPhone")
		_plugin.connect("image_saved", _on_image)
		_plugin.connect("depth_saved", _on_depth)
		_plugin.connect("camera_failed", func(t: String) -> void: failed.emit(t))


func _problem() -> String:
	return "" if _plugin else "Recording only works on a phone."


func _begin() -> void:
	_ground = NAN
	_waited = 0.0
	_tracking = false
	_problem_now = ""
	_lenses.clear()
	_plugin.startCamera(ProjectSettings.globalize_path(folder))


func _end() -> void:
	_plugin.stopCamera()


func _track() -> void:
	_take_frame(_plugin.takeFrame())


func _take_frame(frame: Dictionary) -> void:
	if frame.is_empty(): # the screen is faster than the camera
		return
	_tracking = frame.tracking
	_problem_now = frame.problem
	if _tracking:
		if is_nan(_ground) and (frame.has("floor") or _waited > FLOOR_PATIENCE):
			_ground = frame.get("floor", frame.pose[1] - USUAL_HEIGHT)
			print("HoloFlat floor: %s after %.1f s, %.2f m below the phone" % [
					"found" if frame.has("floor") else "guessed", _waited, frame.pose[1] - _ground])
		_camera.transform = _place(frame.view)
		if not is_nan(_ground):
			_remember(frame.t_ns, _place(frame.pose))
	shown.emit(frame)


## The app shows the camera from the start, also before the first pose counts.
func _wait_for(delta: float) -> String:
	if not _tracking:
		return "%s. Move the phone slowly." % _problem_now if _problem_now != "" else "Move the phone slowly to the sides"
	return ""


func _process(delta: float) -> void:
	super(delta)
	if not running or paused or not is_nan(_ground):
		return
	if _tracking:
		_waited += delta
	var wait := _wait_for(delta)
	changed.emit(images, wait if wait != "" else "Point the phone at the floor and move it slowly", true)


func _capture(number: int) -> void:
	_plugin.captureNext(number)


## From position and quaternion, with the floor at 0.
func _place(p: Array) -> Transform3D:
	return Transform3D(Basis(Quaternion(p[3], p[4], p[5], p[6]).normalized()), Vector3(p[0], p[1] - (0.0 if is_nan(_ground) else _ground), p[2]))


func _on_image(text: String) -> void:
	var m: Dictionary = JSON.parse_string(text)
	if _index == null or not _index.is_open() or is_nan(_ground):
		_discard(m.file)
		return
	var extra := turned(_lens_for(m.lens), int(m.turn))
	extra.cam = "phone"
	for key: String in ["exposure_ns", "iso", "skew_ns"]:
		if m.has(key):
			extra[key] = int(m[key])
	var pose := _place(m.pose)
	pose.basis *= Basis(Vector3.BACK, deg_to_rad(m.turn)) # as the picture was turned
	_keep(m.file, _long(text, "t_ns"), pose, Transform3D.IDENTITY, extra)


func _on_depth(text: String) -> void:
	var m: Dictionary = JSON.parse_string(text)
	if _index == null or not _index.is_open() or is_nan(_ground):
		_discard(m.file)
		return
	depths += 1
	var pose := _place(m.pose)
	_write("depth", m.file, _long(text, "t_ns"), pose, { "w": int(m.w), "h": int(m.h), "tan": m.tan })
	coverage.add_depth(_number(m.file), pose, m.tan, Vector2i(m.w, m.h), FileAccess.get_file_as_bytes(folder + "/" + m.file))


## ARCore estimates the lens anew for every picture. The PC takes each different one for a lens of its own, and can only correct
## the few that a recording really has.
func _lens_for(values: Array) -> PackedFloat64Array:
	for known in _lenses:
		if range(6).all(func(i: int) -> bool: return absf(known[i] - values[i]) <= SAME_LENS * values[0]):
			return known
	_lenses.push_back(PackedFloat64Array(values))
	return _lenses[-1]


## The lens of a picture (w, h, fx, fy, cx, cy) after it was turned clockwise by some quarters.
static func turned(lens: PackedFloat64Array, degrees: int) -> Dictionary:
	var w := lens[0]
	var h := lens[1]
	var center := Vector2(lens[4], lens[5])
	match degrees:
		90: center = Vector2(h - center.y, center.x)
		180: center = Vector2(w - center.x, h - center.y)
		270: center = Vector2(center.y, w - center.x)
	var aside := degrees % 180 != 0
	return { "w": int(h if aside else w), "h": int(w if aside else h), "fx": lens[3 if aside else 2], "fy": lens[2 if aside else 3],
			"cx": center.x, "cy": center.y }
