class_name Recorder
extends Node
## Records photos, depth and head motion into the layout of docs/FORMAT.md.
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
const SIZE := 1728 # wished; the plugin takes 1280 where this is not safe to use
const FREE_BYTES := 2 << 30
# ISO times milliseconds of exposure, so twice as much means half the light. Lit by one ceiling lamp a living room
# has about 11000. Everything gets noisy there, so another lamp is worth a hint.
const DARK := 10_000.0
const LIGHT_PHOTOS := 6 # tell after this many, as the first ones may show a dark corner
const LIGHT_HINT := 8.0 # seconds
const AROUND := 25_000_000 # nanoseconds before and after a photo in which its movement is measured
const DEPTH_SIZE := 320 # as in depth_copy.gdshader
# Right after the start of the app the headset often refuses the depth sensor (XR_ERROR_RUNTIME_FAILURE), and the
# plugin only prints that. So it is started again: soon if it is off, later if it is on but sends nothing.
const DEPTH_OFF := 0.5 # seconds
const DEPTH_WAIT := 1.5
const DEPTH_ASK := 0.25 # from one question for a missing depth map to the next
const DEPTH_PATIENCE := 9.0 # a recording takes no photos while it waits for the first one, but not forever

var folder := ""
var images := 0
var depths := 0
var running := false
var paused := false # the cameras go on, but no photo is kept
var coverage := Coverage.new() # shows where photos are missing
var directions := Directions.new() # shows where nobody has looked at all
var _camera: XRCamera3D
var _plugin: Object
var _depth: Object
var _api: OpenXRAPIExtension
var _index: FileAccess
var _next := 0.0
var _counter := 0
var _times := PackedInt64Array()
var _poses: Array[Transform3D] = []
var _depth_busy := false
var _depth_due := -1.0 # seconds since a depth map was asked for and none came, -1 if none is missing
var _depth_age := 0.0 # seconds since the sensor was started
var _depth_asked := 0.0 # seconds since the last question
var _depth_tries := 0 # starts of the sensor since the last depth map
var _unpacking := 0 # depth maps on worker threads
var _logged := false
var _copy: SubViewport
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
	_api = OpenXRAPIExtension.new()
	if Engine.has_singleton("HoloQuest"):
		_plugin = Engine.get_singleton("HoloQuest")
		_plugin.connect("image_saved", _on_image)
		_plugin.connect("camera_failed", func(t: String) -> void: failed.emit(t))
	if Engine.has_singleton("OpenXRMetaEnvironmentDepthExtension"):
		_depth = Engine.get_singleton("OpenXRMetaEnvironmentDepthExtension")


func start() -> bool:
	if _plugin == null:
		failed.emit("Recording only works on the Quest.")
		return false
	if _depth == null or not _depth.is_environment_depth_supported():
		failed.emit("This headset provides no depth data.")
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
	_depth_busy = false
	_depth_due = -1.0
	_depth_age = 0.0
	_depth_tries = 0
	_unpacking = 0
	if not _depth.is_environment_depth_started():
		_depth.start_environment_depth()
	if _copy == null:
		_make_copy()
	print("HoloFlat recording: %.1f s after the app, depth started %s" % [Time.get_ticks_msec() / 1000.0, _depth.is_environment_depth_started()])
	_plugin.startCameras(ProjectSettings.globalize_path(folder + "/images"), SIZE, SIZE)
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
	_plugin.stopCameras()
	# Pictures and depth maps still on their way belong to the recording.
	await get_tree().create_timer(0.5).timeout
	if _depth.is_environment_depth_started():
		_depth.stop_environment_depth()
	_index.close()
	print("HoloFlat recording: ends with %d photos, %d depth maps, %d%% finished, %d%% never looked at, darkness %d" % [
			images, depths, int(coverage.share() * 100.0), int(directions.missing() * 100.0), int(_darkness / maxi(1, _measured))])


func _process(delta: float) -> void:
	if not running:
		return
	var now := _api.get_predicted_display_time()
	if _times.is_empty() or now > _times[-1]:
		_times.push_back(now)
		_poses.push_back(_camera.transform)
		if _times.size() > 180:
			_times.remove_at(0)
			_poses.remove_at(0)
	if paused:
		return
	_check_depth(delta, now)
	if waits_for_depth():
		changed.emit(images, "One moment, the depth sensor is starting", true)
		return
	_next -= delta
	var news := novelty(_camera.transform, _taken)
	coverage.look(_camera.transform * _lens)
	directions.update(_camera.transform)
	var fresh := is_worth(news, coverage.wanted())
	var steady := _is_steady(slack(news))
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
		_plugin.captureNext(_counter)
		_ask_for_depth(_counter, now)
		_counter += 1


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


## Nothing would show what is still missing without depth, so the recording waits for the first map.
func waits_for_depth() -> bool:
	return depths == 0 and _depth_due >= 0.0 and _depth_due < DEPTH_PATIENCE


## The sensor does not answer, however often it is started.
func lacks_depth() -> bool:
	return _depth_due >= DEPTH_PATIENCE


