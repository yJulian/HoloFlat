class_name Main
extends Node3D
## Viewer for .holo scans, in the headset (OpenXR), on a phone and as a desktop window. In the headset the app
## starts as a 2D window. Only recording and looking at a scan need the room, which is a second
## process of the same app. Both stay open, and one tells the other what to do, see switch_to().
## Desktop: godot --path viewer -- <file.holo>
##          godot --path viewer -- --server http://PC:47110 --code <pairing code>
##          godot --path viewer -- --server http://PC:47110 --meet <code of a meeting>
##          godot --path viewer -- --scans <folder>
## Normally started with "holoflat view", or as HoloFlat-Viewer.exe, which lists the scans beside it.
## Everything that only the PC has is in desktop.gd, and what only the phone has in phone.gd.
## Meetings, the connection to the PC and recordings have their pages in meeting_pages.gd, pc_pages.gd and recording_pages.gd.

const EYE_HEIGHT := 1.6
const SHORTEST_PINCH := 0.25 # seconds; bare hands touch their fingers all the time
const TASK := "user://task-%s.json" # for "room" or "window"

var teleport := Teleport.new()
var origin: XROrigin3D
var camera: XRCamera3D
var right_hand: XRController3D
var cloud: SplatCloud
var arc := MeshInstance3D.new()
var in_vr := false # the room: the headset shows 3D
var in_window := false # a 2D window of the headset, only pages
var phone: Phone # only on a phone, where the pages and the scan share one screen
var hybrid := false # the app can switch between the two
var switched := [] # instead of switching, on the desktop in tests/flow.gd
var _away := false # the other side is in front
var aiming := false
var pinching: XRController3D # a bare hand that aims
var _pinch_time := 0.0
var turned := false
var _head := Vector2.ZERO # where the head was in the play space, last frame
var shot_path := ""
var shot_look := Vector2.ZERO
var desktop: Desktop # only on the PC
var choices: Settings # only on the headset and the phone
var detail: Detail # only where scans can be seen on these
var link := PcLink.new()
var pc := PcPages.new(self)
var meetings := MeetingPages.new(self)
var recording := RecordingPages.new(self)
var recorder: Recorder
var live := LiveUpload.new()
var ui: QuestUi
var hud: Hud
var left_hand: XRController3D
var hands: Hands # only in the headset
var passthrough := false
var scan_path := "" # of the scan that is open
var _loading: Thread
var _exchanging: Thread # loads other splats for the scan that is open
var _reading: HoloFile # by one of the two
var _changing := false # until these can be seen
var _detail_page := -1 # the page where one chooses how many
var _boundary: Object
var _boundary_retry := 0.0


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
	var on_phone := OS.has_feature("phone") or OS.get_cmdline_user_args().has("--phone-ui")
	for part: Node in [link, pc, meetings, recording]:
		add_child(part)
	recorder = PhoneRecorder.new() if on_phone else HeadsetRecorder.new()
	add_child(recorder)
	add_child(live)
	live.setup(link)
	recorder.saved.connect(live.add)
	recorder.setup(camera)
	recorder.failed.connect(notice)
	for hand: XRController3D in [left_hand, right_hand]:
		hand.button_pressed.connect(_on_button.bind(hand))
		hand.button_released.connect(_on_release.bind(hand))
	for plugin: String in ["HoloQuest", "HoloPhone"]:
		if Engine.has_singleton(plugin):
			Engine.get_singleton(plugin).connect("file_picked", open)
			Engine.get_singleton(plugin).connect("file_failed", notice)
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
	hybrid = OS.has_feature("android") and Engine.has_singleton("HoloQuest") \
			and Engine.has_singleton("OpenXRHybridApp") and Engine.get_singleton("OpenXRHybridApp").is_hybrid_app()
	# The options are for tests/flow.gd.
	in_window = not headset and (hybrid or OS.get_cmdline_user_args().has("--window-ui"))
	in_vr = headset or OS.get_cmdline_user_args().has("--headset-ui")
	if headset:
		DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
		get_viewport().use_xr = true
		if Engine.has_singleton("OpenXRMetaBoundaryVisibilityExtension"):
			_boundary = Engine.get_singleton("OpenXRMetaBoundaryVisibilityExtension")
			_boundary.connect("openxr_meta_boundary_visibility_changed", func(on: bool) -> void:
				print("HoloFlat boundary visible: %s" % on))
	if in_vr or in_window or on_phone:
		choices = Settings.new("user://headset.cfg")
		choices.changed.connect(func(_name: String) -> void: choices.save())
		ui = PhoneUi.new() if on_phone else QuestUi.new(in_window)
		add_child(ui)
		ui.section_chosen.connect(show_section)
	if in_window and Engine.has_singleton("HoloQuest"):
		var quest: Object = Engine.get_singleton("HoloQuest")
		if quest.has_java_method("canShowStereo") and quest.canShowStereo():
			ui.window_stereo = quest
	if in_vr or on_phone:
		detail = Detail.new(choices)
		add_child(detail)
		detail.changed.connect(change_detail)
	if on_phone:
		phone = Phone.new(ui, recorder, camera, teleport, choices)
		add_child(phone)
		detail.fixed_rate = Phone.RATE
		phone.menu_wanted.connect(scan_menu)
		phone.finish_wanted.connect(recording.finish)
		recorder.changed.connect(func(photos: int, hint: String, good: bool) -> void:
			phone.hud.show_state(photos, recorder.coverage.share(), hint, good, live.text(), live.state != LiveUpload.WAITING))
		get_tree().quit_on_go_back = false
	if in_vr:
		hud = Hud.new()
		add_child(hud)
		hands = Hands.new(headset)
		origin.add_child(hands)
		hands.menu_wanted.connect(_on_menu)
		recorder.changed.connect(func(photos: int, hint: String, good: bool) -> void:
			hud.show_state(photos, recorder.coverage.share(), hint, good, live.text(), live.state != LiveUpload.WAITING))
		set_passthrough(true)
	if in_window:
		var w := get_window()
		w.content_scale_size = QuestUi.PIXELS
		w.content_scale_mode = Window.CONTENT_SCALE_MODE_CANVAS_ITEMS
		w.content_scale_aspect = Window.CONTENT_SCALE_ASPECT_EXPAND
		w.disable_3d = true
		OS.low_processor_usage_mode = true
		get_tree().quit_on_go_back = false

	var file := ""
	var scans := ""
	var server := ""
	var code := ""
	var meet := ""
	var settings := "user://viewer.cfg"
	var args := OS.get_cmdline_user_args()
	var i := 0
	while i < args.size():
		var value := args[i + 1] if i + 1 < args.size() else ""
		match args[i]:
			"--server": server = value; i += 1
			"--scans": scans = value; i += 1
			"--code": code = value; i += 1
			"--meet": meet = value; i += 1
			"--settings": settings = value; i += 1
			"--headset-ui", "--window-ui", "--phone-ui", "--repair": pass
			"--out": i += 1
			"--shot": shot_path = value; i += 1
			"--look": shot_look = Vector2(value.get_slice(",", 0).to_float(), value.get_slice(",", 1).to_float()); i += 1
			_: file = args[i]
		i += 1
	if ui == null and OS.has_feature("template"): # HoloFlat-Viewer.exe, perhaps on a PC without the PC program
		var here := OS.get_executable_path().get_base_dir()
		if scans == "" and scan_among(DirAccess.get_files_at(here)) != "":
			scans = here
		if file == "":
			file = scan_among(OS.get_cmdline_args())
	if ui == null:
		scans = scans.simplify_path() # the PC program writes \ between folders
		file = file.simplify_path()
		recorder.process_mode = Node.PROCESS_MODE_DISABLED # only for the headset, and it would have every frame drawn again
		desktop = Desktop.new()
		add_child(desktop)
		desktop.open_wanted.connect(func(path: String, stay: bool) -> void:
			if stay:
				change_detail()
			else:
				open(path))
		desktop.setup(camera, teleport, scans, "" if shot_path != "" else settings)
	if server != "" and meet != "" and ui == null:
		meetings.join_from_desktop(server.trim_suffix("/"), meet)
	elif server != "" and ui == null:
		pc.open_from_server(server.trim_suffix("/"), code)
	elif file != "":
		open(file)
	elif ui:
		var task := _take_task()
		if in_vr and task.get("do", "") != "record": # the head pose arrives a moment after the start
			await get_tree().create_timer(1.0).timeout
		carry_on(task)


