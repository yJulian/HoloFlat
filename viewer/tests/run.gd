extends SceneTree
## godot --headless --path viewer --script tests/run.gd -- <recording> <server> <code>
## Checks the depth conversion, the choice of photos, the display of what is missing and the whole way to
## the PC and back. With nothing but a recording it is replayed through the display.


var failed := false


func _initialize() -> void:
	_run.call_deferred()


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func _run() -> void:
	splat_textures()
	await depth_conversion()
	dropped_files()
	desktop_settings()
	await nvidia_fixer()
	line_of_sight()
	places_to_go()
	photo_choice()
	blur()
	stereo()
	photo_index()
	await coverage()
	directions()
	var args := OS.get_cmdline_user_args()
	if args.size() == 1:
		replay(args[0])
	if args.size() == 3:
		var link := PcLink.new()
		root.add_child(link)
		link.url = args[1]
		link.key = ""
		check(await link.list_scans() == null and link.status == 401, "refused without pairing")
		check(await link.pair(args[2]), "paired " + link.error)
		var path: String = await link.compute(args[0], "preview")
		check(path != "", "computed and loaded: " + path + link.error)
		var file := HoloFile.load_file(path, 1000)
		check(file.error == "" and file.positions.size() > 0, "scan readable " + file.error)
	quit(int(failed))


## Phones make 16 bits of every texture with 32, so the numbers and places of splats have to survive that.
func splat_textures() -> void:
	var file := HoloFile.new()
	var n := 70000
	for i in n:
		var p := Vector3(sin(i) * 20.0, cos(i * 0.7) * 3.0, i * 0.0003 - 9.0)
		file.positions.push_back(p)
		file.position_data.append_array([p.x, p.y, p.z, 0.5])
		file.rotation_data.append_array([0.0, 0.0, 0.0, 1.0])
		file.scale_data.append_array([0.01, 0.02, 0.03, 0.0])
		file.color_data.append_array([1, 2, 3, 255])
	var cloud := SplatCloud.new()
	cloud.prepare(file)
	check(cloud._images.values().all(func(i: Image) -> bool: return i.get_format() in [Image.FORMAT_RGBAH, Image.FORMAT_RGBA8]),
			"splats need no texture with 32 bits")
	var worst := 0.0
	for i: int in [0, 2049, 65535, n - 1]:
		var at := Vector2i(i % SplatCloud.WIDTH, i / SplatCloud.WIDTH)
		var c: Color = cloud._images.position_tex.get_pixelv(at) + cloud._images.rest_tex.get_pixelv(at)
		worst = maxf(worst, Vector3(c.r, c.g, c.b).distance_to(file.positions[i]))
		var o: Color = cloud._images.order_tex.get_pixelv(at)
		check(o.r8 | o.g8 << 8 | o.b8 << 16 == i, "the number of splat %d is right" % i)
	check(worst < 0.00001, "and so are the places, %.7f m off" % worst)
	cloud.free()


## A wall 2 m in front of a turned, tilted sensor with an off-centre field of view.
func depth_conversion() -> void:
	var pose := Transform3D(Basis.from_euler(Vector3(-0.4, 0.9, 0.1)), Vector3(1, 1.6, -0.5))
	var near := 0.1
	var far := 50.0
	var p := Projection.create_frustum(-0.12 * near / 0.1, 0.08, -0.1, 0.09, near, far)
	var pv := p * Projection(pose.affine_inverse())
	var clip := p * Vector4(0, 0, -2, 1)
	var img := Image.create(8, 4, false, Image.FORMAT_RF)
	img.fill(Color(clip.z / clip.w * 0.5 + 0.5, 0, 0))
	img.set_pixel(0, 0, Color(1, 0, 0)) # nothing measured, bottom left in OpenGL
	var r := HeadsetRecorder.new()
	r.folder = "user://test"
	DirAccess.make_dir_recursive_absolute("user://test/depth")
	r._index = FileAccess.open("user://test/frames.jsonl", FileAccess.WRITE)
	r._convert_depth(img, pv, pv.inverse(), 1, 1234567890123456789)
	var d := FileAccess.get_file_as_bytes("user://test/depth/000001.bin")
	check(absi(d.decode_u16(2 * 13) - 2000) <= 3, "depth %d mm" % d.decode_u16(2 * 13))
	check(d.decode_u16(2 * 3 * 8) == 0 and d.decode_u16(0) > 0, "rows from top to bottom")
	await process_frame
	await process_frame
	r._index.close()
	var text := FileAccess.get_file_as_string("user://test/frames.jsonl")
	var m: Dictionary = JSON.parse_string(text)
	check(text.contains("1234567890123456789"), "exact time stamp")
	var want := [-1.2, 0.8, 0.9, -1.0]
	check(range(4).all(func(i: int) -> bool: return absf(m.tan[i] - want[i]) < 0.01), "field of view %s" % [m.tan])
	check(Vector3(m.pos[0], m.pos[1], m.pos[2]).distance_to(pose.origin) < 0.01, "position")
	var q := Quaternion(m.rot[0], m.rot[1], m.rot[2], m.rot[3])
	check(q.angle_to(pose.basis.get_rotation_quaternion()) < 0.01, "rotation")
	r.free()


## What Windows hands over when a scan is dropped on the icon of the viewer.
func dropped_files() -> void:
	var main: GDScript = load("res://main.gd")
	check(main.scan_among(["C:/My rooms/a room.holo"]) == "C:/My rooms/a room.holo", "a dropped scan is opened")
	check(main.scan_among(["photo.jpg", "A.HOLO", "b.holo"]) == "A.HOLO", "the first scan of several files")
	check(main.scan_among(["--shot", "-x.holo"]) == "" and main.scan_among([]) == "", "nothing without a scan")


