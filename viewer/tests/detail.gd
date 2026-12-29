extends SceneTree
## godot --headless --path viewer --script tests/detail.gd -- --headset-ui
## How many splats are shown: what is loaded from a file, what Automatic does with frame rates that are made up, and changing
## all that while a scan is open. Without --headset-ui the last part is left out.

const FOLDER := "user://test-detail"
const LEVELS: Array[int] = [2, 4, 8]

var failed := false


func _initialize() -> void:
	_run.call_deferred()


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func _run() -> void:
	DirAccess.make_dir_recursive_absolute(FOLDER)
	versions()
	too_slow()
	fast()
	disturbed()
	other_scans()
	settings()
	if OS.get_cmdline_user_args().has("--headset-ui"):
		await room()
	else:
		print("     without -- --headset-ui: nothing about the room")
	for f in DirAccess.get_files_at(FOLDER):
		DirAccess.remove_absolute(FOLDER.path_join(f))
	DirAccess.remove_absolute(FOLDER)
	quit(int(failed))


# --- files


## A chunk of splats that are all alike. Their colour tells from which version they are.
func chunk(count: int, red: int) -> PackedByteArray:
	var d := "HSP1".to_ascii_buffer()
	d.resize(HoloFile.HEADER)
	d.encode_u32(4, count)
	for i in 3:
		d.encode_float(20 + i * 4, 1.0)
	d.encode_float(32, -5.0)
	d.encode_float(36, -4.0)
	var one := PackedByteArray()
	one.resize(HoloFile.RECORD)
	one[12] = red
	one[15] = 200
	var all := one.duplicate()
	while all.size() < count * HoloFile.RECORD:
		all.append_array(all)
	return d + all.slice(0, count * HoloFile.RECORD)


## A scan of two chunks with `full` splats. `lite`: 0 for none.
func scan(name_: String, full: int, lite: int, levels: bool) -> String:
	var path := FOLDER.path_join(name_ + ".holo")
	var zip := ZIPPacker.new()
	zip.compression_level = ZIPPacker.COMPRESSION_NONE
	zip.open(path)
	var add := func(file: String, d: PackedByteArray) -> void:
		zip.start_file(file)
		zip.write_file(d)
		zip.close_file()
	var m := { "format": "holoflat", "version": 1, "title": name_, "kind": "room", "created_unix": 0, "splat_count": full,
			"min": [0, 0, 0], "max": [1, 1, 1], "spawn": { "position": [0.5, 0, 0.5], "yaw": 0.3 }, "walk_cell": 0.25, "walkable": [], "chunks": [] }
	if lite > 0:
		m.lite = { "splat_count": lite, "chunks": [] }
	for i in 2:
		var part := { "file": "splats/%05d.hsp" % i, "count": full / 2, "min": [0, 0, 0], "max": [1, 1, 1] }
		add.call(part.file, chunk(full / 2, 1))
		if levels:
			part.levels = []
			for n in LEVELS.size():
				var l := { "file": "levels/%d/%05d.hsp" % [n + 1, i], "count": full / 2 / LEVELS[n] }
				add.call(l.file, chunk(l.count, 11 + n))
				part.levels.push_back(l)
		m.chunks.push_back(part)
		if lite > 0:
			var l := { "file": "lite/%05d.hsp" % i, "count": lite / 2, "min": [0, 0, 0], "max": [1, 1, 1] }
			add.call(l.file, chunk(lite / 2, 2))
			m.lite.chunks.push_back(l)
	add.call("manifest.json", JSON.stringify(m).to_utf8_buffer())
	zip.close()
	return path