## A file that was dropped on the icon of the program or opened with it comes without "--" before it.
static func scan_among(args: PackedStringArray) -> String:
	for a in args:
		if not a.begins_with("-") and a.get_extension().to_lower() == "holo":
			return a
	return ""


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_GO_BACK_REQUEST and (in_window or phone) and not _go_back():
		get_tree().quit()
	elif what == NOTIFICATION_APPLICATION_RESUMED and _away:
		_away = false
		var task := _take_task()
		if in_window or not task.is_empty():
			carry_on(task)


## The back gesture. False if there is nothing to go back to.
func _go_back() -> bool:
	if ui.is_open():
		return ui.go_back()
	if recorder.running:
		recording.finish()
	else:
		scan_menu()
	return true


# --- window and room


## Brings the room or the window to the front. `task` says what carry_on() does there. False if the
## app cannot switch, then everything happens where the person is.
func switch_to(room: bool, task := {}) -> bool:
	if room == in_vr or phone:
		return false
	if not hybrid:
		switched = [room, task]
		return in_window
	ui.show_progress("One moment", "Opening the room" if room else "Back to the window")
	await get_tree().create_timer(0.1).timeout # so that this can still be seen
	task.url = link.url # so that the other side need not search
	var file := FileAccess.open(TASK % ("room" if room else "window"), FileAccess.WRITE)
	file.store_string(JSON.stringify(task))
	file.close()
	_away = Engine.get_singleton("HoloQuest").show(room)
	return _away


