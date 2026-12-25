class_name Recorder
extends Node
## Records photos, depth and head motion into the layout of docs/FORMAT.md.
## Poses are relative to the XR origin, so nothing may move the origin meanwhile.

signal changed(photos: int, hint: String, good: bool)
signal failed(text: String)
signal saved(file: String) # complete on the storage and part of the recording

const INTERVAL := 0.4 # shortest time between two photos
const MAX_TURN := deg_to_rad(35.0) # per second; faster photos are blurred
const MAX_SPEED := 0.6 # metres per second
# A photo is worth taking once it differs this much from every earlier one. The camera sees
# about 73 degrees, so neighbouring photos still share most of the picture, as training needs.
const NEW_ANGLE := deg_to_rad(15.0)
const NEW_DISTANCE := 0.25
const IDLE_HINT := 2.5 # seconds without a useful view before saying so
const SIZE := 1280
const FREE_BYTES := 1 << 30
const DEPTH_SIZE := 320 # as in depth_copy.gdshader

var folder := ""
var images := 0
var depths := 0
var running := false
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
var _logged := false
var _copy: SubViewport
var _taken: Array[Transform3D] = [] # head poses of the photos so far
var _idle := 0.0
var _fast := 0.0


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
		failed.emit("Not enough free storage. 1 GB is needed.")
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
	_depth.start_environment_depth()
	if _copy == null:
		_make_copy()
	_plugin.startCameras(ProjectSettings.globalize_path(folder + "/images"), SIZE, SIZE)
	running = true
	return true


func stop() -> void:
	if not running:
		return
	running = false
	_plugin.stopCameras()
	# Pictures and depth maps still on their way belong to the recording.
	await get_tree().create_timer(0.5).timeout
	_depth.stop_environment_depth()
	_index.close()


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
	_next -= delta
	var fresh := is_new(_camera.transform, _taken)
	var steady := _is_steady()
	_idle = 0.0 if fresh else _idle + delta
	_fast = _fast + delta if fresh and not steady else 0.0
	if _fast > 1.0:
		changed.emit(images, "A little slower, or the photos will be blurred", false)
	elif _idle > IDLE_HINT:
		changed.emit(images, "Everything here is recorded. Move on or turn around.", false)
	else:
		changed.emit(images, "Keep walking slowly and look around", true)
	if _next <= 0.0 and fresh and steady:
		_next = INTERVAL
		_plugin.captureNext(_counter)
		if not _depth_busy and _depth.is_environment_depth_started():
			_read_depth(_counter, now)
		_counter += 1


func _is_steady() -> bool:
	var n := _times.size()
	if n < 6:
		return false
	var a := _poses[n - 6]
	var b := _poses[n - 1]
	var seconds := maxf(1e-3, (_times[n - 1] - _times[n - 6]) / 1e9)
	return (a.basis.get_rotation_quaternion().angle_to(b.basis.get_rotation_quaternion()) < MAX_TURN * seconds
			and a.origin.distance_to(b.origin) < MAX_SPEED * seconds)


## Turning and walking add up, so a bit of both counts as well. Rolling the head shows
## nothing new, so only the viewing direction matters.
static func is_new(view: Transform3D, taken: Array[Transform3D]) -> bool:
	for t in taken:
		if view.basis.z.angle_to(t.basis.z) / NEW_ANGLE + view.origin.distance_to(t.origin) / NEW_DISTANCE < 1.0:
			return false
	return true


## Head pose at a past moment, or null if it is not covered by the history.
func _pose_at(t: int) -> Variant:
	var i := _times.bsearch(t)
	if i == 0 or i >= _times.size():
		return null
	var f := float(t - _times[i - 1]) / float(_times[i] - _times[i - 1])
	return _poses[i - 1].interpolate_with(_poses[i], f)


func _on_image(text: String) -> void:
	var m: Dictionary = JSON.parse_string(text)
	# JSON numbers are doubles, which cannot hold nanoseconds exactly. Take them from the text.
	var t := _long(text, "t_ns")
	# OpenXR counts in monotonic time. Some camera drivers count in time since boot instead.
	var mono := _long(text, "mono")
	var elapsed := _long(text, "elapsed")
	if absi(elapsed - t) < absi(mono - t):
		t += mono - elapsed
	var head: Variant = _pose_at(t)
	if not _logged:
		_logged = true
		print("HoloFlat clock: image %d, newest pose %d, now %d" % [t, _times[-1] if _times.size() else 0, mono])
	if head == null or _index == null or not _index.is_open():
		return
	# Android describes the camera with +Z forward and +Y down, relative to the head.
	var r: Array = m.lens_rot
	var p: Array = m.lens_pos
	var lens := Transform3D(
			Basis(Quaternion(r[0], r[1], r[2], r[3]).normalized().inverse()) * Basis(Vector3.RIGHT, PI),
			Vector3(p[0], p[1], p[2]))
	images += 1
	_taken.push_back(head)
	_write("image", m.file, t, head * lens, {
		"cam": m.cam, "w": int(m.w), "h": int(m.h), "fx": m.fx, "fy": m.fy, "cx": m.cx, "cy": m.cy })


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
		WorkerThreadPool.add_task(_unpack_depth.bind(image, number, t))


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
	_depth_done.call_deferred(file, t, Transform3D(Basis(right, up, -forward), pos), { "w": w, "h": h, "tan": tan })


func _depth_done(file: String, t: int, pose: Transform3D, extra: Dictionary) -> void:
	if _index.is_open():
		depths += 1
		_write("depth", file, t, pose, extra)