## What the viewer on the PC remembers.
func desktop_settings() -> void:
	const FILE := "user://test/viewer.cfg"
	DirAccess.make_dir_recursive_absolute("user://test")
	DirAccess.remove_absolute(FILE)
	var s := Settings.new(FILE)
	var heard := []
	s.changed.connect(func(name_: String) -> void: heard.push_back(name_))
	s.put("fov", 500)
	s.put("max_fps", 144)
	s.put("max_fps", 144)
	s.put("vsync", "yes")
	s.put("recent", ["C:/a room.holo"])
	check(s.of("fov") == 100.0 and s.of("max_fps") == 144 and s.of("vsync") == true, "settings: only what is possible")
	check(heard == ["fov", "max_fps", "recent"], "settings: only real changes are told")
	s.save()
	var again := Settings.new(FILE)
	check(again.of("max_fps") == 144 and again.of("recent") == ["C:/a room.holo"], "settings: the same the next time")
	again.reset()
	check(again.of("max_fps") == 0 and again.of("recent").size() == 1, "settings: a reset keeps the list of files")
	FileAccess.open(FILE, FileAccess.WRITE).store_string("[viewer]\nfov=\"wide\"\nmax_fps=61\nspeed=2\nnonsense=1\n")
	var odd := Settings.new(FILE)
	check(odd.of("fov") == 65.0 and odd.of("max_fps") == 0 and odd.of("speed") == 2.0, "settings: a strange file does no harm")


func nvidia_fixer() -> void:
	if OS.has_feature("windows"):
		check(Fixer.judge("NVIDIA GeForce RTX 5070 Ti, 16303\n") == "", "Fixer: a card with 16 GB is enough")
		check(Fixer.judge("NVIDIA GeForce GTX 1050, 4096\nNVIDIA GeForce RTX 2060, 6144\n") == "", "Fixer: the larger of two cards counts")
		check(Fixer.judge("NVIDIA GeForce GTX 1050, 4096\n").contains("4 GB"), "Fixer: a card with 4 GB is not")
		for odd: String in ["", "NVIDIA-SMI has failed because it couldn't communicate with the NVIDIA driver.\n", "Tesla, [N/A]\n"]:
			check(Fixer.judge(odd) == "Needs an NVIDIA graphics card", "Fixer: no card in \"%s\"" % odd.strip_edges().left(20))
	var f := preload("res://tests/fake_fixer.gd").new()
	root.add_child(f)
	var reaches := func(state: int) -> bool:
		var until := Time.get_ticks_msec() + 3000
		while f.state != state and Time.get_ticks_msec() < until:
			await process_frame
		return f.state == state
	f.check()
	if not OS.has_feature("windows"): # says so and does nothing
		check(await reaches.call(Fixer.IMPOSSIBLE), "Fixer: only for Windows")
		f.free()
		return
	check(await reaches.call(Fixer.OFF), "Fixer: installed, but not started by itself")
	f.start()
	check(await reaches.call(Fixer.READY) and f.text == "Fake", "Fixer: started")
	var picture := Image.create_empty(32, 16, false, Image.FORMAT_RGBA8)
	picture.fill(Color8(200, 100, 0))
	for i in 3:
		var fixed: Image = await f.fix(picture)
		check(fixed != null and fixed.get_size() == Vector2i(32, 16) and fixed.get_pixel(31, 15) == Color8(55, 155, 255), "Fixer: picture %d came back" % (i + 1))
	f.works = false
	check(await f.fix(picture) == null and await reaches.call(Fixer.BROKEN), "Fixer: an end in the middle of a picture blocks nothing")
	f.start()
	await process_frame
	check(await reaches.call(Fixer.BROKEN) and f.text == "No memory", "Fixer: tells what went wrong")
	f.works = true
	f.start()
	check(await reaches.call(Fixer.READY), "Fixer: a second try")
	f.stop()
	check(f.state == Fixer.OFF and f._thread == null, "Fixer: switched off")
	f.cards = ""
	f.check()
	check(await reaches.call(Fixer.IMPOSSIBLE), "Fixer: without NVIDIA")
	f.there = false
	f.cards = "NVIDIA GeForce RTX 5070 Ti, 16303\n"
	f.check()
	check(await reaches.call(Fixer.MISSING), "Fixer: has to be loaded first")
	f.start()
	check(f.state == Fixer.MISSING, "Fixer: does not start before")
	f.free()
	var before := Image.create_empty(128, 64, false, Image.FORMAT_RGB8)
	before.fill(Color8(100, 100, 100))
	var after := before.duplicate() as Image
	after.fill_rect(Rect2i(64, 0, 64, 64), Color8(151, 100, 49))
	var tone := Repair.tone(before, after)
	check(tone.get_size() == Vector2i(2, 1) and tone.get_pixel(0, 0).r < 0.01 and absf(tone.get_pixel(1, 0).r - 0.2) < 0.01 \
			and absf(tone.get_pixel(1, 0).b + 0.2) < 0.01, "Fixer: tones are compared square by square")


## A wall of flat splats 2 m ahead, a faint veil before it and a ceiling.
func line_of_sight() -> void:
	var f := HoloFile.new()
	var add := func(p: Vector3, size: Vector3, alpha: float) -> void:
		f.positions.push_back(p)
		f.position_data.append_array([p.x, p.y, p.z, alpha])
		f.rotation_data.append_array([0.0, 0.0, 0.0, 1.0])
		f.scale_data.append_array([size.x, size.y, size.z, 0.0])
	for x in range(-10, 11):
		for y in range(0, 26):
			add.call(Vector3(x * 0.1, y * 0.1, -2.0), Vector3(0.06, 0.06, 0.001), 0.9)
			add.call(Vector3(x * 0.1, y * 0.1, -1.0), Vector3(0.06, 0.06, 0.001), 0.1)
			add.call(Vector3(x * 0.1, 2.6, -y * 0.1), Vector3(0.06, 0.001, 0.06), 0.9)
	f.chunks = [[0, f.positions.size(), AABB(Vector3(-1, 0, -2.5), Vector3(2, 2.6, 2.5)), 0]]
	var eye := Vector3(0.03, 1.6, 0)
	check(absf(f.distance_along(eye, Vector3.FORWARD) - 2.0) < 0.01, "sight: through the veil to the wall")
	var slope := Vector3(0.3, 0, -1).normalized()
	check(absf(f.distance_along(eye, slope) - 2.0 / -slope.z) < 0.02, "sight: also at an angle")
	check(f.distance_along(eye, Vector3.BACK) == INF, "sight: nothing behind")
	check(absf(f.distance_along(eye + Vector3.FORWARD * 0.5, Vector3.UP) - 1.0) < 0.01, "sight: up to the ceiling")
	check(f.distance_along(eye + Vector3.FORWARD * 0.5, Vector3.UP, 2.0) == INF, "sight: not to one that is hidden")
	check(f.core().position.x < -0.8 and f.core().end.x > 0.8 and f.core().size.x < 2.1, "sight: the middle of a scan")
	check(Tape.words(0.426) == "43 cm" and Tape.words(0.997) == "1.00 m" and Tape.words(2.5) == "2.50 m", "lengths in words")