func _ask_for_depth(number: int, now: int) -> void:
	_depth_due = maxf(0.0, _depth_due)
	_depth_asked = 0.0
	if not _depth_busy and _depth.is_environment_depth_started():
		_read_depth(number, now)


func _check_depth(delta: float, now: int) -> void:
	_depth_age += delta
	_depth_asked += delta
	if _depth_due >= 0.0:
		_depth_due += delta
	var on: bool = _depth.is_environment_depth_started()
	if not on and _depth_age > DEPTH_OFF or on and _depth_due > DEPTH_WAIT and _depth_age > DEPTH_WAIT:
		_depth_tries += 1
		print("HoloFlat depth: attempt %d, sensor %s, none for %.1f s, %d on the way" % [
				_depth_tries, "on" if on else "off", maxf(0.0, _depth_due), _unpacking])
		if on:
			_depth.stop_environment_depth()
		_depth.start_environment_depth()
		_depth_age = 0.0
		_depth_busy = false
		_unpacking = 0
	elif _depth_due >= 0.0 and _depth_asked > DEPTH_ASK and _unpacking == 0:
		_ask_for_depth(_counter - 1, now)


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


func _on_image(text: String) -> void:
	var m: Dictionary = JSON.parse_string(text)
	# JSON numbers are doubles, which cannot hold nanoseconds exactly. Take them from the text.
	var t := _long(text, "t_ns")
	# OpenXR counts in monotonic time. Some camera drivers count in time since boot instead.
	var mono := _long(text, "mono")
	var elapsed := _long(text, "elapsed")
	if absi(elapsed - t) < absi(mono - t):
		t += mono - elapsed
	var exposure: float = m.get("exposure_ns", USUAL_EXPOSURE * 1e9)
	# The time stamp is the start of the first row. The pose belongs to the middle of the picture.
	t += int((exposure + m.get("skew_ns", 0.0)) / 2.0)
	# The history runs ahead of the photos, as it holds predictions. If not, wait for it.
	for i in 5:
		if not is_inside_tree() or not _times.is_empty() and _times[-1] > t + AROUND:
			break
		await get_tree().process_frame
	var head: Variant = pose_at(_times, _poses, t)
	if not _logged:
		_logged = true
		print("HoloFlat clock: image %d, newest pose %d, now %d, exposure %.1f ms, iso %s, skew %.1f ms" % [
				t, _times[-1] if _times.size() else 0, mono, exposure / 1e6, m.get("iso", "?"), m.get("skew_ns", 0.0) / 1e6])
	if head == null or _index == null or not _index.is_open():
		_discard(m.file)
		return
	_exposure = exposure / 1e9
	# Between two frames the tracking noise would count as movement, so look a little further.
	var a: Variant = pose_at(_times, _poses, t - AROUND)
	var b: Variant = pose_at(_times, _poses, t + AROUND)
	if a != null and b != null and smear(a, b, 2e-9 * AROUND, _exposure, m.fx / m.w) > MAX_SMEAR * slack(novelty(head, _taken)):
		_blurred = 1.5
		_discard(m.file) # the view stays new, so the next photo makes up for it
		return
	# Android describes the camera with +Z forward and +Y down, relative to the head.
	var r: Array = m.lens_rot
	var p: Array = m.lens_pos
	var lens := Transform3D(
			Basis(Quaternion(r[0], r[1], r[2], r[3]).normalized().inverse()) * Basis(Vector3.RIGHT, PI),
			Vector3(p[0], p[1], p[2]))
	var extra := { "cam": m.cam, "w": int(m.w), "h": int(m.h), "fx": m.fx, "fy": m.fy, "cx": m.cx, "cy": m.cy }
	for key: String in ["exposure_ns", "iso", "skew_ns"]:
		if m.has(key):
			extra[key] = int(m[key])
	if m.has("distortion"):
		extra.distortion = m.distortion
	images += 1
	_measure_light(m.get("iso", 0.0), _exposure)
	_taken.push_back(head)
	_lens = lens
	var reach := Vector2(m.w / m.fx, m.h / m.fy) / 2.0
	coverage.add_photo(_number(m.file), head * lens, reach)
	directions.add_photo(_number(m.file), head * lens, reach)
	_write("image", m.file, t, head * lens, extra)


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


## get_environment_depth_map_async() of the vendor plugin 5.2.1 only returns zeros on the
## Quest 3, because it reads the 16 bit depth texture as half floats. A shader can read it.
func _make_copy() -> void:
	_copy = SubViewport.new()
	_copy.size = Vector2i(DEPTH_SIZE, DEPTH_SIZE + 1)
	_copy.disable_3d = true
	_copy.render_target_update_mode = SubViewport.UPDATE_DISABLED
	var rect := ColorRect.new()
	rect.size = _copy.size
	rect.material = ShaderMaterial.new()
	# Loaded late: the shader needs globals that only exist with the headset plugin.
	rect.material.shader = load("res://depth_copy.gdshader")
	_copy.add_child(rect)
	add_child(_copy)