func versions() -> void:
	const RED := { "full": 1, "lite": 2, "level 1": 11, "level 2": 12, "level 3": 13 }
	var all := scan("all", 1600, 320, true) # levels of 800, 400 and 200
	var close := scan("close", 1920, 320, true) # 960, 480 and 240: the second is just 1.5 times lite
	var lite := scan("lite", 1600, 320, false)
	var levels := scan("levels", 1600, 0, true)
	var plain := scan("plain", 1600, 0, false)
	var little := scan("little", 400, 320, false)
	for t: Array in [
			[all, 0, "full", 1600], [all, 1 << 30, "full", 1600], [all, 1600, "full", 1600],
			[all, 1599, "level 1", 800], [all, 800, "level 1", 800],
			[all, 799, "lite", 320], [all, 400, "lite", 320], [all, 320, "lite", 320], # 400 merged ones are not better
			[all, 319, "level 3", 200], [all, 200, "level 3", 200], [all, 100, "level 3", 100],
			[close, 500, "level 2", 480], [close, 479, "lite", 320],
			[lite, 1599, "lite", 320], [lite, 100, "lite", 100], [lite, 0, "full", 1600],
			[levels, 799, "level 2", 400], [levels, 320, "level 3", 200], [levels, 20, "level 3", 20],
			[plain, 5000, "full", 1600], [plain, 800, "full", 800],
			[little, 400, "full", 400], [little, 399, "lite", 320]]:
		var f := HoloFile.load_file(t[0], t[1])
		var name_: String = t[0].get_file().get_basename()
		check(f.error == "" and f.version.name == t[2] and f.positions.size() == t[3] and f.color_data[0] == RED[t[2]] and f.color_data[-4] == RED[t[2]],
				"%s: %d of %d splats for %d, from %s %s" % [name_, f.positions.size(), f.manifest.splat_count, t[1], f.version.name, f.error])
	check(HoloFile.offers(HoloFile.about(all)) == ([200, 320, 800, 1600] as Array[int]), "all: what makes a difference")
	check(HoloFile.offers(HoloFile.about(levels)) == ([200, 400, 800, 1600] as Array[int]), "levels: what makes a difference")
	check(HoloFile.offers(HoloFile.about(plain)) == ([1600] as Array[int]), "plain: there is only one")
	check(HoloFile.about(FOLDER.path_join("none.holo")).is_empty(), "nothing about a file that is not there")
	var f := HoloFile.new()
	f.stopped = true
	f.read(all, 0)
	check(f.error != "" and f.positions.is_empty(), "reading can be stopped")


# --- Automatic


## Lets a headset that draws `limit` splats just smoothly show a scan for a while. Returns every number it went to.
## `disturb` makes another frame rate of the one it would reach, from that and the time in seconds.
func show_for(a: Automatic, minutes: int, limit: int, disturb := Callable()) -> Array:
	var went := []
	for s in minutes * 60:
		var fps := 72.0 * minf(1.0, float(limit) / a.budget)
		if disturb.is_valid():
			fps = disturb.call(fps, s)
		if a.feed(1.0, fps, 72.0):
			went.push_back(a.budget)
	return went


const LARGE: Array[int] = [125_000, 250_000, 500_000, 1_000_000]


func too_slow() -> void:
	var a := Automatic.new(LARGE)
	check(a.budget == 250_000, "starts with %d" % a.budget)
	var seconds := 0
	while a.budget == 250_000 and seconds < 100:
		a.feed(1.0, 40.0, 72.0)
		seconds += 1
	check(a.budget == 125_000 and seconds == 6, "too slow: %d after %d seconds, the first 3 do not count" % [a.budget, seconds])
	check(show_for(a, 120, 200_000) == [], "and never back in two hours")
	check(show_for(Automatic.new(LARGE), 60, 10_000) == [125_000, 100_000], "far too slow: down to the least, and no further")


func fast() -> void:
	var a := Automatic.new(LARGE)
	check(show_for(a, 60, 9_000_000) == [500_000, 1_000_000], "fast: up to everything there is")
	a = Automatic.new(LARGE)
	check(show_for(a, 120, 460_000) == [500_000, 1_000_000, 500_000], "in between: tries more, goes back and stays there")
	a = Automatic.new(LARGE)
	check(show_for(a, 120, 400_000) == [500_000, 250_000], "the same a little slower")
	check(a.known() == { "start": 250_000, "too_much": 500_000 }, "and knows why")
	var again := Automatic.new(LARGE, a.known())
	check(again.budget == 250_000 and show_for(again, 120, 9_000_000) == [], "the next time it does not even try")
	var gap: Array[int] = [200_000, 1_000_000]
	check(show_for(Automatic.new(gap), 60, 9_000_000) == [], "five times as many at once are too risky")