## Cells of 0.25 m, `from` to `to` along x and one metre along z, at the height `y_of` gives for the number of the cell.
func strip(from: int, to: int, y_of: Callable) -> Array:
	var cells := []
	for x in range(from, to):
		for z in 4:
			cells.push_back([x * 0.25 + 0.125, y_of.call(x), z * 0.25 + 0.125])
	return cells


func plan(cells: Array) -> Teleport:
	var t := Teleport.new()
	t.setup({ "walk_cell": 0.25, "walkable": cells, "spawn": { "position": [0.1, 0.0, 0.1] } })
	return t


## Arcs from a hand at `hand` in all directions: how many end on a place above `y` and how many below.
func throw_all(t: Teleport, hand: Vector3, y: float) -> Array[int]:
	var count: Array[int] = [0, 0, 0]
	for yaw in 72:
		for pitch in range(-85, 86, 5):
			var d := Vector3.FORWARD.rotated(Vector3.RIGHT, deg_to_rad(pitch)).rotated(Vector3.UP, deg_to_rad(yaw * 5.0))
			var r := t.aim(hand, d)
			count[0 if not r.valid else 1 if r.hit.y > y else 2] += 1
	return count


func places_to_go() -> void:
	var old := plan(strip(0, 12, func(_x: int) -> float: return 0.0) + strip(10, 24, func(_x: int) -> float: return 2.7))
	var from := Vector3(2.6, 2.7 + 1.3, 0.5)
	var seen := throw_all(old, from, 1.0)
	print("     two storeys, old file, from the upper one: %d arcs end red, %d above, %d below" % [seen[0], seen[1], seen[2]])
	check(seen[2] > 40, "places: down from above in an old file")
	# A floor at 0.03 m, a gallery at 2.74 m over it, and a stair from the floor, 16 cm a step, up to 2.56 m.
	var stairs := strip(0, 33, func(_x: int) -> float: return 0.03) + strip(10, 24, func(_x: int) -> float: return 2.74) \
			+ strip(33, 49, func(x: int) -> float: return 0.16 * (x - 32))
	var t := plan(stairs)
	seen = throw_all(t, Vector3(4.0, 2.74 + 1.3, 0.5), 1.0)
	check(seen[2] > 40 and seen[1] > 40, "places: down from above in a new one, and still on the own floor")
	var r := t.aim(Vector3(2.0, 1.5, 0.5), Vector3.DOWN)
	check(r.valid and is_equal_approx(r.hit.y, 0.03), "places: straight down lands on the floor of the cell")
	r = t.aim(Vector3(7.0, 1.3, 0.5), Vector3(1, 0.3, 0))
	check(r.valid and r.hit.x > 8.25 and absf(r.hit.y - 0.16 * (floori(r.hit.x / 0.25) - 32)) < 0.001, "places: up a stair, on the step that was hit")
	r = t.aim(Vector3(7.0, 1.0, 0.5), Vector3(1, 0.0, 0))
	check(r.valid and r.hit.x > 8.25 and r.hit.y > 0.3, "places: into the front of a step")
	r = t.aim(Vector3(2.7, 1.5, 0.5), Vector3(0.3, -1, 0))
	check(r.valid and is_equal_approx(r.hit.y, 0.03), "places: below a gallery it lands below")
	var gap := plan(strip(0, 24, func(_x: int) -> float: return 0.0) + strip(0, 6, func(_x: int) -> float: return 2.7) \
			+ strip(11, 24, func(_x: int) -> float: return 2.7)) # nobody walked on 1.25 m of the upper floor
	var through := 0
	for x in 20: # so flat that none gets higher than 2.6 m
		r = gap.aim(Vector3(0.6 + x * 0.1, 1.3, 0.5), Vector3.RIGHT.rotated(Vector3.BACK, deg_to_rad(45)))
		through += int(r.valid and r.hit.y > 1.0)
	check(through == 0, "places: %d of 20 arcs go through the ceiling" % through)
	# From the ground onto a bench and from there onto a deck, as in a real yard. The feet are 5 cm behind on the bench.
	var yard := plan(strip(0, 8, func(_x: int) -> float: return 0.0) + strip(8, 12, func(_x: int) -> float: return 0.44)
			+ strip(12, 24, func(_x: int) -> float: return 0.87))
	var feet := 0.0
	for i in 360:
		var below := yard.follow(Vector3(0.5 + i / 72.0, feet + 1.6, 0.5), feet)
		if not is_nan(below):
			feet += Teleport.lift(below - feet, 1.0 / 72.0, 1.0 / 72.0)
	check(absf(feet - 0.87) <= Teleport.DEAD, "places: over a bench onto a deck: %.2f" % feet)
	# Floors as they are measured, a centimetre or two from cell to cell.
	var uneven := func(x: int) -> float: return 2.5 + [0.0, 0.02, -0.02, 0.01, -0.01, 0.02][x * 7 % 6]
	var storeys := plan(strip(0, 24, func(_x: int) -> float: return 0.0) + strip(0, 24, uneven))
	through = 0
	var lost := 0
	for x in 40:
		for pitch in range(30, 50):
			r = storeys.aim(Vector3(0.6 + x * 0.025, 1.3, 0.5), Vector3.RIGHT.rotated(Vector3.BACK, deg_to_rad(pitch)))
			var top := -INF # before it lands
			for i in r.points.size() - 1:
				top = maxf(top, r.points[i].y)
			through += int(r.valid and r.hit.y > 1.0 and top <= r.hit.y)
		for pitch in range(-60, 20):
			r = storeys.aim(Vector3(0.6 + x * 0.025, 3.7, 0.5), Vector3.RIGHT.rotated(Vector3.BACK, deg_to_rad(pitch)))
			lost += int(r.hit.x < 5.8 and (not r.valid or r.hit.y < 1.0))
	check(through == 0, "places: %d arcs go through an uneven ceiling" % through)
	check(lost == 0, "places: %d arcs fall through an uneven floor" % lost)
	var ramp := plan(strip(0, 40, func(x: int) -> float: return x * 0.01))
	lost = 0
	for x in 40:
		for pitch in range(-60, 20):
			r = ramp.aim(Vector3(0.6 + x * 0.025, 1.3, 0.5), Vector3.RIGHT.rotated(Vector3.BACK, deg_to_rad(pitch)))
			lost += int(r.hit.x < 9.8 and not r.valid)
	check(lost == 0, "places: %d arcs fall through a gentle ramp" % lost)
	r = t.aim(Vector3(4.0, 2.74 + 1.3, 0.5), Vector3(1, -0.2, 0))
	check(r.valid and r.hit.x > 6.0 and r.hit.y < 1.0, "places: over the railing to the floor below")
	check(not t.aim(Vector3(40.0, 1.4, 0.5), Vector3.FORWARD).valid, "places: not far outside")
	var pit := plan(strip(0, 8, func(_x: int) -> float: return 0.0) + strip(8, 32, func(_x: int) -> float: return -1.2))
	r = pit.aim(Vector3(1.0, 1.3, 0.5), Vector3(1, -0.2, 0))
	check(r.valid and r.hit.x > 2.0 and is_equal_approx(r.hit.y, -1.2), "places: a floor below 0")
	check(not pit.aim(Vector3(1.0, -1.0, 0.5), Vector3.DOWN).valid, "places: and nothing below that")
	# Where one stands
	check(t.nearest(Vector3(0.5, 0.03, 0.1), 1.0).is_equal_approx(Vector3(0.5, 0.03, 0.1)), "places: free ground is taken as it is")
	check(t.nearest(Vector3(0.6, 0.0, 1.4), 1.0).is_equal_approx(Vector3(0.625, 0.03, 0.875)), "places: otherwise the closest free one")
	check(t.nearest(Vector3(20.0, 0, 0), 1.0) == null, "places: but not far away")
	check(is_equal_approx(t.nearest(Vector3(4.0, 3.5, 0.125), 1.0).y, 2.74), "places: on the same storey")
	check(is_equal_approx(t.nearest(Vector3(9.0, 1.0, 0.5), 0.5).y, 0.64), "places: the step that is there")
	check(is_equal_approx(t.level_at(Vector3(4.0, 4.0, 0.5)), 2.74) and is_equal_approx(t.level_at(Vector3(4.0, 1.6, 0.5)), 0.03),
			"places: the floor below a place")
	check(is_equal_approx(t.level_at(Vector3(4.0, 4.0, 3.0)), 2.74) and is_equal_approx(t.level_at(Vector3(4.0, 1.6, 3.0)), 0.03),
			"places: also beside the way")
	var down: Variant = t.floor_along(Vector3(2.0, 1.6, 1.7), Vector3(0, -1, -1).normalized())
	check(down != null and absf(down.y - 0.03) < 0.001 and absf(down.z - 0.1) < 0.1, "places: the floor below the mouse")
	check(t.floor_along(Vector3(2.0, 1.6, 0.5), Vector3.UP) == null, "places: none above")
	check(is_equal_approx(t.floor_along(Vector3(4.0, 5.0, 0.5), Vector3.DOWN).y, 2.74), "places: the gallery hides the floor below it")
	check(is_equal_approx(t.floor_along(Vector3(2.0, 1.6, 0.5), Vector3(1, -0.3, 0)).y, 0.03), "places: also from a long way off")
	# Walking
	check(absf(t.follow(Vector3(9.0, 1.6, 0.5), 0.5) - 0.64) < 0.17, "walking: the floor of a stair, mixed from the cells around")
	check(is_nan(t.follow(Vector3(10.0, 1.6, 0.5), 0.0)), "walking: not up a whole stair at once")
	var table := plan(strip(0, 8, func(_x: int) -> float: return 0.0) + strip(8, 12, func(_x: int) -> float: return 0.75))
	check(is_nan(table.follow(Vector3(2.5, 1.6, 0.5), 0.0)), "walking: not up a table")
	check(is_equal_approx(table.follow(Vector3(2.5, 1.6, 0.5), 0.75), 0.75), "walking: but along it, when one is on it")
	check(is_nan(t.follow(Vector3(30.0, 1.6, 0.5), 0.0)), "walking: nothing where nobody walked")
	check(Teleport.lift(0.03, 1.0, 0.1) == 0.0 and Teleport.lift(-0.04, 1.0, 0.1) == 0.0, "walking: a few centimetres move nothing")
	check(Teleport.lift(0.4, 0.0, 0.1) == 0.0 and Teleport.lift(0.4, 0.01, 0.1) == 0.0, "walking: neither sitting still nor a swaying head moves anything")
	check(is_equal_approx(Teleport.lift(0.4, 0.1, 0.1), 0.08) and is_equal_approx(Teleport.lift(-0.4, 0.1, 0.1), -0.08), "walking: as far as the way goes")
	check(is_equal_approx(Teleport.lift(0.1, 1.0, 0.1), 0.1), "walking: and no further than the floor")
	real_stairs()
	# Imported files have no floor plan
	var none := plan([])
	r = none.aim(Vector3(1, 1.5, 1), Vector3(0, -0.5, -1))
	check(r.valid and is_equal_approx(r.hit.y, 0.0), "no plan: the whole ground level is free")
	check(none.nearest(Vector3(3, 1.0, 3), 0.5).is_equal_approx(Vector3(3, 0, 3)) and is_zero_approx(none.level_at(Vector3(3, 1.6, 3))),
			"no plan: also for a click")
	check(is_nan(none.follow(Vector3(3, 1.6, 3), 0.0)), "no plan: and the floor stays")