## One eye is enough, the other sees nearly the same.
func _read_depth(number: int, t: int) -> void:
	_depth_busy = true
	_copy.render_target_update_mode = SubViewport.UPDATE_ONCE
	await RenderingServer.frame_post_draw
	var image := _copy.get_texture().get_image()
	_depth_busy = false
	if _index.is_open():
		# With high priority, as there is only one thread for all tasks without it.
		_unpacking += 1
		WorkerThreadPool.add_task(_unpack_depth.bind(image, number, t), true)


func _unpack_depth(image: Image, number: int, t: int) -> void:
	image.convert(Image.FORMAT_RG8)
	var data := image.get_data()
	var row := DEPTH_SIZE * DEPTH_SIZE * 2
	var m := data.slice(row, row + 128).to_float32_array()
	var matrix := func(o: int) -> Projection:
		return Projection(Vector4(m[o], m[o + 1], m[o + 2], m[o + 3]), Vector4(m[o + 4], m[o + 5], m[o + 6], m[o + 7]),
				Vector4(m[o + 8], m[o + 9], m[o + 10], m[o + 11]), Vector4(m[o + 12], m[o + 13], m[o + 14], m[o + 15]))
	var values := PackedFloat32Array()
	values.resize(DEPTH_SIZE * DEPTH_SIZE)
	for i in values.size():
		values[i] = data.decode_u16(i * 2) / 65535.0
	var depth := Image.create_from_data(DEPTH_SIZE, DEPTH_SIZE, false, Image.FORMAT_RF, values.to_byte_array())
	_convert_depth(depth, matrix.call(0), matrix.call(16), number, t)


## Turns the OpenGL depth buffer into millimetres and recovers the sensor pose from its matrix.
func _convert_depth(image: Image, pv: Projection, inv: Projection, number: int, t: int) -> void:
	var w := image.get_width()
	var h := image.get_height()
	var eye := inv * Vector4(0, 0, 1, 0)
	var pos := Vector3(eye.x, eye.y, eye.z) / eye.w
	# The last row of the matrix is the distance along the viewing direction.
	var forward := Vector3(pv.x.w, pv.y.w, pv.z.w).normalized()
	if not pos.is_finite() or not forward.is_normalized():
		_depth_none.call_deferred() # the sensor sends nothing yet, see _check_depth
		return
	var ray := func(x: float, y: float) -> Vector3:
		var v := inv * Vector4(x, y, 0, 1)
		var d := Vector3(v.x, v.y, v.z) / v.w - pos
		return d / d.dot(forward)
	var right: Vector3 = (ray.call(1.0, 0.0) - ray.call(-1.0, 0.0)).normalized()
	var up: Vector3 = (ray.call(0.0, 1.0) - ray.call(0.0, -1.0)).normalized()
	var inverse_distance := func(z: float) -> float:
		var v := inv * Vector4(0, 0, z, 1)
		return 1.0 / (Vector3(v.x, v.y, v.z) / v.w - pos).dot(forward)
	var at0: float = inverse_distance.call(-1.0)
	var at1: float = inverse_distance.call(0.0) * 2.0 - at0 # 1/distance is linear in depth
	if number == 0:
		print("HoloFlat depth: %dx%d format %d, pos %s fwd %s up %s, 1/z %f..%f, centre %f" % [
				w, h, image.get_format(), pos, forward, up, at0, at1, image.get_pixel(w / 2, h / 2).r])
	image.convert(Image.FORMAT_RF)
	var values := image.get_data().to_float32_array()
	var out := PackedByteArray()
	out.resize(w * h * 2)
	for y in h:
		var row := (h - 1 - y) * w # OpenGL starts at the bottom
		for x in w:
			var d := values[row + x]
			var inverse := lerpf(at0, at1, d)
			if d > 0.0 and d < 1.0 and inverse > 0.02:
				out.encode_u16((y * w + x) * 2, mini(65535, int(1000.0 / inverse)))
	var file := "depth/%06d.bin" % number
	var f := FileAccess.open(folder + "/" + file, FileAccess.WRITE)
	f.store_buffer(out)
	f.close()
	var tan := [ray.call(-1.0, 0.0).dot(right), ray.call(1.0, 0.0).dot(right), ray.call(0.0, 1.0).dot(up), ray.call(0.0, -1.0).dot(up)]
	_depth_done.call_deferred(file, t, Transform3D(Basis(right, up, -forward), pos), { "w": w, "h": h, "tan": tan }, out)


func _depth_none() -> void:
	_unpacking = maxi(0, _unpacking - 1)


func _depth_done(file: String, t: int, pose: Transform3D, extra: Dictionary, data: PackedByteArray) -> void:
	_depth_none()
	if _index.is_open():
		if _depth_tries > 0:
			print("HoloFlat depth: there after %d attempts, %.1f s late" % [_depth_tries, maxf(0.0, _depth_due)])
		_depth_due = -1.0
		_depth_tries = 0
		depths += 1
		_write("depth", file, t, pose, extra)
		coverage.add_depth(_number(file), pose, extra.tan, Vector2i(extra.w, extra.h), data)