func disturbed() -> void:
	var stutter := func(fps: float, s: int) -> float: return 30.0 if s % 15 < 2 else fps
	var a := Automatic.new(LARGE)
	check(show_for(a, 60, 9_000_000, stutter) == [], "a short stutter now and then changes nothing")
	var once := func(fps: float, s: int) -> float: return 20.0 if s in [10, 11] else fps
	a = Automatic.new(LARGE)
	check(show_for(a, 60, 9_000_000, once) == [500_000, 1_000_000], "one alone only delays")
	a = Automatic.new(LARGE) # before the function, which keeps the one it finds
	var swing := func(fps: float, s: int) -> float: return fps if s % 2 == 0 else minf(fps, 72.0 * 150_000 / a.budget)
	check(show_for(a, 120, 9_000_000, swing) == [125_000], "juddering every other second: fewer, and then rest")
	var close := func(fps: float, s: int) -> float: return fps * (1.06 if s % 4 < 2 else 0.94)
	for limit in range(100_000, 1_200_000, 50_000):
		a = Automatic.new(LARGE)
		var went := show_for(a, 60, limit, close)
		var later := show_for(a, 120, limit, close)
		if went.size() > 3 or later != []:
			check(false, "a headset for %d splats swings: %s, then %s" % [limit, went, later])
			return
	check(true, "comes to rest on every headset")
	a = Automatic.new(LARGE)
	for i in 1000:
		if i % 5 == 0:
			a.wait() # a menu, for example
		a.feed(1.0, 25.0, 72.0)
	check(a.budget == 250_000, "the time around menus does not count")


func other_scans() -> void:
	var known := { "start": 250_000, "too_much": 500_000 }
	var near: Array[int] = [120_000, 240_000, 480_000]
	check(show_for(Automatic.new(near, known), 60, 9_000_000) == [], "480,000 are not tried if 500,000 were too much")
	var free: Array[int] = [110_000, 220_000, 440_000]
	check(show_for(Automatic.new(free, known), 60, 9_000_000) == [440_000], "but 440,000 are")
	var little: Array[int] = [187_000]
	var a := Automatic.new(little, { "start": 500_000, "too_much": 0 })
	check(a.budget == 187_000 and show_for(a, 60, 9_000_000) == [] and a.known().start == 500_000, "a small scan is shown whole and changes nothing")
	check(Automatic.new([1_000_000] as Array[int]).budget == 300_000, "without other versions some of 1,000,000 are left out")
	check(Automatic.new([] as Array[int]).budget == 300_000, "300,000 as long as nothing is known")
	check(Automatic.new(LARGE, { "start": "many" }).budget == 250_000, "strange knowledge does no harm")


# --- settings


func settings() -> void:
	var file := FOLDER.path_join("headset.cfg")
	var window := Settings.new(file)
	var in_room := Settings.new(file)
	in_room.put("automatic", { "room": { "start": 250_000, "too_much": 500_000 } })
	in_room.save()
	window.put("headset_splats", 500_000)
	window.save()
	in_room.put("follow_floor", false)
	in_room.save()
	var s := Settings.new(file)
	check(s.of("headset_splats") == 500_000 and s.of("follow_floor") == false and s.of("automatic").room.too_much == 500_000,
			"the window and the room do not undo each other's settings")
	s.put("headset_splats", -1)
	s.save()
	in_room.read()
	check(in_room.of("headset_splats") == -1 and in_room.of("follow_floor") == false, "and see them after reading again")
	s.put("headset_splats", 123)
	check(s.of("headset_splats") == -1, "only numbers there are to choose")
	FileAccess.open(file, FileAccess.WRITE).store_string("[viewer]\nautomatic=5\nheadset_splats=\"all\"\n")
	s = Settings.new(file)
	check(s.of("automatic") == {} and s.of("headset_splats") == -1, "a strange file does no harm")


# --- the room