## Walks a stair of 16 steps down or up, and back to the middle, on real stairs or on a flat real floor. The eyes have to stay
## at the height of a person above the floor of the scan.
func real_stairs() -> void:
	for down: bool in [true, false]:
		for real: bool in [true, false]:
			var sign := -1.0 if down else 1.0
			var height := func(x: int) -> float: return sign * 0.17 * clampi(x - 8, 0, 16)
			var t := plan(strip(0, 40, height))
			var feet := 0.0
			var worst := 0.0
			var way := range(72 * 19) + range(72 * 19, 72 * 8, -1)
			for i: int in way:
				var x := 0.5 + i / 144.0 # half a metre per second
				var there: float = lerpf(height.call(floori(x / 0.25 - 0.5)), height.call(floori(x / 0.25 + 0.5)), fposmod(x / 0.25 - 0.5, 1.0))
				var head := 1.6 + 0.02 * sin(i / 72.0 * TAU * 1.8) + (there if real else 0.0)
				var below := t.follow(Vector3(x, feet + head, 0.5), feet + t.climbed)
				if is_nan(below):
					t.forget(head)
				elif not t.is_climbing(below, head, 1.0 / 144.0, 1.0 / 72.0):
					feet += Teleport.lift(below - feet - t.climbed, 1.0 / 144.0, 1.0 / 72.0)
				worst = maxf(worst, absf(feet + head - there - 1.6))
			check(worst < 0.2, "walking: %s stairs %s and back, the eyes are at most %.2f m off" % ["real" if real else "flat floor,", "down" if down else "up", worst])
			if not real:
				t.forget(1.6)
				check(t.climbed == 0.0, "walking: and a jump forgets what was counted wrongly")
	var t := plan(strip(0, 40, func(_x: int) -> float: return 0.0))
	for i in 144:
		t.is_climbing(0.0, 1.6 - 0.5 * minf(i / 72.0, 1.0), 0.005, 1.0 / 72.0)
	check(t.climbed == 0.0, "walking: sitting down is not a stair")
	# Upstairs in the place itself. The first steps on the ground tell how tall somebody is.
	var upstairs := func(by: float) -> Teleport:
		var u := plan(strip(0, 4, func(_x: int) -> float: return 0.0))
		for i in 72:
			u.is_climbing(0.0, 1.6, 0.01, 1.0 / 72.0)
		for i in 144:
			u.is_climbing(by * i / 143.0, 1.6 + by * i / 143.0, 0.01, 1.0 / 72.0)
		return u
	var u: Teleport = upstairs.call(2.7)
	check(absf(u.climbed - 2.7) < 0.15, "walking: upstairs %.2f m" % u.climbed)
	for i in 216:
		u.is_climbing(2.7, 3.7, 0.01, 1.0 / 72.0)
	check(absf(u.climbed - 2.7) < 0.15, "walking: and still there when crouching: %.2f m" % u.climbed)
	u.forget(1.62)
	check(u.climbed == 0.0, "walking: back on the ground after going down with the menu open")
	u.forget(4.3)
	check(absf(u.climbed - 2.7) < 0.01, "walking: and up again")
	u = upstairs.call(0.5)
	u.forget(2.1)
	check(absf(u.climbed - 0.5) < 0.15, "walking: a jump from the third step keeps the height of the eyes: %.2f m" % u.climbed)
	u = upstairs.call(0.0)
	u.forget(1.1)
	check(u.climbed == 0.0, "walking: a jump while sitting changes nothing")