## What the other side left to do here, empty if nothing.
func _take_task() -> Dictionary:
	var path := TASK % ("room" if in_vr else "window")
	if not hybrid or not FileAccess.file_exists(path):
		return {}
	var task: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	DirAccess.remove_absolute(path)
	return task if task is Dictionary else {}


func carry_on(task: Dictionary) -> void:
	link.read_settings() # the other side may have paired since
	choices.read()
	if task.get("url", "") != "":
		link.url = task.url
	match task.get("do", ""):
		"record":
			recording.record(task.live)
		"open":
			open(task.path)
		"meet":
			meetings.meet(task.path, task.meeting)
		"look":
			recording.preview_page(task.folder)
		"compute":
			recording.compute(task.folder)
		"recordings":
			recording.recordings_page()
			for r: Dictionary in recording.recordings():
				if r.folder == task.get("folder", ""):
					recording.recording_page(r)
			pc.look_for_pc()
		"scans":
			scans_page()
			pc.look_for_pc()
		_:
			main_menu()
			pc.look_for_pc()


func show_section(name_: String) -> void:
	match name_:
		"home": main_menu()
		"scans": scans_page()
		"recordings": recording.recordings_page()
		"meet": meetings.meet_page()
		"pc": pc.pc_page()
		"settings": settings_page()


func show_message(text: String) -> void:
	if ui:
		if text != "":
			ui.show_progress("One moment", text)
			ui.open(camera.global_transform)
	elif text != "":
		desktop.show_loading(text)
	if text != "":
		print(text)