func room() -> void:
	var big := scan("big", 400_000, 100_000, true) # levels of 200,000, 100,000 and 50,000
	var other := scan("other", 2000, 0, false)
	var main: Node = load("res://main.tscn").instantiate()
	root.add_child(main)
	main.choices._file = "" # leaves the settings of this PC alone
	main.choices.put("headset_splats", -1)
	main.choices.put("automatic", {})
	await create_timer(1.3).timeout # the first page
	await main.open(big)
	check(main.cloud.version.name == "level 1" and main.detail.automatic.budget == 200_000, "opens with Automatic: %s" % main.cloud.version.name)
	await until(func() -> bool: return main.cloud.has_order)
	main.stand_at(Vector3(3, 0.5, -2))
	main.turn(0.7)
	var place: Transform3D = main.camera.global_transform
	main.meeting = Meeting.new()
	main.add_child(main.meeting)
	var meeting: Meeting = main.meeting

	# By itself, as if the headset were fast enough.
	var gaps := [0]
	process_frame.connect(func() -> void:
		var shown: Array = main.get_children().filter(func(n: Node) -> bool: return n is SplatCloud and n.visible and n.has_order and not n.is_queued_for_deletion())
		if shown.size() != 1 and not main.passthrough and not main._loading:
			gaps[0] += 1)
	for i in 30:
		main.detail.take(1.0, 72.0, 72.0)
	check(main._changing and main.cloud.version.name == "level 1", "the old splats stay while more are loaded")
	await until(func() -> bool: return not main._changing)
	check(main.cloud.version.name == "full" and main.cloud.has_order, "then all are shown")
	check(main.choices.of("automatic").room == { "start": 300_000, "too_much": 0 }, "what is known is kept")
	for i in 8:
		main.detail.take(1.0, 30.0, 72.0)
	await until(func() -> bool: return not main._changing)
	check(main.cloud.version.name == "level 1" and main.choices.of("automatic").room.too_much == 400_000, "too slow: back to fewer")

	# By hand, from the page.
	main.detail_page()
	check(main.passthrough and not main.cloud.visible and main.ui._detail_text.text.begins_with("200,000 of the 400,000"), "the page says: " + main.ui._detail_text.text)
	click(main.ui, "Everything")
	check(main.ui._detail_text.text.contains("one moment"), "and then: " + main.ui._detail_text.text)
	click(main.ui, "200,000")
	click(main.ui, "Everything")
	click(main.ui, "500,000")
	await until(func() -> bool: return not main._changing)
	check(main.choices.of("headset_splats") == 500_000 and main.cloud.version.name == "full", "the last choice counts")
	check(main.ui._detail_text.text.begins_with("400,000 of the 400,000") and not main.cloud.visible, "the menu stays open: " + main.ui._detail_text.text)
	main.detail.take(100.0, 10.0, 72.0)
	check(not main._changing, "a number that was chosen stays, however slow it is")
	main.resume_scan()
	check(main.cloud.visible, "back in the scan it can be seen")
	click(main.ui, "Automatic")
	check(main.detail.automatic.known().too_much == 0, "choosing Automatic again starts afresh")
	await until(func() -> bool: return not main._changing)
	check(main.cloud.version.name == "level 1", "with what it always starts with")
	check(main.camera.global_transform.is_equal_approx(place) and main.meeting == meeting and is_instance_valid(meeting), "same place, same view, same meeting")
	check(gaps[0] == 0, "there was always exactly one scan to see")

	# Another scan meanwhile.
	main._choose_splats(0)
	check(main._changing, "other splats are loaded")
	await main.open(other)
	await until(func() -> bool: return not main._changing)
	await process_frame
	var clouds := main.get_children().filter(func(n: Node) -> bool: return n is SplatCloud)
	check(main._path == other and clouds == [main.cloud] and main.cloud.manifest.title == "other", "another scan that is opened meanwhile wins")
	main._choose_splats(-1)
	await main.open(big)
	DirAccess.remove_absolute(big)
	main._choose_splats(0)
	await until(func() -> bool: return not main._changing)
	check(main.cloud.version.name == "level 1", "if the file is gone, the old splats stay")
	check(main._reading == null, "nothing keeps the files in memory")
	main.open(scan("late", 300_000, 0, false))
	main.free()


func click(ui: QuestUi, text: String) -> void:
	for b: Button in ui._frame.find_children("*", "Button", true, false):
		if b.text == text:
			b.pressed.emit()


func until(done: Callable) -> void:
	var end := Time.get_ticks_msec() + 30000
	while not done.call() and Time.get_ticks_msec() < end:
		await process_frame