## Standing still gives one photo, a full turn on the spot about 24, a walk one per step.
func photo_choice() -> void:
	var taken: Array[Transform3D] = []
	var shoot := func(t: Transform3D) -> void:
		if Recorder.is_new(t, taken):
			taken.push_back(t)
	for i in 200:
		shoot.call(Transform3D(Basis.IDENTITY.rotated(Vector3.UP, 0.02 * sin(i)), Vector3(0.01 * cos(i), 1.6, 0)))
	check(taken.size() == 1, "standing still: %d photo" % taken.size())
	for i in 1440:
		shoot.call(Transform3D(Basis(Vector3.UP, deg_to_rad(i * 0.5)), Vector3(0, 1.6, 0)))
	check(taken.size() >= 22 and taken.size() <= 25, "turning around twice: %d photos" % taken.size())
	taken.clear()
	for i in 400:
		shoot.call(Transform3D(Basis.IDENTITY, Vector3(i * 0.01, 1.6, 0)))
	check(taken.size() >= 14 and taken.size() <= 17, "walking 4 m: %d photos" % taken.size())
	check(Recorder.is_worth(1.0, 0) and Recorder.is_worth(0.6, 100) and not Recorder.is_worth(0.6, 5)
			and not Recorder.is_worth(0.3, 1000), "unfinished spots bring a photo forward, but not without moving")


## Pose of a head that turns and walks steadily, `t` in seconds.
static func moving(degrees: float, speed: float, t: float) -> Transform3D:
	return Transform3D(Basis(Vector3.UP, deg_to_rad(degrees * t)), Vector3(speed * t, 1.6, 0))


## Sees a wall 2 m away and takes in one photo for each pose. With a hand, something close covers a part.
func look_at_wall(c: Coverage, first: int, poses: Array, hand := false) -> void:
	const SIZE := 320
	for i in poses.size():
		var pose: Transform3D = poses[i]
		var data := PackedByteArray()
		data.resize(SIZE * SIZE * 2)
		for y in SIZE:
			for x in SIZE:
				var ray := pose.basis * Vector3((x + 0.5) / SIZE * 2.0 - 1.0, 1.0 - (y + 0.5) / SIZE * 2.0, -1.0)
				var far := (-2.0 - pose.origin.z) / ray.z if ray.z < -0.1 else 0.0
				if hand and maxi(absi(x - SIZE / 2), absi(y - SIZE / 2)) < 60:
					far = 0.8
				data.encode_u16((y * SIZE + x) * 2, clampi(int(far * 1000.0), 0, 65535))
		# The photo may be ready before or after the depth map.
		if i % 2 == 0:
			c.add_photo(first + i, pose, Vector2(0.74, 0.74))
		c.add_depth(first + i, pose, [-1.0, 1.0, 1.0, -1.0], Vector2i(SIZE, SIZE), data)
		if i % 2 == 1:
			c.add_photo(first + i, pose, Vector2(0.74, 0.74))
	while c._task != -1 or not c._queue.is_empty():
		await process_frame