func open(path: String) -> void:
	if _loading or await switch_to(true, { "do": "open", "path": path }):
		return
	meetings.leave()
	show_message("Loading the scan …")
	var start := Time.get_ticks_msec()
	var file := HoloFile.new()
	var splats := SplatCloud.new()
	_reading = file
	_loading = Thread.new()
	_loading.start(_read.bind(file, splats, path, desktop.budget() if desktop else detail.begin(HoloFile.about(path))))
	while _loading.is_alive():
		if desktop:
			desktop.show_loading("Loading the scan", file.progress)
		await get_tree().process_frame
	_loading.wait_to_finish()
	_loading = null
	_reading = null # it is large
	if file.error != "":
		splats.free()
		if cloud and detail:
			detail.undo()
		fail(file.error)
		change_detail()
		return
	if cloud:
		cloud.queue_free()
	scan_path = path
	cloud = splats
	add_child(cloud)
	cloud.setup(file)
	teleport.setup(file.manifest)
	(arc.mesh as ImmediateMesh).clear_surfaces()
	if desktop:
		desktop.show_scan(path, file, cloud, false)
	elif phone:
		phone.touch.begin(file)
		resume_scan()
	else:
		to_start()
		resume_scan()
	if desktop:
		print("%d of %d splats loaded" % [file.positions.size(), file.manifest.splat_count])
	else:
		detail.tell(file, (Time.get_ticks_msec() - start) / 1000.0)
	if shot_path != "":
		take_shot()
	change_detail() # somebody may have chosen another number meanwhile


## On a thread.
static func _read(file: HoloFile, splats: SplatCloud, path: String, budget: int) -> void:
	file.read(path, budget)
	if file.error == "":
		splats.prepare(file)


## After another number of splats was chosen for the scan that is open. The old ones stay until the new ones are loaded and
## sorted, and nothing else changes: not the place, the view, the menu or the meeting.
func change_detail() -> void:
	if _changing: # it looks again when it is done
		return
	_changing = true
	while cloud and not _loading and HoloFile.choose(cloud.manifest, _budget()) != cloud.version:
		_show_detail()
		if not await _exchange():
			break
	_changing = false
	_show_detail()


func _budget() -> int:
	return desktop.budget() if desktop else detail.budget()


## False if the file cannot be read any more.
func _exchange() -> bool:
	var start := Time.get_ticks_msec()
	var old := cloud
	var next := SplatCloud.new()
	var file := HoloFile.new()
	_reading = file
	_exchanging = Thread.new()
	_exchanging.start(_read.bind(file, next, scan_path, _budget()))
	while _exchanging.is_alive():
		file.stopped = _loading != null or cloud != old # another scan was opened
		await get_tree().process_frame
	_exchanging.wait_to_finish()
	_exchanging = null
	if _reading == file:
		_reading = null
	if file.error != "":
		next.free()
		if not file.stopped:
			fail(file.error)
		return file.stopped
	next.visible = false
	add_child(next)
	next.setup(file)
	while not next.has_order:
		if detail:
			next.budget = detail.wanted_splats()
		next.update_order(camera.global_position)
		await get_tree().process_frame
	if _loading or cloud != old:
		next.queue_free()
		return true
	cloud = next
	cloud.visible = not passthrough
	old.queue_free()
	if phone:
		phone.touch.begin(file, true)
	if desktop:
		desktop.show_scan(scan_path, file, cloud, true)
	else:
		detail.tell(file, (Time.get_ticks_msec() - start) / 1000.0)
	return true


## A thread must not outlive what it works on.
func _exit_tree() -> void:
	if _reading:
		_reading.stopped = true
	for t: Thread in [_loading, _exchanging]:
		if t:
			t.wait_to_finish()


func fail(text: String) -> void:
	if ui:
		notice(text)
	else:
		printerr(text)
		desktop.show_problem(text)
	if shot_path != "":
		get_tree().quit(1)


## Leaves the window and returns to the scan that is open.
func resume_scan() -> void:
	if in_vr:
		ui.close()
		set_passthrough(false)
	elif phone:
		ui.close()
		phone.touch.apply_fov() # a recording may have changed it


func main_menu() -> void:
	if in_vr and hybrid:
		if cloud:
			scan_menu()
		else:
			switch_to(false)
		return
	set_passthrough(true)
	ui.show_home(recording.guide_page, latest(), pick_file, resume_scan if cloud else Callable())
	ui.open(camera.global_transform)


