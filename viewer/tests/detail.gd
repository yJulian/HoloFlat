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
	by_distance()
	rings()
	places()
	undone()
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
func crc(d: PackedByteArray) -> int:
	var c := 0xffffffff
	for b in d:
		c ^= b
		for i in 8:
			c = (c >> 1) ^ (0xedb88320 if c & 1 else 0)
	return c ^ 0xffffffff


## Writes a ZIP as HoloFlat does. That of Godot says "compressed" in the file even if it is told not to. Only the manifest has
## a checksum, the rest would take too long and nobody looks at it.
func store(path: String, files: Dictionary) -> void:
	var data := StreamPeerBuffer.new()
	var list := StreamPeerBuffer.new()
	for file: String in files:
		var name_ := file.to_utf8_buffer()
		var d: PackedByteArray = files[file]
		var at := data.get_position()
		for where: StreamPeerBuffer in [data, list]:
			where.put_u32(StoredZip.LOCAL if where == data else StoredZip.ENTRY)
			if where == list:
				where.put_u16(20)
			for n in [20, 0, 0, 0, 0]:
				where.put_u16(n)
			for n in [crc(d) if file == "manifest.json" else 0, d.size(), d.size()]:
				where.put_u32(n)
			where.put_u16(name_.size())
			where.put_u16(0)
		for n in [0, 0, 0, 0, 0]:
			list.put_u16(n)
		list.put_u32(at)
		list.put_data(name_)
		data.put_data(name_)
		data.put_data(d)
	var from := data.get_position()
	data.put_data(list.data_array)
	data.put_u32(StoredZip.END)
	for n in [0, 0, files.size(), files.size()]:
		data.put_u16(n)
	data.put_u32(list.data_array.size())
	data.put_u32(from)
	data.put_u16(0)
	FileAccess.open(path, FileAccess.WRITE).store_buffer(data.data_array)


func scan(name_: String, full: int, lite: int, levels: bool) -> String:
	var path := FOLDER.path_join(name_ + ".holo")
	var files := {}
	var add := func(file: String, d: PackedByteArray) -> void:
		files[file] = d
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
	store(path, files)
	return path


## A copy of a scan with another manifest.
func changed(path: String, change: Callable) -> String:
	var from := StoredZip.new()
	from.open(path)
	var files := {}
	for file: String in from._entries:
		var d := from.read(file)
		if file == "manifest.json":
			var m: Dictionary = JSON.parse_string(d.get_string_from_utf8())
			change.call(m)
			d = JSON.stringify(m).to_utf8_buffer()
		files[file] = d
	store(path + ".changed", files)
	return path + ".changed"