func coverage() -> void:
	var c := Coverage.new()
	root.add_child(c)
	var at := func(x: float, degrees := 0.0) -> Transform3D:
		return Transform3D(Basis(Vector3.UP, deg_to_rad(degrees)), Vector3(x, 1.6, 0))
	var states := func() -> Array:
		var n := [0, 0, 0, 0]
		for cell: Coverage.Cell in c._cells.values():
			n[cell.state] += 1
		return n
	await look_at_wall(c, 0, [at.call(0.0)])
	var once: Array = states.call()
	# 3 x 3 m of wall in view
	check(once[1] > 300 and once[1] < 450 and c.cells() == once[1] and c.share() == 0.0, "one photo: %d spots, all seen once" % once[1])
	check(c._shown == c.cells() and c._dots.multimesh.visible_instance_count == c._shown, "each one gets a dot")
	check(c._cells.values().all(func(cell: Coverage.Cell) -> bool:
		return absf(cell.position.z + 2.0) < 0.01 and cell.normal.z > 0.99), "which lies on the wall")
	await look_at_wall(c, 1, [at.call(0.0, 4.0), at.call(0.0, -4.0), at.call(0.0, 8.0), at.call(0.0, -8.0)])
	check(states.call()[2] > 300 and c.share() == 0.0, "turning on the spot finishes nothing")
	c.look(at.call(0.0))
	c._look_in = 0.0
	await look_at_wall(c, 5, [])
	await process_frame
	await look_at_wall(c, 5, [])
	check(c.in_view() > 200 and c.wanted() == 0, "nor does it ask for photos")
	c.look(at.call(0.5))
	c._look_in = 0.0
	await process_frame
	await look_at_wall(c, 5, [])
	check(c.wanted() > 200, "another one from the side would help %d spots" % c.wanted())
	var walk := range(1, 9).map(func(i: int) -> Transform3D: return at.call(i * 0.25))
	await look_at_wall(c, 5, walk)
	check(c.share() > 0.5 and c.share() < 1.0, "walking past it finishes %d%% of all spots" % (c.share() * 100))
	c.add_depth(20, at.call(5.0), [-1.0, 1.0, 1.0, -1.0], Vector2i(320, 320), PackedByteArray())
	c.add_depth(30, at.call(5.0), [-1.0, 1.0, 1.0, -1.0], Vector2i(320, 320), PackedByteArray())
	check(c._maps.keys() == [30], "depth maps of photos that were thrown away are forgotten")
	c.clear()
	check(c.cells() == 0 and c.share() == 0.0 and c._dots.multimesh.visible_instance_count == 0, "a new recording starts empty")
	await look_at_wall(c, 0, [at.call(0.0)], true)
	var near := func() -> int:
		return c._cells.values().filter(func(cell: Coverage.Cell) -> bool: return cell.position.z > -1.0).size()
	var hands: int = near.call()
	await look_at_wall(c, 1, [at.call(0.0), at.call(0.05)])
	check(hands > 5 and near.call() == 0, "a hand leaves no spots behind")
	c.free()


## Looks around at one place and leaves out a part, as happens in real recordings.
func directions() -> void:
	var d := Directions.new()
	var reach := Vector2(0.7, 0.7)
	var stand := Vector3(1.0, 1.6, -2.0)
	var look := func(turn: float, tilt: float) -> Transform3D:
		return Transform3D(Basis(Vector3.UP, deg_to_rad(turn)) * Basis(Vector3.RIGHT, deg_to_rad(tilt)), stand)
	var ahead: Transform3D = look.call(0.0, 0.0)
	var wait := func(head: Transform3D) -> void:
		for i in 2 * Directions.TURNS * Directions.TILTS.size():
			d.update(head)
	check(d.missing() == 0.0, "directions: nothing is claimed before the first round")
	d.add_photo(0, ahead, reach)
	d.add_photo(0, look.call(180.0, 0.0), reach)
	check(d._photos.size() == 1, "directions: left and right count as one photo")
	wait.call(ahead)
	check(d.missing() > 0.7 and not d.points_somewhere(), "directions: at the start nothing is shown")
	var n := 1
	for turn in range(0, 360, 20):
		for tilt: int in [-30, 0, 30]:
			if turn < 200 or turn > 300: # never to the right
				d.add_photo(n, look.call(turn, tilt), reach)
				n += 1
	wait.call(ahead)
	check(d.points_somewhere() and d.missing() > 0.05 and d.missing() < 0.3, "directions: a missing part is found (%.2f)" % d.missing())
	var to: Vector3 = d._target - stand if d.points_somewhere() else Vector3.ZERO
	check(to.normalized().x > 0.8, "directions: it is on the right (%s)" % to)
	check(d._ring.visible and d._arrow.visible, "directions: ring and arrow are shown")
	var arrow := ahead.affine_inverse() * d._arrow.transform
	check(arrow.origin.x > 0.1 and arrow.basis.x.x > 0.9, "directions: the arrow is at the right edge and points right")
	d.update(look.call(-90.0, 0.0))
	check(d._ring.visible and not d._arrow.visible, "directions: no arrow when the ring is in view")
	for tilt: int in [-30, 0, 30]:
		for turn: int in [-60, -90, -120, -150]:
			d.add_photo(n, look.call(turn, tilt), reach)
			n += 1
	wait.call(ahead)
	check(not d.points_somewhere() and not d._ring.visible and d.missing() == 0.0, "directions: gone after looking there (%.2f)" % d.missing())
	check(absf(Directions.side(ahead, stand + Vector3(-1, 0, 0))) > 3.0, "directions: left is left")
	check(absf(Directions.side(ahead, stand + Vector3(0, 1, -1)) - PI / 2) < 0.01, "directions: up is up")
	check(absf(Directions.side(ahead, stand + Vector3(0.1, 3, 1))) < 0.01, "directions: behind the back is always a side")
	d.clear()
	check(not d.points_somewhere() and d.missing() == 0.0, "directions: empty again for the next recording")
	d.free()


## Real recordings show whether the display keeps up and fills at a sensible pace.
func replay(folder: String) -> void:
	var c := Coverage.new()
	var photos := {}
	var depths := {}
	for line in FileAccess.get_file_as_string(folder + "/frames.jsonl").split("\n", false):
		var m: Dictionary = JSON.parse_string(line)
		(photos if m.type == "image" else depths).get_or_add(Recorder._number(m.file), m)
	var pose := func(m: Dictionary) -> Transform3D:
		return Transform3D(Basis(Quaternion(m.rot[0], m.rot[1], m.rot[2], m.rot[3]).normalized()), Vector3(m.pos[0], m.pos[1], m.pos[2]))
	var times := []
	for n: int in photos:
		if not depths.has(n):
			continue
		var p: Dictionary = photos[n]
		var d: Dictionary = depths[n]
		c._clock = (p.t_ns - photos.values()[0].t_ns) / 1e9
		c.add_photo(n, pose.call(p), Vector2(p.w / p.fx, p.h / p.fy) / 2.0)
		c.add_depth(n, pose.call(d), d.tan, Vector2i(d.w, d.h), FileAccess.get_file_as_bytes(folder + "/" + d.file))
		var start := Time.get_ticks_usec()
		c._sort_in(c._maps[n], c._photos[n][0], c._photos[n][1])
		times.push_back((Time.get_ticks_usec() - start) / 1000.0)
		c._take_over()
		c._look_around(pose.call(p))
		c._take_over()
		if n % 20 == 0 or n == photos.keys()[-1]:
			print("%3.0f s, photo %3d: %4d spots, %2d%% done, %3d unfinished in view, %3d of them gain from a photo here" % [
					c._clock, n, c.cells(), c.share() * 100, c.in_view(), c.wanted()])
	times.sort()
	check(times[times.size() / 2] < 100.0, "sorting in a depth map takes %.0f ms, at most %.0f ms" % [times[times.size() / 2], times[-1]])
	c.free()


