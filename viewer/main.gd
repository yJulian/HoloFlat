extends Node3D
## Viewer for .holo scans, in the headset (OpenXR) and as a desktop window.
## Desktop: godot --path viewer -- <file.holo>
##          godot --path viewer -- --server http://PC:47110 --code <Kopplungscode>
##          godot --path viewer -- --scans <folder>
## Normally started with "holoflat view". WASD and right mouse button to move, left click to teleport.

const BUDGET_HEADSET := 200_000 # what a Quest 3 draws smoothly
const BUDGET_DESKTOP := 1_000_000
const EYE_HEIGHT := 1.6

var teleport := Teleport.new()
var origin: XROrigin3D
var camera: XRCamera3D
var right_hand: XRController3D
var cloud: SplatCloud
var label: Label3D
var arc := MeshInstance3D.new()
var in_vr := false
var aiming := false
var turned := false
var shot_path := ""
var shot_look := Vector2.ZERO
var pitch := 0.0
var library: Library
var _loading: Thread


func _ready() -> void:
	origin = XROrigin3D.new()
	add_child(origin)
	camera = XRCamera3D.new()
	camera.near = 0.05
	camera.position.y = EYE_HEIGHT
	origin.add_child(camera)
	right_hand = XRController3D.new()
	right_hand.tracker = &"right_hand"
	right_hand.pose = &"aim"
	origin.add_child(right_hand)
	label = Label3D.new()
	label.position = Vector3(0, 0, -1.5)
	label.pixel_size = 0.0015
	label.no_depth_test = true
	label.render_priority = 10
	camera.add_child(label)
	arc.mesh = ImmediateMesh.new()
	arc.top_level = true
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	mat.no_depth_test = true
	mat.render_priority = 10
	arc.material_override = mat
	add_child(arc)

	var xr := XRServer.find_interface("OpenXR")
	in_vr = xr != null and xr.is_initialized()
	if in_vr:
		DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
		get_viewport().use_xr = true

	var file := ""
	var scans := ""
	var server := ""
	var code := ""
	var args := OS.get_cmdline_user_args()
	var i := 0
	while i < args.size():
		var value := args[i + 1] if i + 1 < args.size() else ""
		match args[i]:
			"--server": server = value; i += 1
			"--scans": scans = value; i += 1
			"--code": code = value; i += 1
			"--shot": shot_path = value; i += 1
			"--look": shot_look = Vector2(value.get_slice(",", 0).to_float(), value.get_slice(",", 1).to_float()); i += 1
			_: file = args[i]
		i += 1
	if not in_vr:
		library = Library.new()
		add_child(library)
		library.setup(scans)
		library.chosen.connect(open)
		get_window().files_dropped.connect(func(files: PackedStringArray) -> void: open(files[0]))
	if server != "":
		open_from_server(server.trim_suffix("/"), code)
	elif file != "":
		open(file)
	else:
		show_message("Links einen Scan wählen\noder eine .holo-Datei ins Fenster ziehen." if library else "Keine Datei angegeben.")


func show_message(text: String) -> void:
	label.text = text
	if text != "":
		print(text)


func open(path: String) -> void:
	if _loading:
		return
	show_message("Scan wird geladen …")
	_loading = Thread.new()
	_loading.start(HoloFile.load_file.bind(path, BUDGET_HEADSET if in_vr else BUDGET_DESKTOP))
	while _loading.is_alive():
		await get_tree().process_frame
	var file: HoloFile = _loading.wait_to_finish()
	_loading = null
	if file.error != "":
		fail(file.error)
		return
	if cloud:
		cloud.queue_free()
	cloud = SplatCloud.new()
	add_child(cloud)
	cloud.setup(file)
	teleport.setup(file.manifest)
	(arc.mesh as ImmediateMesh).clear_surfaces()
	var s: Dictionary = file.manifest.spawn
	origin.rotation.y = 0.0 if file.manifest.kind == "object" else float(s.yaw)
	stand_at(Vector3(s.position[0], s.position[1], s.position[2]))
	if file.manifest.kind == "object":
		# Start in front of an object instead of inside it.
		stand_at(origin.position + Vector3(0, 0, file.manifest.max[2] - s.position[2] + 1.0))
	show_message("")
	print("%d von %d Splats geladen" % [file.positions.size(), file.manifest.splat_count])
	if shot_path != "":
		take_shot()


func fail(text: String) -> void:
	show_message(text)
	if shot_path != "":
		get_tree().quit(1)


