class_name HeadsetRecorder
extends Recorder
## Records with the two cameras, the depth sensor and the tracking of the headset.

const SIZE := 1728 # wished; the plugin takes 1280 where this is not safe to use
const DEPTH_SIZE := 320 # as in depth_copy.gdshader
# Right after the start of the app the headset often refuses the depth sensor (XR_ERROR_RUNTIME_FAILURE), and the
# plugin only prints that. So it is started again: soon if it is off, later if it is on but sends nothing.
const DEPTH_OFF := 0.5 # seconds
const DEPTH_WAIT := 1.5
const DEPTH_ASK := 0.25 # from one question for a missing depth map to the next
const DEPTH_PATIENCE := 9.0 # a recording takes no photos while it waits for the first one, but not forever

var _plugin: Object
var _depth: Object
var _api: OpenXRAPIExtension
var _depth_busy := false
var _depth_due := -1.0 # seconds since a depth map was asked for and none came, -1 if none is missing
var _depth_age := 0.0 # seconds since the sensor was started
var _depth_asked := 0.0 # seconds since the last question
var _depth_tries := 0 # starts of the sensor since the last depth map
var _unpacking := 0 # depth maps on worker threads
var _logged := false
var _copy: SubViewport


func setup(camera: XRCamera3D) -> void:
	super(camera)
	_api = OpenXRAPIExtension.new()
	if Engine.has_singleton("HoloQuest"):
		_plugin = Engine.get_singleton("HoloQuest")
		_plugin.connect("image_saved", _on_image)
		_plugin.connect("camera_failed", func(t: String) -> void: failed.emit(t))
	if Engine.has_singleton("OpenXRMetaEnvironmentDepthExtension"):
		_depth = Engine.get_singleton("OpenXRMetaEnvironmentDepthExtension")


func _problem() -> String:
	if _plugin == null:
		return "Recording only works on the Quest."
	if _depth == null or not _depth.is_environment_depth_supported():
		return "This headset provides no depth data."
	return ""


func _begin() -> void:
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


func _end() -> void:
	_plugin.stopCameras()


func _end_late() -> void:
	if _depth.is_environment_depth_started():
		_depth.stop_environment_depth()


func _track() -> void:
	_remember(_api.get_predicted_display_time(), _camera.transform)


func _wait_for(delta: float) -> String:
	_check_depth(delta, _times[-1])
	return "One moment, the depth sensor is starting" if waits_for_depth() else ""


func _capture(number: int) -> void:
	_plugin.captureNext(number)
	_ask_for_depth(number, _times[-1])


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
	_keep(m.file, t, head, lens, extra)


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
	rect.material.shader = load("res://headset/depth_copy.gdshader")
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