## All that stays in the room while a scan is open. Everything else is in the window.
func scan_menu() -> void:
	set_passthrough(true)
	if meetings.meeting:
		meetings.show_meeting()
		return
	var how := "Push the right stick forward to aim and let go to jump there.\nTurn with the stick to the sides."
	if Hands.is_bare(left_hand) or Hands.is_bare(right_hand):
		how = "Pinch and hold to aim, let go to jump there.\nFor this menu, turn your left palm to your face and pinch."
	if phone:
		how = "Pull with one finger to look around and tap to go somewhere.\nTwo fingers walk."
	ui.show_message("Scan", how, [
		["Back to the scan", resume_scan],
		["Back to the start", func() -> void:
			to_start()
			resume_scan()],
		["Meet here", meetings.open_meeting],
		["Settings", detail_page],
		["Other scans", scans_page if phone else switch_to.bind(false, { "do": "scans" })],
		["Main menu", main_menu] if phone else ["Close", switch_to.bind(false)]], resume_scan, "cube")
	ui.select("")
	ui.open(camera.global_transform)


# --- settings


func settings_page() -> void:
	_detail_page = _show_settings()


## The same from the menu of the scan.
func detail_page() -> void:
	set_passthrough(true)
	_detail_page = _show_settings(scan_menu)
	ui.select("")
	ui.open(camera.global_transform)


func _show_settings(back := Callable()) -> int:
	return ui.show_settings(choices.of("headset_splats"), choices.of("follow_floor"), _about_detail(), _choose_splats,
			Callable() if phone else func(on: bool) -> void: choices.put("follow_floor", on), back,
			choices.of("headset_fps"), Callable() if phone else func(fps: int) -> void: choices.put("headset_fps", fps))


## Automatic starts afresh each time it is chosen. Perhaps something else slowed the headset down the last time.
func _choose_splats(n: int) -> void:
	if n < 0:
		choices.put("automatic", {})
	choices.put("headset_splats", n)


func _about_detail() -> String:
	if cloud == null:
		return ""
	if _changing:
		return "The scan gets other splats, one moment"
	if cloud.version.name == "by distance":
		if cloud.is_finest:
			return "Full detail everywhere, with %s splats" % QuestUi.with_commas(cloud.shown)
		return "Here, full detail up to %s m around you and less further away, with %s splats" % [String.num(cloud.reach, 1), QuestUi.with_commas(cloud.shown)]
	return "%s of the %s splats of this scan are shown" % [QuestUi.with_commas(roundi(cloud.version.count * cloud.version.share)),
			QuestUi.with_commas(int(cloud.manifest.splat_count))]


func _show_detail() -> void:
	if ui and ui.is_open() and ui.page == _detail_page:
		ui.tell_detail(_about_detail())


# --- lists


## The newest recordings that are not computed yet and the newest scans, as cards.
func latest() -> Array:
	var all := recording.recordings().filter(func(r: Dictionary) -> bool: return not r.computed)
	all.append_array(Library.scans("user://scans"))
	all.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a.created > b.created)
	return all.slice(0, ui.columns).map(func(e: Dictionary) -> Array:
		return recording.recording_card(e) if e.has("folder") else scan_card(e, open.bind(e.path)))


func scan_card(s: Dictionary, action: Callable) -> Array:
	var photo := ""
	for r: Dictionary in recording.recordings():
		if r.title == s.title: # recorded with this headset
			photo = r.photo
	var size := "%dk splats" % int(s.splats / 1000.0)
	return [Library.nice_title(s.title), size if Library.nice_title(s.title) != s.title else "%s, %s" % [Library.day(s.created), size], action, photo, "cube"]


func scan_tabs(on_pc: bool) -> Array:
	return [["On this " + ui.device, not on_pc, scans_page], ["On the PC", on_pc, pc.pc_scans_page]]


func scans_page() -> void:
	var items := Library.scans("user://scans").map(func(s: Dictionary) -> Array: return scan_card(s, open.bind(s.path)))
	ui.show_grid("scans", items, ["There is no scan here yet.\nLoad one from the PC or record a room.", "Record a room", recording.guide_page], scan_tabs(false))


# --- what all pages need


