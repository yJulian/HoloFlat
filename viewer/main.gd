extends Node3D
## Viewer for .holo scans, in the headset (OpenXR) and as a desktop window.
## Desktop: godot --path viewer -- <file.holo>
##          godot --path viewer -- --server http://PC:47110 --code <pairing code>
##          godot --path viewer -- --scans <folder>
## Normally started with "holoflat view". WASD and right mouse button to move, left click to teleport.

const BUDGET_HEADSET := 200_000 # what a Quest 3 draws smoothly
const BUDGET_DESKTOP := 1_000_000
const EYE_HEIGHT := 1.6
const MONTHS: Array[String] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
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
var live := LiveUpload.new()
var ui: QuestUi
var hud: Hud
var left_hand: XRController3D
var passthrough := false
var _loading: Thread
var _boundary: Object
var _boundary_retry := 0.0
var _scan_origin := Transform3D.IDENTITY
var _computing := false
var _link_check := 0.0
var _checking := false


func _ready() -> void:
	for folder: String in ["user://scans", "user://recordings"]: # missing on the first start
		DirAccess.make_dir_recursive_absolute(folder)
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
	left_hand.pose = &"aim"
	origin.add_child(left_hand)
	add_child(link)
	add_child(recorder)
	add_child(live)
	live.setup(link)
	recorder.saved.connect(live.add)
	recorder.setup(camera)
	recorder.failed.connect(notice)
	for hand: XRController3D in [left_hand, right_hand]:
		hand.button_pressed.connect(_on_button.bind(hand))
		hand.button_released.connect(_on_release.bind(hand))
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
	var headset := xr != null and xr.is_initialized()
	in_vr = headset or OS.get_cmdline_user_args().has("--headset-ui") # the latter for tests/flow.gd
	if headset:
		DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
		get_viewport().use_xr = true
		if Engine.has_singleton("OpenXRMetaBoundaryVisibilityExtension"):
			_boundary = Engine.get_singleton("OpenXRMetaBoundaryVisibilityExtension")
			_boundary.connect("openxr_meta_boundary_visibility_changed", func(on: bool) -> void:
				print("HoloFlat boundary visible: %s" % on))
	if in_vr:
		ui = QuestUi.new()
		add_child(ui)
		ui.pc_pressed.connect(pc_page)
		hud = Hud.new()
		add_child(hud)
		recorder.changed.connect(func(photos: int, hint: String, good: bool) -> void:
			hud.show_state(photos, hint, QuestUi.GOOD if good else QuestUi.WARN, live.text(), live.state != LiveUpload.WAITING))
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
			"--headset-ui": pass
			"--out": i += 1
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
	if server != "" and not args.has("--headset-ui"):
		open_from_server(server.trim_suffix("/"), code)
	elif file != "":
		open(file)
	else:
		if library:
			show_message("Choose a scan on the left\nor drop a .holo file into the window.")
		else:
			# The head pose arrives a moment after the start.
			await get_tree().create_timer(1.0).timeout
			main_menu()
			look_for_pc()


func show_message(text: String) -> void:
	if in_vr:
		if text != "":
			ui.show_progress("One moment", text)
			ui.open(camera.global_transform)
	else:
		label.text = text
	if text != "":
		print(text)


func open(path: String) -> void:
	if _loading:
		return
	show_message("Loading the scan …")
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
	resume_scan()
	print("%d of %d splats loaded" % [file.positions.size(), file.manifest.splat_count])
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
	show_message("Connecting to the PC …")
	link.url = server
	if code != "" and not await link.pair(code):
		fail("The pairing code is wrong." if link.status == 401 else link.error)
		return
	var scans: Variant = await link.list_scans()
	if not scans is Array:
		fail(link.error)
	elif scans.is_empty():
		fail("There is no finished scan on the PC yet.")
	else:
		open_remote(scans[0].id, scans[0].title)


func open_remote(id: String, title: String) -> void:
	show_message("Loading \"%s\" …" % title)
	var path := await link.fetch(id)
	if path == "":
		fail(link.error)
	else:
		open(path)


