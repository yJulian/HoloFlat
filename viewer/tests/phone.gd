extends Node
## Uses the phone app on the desktop. ARCore is replaced by a made-up room with a wall at each side, in which somebody walks:
## godot --path viewer res://tests/phone.tscn -- --phone-ui [--out <folder>]
## Needs no PC program. With the environment variable KEEP the recording stays in user://recordings, to compute it.

const MAIN := preload("res://main.tscn")
const ROOM := AABB(Vector3(-2, 0, -2.5), Vector3(4, 2.5, 5))
const GROUND := -1.2 # of the floor in the made-up world of ARCore, which starts where the phone is

var main: Node
var fake := FakePhone.new()
var failed := false
var out := ""


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	if args.has("--out"):
		out = args[args.find("--out") + 1]
	get_window().size = Vector2i(480, 1040)
	lens_of_turned_pictures()
	main = MAIN.instantiate()
	main.link.settings = "user://test-phone.cfg"
	add_child(main)
	main.choices._file = "" # leaves the settings of this PC alone
	check(main.recorder is PhoneRecorder and main.ui is PhoneUi and main.phone != null and not main.in_vr, "it is the phone app")
	await until(func() -> bool: return main.ui.page > 0)
	await pages()
	await recording()
	await scan()
	print("finished")
	get_tree().quit(int(failed))


## A point must be at the same place of the picture, whether the camera or the picture is turned.
func lens_of_turned_pictures() -> void:
	var lens := PackedFloat64Array([1920, 1080, 1500, 1490, 940, 560])
	var point := Vector3(0.3, -0.2, -2.0) # as the camera sees it
	var at := Vector2(lens[4] + lens[2] * point.x / 2.0, lens[5] - lens[3] * point.y / 2.0)
	for turn: int in [0, 90, 180, 270]:
		var want := at
		for i in turn / 90: # a quarter clockwise, like Nv21.turned()
			want = Vector2((1080 if i % 2 == 0 else 1920) - want.y, want.x)
		var m := PhoneRecorder.turned(lens, turn)
		var p := Basis(Vector3.BACK, deg_to_rad(turn)).inverse() * point
		var got := Vector2(m.cx + m.fx * p.x / -p.z, m.cy - m.fy * p.y / -p.z)
		check(got.distance_to(want) < 0.01 and m.w == (1920 if turn % 180 == 0 else 1080), "turned by %d: %s" % [turn, got])


func pages() -> void:
	for page: Array in [["home", main.main_menu], ["scans", main.scans_page], ["recordings", main.recording.recordings_page], ["meet", main.meetings.meet_page],
			["settings", main.settings_page], ["guide", main.recording.guide_page], ["code", main.pc.code_page.bind(func() -> void: pass)],
			["server", main.pc.server_address_page.bind(func() -> void: pass)], ["join", main.meetings.join_page],
			["no_pc", main.pc.no_pc_page.bind(func() -> void: pass, func() -> void: pass)]]:
		page[1].call()
		await wait(0.3)
		check(main.ui.is_open() and fits(), "page %s fits" % page[0])
		await shot("page_" + page[0])


## Nothing sticks out at the side.
func fits() -> bool:
	var width: float = get_viewport().get_visible_rect().size.x
	for c: Control in main.ui.find_children("*", "Control", true, false):
		if c.is_visible_in_tree() and (c.get_global_rect().position.x < -1.0 or c.get_global_rect().end.x > width + 1.0):
			print("     %s ends at %.0f of %.0f" % [c, c.get_global_rect().end.x, width])
			return false
	return true