func versions() -> void:
	const RED := { "full": 1, "lite": 2, "level 1": 11, "level 2": 12, "level 3": 13 }
	var all := scan("all", 1600, 330, true) # levels of 800, 400 and 200
	var close := scan("close", 1600, 320, true) # the second level is just 1.25 times lite
	var lite := scan("lite", 1600, 320, false)
	var levels := scan("levels", 1600, 0, true)
	var plain := scan("plain", 1600, 0, false)
	var little := scan("little", 400, 320, false)
	for t: Array in [
			[all, 0, "full", 1600], [all, 1 << 30, "full", 1600], [all, 1600, "full", 1600],
			[all, 1599, "level 1", 800], [all, 800, "level 1", 800],
			[all, 799, "lite", 330], [all, 400, "lite", 330], [all, 330, "lite", 330], # 400 merged ones are not better
			[all, 329, "level 3", 200], [all, 200, "level 3", 200], [all, 100, "level 3", 100],
			[close, 500, "level 2", 400], [close, 399, "lite", 320],
			[lite, 1599, "lite", 320], [lite, 100, "lite", 100], [lite, 0, "full", 1600],
			[levels, 799, "level 2", 400], [levels, 320, "level 3", 200], [levels, 20, "level 3", 20],
			[plain, 5000, "full", 1600], [plain, 800, "full", 800],
			[little, 400, "full", 400], [little, 399, "lite", 320]]:
		var f := HoloFile.load_file(t[0], t[1])
		var name_: String = t[0].get_file().get_basename()
		check(f.error == "" and f.version.name == t[2] and f.positions.size() == t[3] and f.color_data[0] == RED[t[2]] and f.color_data[-4] == RED[t[2]],
				"%s: %d of %d splats for %d, from %s %s" % [name_, f.positions.size(), f.manifest.splat_count, t[1], f.version.name, f.error])
	check(HoloFile.offers(HoloFile.about(all)) == ([200, 330, 800, 1600] as Array[int]), "all: what makes a difference")
	check(HoloFile.offers(HoloFile.about(levels)) == ([200, 400, 800, 1600] as Array[int]), "levels: what makes a difference")
	check(HoloFile.offers(HoloFile.about(plain)) == ([1600] as Array[int]), "plain: there is only one")
	check(HoloFile.about(FOLDER.path_join("none.holo")).is_empty(), "nothing about a file that is not there")
	var broken := scan("broken", 1600, 320, true)
	var bytes := FileAccess.get_file_as_bytes(broken)
	var entry := "levels/1/00001.hsp".to_ascii_buffer()
	var from := bytes.find(entry[0])
	while from >= 0: # another name for the entry, but not in the manifest, where a quotation mark comes before it
		if bytes[from - 1] != 34 and bytes.slice(from, from + entry.size()) == entry:
			bytes[from] = 120
		from = bytes.find(entry[0], from + 1)
	FileAccess.open(broken, FileAccess.WRITE).store_buffer(bytes)
	var b := HoloFile.load_file(broken, 800)
	check(b.error == "" and b.version.name == "full" and b.positions.size() == 800 and HoloFile.choose(b.manifest, 800) == b.version,
			"a level that is missing does not cost the scan %s" % b.error)
	var odd := { "chunks": [{ "file": "a", "count": 9, "levels": [{ "file": "b", "count": 4 }, 5] }, { "file": "c", "count": 9, "levels": [{ "file": "d", "count": 4 }, {}] }] }
	check(HoloFile.versions(odd).size() == 2, "strange levels are left out")
	for strange: Variant in [{}, { "chunks": 5 }, { "chunks": [{ "file": 3 }] }, 7]:
		var s := HoloFile.load_file(changed(lite, func(m: Dictionary) -> void: m.lite = strange), 400)
		check(s.error == "" and s.version.name == "full" and s.positions.size() == 400, "and so is lite: %s %s" % [strange, s.error])
	for strange: Variant in [null, 5, [7], [{ "file": "splats/00000.hsp" }]]:
		var path := changed(lite, func(m: Dictionary) -> void: m.chunks = strange)
		check(HoloFile.load_file(path, 400).error.contains("damaged") and HoloFile.offers(HoloFile.about(path)).is_empty(),
				"without a list of the splats it is damaged: %s" % [strange])
	var direct := StoredZip.new()
	check(direct.open(all) == OK and direct._other == null and direct.has("lite/00001.hsp") and not direct.has("lite/1"), "files of HoloFlat are read directly")
	var again := ZIPPacker.new()
	again.open(FOLDER.path_join("packed.holo")) # compressed, as other programs do it
	for file: String in direct._entries:
		again.start_file(file)
		again.write_file(direct.read(file))
		again.close_file()
	again.close()
	var p := HoloFile.load_file(FOLDER.path_join("packed.holo"), 800)
	check(direct.open(FOLDER.path_join("packed.holo")) == OK and direct._other != null, "others are not")
	check(p.error == "" and p.version.name == "level 1" and p.positions.size() == 800, "a file that was packed again can be read %s" % p.error)
	var bytes_of := FileAccess.get_file_as_bytes(all)
	var cut := FOLDER.path_join("cut.holo")
	var quiet := 0
	for n in [0, 10, 21, 22, 500, bytes_of.size() / 2, bytes_of.size() - 1, bytes_of.size() - 30]:
		FileAccess.open(cut, FileAccess.WRITE).store_buffer(bytes_of.slice(0, n))
		quiet += int(HoloFile.load_file(cut, 0).error == "")
	check(quiet == 0, "a file that is cut off is not opened")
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
	check(show_for(a, 2, 200_000) == [], "and not back at once")
	check(show_for(Automatic.new(LARGE), 60, 10_000) == [125_000, 100_000], "far too slow: down to the least, and no further")
	a = Automatic.new(LARGE)
	show_for(a, 1, 10_000)
	check(a.budget == 100_000 and show_for(a, 10, 9_000_000).back() == 1_000_000, "when it was only for a while, it comes back up")
	a.feed(60.0, 0.1, 72.0)
	check(a.feed(1.0, 72.0, 72.0) == false and a.budget == 1_000_000, "a minute without any picture is no slow drawing")