## Leaves the window and returns to the scan that is open.
func resume_scan() -> void:
	if in_vr:
		ui.close()
		set_passthrough(false)


func main_menu() -> void:
	set_passthrough(true)
	var open_recordings := recordings().filter(func(r: Dictionary) -> bool: return not r.computed).size()
	ui.show_home({ "record": start_recording, "scans": scans_page, "recordings": recordings_page, "file": pick_file },
			{ "scans": local_scans().size(), "recordings": open_recordings },
			resume_scan if cloud else Callable())
	ui.open(camera.global_transform)


func local_scans() -> Array:
	var list := []
	for f in DirAccess.get_files_at("user://scans"):
		if f.get_extension() == "holo":
			var m := Library.manifest_of("user://scans/" + f)
			if not m.is_empty():
				list.push_back({ "path": "user://scans/" + f, "title": m.title, "created": m.created_unix, "splats": m.splat_count })
	list.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a.created > b.created)
	return list


func _scan_info(created: float, splats: float) -> String:
	var local: int = int(created) + int(Time.get_time_zone_from_system().bias) * 60
	var d := Time.get_datetime_dict_from_unix_time(local)
	return "%d %s %d, %02d:%02d, %dk splats" % [d.day, MONTHS[d.month - 1], d.year, d.hour, d.minute, int(splats / 1000.0)]


func _scan_tabs(on_pc: bool) -> Array:
	return [["On this headset", not on_pc, scans_page], ["On the PC", on_pc, pc_scans_page]]


func scans_page() -> void:
	var items := []
	for s: Dictionary in local_scans():
		items.push_back([s.title, _scan_info(s.created, s.splats), open.bind(s.path)])
	ui.show_list("Scans", items, "There is no scan here yet.\nLoad one from the PC or record a room.", main_menu, _scan_tabs(false))


func pc_scans_page() -> void:
	with_pc(func() -> void:
		var page := ui.show_progress("Scans", "Loading the list")
		var scans: Variant = await link.list_scans()
		if page != ui.page:
			return
		if not scans is Array:
			notice(link.error)
			return
		var items := []
		for s: Dictionary in scans:
			items.push_back([s.title, _scan_info(s.created_unix, s.splat_count), open_remote.bind(s.id, s.title)])
		ui.show_list("Scans", items, "There is no finished scan on the PC yet.", main_menu, _scan_tabs(true)))


## Recordings stay on the headset, so a missing PC never costs one.
func recordings() -> Array:
	var list := []
	for d in DirAccess.get_directories_at("user://recordings"):
		var folder := "user://recordings/" + d
		var s: Variant = JSON.parse_string(FileAccess.get_file_as_string(folder + "/session.json"))
		var photos := DirAccess.get_files_at(folder + "/images").size()
		if s is Dictionary and photos > 0:
			list.push_front({ "folder": folder, "title": s.title, "photos": photos,
					"computed": FileAccess.file_exists(folder + "/computed") })
	return list


func recordings_page() -> void:
	var items := []
	for r: Dictionary in recordings():
		items.push_back([r.title, "%d photos, %s" % [r.photos, "computed" if r.computed else "not computed yet"],
				recording_page.bind(r)])
	ui.show_list("Recordings", items, "No recording on this headset yet.", main_menu)


func recording_page(r: Dictionary) -> void:
	ui.show_message(r.title, "%d photos" % r.photos, [
		["Compute on the PC", compute.bind(r.folder)],
		["Delete", func() -> void:
			ui.show_message("Delete recording?", "%s will be deleted from the headset for good." % r.title, [
				["Keep", recordings_page],
				["Delete for good", func() -> void:
					delete_recording(r.folder)
					recordings_page()]], recordings_page)]], recordings_page)


func delete_recording(folder: String) -> void:
	for sub: String in ["/images", "/depth", ""]:
		for f in DirAccess.get_files_at(folder + sub):
			DirAccess.remove_absolute(folder + sub + "/" + f)
		DirAccess.remove_absolute(folder + sub)


# --- connection to the PC