func notice(text: String) -> void:
	set_passthrough(true)
	ui.show_message("Note", text, [["Main menu", main_menu]], main_menu)
	ui.open(camera.global_transform)


func pick_file() -> void:
	if phone:
		phone.pick_file()
	elif Engine.has_singleton("HoloQuest"):
		Engine.get_singleton("HoloQuest").pickFile()


## Menus and recording show the real room, a scan replaces it. The headset only allows
## hiding its boundary while the real room is visible, so the two are switched together.
func set_passthrough(on: bool) -> void:
	if not in_vr or on == passthrough:
		return
	passthrough = on
	hands.visible = not on # the real ones can be seen
	_stop_aiming()
	_boundary_retry = 0.0
	if not on and _boundary:
		_boundary.set_boundary_visible(true) # must come before the blend mode changes
	var xr := XRServer.find_interface("OpenXR")
	if xr and xr.is_initialized():
		xr.environment_blend_mode = XRInterface.XR_ENV_BLEND_MODE_ALPHA_BLEND if on else XRInterface.XR_ENV_BLEND_MODE_OPAQUE
		# Coarser towards the edges of the view, where the lenses are not sharp either. Low keeps the text of the menus sharp.
		# Never 0, because Godot prepares its images for this only if it is on while it makes them.
		(xr as OpenXRInterface).foveation_level = 1 if on else 3
	get_viewport().transparent_bg = on
	if cloud:
		cloud.visible = not on
	if meetings.meeting:
		meetings.meeting.visible = not on


## Requests are refused until the session runs, so ask again until it worked.
func _hide_boundary(delta: float) -> void:
	_boundary_retry -= delta
	if _boundary and passthrough and _boundary_retry <= 0.0 and _boundary.is_boundary_visible():
		_boundary_retry = 2.0
		_boundary.set_boundary_visible(false)


# --- moving around


## Puts the person where the scan starts, in front of it if it is an object.
func to_start() -> void:
	if phone:
		phone.touch.start_again()
		return
	var scan := cloud.manifest
	var s: Dictionary = scan.spawn
	origin.rotation.y = 0.0 if scan.kind == "object" else float(s.yaw)
	stand_at(Vector3(s.position[0], s.position[1], s.position[2]))
	if scan.kind == "object":
		# Start in front of an object instead of inside it.
		stand_at(Vector3(origin.position.x, s.position[1], origin.position.z + scan.max[2] - s.position[2] + 1.0))


## Puts the person's head, not the play space centre, above the target.
func stand_at(p: Vector3) -> void:
	var offset := camera.global_position - origin.global_position
	teleport.forget(camera.position.y)
	origin.global_position = Vector3(p.x - offset.x, p.y - teleport.climbed, p.z - offset.z)


func turn(angle: float) -> void:
	var head := camera.global_position
	origin.rotate_y(angle)
	origin.global_position += head - camera.global_position


func _process(delta: float) -> void:
	if cloud and cloud.visible:
		if detail:
			cloud.budget = detail.wanted_splats()
		cloud.update_order(camera.global_position)
	if in_vr:
		_hide_boundary(delta)
		_vr_controls(delta)
		_follow_floor(delta)
		detail.update(cloud if not (passthrough or ui.is_open() or _loading or _changing) else null)
		if recorder.running and not ui.is_open():
			hud.follow(camera.global_transform, delta, Hands.is_bare(left_hand))
	elif in_window:
		pc.watch_cable(delta)
	elif phone:
		phone.update(cloud)
		detail.update(cloud if not (ui.is_open() or _loading or _changing or recorder.running) else null)


func _on_button(button: String, hand: XRController3D) -> void:
	if not in_vr:
		return
	match button:
		"menu_button", "by_button":
			_on_menu()
		"trigger_click", "ax_button":
			if hands.is_calling(hand):
				return
			if ui.is_open():
				ui.press(hand, true, Hands.is_bare(hand))
			elif not passthrough and Hands.is_bare(hand):
				_stop_aiming()
				pinching = hand
		"grip_click":
			if not Hands.is_bare(hand): # a relaxed hand is half a fist
				ui.grab(hand, true)