## Fetches the newest scan from the PC program. Finished scans are only a few megabytes,
## so the file is taken as a whole and kept for offline use.
func open_from_server(server: String, code: String) -> void:
	show_message("Verbinde mit dem PC …")
	var http := HTTPRequest.new()
	add_child(http)
	var headers := PackedStringArray(["Authorization: Bearer " + code])
	http.request(server + "/api/scans", headers)
	var r: Array = await http.request_completed
	if r[0] != HTTPRequest.RESULT_SUCCESS:
		fail("PC nicht erreichbar.")
	elif r[1] == 401:
		fail("Der Kopplungscode stimmt nicht.")
	else:
		var scans: Variant = JSON.parse_string(r[3].get_string_from_utf8())
		if not scans is Array or scans.is_empty():
			fail("Auf dem PC gibt es noch keinen fertigen Scan.")
		else:
			var id: String = scans[0].id
			DirAccess.make_dir_recursive_absolute("user://scans")
			var target := "user://scans/%s.holo" % id.validate_filename()
			http.download_file = target + ".part"
			show_message("Lade \"%s\" …" % scans[0].title)
			http.request(server + "/api/scans/" + id, headers)
			r = await http.request_completed
			if r[0] != HTTPRequest.RESULT_SUCCESS or r[1] != 200:
				fail("Übertragung abgebrochen.")
			else:
				DirAccess.rename_absolute(target + ".part", target)
				open(target)
	http.queue_free()


## Puts the person's head, not the play space centre, above the target.
func stand_at(p: Vector3) -> void:
	var offset := camera.global_position - origin.global_position
	origin.global_position = Vector3(p.x - offset.x, p.y, p.z - offset.z)


func turn(angle: float) -> void:
	var head := camera.global_position
	origin.rotate_y(angle)
	origin.global_position += head - camera.global_position


func _process(delta: float) -> void:
	if cloud:
		cloud.update_order(camera.global_position)
	if in_vr:
		_vr_controls()
	elif shot_path == "":
		var move := Vector3(
				int(Input.is_physical_key_pressed(KEY_D)) - int(Input.is_physical_key_pressed(KEY_A)), 0,
				int(Input.is_physical_key_pressed(KEY_S)) - int(Input.is_physical_key_pressed(KEY_W)))
		origin.position += (origin.basis * move).normalized() * delta * 1.5


## Stick forward aims, letting go jumps. Stick sideways turns in steps.
func _vr_controls() -> void:
	var stick := right_hand.get_vector2("primary")
	if stick.y > 0.7:
		aiming = true
	if aiming:
		var t := teleport.aim(right_hand.global_position, -right_hand.global_basis.z)
		draw_arc_line(t)
		if stick.length() < 0.3:
			aiming = false
			(arc.mesh as ImmediateMesh).clear_surfaces()
			if t.valid:
				stand_at(t.hit)
	elif absf(stick.x) > 0.7 and not turned:
		turned = true
		turn(-signf(stick.x) * PI / 4.0)
	elif absf(stick.x) < 0.3:
		turned = false


func draw_arc_line(t: Dictionary) -> void:
	var color := Color(0.3, 0.9, 0.5) if t.valid else Color(0.95, 0.35, 0.3)
	var m: ImmediateMesh = arc.mesh
	m.clear_surfaces()
	m.surface_begin(Mesh.PRIMITIVE_LINE_STRIP)
	for p: Vector3 in t.points:
		m.surface_set_color(color)
		m.surface_add_vertex(p)
	m.surface_end()
	if t.valid:
		m.surface_begin(Mesh.PRIMITIVE_LINE_STRIP)
		for i in 25:
			m.surface_set_color(color)
			m.surface_add_vertex(t.hit + Vector3(cos(i * TAU / 24), 0.02, sin(i * TAU / 24)) * Vector3(0.25, 1, 0.25))
		m.surface_end()


func _unhandled_input(event: InputEvent) -> void:
	if in_vr:
		return
	if event is InputEventMouseMotion and event.button_mask & MOUSE_BUTTON_MASK_RIGHT:
		turn(-event.relative.x * 0.004)
		pitch = clampf(pitch - event.relative.y * 0.004, -1.5, 1.5)
		camera.rotation.x = pitch
	elif event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
		var t := teleport.aim(camera.global_position, camera.project_ray_normal(event.position))
		draw_arc_line(t)
		if t.valid:
			stand_at(t.hit)


## For automatic tests: saves one picture and quits.
func take_shot() -> void:
	turn(deg_to_rad(shot_look.x))
	camera.rotation.x = deg_to_rad(shot_look.y)
	draw_arc_line(teleport.aim(camera.global_position + camera.global_basis * Vector3(0.2, -0.3, 0), -camera.global_basis.z))
	await get_tree().process_frame
	while not cloud.is_sorted():
		await get_tree().process_frame
	var t := Time.get_ticks_usec()
	for i in 60:
		await get_tree().process_frame
	print("Sortieren: %.0f ms, Bild: %.1f ms" % [cloud.last_sort_ms, (Time.get_ticks_usec() - t) / 60000.0])
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(shot_path)
	get_tree().quit()