func recording() -> void:
	var r: PhoneRecorder = main.recorder
	r._plugin = fake
	fake.recorder = r
	main.recording.record(false)
	check(r.running and not main.ui.is_open(), "the recording runs")
	await wait(0.5)
	check(r.images == 0 and main.phone.hud._hint.text.contains("floor"), "it looks for the floor first: " + main.phone.hud._hint.text)
	check(main.phone.picture.visible, "and already shows the camera")
	fake.knows_floor = true
	while fake.angle < TAU:
		await get_tree().process_frame
		if fake.angle > 2.0 and out != "" and not FileAccess.file_exists(out + "/recording.png"):
			await shot("recording")
	var size := get_window().size
	for scale_: float in [1.0, 0.5]: # with 0.5 as on a phone with a fine screen
		get_viewport().scaling_3d_scale = scale_
		await get_tree().process_frame
		r.coverage.visible = false
		var frame := {}
		while frame.is_empty():
			await get_tree().process_frame
			frame = fake.last
			fake.last = {}
		await RenderingServer.frame_post_draw
		var seen := get_viewport().get_texture().get_image()
		var right := 0
		for at: Vector2 in [Vector2(0.5, 0.1), Vector2(0.1, 0.3), Vector2(0.9, 0.3), Vector2(0.3, 0.6), Vector2(0.8, 0.65), Vector2(0.15, 0.7)]:
			var ray: Vector3 = main.camera.project_local_ray_normal(at * get_viewport().get_visible_rect().size)
			var c: Color = fake.seen_along(frame.view, ray)
			var got := seen.get_pixelv(Vector2i(at * Vector2(size)))
			right += int(absf(c.r - got.r) + absf(c.g - got.g) + absf(c.b - got.b) < 0.15)
		check(right >= 5, "the picture lies behind the dots, drawn at %.1f: %d of 6" % [scale_, right]) # one may be at an edge
		r.coverage.visible = true
	get_viewport().scaling_3d_scale = 1.0
	check(r.images > 15 and r.depths > 10, "%d photos and %d depth maps" % [r.images, r.depths])
	check(r.coverage.cells() > 50, "the walls have %d cells, %d%% finished" % [r.coverage.cells(), int(r.coverage.share() * 100)])
	check(absf(main.camera.position.y + GROUND) < 0.01, "the floor is at 0")
	main.recording.finish_now()
	await until(func() -> bool: return main.ui.is_open() and find_text("Recording finished") != null)
	await wait(0.3)
	await shot("finished")
	check(fits(), "the page after it fits")
	var lines := FileAccess.get_file_as_string(r.folder + "/frames.jsonl").split("\n", false)
	var lenses := {}
	var worst := 0.0
	for line in lines:
		var m: Dictionary = JSON.parse_string(line)
		var pose := Transform3D(Basis(Quaternion(m.rot[0], m.rot[1], m.rot[2], m.rot[3])), Vector3(m.pos[0], m.pos[1], m.pos[2]))
		if m.type == "image":
			lenses[[m.w, m.h, m.fx, m.fy, m.cx, m.cy]] = true
			check(pose.basis.y.y > 0.9 and m.h > m.w and m.cam == "phone", "photos are upright") if lenses.size() == 1 and worst == 0.0 else null
		else:
			# The middle of the depth map, as the PC reads it, has to lie on a wall.
			var data := FileAccess.get_file_as_bytes(r.folder + "/" + m.file)
			var x := int(m.w) / 2
			var y := int(m.h) / 2
			var z := data.decode_u16((y * int(m.w) + x) * 2) * 0.001
			var p := pose * Vector3(lerpf(m.tan[0], m.tan[1], (x + 0.5) / m.w) * z, lerpf(m.tan[2], m.tan[3], (y + 0.5) / m.h) * z, -z)
			worst = maxf(worst, maxf(absf(maxf(absf(p.x) - 2.0, absf(p.z) - 2.5)), 0.001))
	check(lenses.size() == 1, "small changes of the lens values are left out: %d" % lenses.size())
	check(worst < 0.05, "the depth lies on the walls, at most %.3f m beside" % worst)
	if OS.has_environment("KEEP"):
		print("recording: ", ProjectSettings.globalize_path(r.folder))
	else:
		main.recording.delete_recording(r.folder)


func scan() -> void:
	var splats := 30_000
	var path := "user://phone-test.holo"
	_write_scan(path, splats)
	await main.open(path)
	check(main.cloud != null and not main.ui.is_open(), "a scan opens")
	await wait(1.0)
	await shot("scan")
	check(main.phone.touch.active and main.phone.hud._buttons.visible, "fingers move through it")
	var before: Vector3 = main.camera.global_position
	main.phone.hud.overview_wanted.emit()
	await wait(1.2)
	await shot("overview")
	check(main.camera.global_position.y > before.y + 1.0, "it can be seen from above")
	main.phone.hud.overview_wanted.emit()
	await wait(1.2)
	get_window().size = Vector2i(1040, 480)
	await wait(0.5)
	await shot("scan_wide")
	get_window().size = Vector2i(480, 1040)
	main.notification(NOTIFICATION_WM_GO_BACK_REQUEST)
	await wait(0.4)
	check(main.ui.is_open() and find_text("Back to the scan") != null and not main.phone.touch.active, "going back opens the menu")
	await shot("scan_menu")
	check(fits(), "which fits")
	DirAccess.remove_absolute(path)