func _on_menu() -> void:
	if recorder.running and ui.is_open():
		recording.go_on()
	elif recorder.running:
		recording.finish()
	elif not ui.is_open():
		main_menu()
	elif cloud:
		resume_scan()
	else:
		ui.place(camera.global_transform)


func _on_release(button: String, hand: XRController3D) -> void:
	if not in_vr:
		return
	match button:
		"trigger_click", "ax_button":
			if hand == pinching:
				var t := teleport.aim(hand.global_position, -hand.global_basis.z)
				var meant := _pinch_time >= SHORTEST_PINCH and hand.get_has_tracking_data() and not hands.is_calling(hand)
				_stop_aiming()
				if meant and t.valid:
					stand_at(t.hit)
			elif ui.is_open():
				ui.press(hand, false, Hands.is_bare(hand))
		"grip_click":
			if ui.is_open():
				ui.grab(hand, false)


func _stop_aiming() -> void:
	aiming = false
	pinching = null
	_pinch_time = 0.0
	(arc.mesh as ImmediateMesh).clear_surfaces()


## Stick forward aims, letting go jumps. Stick sideways turns in steps. Bare hands aim while they pinch.
func _vr_controls(delta: float) -> void:
	if ui.is_open():
		pc.watch_cable(delta)
		ui.update([left_hand, right_hand], camera.global_transform, delta)
		return
	var stick := right_hand.get_vector2("primary")
	if passthrough:
		return
	if pinching:
		_pinch_time += delta
		if not pinching.get_has_tracking_data() or hands.is_calling(pinching):
			_stop_aiming()
		elif _pinch_time >= SHORTEST_PINCH:
			draw_arc_line(teleport.aim(pinching.global_position, -pinching.global_basis.z))
		return
	if stick.y > 0.7:
		aiming = true
	if aiming:
		var t := teleport.aim(right_hand.global_position, -right_hand.global_basis.z)
		draw_arc_line(t)
		if stick.length() < 0.3:
			_stop_aiming()
			if t.valid:
				stand_at(t.hit)
	elif absf(stick.x) > 0.7 and not turned:
		turned = true
		turn(-signf(stick.x) * PI / 4.0)
	elif absf(stick.x) < 0.3:
		turned = false


## While the head walks sideways, the floor of the scan pulls the play space up or down, as far as the way goes.
func _follow_floor(delta: float) -> void:
	var now := Vector2(camera.position.x, camera.position.z)
	var walked := now.distance_to(_head)
	_head = now
	var below := NAN
	var feet := origin.global_position.y + teleport.climbed
	# More than half a metre in one frame is the tracking, not a step.
	if cloud and not ui.is_open() and not passthrough and walked <= 0.5 and choices.of("follow_floor"):
		below = teleport.follow(camera.global_position, feet)
	if is_nan(below):
		teleport.forget(camera.position.y)
	elif not teleport.is_climbing(below, camera.position.y, walked, delta):
		feet = origin.global_position.y + teleport.climbed
		origin.global_position.y += Teleport.lift(below - feet, walked, delta)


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


## For automatic tests: saves one picture and quits.
func take_shot() -> void:
	desktop.settings.put("draw_when_needed", false) # otherwise there would be nothing to measure
	desktop.settings.put("vsync", false)
	desktop.settings.put("fixer", OS.get_cmdline_user_args().has("--repair"))
	desktop.controls.look(shot_look)
	await get_tree().process_frame
	while not cloud.is_sorted():
		await get_tree().process_frame
	var t := Time.get_ticks_usec()
	for i in 60:
		await get_tree().process_frame
	print("Sorting: %.0f ms, frame: %.1f ms" % [cloud.last_sort_ms, (Time.get_ticks_usec() - t) / 60000.0])
	while not desktop.is_repaired():
		await get_tree().process_frame
	if desktop.fixer.last_ms > 0:
		print("Fixer: %d ms" % desktop.fixer.last_ms)
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(shot_path)
	get_tree().quit()
