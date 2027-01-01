class_name Recorder
extends Node
## Records photos, depth and motion into the layout of docs/FORMAT.md: decides when a photo is worth taking, throws blurred
## ones away and tells the person what to do. Where photos, depth maps and poses come from is different on the headset
## (headset_recorder.gd) and on a phone (phone_recorder.gd).
## Poses are relative to the XR origin, so nothing may move the origin meanwhile.

signal changed(photos: int, hint: String, good: bool)
signal failed(text: String)
signal saved(file: String) # complete on the storage and part of the recording

const INTERVAL := 0.4 # shortest time between two photos
const MAX_TURN := deg_to_rad(20.0) # per second; beyond, poses and rolling shutter get inexact
const MAX_SPEED := 0.4 # metres per second
# How far the picture may smear while it is exposed, as a share of its width. A photo is asked for
# below the first value and thrown away above the second, as the head moves on in between.
const WANTED_SMEAR := 2.0 / 1280
const MAX_SMEAR := 3.0 / 1280
# A gap between the photos harms more than a little blur. So the limits above rise by up to this much
# while the view moves away from all photos so far. People turn at 25 to 30 degrees per second.
const SLACK := 1.5
const USUAL_DISTANCE := 1.5 # metres to what is seen, turns walking into smear
const USUAL_EXPOSURE := 0.01 # seconds, indoors, for headsets that do not tell
const USUAL_FOCAL := 0.68 # share of the picture width, for a view of 73 degrees
# A photo is worth taking once it differs this much from every earlier one. The camera sees
# about 73 degrees, so neighbouring photos still share most of the picture, as training needs.
const NEW_ANGLE := deg_to_rad(15.0)
const NEW_DISTANCE := 0.25
# Already this share of it is enough where this many unfinished cells in view gain a new direction.
const LEAST_NEWS := 0.5
const WANTED_CELLS := 40
const IDLE_HINT := 2.5 # seconds without a useful view before saying so
const FREE_BYTES := 2 << 30
# ISO times milliseconds of exposure, so twice as much means half the light. Lit by one ceiling lamp a living room
# has about 11000. Everything gets noisy there, so another lamp is worth a hint.
const DARK := 10_000.0
const LIGHT_PHOTOS := 6 # tell after this many, as the first ones may show a dark corner
const LIGHT_HINT := 8.0 # seconds
const AROUND := 25_000_000 # nanoseconds before and after a photo in which its movement is measured

var folder := ""
var images := 0
var depths := 0
var running := false
var paused := false # the cameras go on, but no photo is kept
var coverage := Coverage.new() # shows where photos are missing
var tolerance := 1.0 # raises the limits for movement and blur
var directions := Directions.new() # shows where nobody has looked at all
var _camera: XRCamera3D
var _index: FileAccess
var _next := 0.0
var _counter := 0
var _times := PackedInt64Array()
var _poses: Array[Transform3D] = []
var _taken: Array[Transform3D] = [] # head poses of the photos so far
var _idle := 0.0
var _fast := 0.0
var _blurred := 0.0 # seconds left to show that a photo was thrown away
var _exposure := USUAL_EXPOSURE # of the latest photo, in seconds
var _darkness := 0.0 # sum over all photos that tell their ISO, see DARK
var _measured := 0
var _light_hint := 0.0 # seconds left to show it
var _lens := Transform3D.IDENTITY # of the latest photo, relative to the head


func _init() -> void:
	add_child(coverage)
	add_child(directions)


func setup(camera: XRCamera3D) -> void:
	_camera = camera


# --- what each device does in its own way


## Why it cannot record, "" if it can.
func _problem() -> String:
	return ""


func _begin() -> void:
	pass


func _end() -> void:
	pass


## When the last pictures have arrived.
func _end_late() -> void:
	pass


## Every frame: tells _remember() where the device is.
func _track() -> void:
	pass


## What the person has to wait for before there can be photos, "" if nothing.
func _wait_for(_delta: float) -> String:
	return ""


## Takes a photo and a depth map.
func _capture(_number: int) -> void:
	pass


## Nothing measures how far away things are, so nothing shows what is missing.
func lacks_depth() -> bool:
	return false


# --- recording