## The same walls as splats.
func _write_scan(path: String, count: int) -> void:
	var data := PackedByteArray()
	data.resize(40 + count * 20)
	data.encode_u32(0, 0x31505348) # HSP1
	data.encode_u32(4, count)
	for i in 3:
		data.encode_float(8 + i * 4, ROOM.position[i])
		data.encode_float(20 + i * 4, ROOM.end[i])
	data.encode_float(32, log(0.02))
	data.encode_float(36, log(0.06))
	for i in count:
		var p := Vector3(randf(), randf(), randf())
		var wall := randi() % 5
		p[[0, 0, 2, 2, 1][wall]] = [0.0, 1.0, 0.0, 1.0, 0.0][wall]
		var at := 40 + i * 20
		for k in 3:
			data.encode_u16(at + k * 2, int(p[k] * 65535))
		var c := FakePhone.color(ROOM.position + p * ROOM.size)
		for k in 3:
			data[at + 12 + k] = int(c[k] * 255)
			data[at + 16 + k] = 128
		# The largest part of the rotation is w, the other three are 0.
		var half := 16383
		var bits := 3 << 45 | half << 30 | half << 15 | half
		for k in 6:
			data[at + 6 + k] = bits >> (8 * k) & 255
		data[at + 15] = 230
	var box := { "min": [ROOM.position.x, 0, ROOM.position.z], "max": [ROOM.end.x, ROOM.end.y, ROOM.end.z] }
	var cells := []
	for x in range(-3, 4):
		for z in range(-4, 5):
			cells.push_back([x, z, 0.0])
	var manifest := { "format": "holoflat", "version": 1, "title": "Made up", "kind": "room", "created_unix": 1, "splat_count": count,
			"min": box.min, "max": box.max, "spawn": { "position": [0, 0, 0], "yaw": 0.0 },
			"walk_cell": 0.5, "walkable": cells, "chunks": [{ "file": "splats/00000.hsp", "count": count, "min": box.min, "max": box.max }] }
	var zip := ZIPPacker.new()
	zip.open(path)
	for f: Array in [["manifest.json", JSON.stringify(manifest).to_utf8_buffer()], ["splats/00000.hsp", data]]:
		zip.start_file(f[0])
		zip.write_file(f[1])
		zip.close_file()
	zip.close()


# --- helpers


func until(what: Callable) -> void:
	var t := Time.get_ticks_msec()
	while not what.call():
		if Time.get_ticks_msec() - t > 20000:
			check(false, "waited too long")
			return
		await get_tree().process_frame


func wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func find_text(text: String) -> Control:
	for c: Control in main.ui.find_children("*", "Control", true, false):
		if c.is_visible_in_tree() and "text" in c and str(c.text).contains(text):
			return c
	return null


func shot(name_: String) -> void:
	if out == "":
		return
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png("%s/%s.png" % [out, name_])


