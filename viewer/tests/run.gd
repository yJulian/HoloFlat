extends SceneTree
## godot --headless --path viewer --script tests/run.gd -- <recording> <server> <code>
## Checks the depth conversion and the whole way to the PC and back.


func _initialize() -> void:
	_run.call_deferred()


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	if not ok:
		quit(1)


func _run() -> void:
	depth_conversion()
	photo_choice()
	var args := OS.get_cmdline_user_args()
	if args.size() == 3:
		var link := PcLink.new()
		root.add_child(link)
		link.url = args[1]
		link.key = ""
		check(await link.list_scans() == null and link.error.contains("koppeln"), "ohne Kopplung abgelehnt")
		check(await link.pair(args[2]), "gekoppelt " + link.error)
		var path: String = await link.compute(args[0], "preview")
		check(path != "", "berechnet und geladen: " + path + link.error)
		var file := HoloFile.load_file(path, 1000)
		check(file.error == "" and file.positions.size() > 0, "Scan lesbar " + file.error)
	quit()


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
	var r := Recorder.new()
	r.folder = "user://test"
	DirAccess.make_dir_recursive_absolute("user://test/depth")
	r._index = FileAccess.open("user://test/frames.jsonl", FileAccess.WRITE)
	r._convert_depth(img, pv, pv.inverse(), 1, 1234567890123456789)
	var d := FileAccess.get_file_as_bytes("user://test/depth/000001.bin")
	check(absi(d.decode_u16(2 * 13) - 2000) <= 3, "Tiefe %d mm" % d.decode_u16(2 * 13))
	check(d.decode_u16(2 * 3 * 8) == 0 and d.decode_u16(0) > 0, "Zeilen von oben nach unten")
	await process_frame
	await process_frame
	r._index.close()
	var text := FileAccess.get_file_as_string("user://test/frames.jsonl")
	var m: Dictionary = JSON.parse_string(text)
	check(text.contains("1234567890123456789"), "Zeitstempel genau")
	var want := [-1.2, 0.8, 0.9, -1.0]
	check(range(4).all(func(i: int) -> bool: return absf(m.tan[i] - want[i]) < 0.01), "Blickwinkel %s" % [m.tan])
	check(Vector3(m.pos[0], m.pos[1], m.pos[2]).distance_to(pose.origin) < 0.01, "Position")
	var q := Quaternion(m.rot[0], m.rot[1], m.rot[2], m.rot[3])
	check(q.angle_to(pose.basis.get_rotation_quaternion()) < 0.01, "Drehung")
	r.free()


## Standing still gives one photo, a full turn on the spot about 24, a walk one per step.
func photo_choice() -> void:
	var taken: Array[Transform3D] = []
	var shoot := func(t: Transform3D) -> void:
		if Recorder.is_new(t, taken):
			taken.push_back(t)
	for i in 200:
		shoot.call(Transform3D(Basis.IDENTITY.rotated(Vector3.UP, 0.02 * sin(i)), Vector3(0.01 * cos(i), 1.6, 0)))
	check(taken.size() == 1, "Stillstehen: %d Foto" % taken.size())
	for i in 1440:
		shoot.call(Transform3D(Basis(Vector3.UP, deg_to_rad(i * 0.5)), Vector3(0, 1.6, 0)))
	check(taken.size() >= 22 and taken.size() <= 25, "Zweimal im Kreis drehen: %d Fotos" % taken.size())
	taken.clear()
	for i in 400:
		shoot.call(Transform3D(Basis.IDENTITY, Vector3(i * 0.01, 1.6, 0)))
	check(taken.size() >= 14 and taken.size() <= 17, "4 m gehen: %d Fotos" % taken.size())