func _show_link(connected: bool) -> void:
	var way := "PC over USB" if link.on_usb() else "PC on Wi-Fi"
	var problem := "Pair with PC" if link.status == 401 else "No PC"
	ui.set_pc(way if connected else problem, QuestUi.GOOD if connected else QuestUi.WARN)


## Quietly at the start, so the first page already shows whether the PC is there.
func look_for_pc() -> void:
	var found := await link.find()
	_show_link(found and link.status != 401)


## Notices when the cable is plugged in or pulled while a page is open.
func _watch_cable(delta: float) -> void:
	_link_check -= delta
	if _link_check > 0.0 or _checking or not link.usb:
		return
	_link_check = 3.0
	_checking = true
	var before := link.on_usb()
	if await link.try_usb():
		if not before:
			_show_link(link.status != 401)
	elif before:
		await look_for_pc()
	_checking = false


## Runs `then` once the PC is found and paired, asking the person for whatever is missing.
## `without` is what can be done instead without a PC, if anything.
func with_pc(then: Callable, without := Callable()) -> void:
	var page := ui.show_progress("Connect to PC", "Looking for the PC")
	var found := await link.find()
	if page != ui.page:
		return
	if not found:
		_show_link(false)
		no_pc_page(then, without)
		return
	var ok := await link.answers()
	if page != ui.page:
		return
	if ok and link.status == 401:
		_show_link(false)
		code_page(then, without)
	elif ok:
		_show_link(true)
		then.call()
	else:
		no_pc_page(then, without)


func no_pc_page(then: Callable, without := Callable()) -> void:
	var buttons := [["Search again", with_pc.bind(then, without)], ["Enter IP address", address_page.bind(then, without)]]
	if without.is_valid():
		buttons.push_back(["Record without PC", without])
	ui.show_message("No PC connected", "Start HoloFlat on the PC and plug the headset in over USB.\nWithout a cable, both must be in the same Wi-Fi.", buttons, main_menu)


func address_page(then: Callable, without := Callable()) -> void:
	var start := link.address() if link.address() != "" else PcLink.address_start()
	ui.show_keypad("IP address of the PC", "It is shown in the HoloFlat window on the PC.", start, 15, true, "Connect",
			func(t: String) -> bool: return t.count(".") == 3 and t.is_valid_ip_address(),
			func(t: String) -> void:
				var page := ui.show_progress("Connect to PC", "Connecting to %s" % t)
				var ok := await link.use_address(t)
				if page != ui.page:
					return
				if ok:
					with_pc(then, without)
				else:
					_show_link(false)
					ui.show_message("No answer", "HoloFlat does not answer at %s. Is it running there?\nIf so, the Windows firewall is probably blocking the connection." % t, [
						["Change address", address_page.bind(then, without)], ["Main menu", main_menu]], main_menu),
			main_menu)


func code_page(then: Callable, without := Callable()) -> void:
	ui.show_keypad("Pair with PC", "Enter the pairing code. It is shown in the HoloFlat window on the PC.", "", 6, false, "Pair",
			func(t: String) -> bool: return t.length() == 6,
			func(t: String) -> void:
				var page := ui.show_progress("Pair with PC", "Pairing")
				var ok := await link.pair(t)
				if page != ui.page:
					return
				if ok:
					_show_link(true)
					then.call()
				else:
					var wrong := link.status == 401
					ui.show_message("Pairing failed", "The code is wrong." if wrong else link.error, [
						["Enter again", code_page.bind(then, without)], ["Main menu", main_menu]], main_menu),
			no_pc_page.bind(then, without) if without.is_valid() else main_menu)


func pc_page() -> void:
	with_pc(func() -> void:
		ui.show_message("PC connected", "The headset is connected by USB cable." if link.on_usb() else "Address: %s" % link.address(), [
			["Scans on the PC", pc_scans_page], ["Other IP address", address_page.bind(pc_page)]], main_menu))


func notice(text: String) -> void:
	set_passthrough(true)
	ui.show_message("Note", text, [["Main menu", main_menu]], main_menu)
	ui.open(camera.global_transform)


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
	if xr and xr.is_initialized():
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
				notice("The headset cannot record without access to the cameras and spatial data.")
				return
	with_pc(_record.bind(true), _record.bind(false))