## Stands in for the plugin HoloPhone: somebody turns around once in the room, with the phone upright.
class FakePhone:
	const SIZE := Vector2i(320, 180)
	const LENS: Array[float] = [1920.0, 1080.0, 1450.0, 1450.0, 965.0, 536.0]

	var recorder: PhoneRecorder
	var knows_floor := false
	var angle := 0.0
	var last := {} # the newest frame
	var _number := -1
	var _last := 0
	var _start := Time.get_ticks_usec()

	func startCamera(_folder: String) -> void:
		pass

	func stopCamera() -> void:
		pass

	func captureNext(number: int) -> void:
		_number = number

	func takeFrame() -> Dictionary:
		var now := Time.get_ticks_usec()
		if now - _last < 33_000:
			return {}
		if knows_floor and _last > 0:
			angle += minf(0.1, (now - _last) / 1e6) * 0.2
		_last = now
		var view := Transform3D(Basis(Vector3.UP, angle) * Basis(Vector3.RIGHT, -0.15), Vector3(sin(angle), 0.0, 1.0 - cos(angle)) * 0.8)
		var raw := view * Transform3D(Basis(Vector3.BACK, -PI / 2.0), Vector3.ZERO) # the sensor lies on its side
		var lens: Array = LENS.duplicate()
		lens[2] += randf() # it is never quite the same
		var f := { "t_ns": now * 1000, "tracking": true, "problem": "", "lens": lens, "pose": numbers(raw), "view": numbers(view),
				"w": SIZE.x, "h": SIZE.y }
		if knows_floor:
			f.floor = GROUND
		var image := see(raw, SIZE)
		f.y = image[0]
		f.u = image[1]
		f.v = image[2]
		if _number >= 0:
			_save(raw, lens, now * 1000)
		last = f
		return f

	func seen_along(view: Array, ray: Vector3) -> Color:
		var way := Quaternion(view[3], view[4], view[5], view[6]) * ray
		var from := Vector3(view[0], view[1] - GROUND, view[2])
		var far := INF
		for i in 3:
			if absf(way[i]) > 1e-6:
				far = minf(far, ((ROOM.end[i] if way[i] > 0.0 else ROOM.position[i]) - from[i]) / way[i])
		return color(from + way * far)

	func numbers(t: Transform3D) -> Array:
		var q := t.basis.get_rotation_quaternion()
		return [t.origin.x, t.origin.y, t.origin.z, q.x, q.y, q.z, q.w]

	static func color(p: Vector3) -> Color:
		var tile := (int(floorf(p.x * 2.0 + 0.01)) + int(floorf(p.y * 2.0 + 0.01)) + int(floorf(p.z * 2.0 + 0.01))) & 1
		return Color.from_hsv(fposmod(p.x * 0.13 + p.z * 0.09 + p.y * 0.2, 1.0), 0.5, 0.85 if tile else 0.45)

	## Where the line of sight through a pixel ends, and how far away that is along the axis of the camera.
	func hit(raw: Transform3D, x: float, y: float) -> Array:
		var d := Vector3((x * LENS[0] - LENS[4]) / LENS[2], (LENS[5] - y * LENS[1]) / LENS[3], -1.0)
		var way := raw.basis * d
		var from := raw.origin - Vector3(0, GROUND, 0)
		var far := INF
		for i in 3:
			if absf(way[i]) > 1e-6:
				far = minf(far, ((ROOM.end[i] if way[i] > 0.0 else ROOM.position[i]) - from[i]) / way[i])
		return [from + way * far, far]

	func see(raw: Transform3D, size: Vector2i) -> Array:
		var y := PackedByteArray()
		var u := PackedByteArray()
		var v := PackedByteArray()
		for row in size.y:
			for col in size.x:
				var c := color(hit(raw, (col + 0.5) / size.x, (row + 0.5) / size.y)[0])
				var l := c.r * 0.299 + c.g * 0.587 + c.b * 0.114
				y.push_back(int(l * 255))
				if row % 2 == 0 and col % 2 == 0:
					u.push_back(int(clampf((c.b - l) / 1.772 + 0.5, 0, 1) * 255))
					v.push_back(int(clampf((c.r - l) / 1.402 + 0.5, 0, 1) * 255))
		return [y, u, v]

	func _save(raw: Transform3D, lens: Array, t: int) -> void:
		var n := _number
		_number = -1
		var image := Image.create(320, 180, false, Image.FORMAT_RGB8)
		for y in 180:
			for x in 320:
				image.set_pixel(x, y, color(hit(raw, (x + 0.5) / 320, (y + 0.5) / 180)[0]))
		image.rotate_90(CLOCKWISE)
		image.resize(1080, 1920, Image.INTERPOLATE_BILINEAR)
		var file := "images/%06d_phone.jpg" % n
		image.save_jpg(recorder.folder + "/" + file)
		recorder._on_image.call_deferred("%s,\"t_ns\":%d}" % [JSON.stringify({ "file": file, "turn": 90, "lens": lens, "pose": numbers(raw),
				"exposure_ns": 12_000_000, "iso": 200 }).left(-1), t])
		var out := PackedByteArray()
		out.resize(160 * 90 * 2)
		for y in 90:
			for x in 160:
				out.encode_u16((y * 160 + x) * 2, int(hit(raw, (x + 0.5) / 160, (y + 0.5) / 90)[1] * 1000.0))
		file = "depth/%06d.bin" % n
		var f := FileAccess.open(recorder.folder + "/" + file, FileAccess.WRITE)
		f.store_buffer(out)
		f.close()
		var tan := [-lens[4] / lens[2], (lens[0] - lens[4]) / lens[2], lens[5] / lens[3], (lens[5] - lens[1]) / lens[3]]
		recorder._on_depth.call_deferred("%s,\"t_ns\":%d}" % [JSON.stringify({ "file": file, "w": 160, "h": 90, "tan": tan, "pose": numbers(raw) }).left(-1), t])