func start() -> bool:
	var problem := _problem()
	if problem != "":
		failed.emit(problem)
		return false
	if DirAccess.open("user://").get_space_left() < FREE_BYTES:
		failed.emit("Not enough free storage. 2 GB are needed.")
		return false
	var stamp := Time.get_datetime_string_from_system().replace(":", "-")
	folder = "user://recordings/" + stamp
	DirAccess.make_dir_recursive_absolute(folder + "/images")
	DirAccess.make_dir_recursive_absolute(folder + "/depth")
	var session := FileAccess.open(folder + "/session.json", FileAccess.WRITE)
	session.store_string(JSON.stringify({ "version": 1, "title": "Room " + stamp.replace("T", " "), "kind": "room" }))
	session.close()
	_index = FileAccess.open(folder + "/frames.jsonl", FileAccess.WRITE)
	images = 0
	depths = 0
	_counter = 0
	_next = 1.0 # exposure needs a moment to settle
	_times.clear()
	_poses.clear()
	_taken.clear()
	_idle = 0.0
	_fast = 0.0
	_blurred = 0.0
	_exposure = USUAL_EXPOSURE
	_darkness = 0.0
	_measured = 0
	_light_hint = 0.0
	coverage.clear()
	coverage.visible = true
	directions.clear()
	directions.visible = true
	_begin()
	running = true
	paused = false
	return true


func pause(on: bool) -> void:
	paused = on
	coverage.visible = not on
	directions.visible = not on
	_idle = 0.0
	_fast = 0.0


func stop() -> void:
	if not running:
		return
	running = false
	coverage.visible = false
	directions.visible = false
	_end()
	# Pictures and depth maps still on their way belong to the recording.
	await get_tree().create_timer(0.5).timeout
	_end_late()
	_index.close()
	print("HoloFlat recording: ends with %d photos, %d depth maps, %d%% finished, %d%% never looked at, darkness %d" % [
			images, depths, int(coverage.share() * 100.0), int(directions.missing() * 100.0), int(_darkness / maxi(1, _measured))])


func _process(delta: float) -> void:
	if not running:
		return
	_track()
	if paused or _times.is_empty():
		return
	var wait := _wait_for(delta)
	if wait != "":
		changed.emit(images, wait, true)
		return
	_next -= delta
	var news := novelty(_camera.transform, _taken)
	coverage.look(_camera.transform * _lens)
	directions.update(_camera.transform)
	var fresh := is_worth(news, coverage.wanted())
	var steady := _is_steady(slack(news) * tolerance)
	_idle = 0.0 if fresh else _idle + delta
	_fast = _fast + delta if fresh and not steady else 0.0
	_blurred -= delta
	_light_hint -= delta
	if lacks_depth():
		changed.emit(images, "No depth data, so the dots are missing. Please record again.", false)
	elif _fast > 1.0 or _blurred > 0.0:
		changed.emit(images, "A little slower, or the photos will be blurred", false)
	elif _light_hint > 0.0:
		changed.emit(images, "It is quite dark. Turn on more light for a better scan.", false)
	elif _idle > IDLE_HINT:
		changed.emit(images, _idle_hint(), false)
	elif directions.points_somewhere():
		changed.emit(images, directions.hint(), true)
	else:
		changed.emit(images, "Keep walking slowly and look around", true)
	if _next <= 0.0 and fresh and steady:
		_next = INTERVAL
		_capture(_counter)
		_counter += 1


func _remember(t: int, pose: Transform3D) -> void:
	if not _times.is_empty() and t <= _times[-1]:
		return
	_times.push_back(t)
	_poses.push_back(pose)
	if _times.size() > 180:
		_times.remove_at(0)
		_poses.remove_at(0)


## Whether the photos so far had little light. Headsets that do not tell the ISO are never dark.
func is_dark() -> bool:
	return _measured > 0 and _darkness / _measured > DARK


func _measure_light(iso: float, exposure: float) -> void:
	if iso <= 0.0:
		return
	_darkness += iso * exposure * 1000.0
	_measured += 1
	if _measured == LIGHT_PHOTOS and is_dark():
		_light_hint = LIGHT_HINT


## What helps when nothing new comes into view.
func _idle_hint() -> String:
	if coverage.in_view() >= WANTED_CELLS:
		return "Step aside and look at the spots from there"
	if directions.points_somewhere():
		return directions.hint()
	if coverage.share() > 0.8:
		return "Nearly everything is done. You can finish."
	return "All done here. Turn to the red spots."


func _is_steady(more: float) -> bool:
	var n := _times.size()
	if n < 6:
		return false
	return is_steady(_poses[n - 6], _poses[n - 1], (_times[n - 1] - _times[n - 6]) / 1e9, _exposure, more)