func fast() -> void:
	var a := Automatic.new(LARGE)
	check(show_for(a, 60, 9_000_000) == [500_000, 1_000_000], "fast: up to everything there is")
	a = Automatic.new(LARGE)
	check(show_for(a, 3, 460_000) == [500_000, 1_000_000, 500_000], "in between: tries more and goes back")
	a = Automatic.new(LARGE)
	check(show_for(a, 3, 400_000) == [500_000, 250_000], "the same a little slower")
	var knows := a.known()
	check(knows.start == 250_000 and knows.too_much == 500_000 and knows.tries == 1, "and knows why")
	var went := show_for(a, 240, 400_000)
	check(went == [500_000, 250_000, 500_000, 250_000, 500_000, 250_000, 500_000, 250_000].slice(0, went.size()) and went.size() <= 6,
			"in four hours it tries again %d times" % (went.size() / 2))
	knows = a.known()
	knows.calm = 0
	var again := Automatic.new(LARGE, knows)
	check(again.budget == 250_000 and show_for(again, 45, 9_000_000) == [], "and the next time it does not even try for a long time")
	a = Automatic.new(LARGE, { "start": 250_000, "too_much": 500_000, "tries": 4, "calm": 0 })
	check(show_for(a, 1, 150_000) == [125_000] and show_for(a, 5, 400_000).has(250_000), "how often 500,000 were too much says nothing about 250,000")
	var known := { "start": 100_000, "too_much": 125_000, "tries": 1 }
	for i in 6:
		a = Automatic.new(LARGE, known)
		show_for(a, 2, 9_000_000)
		known = a.known()
	check(a.budget > 125_000, "many short visits count together: %d" % a.budget)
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
	check(show_for(a, 3, 9_000_000, swing) == [125_000], "juddering every other second: fewer")
	var close := func(fps: float, s: int) -> float: return fps * (1.06 if s % 4 < 2 else 0.94)
	for limit in range(100_000, 1_200_000, 50_000):
		a = Automatic.new(LARGE)
		var went := show_for(a, 60, limit, close)
		var later := show_for(a, 120, limit, close)
		if went.size() > 9 or later.size() > 2:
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
	var known := { "start": 250_000, "too_much": 500_000, "tries": 5 }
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


## Scans with levels: Automatic changes how far the levels reach. They can show any number of splats.
func by_distance() -> void:
	var a := Automatic.by_distance()
	check(a.budget == 200_000 and show_for(a, 2, 9_000_000).back() == 2_500_000, "levels: goes on as long as it is smooth")
	a = Automatic.by_distance()
	check(show_for(a, 2, 300_000) == [250_000, 320_000, 400_000, 320_000], "to what the headset draws")
	check(Automatic.by_distance(a.known()).budget == 320_000, "and starts there the next time")
	check(show_for(Automatic.by_distance(), 3, 30_000).back() == 80_000, "too slow: down to the least")
	a = Automatic.by_distance()
	a.least = true
	check(show_for(a, 5, 30_000) == [], "not if nothing would be gone here")
	a = Automatic.by_distance()
	a.enough = true
	check(show_for(a, 5, 9_000_000) == [], "nothing more if all is there in full already")


## Which splats are drawn from where: a row of them every 2 cm, each level as its own.
func rings() -> void:
	var c := SplatCloud.new()
	for level in 4:
		for part in 5: # 2 m each, like the cubes of a file
			c._parts.push_back([c._positions.size(), 100, AABB(Vector3(part * 2.0, 0, 0), Vector3(1.98, 0, 0)), level])
			for i in 100:
				c._positions.push_back(Vector3(part * 2.0 + i * 0.02, 0, 0))
	c._last = 3
	for reach: float in [1.0, 2.5]:
		var seen := {}
		for k in c._by_distance(Vector3.ZERO, reach):
			var i := k & 0xffffff
			var at := c._positions[i].x
			var ring := mini(int(at / reach), 3)
			var level := i / 500
			seen[Vector2i(roundi(at * 50), level)] = true
			if absi(level - ring) > 1 or level != ring and absf(at - reach * maxi(level, ring)) > reach * SplatCloud.FADE + SplatCloud.AHEAD + 0.001:
				check(false, "a splat of level %d at %.2f m" % [level, at])
				c.free()
				return
		var missing := range(500).filter(func(n: int) -> bool: return not seen.has(Vector2i(n, mini(int(n * 0.02 / reach + 0.0001), 3))))
		check(missing.is_empty(), "rings of %.1f m: each has its level, and none has a hole %s" % [reach, missing.slice(0, 5)])
	check(c._by_distance(Vector3.ZERO, 20.0).size() == 500 and c._finest, "with a large reach all is there in full, and only once")
	c.free()