## Two cameras that look slightly past each other, as in the headset, with the head tilted.
func stereo() -> void:
	var head := Transform3D(Basis.from_euler(Vector3(-0.3, 1.1, 0.25)), Vector3(1, 1.5, -2))
	var cams: Array[Transform3D] = []
	var frames: Array[Dictionary] = []
	for i in 2:
		var side := -1.0 if i == 0 else 1.0
		var cam := head * Transform3D(Basis.from_euler(Vector3(0.02 * side, -0.05 * side, 0.015 * side)), Vector3(0.032 * side, 0, 0))
		var q := cam.basis.get_rotation_quaternion()
		cams.push_back(cam)
		frames.push_back({ "w": 1728, "h": 1728, "fx": 1169.0, "fy": 1169.0, "cx": 865.0, "cy": 860.0,
				"pos": [cam.origin.x, cam.origin.y, cam.origin.z], "rot": [q.x, q.y, q.z, q.w] })
	var view := StereoPhoto.arrange(frames[0], frames[1], 1.5)
	var common: Basis = cams[0].basis * view.turns[0]
	var apart := [] # how far right of the left eye's picture the right eye sees a point
	for depth: float in [0.5, 1.0, 5.0]:
		var point := head * Vector3(0.1, 0.05, -depth)
		var seen: Array[Vector2] = []
		for i in 2:
			var d := common.inverse() * (point - cams[i].origin)
			var c := cams[i].affine_inverse() * point
			var direct := Vector2(865.0 - 1169.0 * c.x / c.z, 860.0 + 1169.0 * c.y / c.z) / 1728.0
			check(StereoPhoto.place(view, i, d).distance_to(direct) < 1e-4, "point %.1f m away found in photo %d" % [depth, i])
			seen.push_back(Vector2(d.x, d.y) / -d.z - Vector2(view.shift if i == 0 else -view.shift, 0))
		check(absf(seen[0].y - seen[1].y) < 0.003, "both eyes see it at the same height")
		apart.push_back(seen[1].x - seen[0].x)
	check(apart[0] < -0.03 and absf(apart[1]) < 0.003 and apart[2] > 0.03, "near things come forward, far ones lie behind: %s" % [apart])
	check(view.half.x > 0.5, "most of the photo is shown: %s" % view.half)
	var corners := StereoPhoto.corners(view, view.half)
	check(corners.size() == 8 and corners[0].x < corners[1].x and corners[0].y < corners[3].y, "corners start at the top left")
	# StereoWindow.kt draws with these corners alone, so the rest of the picture has to follow from them.
	for i in 2:
		var ray := Vector3(0.1 * view.half.x + (view.shift if i == 0 else -view.shift), 0.4 * view.half.y, -1.0)
		var s := 4 * i
		check(from_corners(corners.slice(s, s + 4), Vector2(0.55, 0.3)).distance_to(StereoPhoto.place(view, i, ray)) < 1e-4,
				"corners alone turn photo %d the same way" % i)
	frames[1].pos = frames[0].pos
	check(StereoPhoto.arrange(frames[0], frames[1], 1.5).is_empty(), "no 3D without two places")


## Place `at` (0 to 1) of a picture whose corners show the given places, in perspective.
func from_corners(c: PackedVector2Array, at: Vector2) -> Vector2:
	var d1 := c[1] - c[2]
	var d2 := c[3] - c[2]
	var d3 := c[0] - c[1] + c[2] - c[3]
	var g := d3.cross(d2) / d1.cross(d2)
	var h := d1.cross(d3) / d1.cross(d2)
	var a := c[1] - c[0] + g * c[1]
	var b := c[3] - c[0] + h * c[3]
	return (a * at.x + b * at.y + c[0]) / (g * at.x + h * at.y + 1.0)


func blur() -> void:
	var start := moving(0, 0, 0)
	# 10 degrees per second for 10 ms are 0.1 degrees, with 870 pixels per radian.
	var px := Recorder.smear(start, moving(10, 0, 0.05), 0.05, 0.01) * 1280
	check(absf(px - 1.52) < 0.02, "turning smears %.2f pixels" % px)
	px = Recorder.smear(start, moving(0, 0.3, 0.05), 0.05, 0.01) * 1280
	check(absf(px - 1.74) < 0.02, "walking smears %.2f pixels" % px)
	var steady := func(degrees: float, speed: float, exposure: float) -> bool:
		return Recorder.is_steady(start, moving(degrees, speed, 0.05), 0.05, exposure)
	check(steady.call(12, 0, 0.01) and not steady.call(12, 0, 0.016), "dark rooms need a calmer head")
	check(not steady.call(25, 0, 0.001) and not steady.call(0, 0.5, 0.001), "fast movement never counts as steady")
	var turning := moving(28, 0, 0.05)
	check(not Recorder.is_steady(start, turning, 0.05, 0.006, Recorder.slack(1.1))
			and Recorder.is_steady(start, turning, 0.05, 0.006, Recorder.slack(1.5)), "a gap allows turning at a normal pace")
	check(not Recorder.is_steady(start, moving(45, 0, 0.05), 0.05, 0.006, Recorder.slack(INF)), "but no hasty turning")