## Whether a photo that is exposed this long is worth taking while the head moves from a to b.
## `more` raises the limits, see SLACK.
static func is_steady(a: Transform3D, b: Transform3D, seconds: float, exposure: float, more := 1.0) -> bool:
	seconds = maxf(1e-3, seconds)
	return (_turn(a, b) < MAX_TURN * more * seconds and a.origin.distance_to(b.origin) < MAX_SPEED * more * seconds
			and smear(a, b, seconds, exposure) < WANTED_SMEAR * more)


## How far the picture moves during the exposure, as a share of its width.
static func smear(a: Transform3D, b: Transform3D, seconds: float, exposure: float, focal := USUAL_FOCAL) -> float:
	return (_turn(a, b) + a.origin.distance_to(b.origin) / USUAL_DISTANCE) / maxf(1e-3, seconds) * exposure * focal


static func _turn(a: Transform3D, b: Transform3D) -> float:
	return a.basis.get_rotation_quaternion().angle_to(b.basis.get_rotation_quaternion())


## How far a view is from the nearest photo; from 1 on it is worth another one. Turning and walking add
## up, so a bit of both counts as well. Rolling the head shows nothing new, so only the viewing direction
## matters.
static func novelty(view: Transform3D, taken: Array[Transform3D]) -> float:
	var least := INF
	for t in taken:
		least = minf(least, view.basis.z.angle_to(t.basis.z) / NEW_ANGLE + view.origin.distance_to(t.origin) / NEW_DISTANCE)
	return least


## Walking slowly past something, spots gain a new direction before the whole view counts as new.
static func is_worth(news: float, wanted: int) -> bool:
	return news >= 1.0 or news >= LEAST_NEWS and wanted >= WANTED_CELLS


static func is_new(view: Transform3D, taken: Array[Transform3D]) -> bool:
	return novelty(view, taken) >= 1.0


static func slack(news: float) -> float:
	return clampf(news, 1.0, SLACK)


## Head pose at a past moment, or null if it is not covered by the history.
static func pose_at(times: PackedInt64Array, poses: Array[Transform3D], t: int) -> Variant:
	var i := times.bsearch(t)
	if i == 0 or i >= times.size():
		return null
	var f := float(t - times[i - 1]) / float(times[i] - times[i - 1])
	return poses[i - 1].interpolate_with(poses[i], f)


## A photo lies in the storage. It becomes part of the recording unless it is blurred. `device` is where the headset or the phone was
## at the moment `t`, `lens` the place of the camera in it.
func _keep(file: String, t: int, device: Transform3D, lens: Transform3D, extra: Dictionary) -> void:
	_exposure = extra.get("exposure_ns", USUAL_EXPOSURE * 1e9) / 1e9
	# Between two frames the tracking noise would count as movement, so look a little further.
	var a: Variant = pose_at(_times, _poses, t - AROUND)
	var b: Variant = pose_at(_times, _poses, t + AROUND)
	if a != null and b != null and smear(a, b, 2e-9 * AROUND, _exposure, extra.fx / extra.w) > MAX_SMEAR * tolerance * slack(novelty(device, _taken)):
		_blurred = 1.5
		_discard(file) # the view stays new, so the next photo makes up for it
		return
	images += 1
	_measure_light(extra.get("iso", 0.0), _exposure)
	_taken.push_back(device)
	_lens = lens
	var reach := Vector2(extra.w / extra.fx, extra.h / extra.fy) / 2.0
	coverage.add_photo(_number(file), device * lens, reach)
	directions.add_photo(_number(file), device * lens, reach)
	_write("image", file, t, device * lens, extra)


## A photo that is not part of the recording must not stay on the headset.
func _discard(file: String) -> void:
	DirAccess.remove_absolute(folder + "/" + file)


## "images/000012_left.jpg" and "depth/000012.bin" belong together.
static func _number(file: String) -> int:
	return file.get_file().get_slice("_", 0).to_int()


func _long(text: String, field: String) -> int:
	var at := text.find("\"%s\":" % field)
	return text.substr(at + field.length() + 3, 24).get_slice(",", 0).get_slice("}", 0).to_int()


func _write(type: String, file: String, t: int, pose: Transform3D, extra: Dictionary) -> void:
	var q := pose.basis.get_rotation_quaternion()
	extra.merge({ "type": type, "file": file, "pos": [pose.origin.x, pose.origin.y, pose.origin.z], "rot": [q.x, q.y, q.z, q.w] })
	var line := JSON.stringify(extra)
	_index.store_line("%s,\"t_ns\":%d}" % [line.left(-1), t])
	_index.flush() # an app that is closed or crashes must not lose the recording
	saved.emit(file)