## How far the finest level reaches where much is around, and where there is little. `n` splats in a room of 20 m, half of them
## in one corner of 2 m.
func places() -> void:
	var n := 80_000
	var c := SplatCloud.new()
	var rng := RandomNumberGenerator.new()
	rng.seed = 3
	c._last = 3
	for level in 4:
		for size: float in [2.0, 20.0]:
			c._parts.push_back([c._positions.size(), n / 2 >> level, AABB(Vector3.ZERO, Vector3(size, 2, size)), level])
			for i in n / 2 >> level:
				c._positions.push_back(Vector3(rng.randf() * size, rng.randf() * 2.0, rng.randf() * size))
	c._take_samples()
	var corner := Vector3(1, 1.6, 1)
	var far := Vector3(15, 1.6, 15)
	for budget: int in [25_000, 40_000]:
		var reaches := []
		for eye: Vector3 in [corner, far]:
			var reach := c._reach_for(eye, budget)
			var drawn := c._by_distance(eye, reach).size()
			reaches.push_back(reach)
			check(reach == SplatCloud.LEAST or absf(drawn - budget) < budget * 0.05, "%d splats wanted, %d drawn with %.2f m" % [budget, drawn, reach])
		check(reaches[1] > reaches[0] * 2.0, "further where there is little around")
	check(c._reach_for(corner, 5000) == SplatCloud.LEAST, "never less than half a metre")
	check(c._reach_for(corner, n * 2) == SplatCloud.MOST and c._by_distance(corner, SplatCloud.MOST).size() == n and c._finest, "enough for all: all of it in full")
	c.free()


## A scan could not be opened, and meanwhile the settings forgot what they knew.
func undone() -> void:
	var choices := Settings.new(FOLDER.path_join("undone.cfg"))
	choices.put("automatic", { "room": { "start": 125_000, "too_much": 250_000, "tries": 1, "calm": 0 } })
	var d := Detail.new(choices)
	var here := { "chunks": [{ "file": "a", "count": 800_000 }], "lite": { "chunks": [{ "file": "c", "count": 100_000 }] } }
	var budget := d.begin(here)
	var automatic := d.automatic
	d.begin({ "chunks": [{ "file": "a", "count": 4000 }] })
	d.undo()
	check(d.automatic == automatic and d.budget() == budget and budget == 100_000, "a scan that cannot be opened leaves everything as it was")
	d.begin({ "chunks": [{ "file": "a", "count": 4000 }] })
	choices.put("automatic", {})
	d.undo()
	check(d._scan == here and d.budget() == 100_000, "also if Automatic starts afresh meanwhile: %d" % d.budget())
	d.free()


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
	var big := scan("big", 400_000, 150_000, false)
	var other := scan("other", 2000, 0, false)
	var main: Node = load("res://main.tscn").instantiate()
	root.add_child(main)
	main.choices._file = "" # leaves the settings of this PC alone
	main.choices.put("headset_splats", -1)
	main.choices.put("automatic", {})
	await create_timer(1.3).timeout # the first page
	await main.open(big)
	check(main.cloud.version.name == "lite" and main.detail.automatic.budget == 150_000, "opens with Automatic: %s" % main.cloud.version.name)
	await until(func() -> bool: return main.cloud.has_order)
	main.stand_at(Vector3(3, 0.5, -2))
	main.turn(0.7)
	var place: Transform3D = main.camera.global_transform
	main.meetings.meeting = Meeting.new()
	main.add_child(main.meetings.meeting)
	var meeting: Meeting = main.meetings.meeting

	# By itself, as if the headset were fast enough.
	var gaps := [0]
	process_frame.connect(func() -> void:
		var shown: Array = main.get_children().filter(func(n: Node) -> bool: return n is SplatCloud and n.visible and n.has_order and not n.is_queued_for_deletion())
		if shown.size() != 1 and not main.passthrough and not main._loading:
			gaps[0] += 1)
	for i in 30:
		main.detail.take(1.0, 72.0, 72.0)
	check(main._changing and main.cloud.version.name == "lite", "the old splats stay while more are loaded")
	await until(func() -> bool: return not main._changing)
	check(main.cloud.version.name == "full" and main.cloud.has_order, "then all are shown")
	check(main.choices.of("automatic").room == { "start": 300_000, "too_much": 0, "tries": 0, "calm": 0 }, "what is known is kept")
	for i in 8:
		main.detail.take(1.0, 30.0, 72.0)
	await until(func() -> bool: return not main._changing)
	check(main.cloud.version.name == "lite" and main.choices.of("automatic").room.too_much == 400_000, "too slow: back to fewer")

	# By hand, from the page.
	main.detail_page()
	check(main.passthrough and not main.cloud.visible and main.ui._detail_text.text.begins_with("150,000 of the 400,000"), "the page says: " + main.ui._detail_text.text)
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
	check(main.cloud.version.name == "lite", "with what it always starts with")
	check(main.camera.global_transform.is_equal_approx(place) and main.meetings.meeting == meeting and is_instance_valid(meeting), "same place, same view, same meeting")
	check(gaps[0] == 0, "there was always exactly one scan to see")

	# Another scan meanwhile.
	main._choose_splats(0)
	check(main._changing, "other splats are loaded")
	await main.open(other)
	await until(func() -> bool: return not main._changing)
	await process_frame
	var budget: int = main.detail.budget()
	var automatic: Automatic = main.detail.automatic
	await main.open(FOLDER.path_join("none.holo"))
	check(main.detail.automatic == automatic and main.detail.budget() == budget and main.scan_path == other, "a scan that cannot be opened changes nothing")
	var clouds := main.get_children().filter(func(n: Node) -> bool: return n is SplatCloud)
	check(main.scan_path == other and clouds == [main.cloud] and main.cloud.manifest.title == "other", "another scan that is opened meanwhile wins")
	main._choose_splats(200_000)
	main.open(big)
	main._choose_splats(0)
	await until(func() -> bool: return not main._loading and not main._changing)
	check(main.cloud.manifest.title == "big" and main.cloud.version.name == "full", "a choice while a scan is opened counts for it")
	main._choose_splats(-1)
	await until(func() -> bool: return not main._changing)
	DirAccess.remove_absolute(big)
	main._choose_splats(0)
	await until(func() -> bool: return not main._changing)
	check(main.cloud.version.name == "lite", "if the file is gone, the old splats stay")
	await levels_in_room(main)
	check(main._reading == null, "nothing keeps the files in memory")
	main.open(scan("late", 300_000, 0, false))
	main.free()