## A calm photo gets the pose of the middle of its exposure, a blurred one disappears.
func photo_index() -> void:
	var r := HeadsetRecorder.new()
	r._logged = true
	r.folder = "user://test"
	DirAccess.make_dir_recursive_absolute("user://test/images")
	r._index = FileAccess.open("user://test/frames.jsonl", FileAccess.WRITE)
	var zero := 1234567890123456789
	var shoot := func(name_: String, at: int, more: Dictionary) -> void:
		var f := FileAccess.open("user://test/images/%s.jpg" % name_, FileAccess.WRITE)
		f.store_8(0)
		f.close()
		var m := { "file": "images/%s.jpg" % name_, "cam": "left", "w": 1280, "h": 1280, "fx": 870.0, "fy": 870.0,
				"cx": 640.0, "cy": 640.0, "lens_pos": [0, 0, 0], "lens_rot": [1, 0, 0, 0] }
		m.merge(more)
		# As the plugin writes it: exact whole numbers, time since boot running ahead of the monotonic one.
		r._on_image("%s,\"t_ns\":%d,\"elapsed\":%d,\"mono\":%d}" % [
				JSON.stringify(m).left(-1), at + 7_000_000_000, at + 7_030_000_000, at + 30_000_000])
	var remember := func(degrees: float) -> void:
		r._times.clear()
		r._poses.clear()
		for i in 60:
			r._times.push_back(zero + i * 10_000_000)
			r._poses.push_back(moving(degrees, 0, i * 0.01))
	var known := { "exposure_ns": 12_000_000, "iso": 400, "skew_ns": 4_000_000, "distortion": [0.1, 0, 0, 0, 0] }
	remember.call(5.0)
	shoot.call("calm", zero + 200_000_000, known)
	shoot.call("plain", zero + 300_000_000, {})
	remember.call(30.0)
	shoot.call("fast", zero + 200_000_000, known)
	shoot.call("lost", zero + 900_000_000, known)
	r._index.close()
	var lines := FileAccess.get_file_as_string("user://test/frames.jsonl").split("\n", false)
	check(lines.size() == 2 and r.images == 2 and r._taken.size() == 2, "two of four photos are kept: %d" % lines.size())
	check(FileAccess.file_exists("user://test/images/calm.jpg") and not FileAccess.file_exists("user://test/images/fast.jpg")
			and not FileAccess.file_exists("user://test/images/lost.jpg"), "the others are deleted")
	check(r._blurred > 0.0 and is_equal_approx(r._exposure, 0.012), "blur is reported")
	depth_sensor()
	light()
	check(Recorder._number("images/000012_left.jpg") == 12 and Recorder._number("depth/000012.bin") == 12, "photo and depth map find each other")
	check(lines[0].contains("\"t_ns\":%d}" % (zero + 208_000_000)), "time of the middle of the exposure")
	check(r._taken[0].basis.get_rotation_quaternion().angle_to(moving(5, 0, 0.208).basis.get_rotation_quaternion()) < 1e-4, "pose of the same moment")
	var first: Dictionary = JSON.parse_string(lines[0])
	var second: Dictionary = JSON.parse_string(lines[1])
	check(first.exposure_ns == 12_000_000 and first.iso == 400 and first.skew_ns == 4_000_000 and first.distortion.size() == 5
			and not second.has("exposure_ns") and not second.has("distortion"), "values of the photo, only if known")
	r.free()


## The headset refuses the first starts, or the sensor is on but sends nothing.
class FakeSensor:
	var refuses := 0 # starts that fail
	var silent := 0 # starts without a depth map
	var starts := 0
	var on := false

	func is_environment_depth_started() -> bool:
		return on

	func start_environment_depth() -> void:
		starts += 1
		on = starts > refuses

	func stop_environment_depth() -> void:
		on = false


class FakeRecorder:
	extends HeadsetRecorder

	func _read_depth(number: int, t: int) -> void:
		_unpacking += 1
		if _depth.starts > _depth.silent:
			_depth_done("depth/%06d.bin" % number, t, Transform3D.IDENTITY, { "w": 1, "h": 1, "tan": [-1, 1, 1, -1] }, PackedByteArray([0, 0]))
		else:
			_depth_none()


func depth_sensor() -> void:
	for how: Array in [["at once", 0, 0, 0.0], ["after a refused start", 1, 0, 1.0], ["after two silent starts", 0, 2, 4.0], ["never", 0, 999, 99.0]]:
		var r := FakeRecorder.new()
		r.folder = "user://test"
		r._index = FileAccess.open("user://test/depth.jsonl", FileAccess.WRITE)
		r._depth = FakeSensor.new()
		r._depth.refuses = how[1]
		r._depth.silent = how[2]
		r._depth.start_environment_depth()
		check(not r.waits_for_depth(), "a recording begins with a photo")
		r._ask_for_depth(0, 1)
		check(r.waits_for_depth() == (how[3] > 0.0), "and waits for the first depth map")
		var seconds := 0.0
		while r.waits_for_depth():
			r._check_depth(0.05, 1)
			seconds += 0.05
		if how[0] == "never":
			check(r.lacks_depth() and r.depths == 0 and seconds < 10.0, "without an answer it goes on after %.1f s and says so" % seconds)
			r._depth.silent = 0
			while r.depths == 0 and seconds < 20.0:
				r._check_depth(0.05, 1)
				seconds += 0.05
		check(r.depths == 1 and not r.lacks_depth() and r._depth_due < 0.0 and seconds <= how[3],
				"depth %s: %d starts, %.1f s" % [how[0], r._depth.starts, seconds])
		for i in 100:
			r._check_depth(0.05, 1)
		check(r.depths == 1 and r._depth.on, "nobody asks for more than one per photo")
		r._index.close()
		r.free()


func light() -> void:
	# ISO and milliseconds of recordings: daylight, evening with a ceiling lamp, evening with less than that.
	for how: Array in [[300, 5.8, false], [1310, 5.8, false], [1750, 6.3, true], [2060, 9.1, true], [0, 10.0, false]]:
		var r := HeadsetRecorder.new()
		for i in Recorder.LIGHT_PHOTOS - 1:
			r._measure_light(how[0], how[1] / 1000.0)
		check(r._light_hint == 0.0, "no hint before a few photos")
		r._measure_light(how[0], how[1] / 1000.0)
		check(r.is_dark() == how[2] and (r._light_hint > 0.0) == how[2], "ISO %d at %.1f ms is %s" % [how[0], how[1], "dark" if how[2] else "fine"])
		r.free()
