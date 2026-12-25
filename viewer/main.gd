extends Node3D
## Viewer for .holo scans, in the headset (OpenXR) and as a desktop window.
## Desktop: godot --path viewer -- <file.holo>
##          godot --path viewer -- --server http://PC:47110 --code <Kopplungscode>
##          godot --path viewer -- --scans <folder>
## Normally started with "holoflat view". WASD and right mouse button to move, left click to teleport.

const BUDGET_HEADSET := 200_000 # what a Quest 3 draws smoothly
const BUDGET_DESKTOP := 1_000_000
const EYE_HEIGHT := 1.6
const PERMISSIONS: Array[String] = ["horizonos.permission.HEADSET_CAMERA", "com.oculus.permission.USE_SCENE"]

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
var link := PcLink.new()
var recorder := Recorder.new()
var menu := VrMenu.new()
var left_hand: XRController3D
var passthrough := false
var _loading: Thread
var _boundary: Object
var _boundary_retry := 0.0
var _scan_origin := Transform3D.IDENTITY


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
	left_hand = XRController3D.new()
	left_hand.tracker = &"left_hand"
	origin.add_child(left_hand)
	add_child(menu)
	add_child(link)
	add_child(recorder)
	link.progress.connect(show_message)
	recorder.setup(camera)
	recorder.changed.connect(func(t: String) -> void: label.text = t)
	recorder.failed.connect(notice)
	for hand: XRController3D in [left_hand, right_hand]:
		hand.button_pressed.connect(_on_button)
	if Engine.has_singleton("HoloQuest"):
		var quest: Object = Engine.get_singleton("HoloQuest")
		quest.connect("file_picked", open)
		quest.connect("file_failed", notice)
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
		if Engine.has_singleton("OpenXRMetaBoundaryVisibilityExtension"):
			_boundary = Engine.get_singleton("OpenXRMetaBoundaryVisibilityExtension")
			_boundary.connect("openxr_meta_boundary_visibility_changed", func(on: bool) -> void:
				print("HoloFlat boundary visible: %s" % on))
		set_passthrough(true)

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
		if library:
			show_message("Links einen Scan wählen\noder eine .holo-Datei ins Fenster ziehen.")
		else:
			# The head pose arrives a moment after the start.
			await get_tree().create_timer(1.0).timeout
			main_menu()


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
	set_passthrough(false)
	print("%d von %d Splats geladen" % [file.positions.size(), file.manifest.splat_count])
	if shot_path != "":
		take_shot()


func fail(text: String) -> void:
	if in_vr:
		notice(text)
	else:
		show_message(text)
	if shot_path != "":
		get_tree().quit(1)


## Fetches the newest scan from the PC program.
func open_from_server(server: String, code: String) -> void:
	show_message("Verbinde mit dem PC …")
	link.url = server
	if code != "" and not await link.pair(code):
		fail("Der Kopplungscode stimmt nicht." if link.error.contains("koppeln") else link.error)
		return
	var scans: Variant = await link.list_scans()
	if not scans is Array:
		fail(link.error)
	elif scans.is_empty():
		fail("Auf dem PC gibt es noch keinen fertigen Scan.")
	else:
		open_remote(scans[0].id, scans[0].title)


func open_remote(id: String, title: String) -> void:
	show_message("Lade \"%s\" …" % title)
	var path := await link.fetch(id)
	if path == "":
		fail(link.error)
	else:
		open(path)


func main_menu() -> void:
	if recorder.running:
		_finish_recording()
		return
	set_passthrough(true)
	var items := [["Raum aufnehmen", start_recording], ["Scans vom PC", pc_menu],
			["Datei öffnen (Speicher oder USB)", pick_file], ["Scans auf dieser Brille", local_menu]]
	if cloud:
		items.push_back(["Zurück zum Scan", set_passthrough.bind(false)])
	menu.open("HoloFlat", items, camera.global_transform)


func pc_menu() -> void:
	show_message("Suche den PC …")
	if not await link.discover():
		notice(link.error)
		return
	var scans: Variant = await link.list_scans()
	if not scans is Array:
		if link.error.contains("koppeln"):
			enter_code("", pc_menu)
		else:
			notice(link.error)
		return
	show_message("")
	var items := []
	for s: Dictionary in scans.slice(0, 10):
		items.push_back(["%s (%s)" % [s.title, s.generator], open_remote.bind(s.id, s.title)])
	items.push_back(["Zurück", main_menu])
	menu.open("Scans vom PC", items, camera.global_transform)