## With a PC the photos are sent while recording, so there is no long upload at the end.
func _record(with_live: bool) -> void:
	set_passthrough(true)
	_scan_origin = origin.transform
	origin.transform = Transform3D.IDENTITY
	if not recorder.start():
		origin.transform = _scan_origin
		return
	if with_live:
		live.start(recorder.folder)
	ui.close()


func _finish_recording() -> void:
	await recorder.stop()
	live.finish()
	origin.transform = _scan_origin
	hud.visible = false
	ui.open(camera.global_transform)
	if recorder.images < 10 or recorder.depths < 5:
		var text := "Not enough recorded (%d photos). Walk through the room for 1 to 2 minutes to get a scan." % recorder.images
		live.discard(recorder.folder)
		delete_recording(recorder.folder)
		notice(text)
		return
	ui.show_message("Recording finished", "%d photos taken" % recorder.images, [
		["Compute on the PC", compute.bind(recorder.folder)], ["Later", main_menu]], main_menu)


func compute(folder: String) -> void:
	if _computing:
		notice("A transfer or computation is already running.")
		return
	with_pc(_compute_now.bind(folder))


func _compute_now(folder: String) -> void:
	_computing = true
	var page := ui.show_progress("Compute scan", "Preparing", [["Continue in background", main_menu]])
	var show := func(text: String, fraction: float) -> void:
		if page == ui.page:
			ui.set_progress(text, fraction)
	link.progress.connect(show)
	show.call("Sending the last photos", -1.0)
	await live.settle(folder)
	var path := ""
	var problem := ""
	var backends: Variant = await link.call_json(HTTPClient.METHOD_GET, "/api/backends")
	if backends is Array:
		# The preview is always there; prefer anything better that works on this PC.
		var choice := "preview"
		for b: Dictionary in backends:
			if b.available and b.id != "preview":
				choice = b.id
				break
		path = await link.compute(folder, choice)
	if path == "":
		problem = link.error
	else:
		FileAccess.open(folder + "/computed", FileAccess.WRITE).close()
	link.progress.disconnect(show)
	_computing = false
	# Someone who went on to do something else finds the scan in the list instead.
	if page != ui.page:
		return
	if path == "":
		notice(problem)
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
		_vr_controls(delta)
		if recorder.running:
			hud.follow(camera.global_transform, delta)
	elif shot_path == "":
		var move := Vector3(
				int(Input.is_physical_key_pressed(KEY_D)) - int(Input.is_physical_key_pressed(KEY_A)), 0,
				int(Input.is_physical_key_pressed(KEY_S)) - int(Input.is_physical_key_pressed(KEY_W)))
		origin.position += (origin.basis * move).normalized() * delta * 1.5


func _on_button(button: String, hand: XRController3D) -> void:
	if not in_vr:
		return
	match button:
		"menu_button", "by_button":
			if recorder.running:
				_finish_recording()
			elif not ui.is_open():
				main_menu()
			elif cloud:
				resume_scan()
			else:
				ui.place(camera.global_transform)
		"trigger_click", "ax_button":
			if ui.is_open():
				ui.press(hand, true)
		"grip_click":
			ui.grab(hand, true)


func _on_release(button: String, hand: XRController3D) -> void:
	if in_vr and ui.is_open():
		match button:
			"trigger_click", "ax_button": ui.press(hand, false)
			"grip_click": ui.grab(hand, false)


## Stick forward aims, letting go jumps. Stick sideways turns in steps.
func _vr_controls(delta: float) -> void:
	if ui.is_open():
		_watch_cable(delta)
		ui.update([left_hand, right_hand], camera.global_transform, delta)
		return
	var stick := right_hand.get_vector2("primary")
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
	print("Sorting: %.0f ms, frame: %.1f ms" % [cloud.last_sort_ms, (Time.get_ticks_usec() - t) / 60000.0])
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(shot_path)
	get_tree().quit()