## A scan with levels: these are all loaded at once, and nothing has to be loaded when Automatic goes on.
func levels_in_room(main: Node) -> void:
	main._choose_splats(-1)
	await until(func() -> bool: return not main._changing)
	await main.open(scan("by distance", 400_000, 0, true))
	await until(func() -> bool: return main.cloud.has_order)
	var cloud: SplatCloud = main.cloud
	check(cloud.version.name == "by distance" and cloud._positions.size() == 750_000 and cloud.budget == 200_000, "Automatic loads all levels: %d splats" % cloud._positions.size())
	check(cloud.shown > 0 and cloud.shown <= 480_000 and cloud.multimesh.visible_instance_count == cloud.shown, "and draws some of them: %d" % cloud.shown)
	for i in 20:
		main.detail.take(1.0, 72.0, 72.0)
	await until(func() -> bool: return main.cloud._sorted_budget == main.detail.wanted_splats() and main.cloud.is_sorted())
	check(main.detail.wanted_splats() > 200_000 and main.cloud == cloud and not main._changing, "more without loading: %d" % main.detail.wanted_splats())
	check(main.choices.of("automatic").has("room with levels"), "kept apart from scans without levels")
	main.choices.put("headset_fps", 45)
	check(main.detail.wanted_splats() == 200_000 and main.detail._kind() == "room with levels at 45", "for another number of pictures it starts afresh")
	main.choices.put("headset_fps", 72)
	check(main.detail.wanted_splats() > 200_000, "and still knows what it found out before")
	main.detail_page()
	check(main.ui._detail_text.text.contains("ull detail"), "the page says: " + main.ui._detail_text.text)
	main._choose_splats(0)
	await until(func() -> bool: return not main._changing)
	check(main.cloud.version.name == "full" and main.cloud.multimesh.visible_instance_count == 400_000, "a number that was chosen shows one version only")


func click(ui: QuestUi, text: String) -> void:
	for b: Button in ui._frame.find_children("*", "Button", true, false):
		if b.text == text:
			b.pressed.emit()


func until(done: Callable) -> void:
	var end := Time.get_ticks_msec() + 30000
	while not done.call() and Time.get_ticks_msec() < end:
		await process_frame