## Digit by digit, because the headset keyboard would need another extension.
func enter_code(so_far: String, then: Callable) -> void:
	show_message("")
	if so_far.length() == 6:
		show_message("Kopple …")
		if await link.pair(so_far):
			show_message("")
			then.call()
		else:
			notice("Der Kopplungscode stimmt nicht.")
		return
	var items := []
	for d in 10:
		items.push_back([str(d), enter_code.bind(so_far + str(d), then)])
	items.push_back(["Abbrechen", main_menu])
	menu.open("Kopplungscode vom PC: %s" % (so_far + "______").left(6), items, camera.global_transform)


func local_menu() -> void:
	var items := []
	for f in DirAccess.get_files_at("user://scans"):
		if f.get_extension() == "holo":
			var m := Library.manifest_of("user://scans/" + f)
			if not m.is_empty():
				items.push_back([m.title, open.bind("user://scans/" + f)])
	items.push_back(["Zurück", main_menu])
	menu.open("Scans auf dieser Brille", items, camera.global_transform)


func notice(text: String) -> void:
	show_message("")
	set_passthrough(true)
	menu.open(text, [["Zurück", main_menu]], camera.global_transform)


func pick_file() -> void:
	if Engine.has_singleton("HoloQuest"):
		Engine.get_singleton("HoloQuest").pickFile()


## Menus and recording show the real room, a scan replaces it. The headset only allows
## hiding its boundary while the real room is visible, so the two are switched together.
func set_passthrough(on: bool) -> void:
	if not in_vr or on == passthrough:
		return
	passthrough = on
	_boundary_retry = 0.0
	if not on and _boundary:
		_boundary.set_boundary_visible(true) # must come before the blend mode changes
	var xr := XRServer.find_interface("OpenXR")
	xr.environment_blend_mode = XRInterface.XR_ENV_BLEND_MODE_ALPHA_BLEND if on else XRInterface.XR_ENV_BLEND_MODE_OPAQUE
	get_viewport().transparent_bg = on
	if cloud:
		cloud.visible = not on


## Requests are refused until the session runs, so ask again until it worked.
func _hide_boundary(delta: float) -> void:
	_boundary_retry -= delta
	if _boundary and passthrough and _boundary_retry <= 0.0 and _boundary.is_boundary_visible():
		_boundary_retry = 2.0
		_boundary.set_boundary_visible(false)


func start_recording() -> void:
	for p in PERMISSIONS:
		if not OS.get_granted_permissions().has(p):
			OS.request_permission(p)
			var r: Array = await get_tree().on_request_permissions_result
			if not r[1]:
				notice("Ohne Kamera- und Raumdaten-Freigabe kann die Brille nicht aufnehmen.")
				return
	set_passthrough(true)
	_scan_origin = origin.transform
	origin.transform = Transform3D.IDENTITY
	if recorder.start():
		show_message("Langsam durch den Raum gehen.\nMenütaste oder Y beendet die Aufnahme.")
	else:
		origin.transform = _scan_origin


func _finish_recording() -> void:
	await recorder.stop()
	origin.transform = _scan_origin
	show_message("")
	if recorder.images < 10 or recorder.depths < 5:
		notice("Zu wenig aufgenommen (%d Fotos, %d Tiefenbilder)." % [recorder.images, recorder.depths])
		return
	menu.open("%d Fotos aufgenommen" % recorder.images, [
		["Auf dem PC berechnen", compute.bind(recorder.folder)], ["Später", main_menu]], camera.global_transform)


func compute(folder: String) -> void:
	show_message("Suche den PC …")
	if not await link.discover():
		notice(link.error)
		return
	var backends: Variant = await link.call_json(HTTPClient.METHOD_GET, "/api/backends")
	if not backends is Array:
		if link.error.contains("koppeln"):
			enter_code("", compute.bind(folder))
		else:
			notice(link.error)
		return
	# The preview is always there; prefer anything better that works on this PC.
	var choice := "preview"
	for b: Dictionary in backends:
		if b.available and b.id != "preview":
			choice = b.id
			break
	var path := await link.compute(folder, choice)
	if path == "":
		notice(link.error)
	else:
		open(path)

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
		_hide_boundary(delta)
		_vr_controls()
	elif shot_path == "":
		var move := Vector3(
				int(Input.is_physical_key_pressed(KEY_D)) - int(Input.is_physical_key_pressed(KEY_A)), 0,
				int(Input.is_physical_key_pressed(KEY_S)) - int(Input.is_physical_key_pressed(KEY_W)))
		origin.position += (origin.basis * move).normalized() * delta * 1.5


func _on_button(button: String) -> void:
	match button:
		"menu_button", "by_button":
			main_menu()
		"trigger_click", "ax_button":
			menu.confirm()


## Stick forward aims, letting go jumps. Stick sideways turns in steps.
func _vr_controls() -> void:
	var stick := right_hand.get_vector2("primary")
	if menu.visible:
		menu.steer(stick)
		return
	if passthrough:
		return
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
