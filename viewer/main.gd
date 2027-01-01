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

const EYE_HEIGHT := 1.6
const ENOUGH_SHARE := 0.5 # of what was seen; two minutes in a living room gave 0.6
const SHORTEST_PINCH := 0.25 # seconds; bare hands touch their fingers all the time
const MICROPHONE := "android.permission.RECORD_AUDIO"
const TASK := "user://task-%s.json" # for "room" or "window"
const PC_CODE: Array[int] = [6, 12] # digits of a meeting over the PC, and over a server for several people
const PERMISSIONS: Array[String] = ["horizonos.permission.HEADSET_CAMERA", "com.oculus.permission.USE_SCENE"]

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
var recorder: Recorder
var live := LiveUpload.new()
var ui: QuestUi
var hud: Hud
var left_hand: XRController3D
var hands: Hands # only in the headset
var passthrough := false
var meeting: Meeting # with others in the scan that is open
var _path := "" # of that scan
var _meeting_page := -1 # the menu that shows who is there
var _door_page := -1 # the one that asks whether somebody may come in
var _loading: Thread
var _exchanging: Thread # loads other splats for the scan that is open
var _reading: HoloFile # by one of the two
var _changing := false # until these can be seen
var _detail_page := -1 # the page where one chooses how many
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
	var on_phone := OS.has_feature("phone") or OS.get_cmdline_user_args().has("--phone-ui")
	add_child(link)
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
		phone.finish_wanted.connect(_finish_recording)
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
		_join_from_desktop(server.trim_suffix("/"), meet)
	elif server != "" and ui == null:
		open_from_server(server.trim_suffix("/"), code)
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
		_finish_recording()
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
			_record(task.live)
		"open":
			open(task.path)
		"meet":
			_meet(task.path, task.meeting)
		"look":
			preview_page(task.folder)
		"compute":
			compute(task.folder)
		"recordings":
			recordings_page()
			for r: Dictionary in recordings():
				if r.folder == task.get("folder", ""):
					recording_page(r)
			look_for_pc()
		"scans":
			scans_page()
			look_for_pc()
		_:
			main_menu()
			look_for_pc()


func show_section(name_: String) -> void:
	match name_:
		"home": main_menu()
		"scans": scans_page()
		"recordings": recordings_page()
		"meet": meet_page()
		"pc": pc_page()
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
	leave_meeting()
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
	_path = path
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
	_exchanging.start(_read.bind(file, next, _path, _budget()))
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
		desktop.show_scan(_path, file, cloud, true)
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
	ui.show_home(guide_page, latest(), pick_file, resume_scan if cloud else Callable())
	ui.open(camera.global_transform)


## All that stays in the room while a scan is open. Everything else is in the window.
func scan_menu() -> void:
	set_passthrough(true)
	if meeting:
		_show_meeting()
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
		["Meet here", _open_meeting],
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
			Callable() if phone else func(on: bool) -> void: choices.put("follow_floor", on), back)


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
	return "%s of the %s splats of this scan are shown" % [QuestUi.with_commas(roundi(cloud.version.count * cloud.version.share)),
			QuestUi.with_commas(int(cloud.manifest.splat_count))]


func _show_detail() -> void:
	if ui and ui.is_open() and ui.page == _detail_page:
		ui.tell_detail(_about_detail())


# --- meetings


func meet_page() -> void:
	var others := _to_server(meet_page, meet_page) if DirectMeeting.is_possible() else []
	ui.show_meet(Meeting.me(), Meeting.COLORS, func(c: Color) -> void: Meeting.set_me("color", c), name_page, join_page, others)


func name_page() -> void:
	ui.show_letters("Your name", "It hangs above your egg, where the others can see it.", Meeting.me().name, 12, "Save", func(t: String) -> void:
		Meeting.set_me("name", t)
		meet_page(), meet_page)


func join_page() -> void:
	var lengths := PC_CODE + ([DirectMeeting.code_length()] as Array[int] if DirectMeeting.is_possible() else [] as Array[int])
	ui.show_keypad("Join a meeting", "Enter the code. Whoever opened the meeting can see it.", "", lengths.max(), false, "Join",
			func(t: String) -> bool: return lengths.has(t.length()), _join, meet_page)


## The length of the code tells which way it is. Whoever has one needs no pairing.
func _join(code: String) -> void:
	if PC_CODE.has(code.length()):
		with_pc(_join_now.bind(code), Callable(), false)
	else:
		_knock(code)


## Over the internet. The scan is fetched here, and the room then takes the place in the meeting over.
func _knock(code: String) -> void:
	if DirectMeeting.server() == "":
		server_page(_knock.bind(code), join_page)
		return
	var page := ui.show_progress("Join a meeting", "Connecting to the meeting server", [["Cancel", meet_page]])
	var way := DirectMeeting.new()
	var end := { "path": "", "why": "" }
	var show := func(text: String, fraction: float) -> void:
		if page == ui.page:
			ui.set_progress(text, fraction)
	way.waiting.connect(show.bind("Waiting for somebody to let you in", -1.0))
	way.progress.connect(show)
	way.fetched.connect(func(path: String) -> void: end.path = path)
	way.over.connect(func(why: String) -> void: end.why = why)
	add_child(way)
	way.knock(DirectMeeting.server(), code, Meeting.me())
	while page == ui.page and end.path == "" and end.why == "":
		await get_tree().process_frame
	if page != ui.page:
		way.leave()
	elif end.why != "":
		way.queue_free()
		ui.show_message("Not joined", end.why, [["Enter again", join_page]] + _to_server(_knock.bind(code), join_page), meet_page, "people")
	else:
		var invitation := way.hand_over()
		way.queue_free()
		_meet(end.path, invitation)


## The button for the page below, unless the app only knows its own server.
func _to_server(then: Callable, back: Callable) -> Array:
	return [] if DirectMeeting.has_own_server() else [["Meeting server", server_page.bind(then, back)]]


## Where people find each other over the internet. Everybody types it in once.
func server_page(then: Callable, back: Callable) -> void:
	ui.show_letters("Meeting server", "The address that all of you use, for example meet.example.org.", DirectMeeting.server(), 50, "Next",
			func(t: String) -> void:
				if t == "":
					return
				if t != DirectMeeting.server():
					Meeting.set_me("password", null)
				Meeting.set_me("server", t)
				then.call(), back, true)


func password_page(then: Callable, back: Callable) -> void:
	ui.show_letters("Password", "Whoever opens meetings on %s needs it. Guests do not." % DirectMeeting.server(), "", 40, "Next",
			func(t: String) -> void:
				Meeting.set_me("password", t)
				then.call(), back, true, true)

func _join_now(code: String) -> void:
	var page := ui.show_progress("Join a meeting", "Looking for the meeting")
	var invitation: Variant = await link.join(code)
	if page != ui.page:
		return
	if not invitation is Dictionary:
		ui.show_message("Not joined", link.error, [["Enter again", join_page],
				["Other IP address", address_page.bind(_join.bind(code), Callable(), false)]], meet_page, "people")
		return
	var show := func(text: String, fraction: float) -> void:
		if page == ui.page:
			ui.set_progress(text, fraction)
	link.progress.connect(show)
	var path := await link.fetch_for(invitation)
	link.progress.disconnect(show)
	if page != ui.page:
		return
	if path == "":
		notice(link.error)
	else:
		_meet(path, invitation)


func _join_from_desktop(server: String, code: String) -> void:
	show_message("Joining the meeting …")
	link.url = server
	var invitation: Variant = await link.join(code)
	var path := await link.fetch_for(invitation) if invitation is Dictionary else ""
	if path == "":
		fail(link.error)
	else:
		_meet(path, invitation)


func _meet(path: String, invitation: Dictionary) -> void:
	if await switch_to(true, { "do": "meet", "path": path, "meeting": invitation }):
		return
	await open(path)
	if cloud and _path == path:
		_enter(invitation)


func _open_meeting() -> void:
	if not DirectMeeting.is_possible():
		_open_over_pc()
		return
	ui.show_message("Meet here", "Over the internet, the devices connect directly and yours sends the scan.\nIn the same network, all of that can go over your PC.", [
			["Over the internet", _open_direct], ["Over the PC", _open_over_pc]], scan_menu, "people")


func _open_direct() -> void:
	var server := DirectMeeting.server()
	if server == "":
		server_page(_open_direct, _open_meeting)
	elif Meeting.setting("password", null) == null and not DirectMeeting.has_own_server():
		password_page(_open_direct, _open_meeting)
	else:
		_enter({ "server": server })
		scan_menu()


## The PC must have the scan, because the others get it from there.
func _open_over_pc() -> void:
	with_pc(func() -> void:
		var page := ui.show_progress("Meet here", "Opening the meeting")
		var invitation: Variant = await link.call_json(HTTPClient.METHOD_POST, "/api/meetings", { "scan": _path.get_file().get_basename() })
		if page != ui.page:
			return
		if invitation is Dictionary:
			_enter(invitation)
			scan_menu()
		else:
			notice("This scan is not on the PC, so the others cannot get it." if link.status == 404 else link.error))


## `invitation` comes from the PC, or from DirectMeeting.hand_over(), or has only the server for a new meeting.
func _enter(invitation: Dictionary) -> void:
	leave_meeting()
	var direct := invitation.has("server")
	var head := func() -> Transform3D: return camera.global_transform
	meeting = DirectMeeting.new() if direct else PcMeeting.new()
	add_child(meeting)
	meeting.visible = not passthrough
	meeting.entered.connect(_stand_apart)
	meeting.changed.connect(func() -> void:
		if ui and ui.is_open() and ui.page == _meeting_page:
			_show_meeting())
	meeting.over.connect(_on_meeting_over)
	if not direct:
		invitation.url = link.url
		(meeting as PcMeeting).join(invitation, Meeting.me(), head)
	else:
		var way := meeting as DirectMeeting
		way.knocks_changed.connect(_look_at_door)
		if invitation.has("token"):
			way.back(invitation, Meeting.me(), head, _path)
		else:
			way.open(invitation.server, str(Meeting.setting("password", "")), Meeting.me(), head, _path)
	_ask_for_microphone(meeting)


func _on_meeting_over(why: String) -> void:
	var never_open := meeting is DirectMeeting and meeting.code == ""
	leave_meeting()
	if ui == null:
		desktop.ui.tell(why)
	elif never_open:
		set_passthrough(true)
		var ways := [["Try again", _open_direct]]
		if not DirectMeeting.has_own_server():
			ways.push_back(["Change the server", func() -> void:
				Meeting.set_me("password", null)
				server_page(_open_direct, scan_menu)])
		ui.show_message("No meeting", why, ways, scan_menu, "people")
		ui.open(camera.global_transform)
	else:
		notice(why)


## Somebody wants to come in. The scan stays visible meanwhile.
func _look_at_door() -> void:
	var way := meeting as DirectMeeting
	if way.knocking.is_empty():
		if ui and ui.is_open() and ui.page == _door_page:
			if passthrough:
				_show_meeting() # its menu was open before
			else:
				ui.close()
		return
	var guest := way.knocking[0]
	if ui == null:
		desktop.ui.tell("%s wants to come in" % guest.name, 60.0, false, "Let in", way.answer.bind(guest, true))
		return
	_door_page = ui.show_message("%s is at the door" % guest.name, "Whoever comes in sees this scan and gets a copy of it.", [
			["Let in", way.answer.bind(guest, true)], ["Turn away", way.answer.bind(guest, false)]], Callable(), "people")
	ui.select("")
	ui.open(camera.global_transform)

func leave_meeting() -> void:
	if meeting:
		meeting.leave()
		meeting = null


## Only the headset speaks. On a PC and a phone the loudspeakers would send everybody their own voice back.
func _ask_for_microphone(for_: Meeting) -> void:
	if not OS.has_feature("android") or phone:
		return
	if not OS.get_granted_permissions().has(MICROPHONE):
		OS.request_permission(MICROPHONE)
		await get_tree().on_request_permissions_result
	if is_instance_valid(for_) and OS.get_granted_permissions().has(MICROPHONE):
		for_.voice.listen()
		for_.changed.emit()


## Everybody starts at the same spot of the scan, so whoever comes later steps aside.
func _stand_apart(place: int) -> void:
	if place < 2:
		return
	var aside := Vector3.RIGHT.rotated(Vector3.UP, camera.global_rotation.y) * 0.8 * (place / 2) * (1 if place % 2 == 0 else -1)
	var spot: Variant = teleport.nearest(camera.global_position + aside, 1.5)
	if spot == null:
		return
	if desktop:
		desktop.controls.go_to(spot)
	elif phone:
		phone.touch.go_to(spot)
	else:
		stand_at(spot)


## Takes the place of the menu of the scan. It also comes again when somebody arrives or leaves.
func _show_meeting() -> void:
	var direct := meeting as DirectMeeting
	if direct and not direct.knocking.is_empty():
		_look_at_door()
		return
	var who := "Connecting to the meeting server" if direct else "Connecting to the PC"
	if meeting.people > 0:
		who = "You are alone so far" if meeting.people == 1 else "With %s" % ", ".join(meeting.names())
		if direct and not direct.missing().is_empty():
			who += ".\nStill connecting to %s" % ", ".join(direct.missing())
	var voice := meeting.voice
	var sound := "You can hear the others. On a phone they cannot hear you." if phone else "The others cannot hear you, because the app may not use the microphone."
	if voice.can_hear():
		sound = "Your microphone is off." if voice.muted else "The others can hear you."
	var buttons := [["Back to the scan", resume_scan], ["Back to the start", func() -> void:
		to_start()
		resume_scan()], ["Settings", detail_page]]
	if voice.can_hear():
		buttons.push_back(["Speak again" if voice.muted else "Mute me", func() -> void:
			voice.muted = not voice.muted
			_show_meeting()])
	buttons.push_back(["Leave the meeting", func() -> void:
		leave_meeting()
		scan_menu()])
	var title := "Code  " + Meeting.readable(meeting.code) if meeting.code != "" else "Meet here"
	_meeting_page = ui.show_message(title, who + ".\n" + sound, buttons, resume_scan, "people")
	ui.select("")
	ui.open(camera.global_transform)

# --- lists


## The newest recordings that are not computed yet and the newest scans, as cards.
func latest() -> Array:
	var all := recordings().filter(func(r: Dictionary) -> bool: return not r.computed)
	all.append_array(Library.scans("user://scans"))
	all.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a.created > b.created)
	return all.slice(0, ui.columns).map(func(e: Dictionary) -> Array:
		return recording_card(e) if e.has("folder") else scan_card(e, open.bind(e.path)))


func scan_card(s: Dictionary, action: Callable) -> Array:
	var photo := ""
	for r: Dictionary in recordings():
		if r.title == s.title: # recorded with this headset
			photo = r.photo
	var size := "%dk splats" % int(s.splats / 1000.0)
	return [Library.nice_title(s.title), size if Library.nice_title(s.title) != s.title else "%s, %s" % [Library.day(s.created), size], action, photo, "cube"]


func recording_card(r: Dictionary) -> Array:
	return [Library.nice_title(r.title), "%d photos, %s" % [r.photos, "computed" if r.computed else "not computed"],
			recording_page.bind(r), r.photo, "film"]


func _scan_tabs(on_pc: bool) -> Array:
	return [["On this " + ui.device, not on_pc, scans_page], ["On the PC", on_pc, pc_scans_page]]


func scans_page() -> void:
	var items := Library.scans("user://scans").map(func(s: Dictionary) -> Array: return scan_card(s, open.bind(s.path)))
	ui.show_grid("scans", items, ["There is no scan here yet.\nLoad one from the PC or record a room.", "Record a room", guide_page], _scan_tabs(false))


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
			var action := remote_page.bind(s) if link.is_server() else open_remote.bind(s.id, s.title)
			items.push_back(scan_card({ "title": s.title, "created": s.created_unix, "splats": s.splat_count }, action))
		ui.show_grid("scans", items, ["There is no finished scan on the PC yet."], _scan_tabs(true)))


## On a server for several people there is only so much space for each, and no window in which to make some.
func remote_page(s: Dictionary) -> void:
	var title := Library.nice_title(s.title)
	ui.show_message(title, "%s splats" % QuestUi.with_commas(int(s.splat_count)), [["Open the scan", open_remote.bind(s.id, s.title)],
		["Delete on the server", func() -> void:
			ui.show_message("Delete on the server?", "%s and its recording will be deleted there. What is on this %s stays." % [title, ui.device], [
				["Keep", pc_scans_page],
				["Delete", func() -> void:
					await link.remove_scan(s.id)
					var problem := link.error
					await link.drop(s.id)
					if problem != "":
						notice(problem)
					else:
						pc_scans_page()]], pc_scans_page, "trash")]], pc_scans_page, "cube")
	ui.select("scans")


## Recordings stay on the headset, so a missing PC never costs one.
func recordings() -> Array:
	var list := []
	for d in DirAccess.get_directories_at("user://recordings"):
		var folder := "user://recordings/" + d
		var s: Variant = JSON.parse_string(FileAccess.get_file_as_string(folder + "/session.json"))
		var photos := DirAccess.get_files_at(folder + "/images")
		if s is Dictionary and not photos.is_empty():
			var stamp := d.left(13) + d.substr(13).replace("-", ":") # folders cannot have a colon in the name
			list.push_front({ "folder": folder, "title": s.title, "photos": photos.size(), "created": Library.utc(stamp),
					"photo": folder + "/images/" + _preview(photos),
					"computed": FileAccess.file_exists(folder + "/computed") })
	return list


## A photo from the middle, if possible one that both cameras took.
static func _preview(photos: PackedStringArray) -> String:
	for i in photos.size():
		var name_ := photos[(photos.size() / 2 + i) % photos.size()]
		if photos.has(StereoPhoto.other(name_)):
			return name_
	return photos[photos.size() / 2]


func recordings_page() -> void:
	ui.show_grid("recordings", recordings().map(recording_card), ["No recording on this %s yet." % ui.device, "Record a room", guide_page])


func recording_page(r: Dictionary) -> void:
	var delete := func() -> void:
		ui.show_message("Delete recording?", "%s will be deleted from the %s for good." % [Library.nice_title(r.title), ui.device], [
			["Keep", recordings_page],
			["Delete for good", func() -> void:
				delete_recording(r.folder)
				recordings_page()]], recordings_page, "trash")
	var buttons := [["Compute on the PC", compute.bind(r.folder)], ["Delete", delete]]
	if in_window and ui.window_stereo == null: # an older system shows both eyes the same here
		buttons.insert(1, ["View in 3D", switch_to.bind(true, { "do": "look", "folder": r.folder })])
	ui.show_message(Library.nice_title(r.title), _about(r), buttons, recordings_page, "", r.photo)
	ui.select("recordings")


static func _about(r: Dictionary) -> String:
	return "%d photos, %s" % [r.photos, "already computed" if r.computed else "not computed yet"]


## Shows the photo of a recording in the room, where each eye can get its own.
func preview_page(folder: String) -> void:
	var back := switch_to.bind(false, { "do": "recordings", "folder": folder })
	for r: Dictionary in recordings():
		if r.folder == folder:
			set_passthrough(true)
			ui.show_message(Library.nice_title(r.title), _about(r), [["Compute on the PC", compute.bind(folder)], ["Close", back]], back, "", r.photo)
			ui.select("")
			ui.open(camera.global_transform)


func delete_recording(folder: String) -> void:
	for sub: String in ["/images", "/depth", ""]:
		for f in DirAccess.get_files_at(folder + sub):
			DirAccess.remove_absolute(folder + sub + "/" + f)
		DirAccess.remove_absolute(folder + sub)


# --- connection to the PC


func _show_link(connected: bool) -> void:
	var way := "Server" if link.is_server() else "PC over USB" if link.on_usb() else "PC on Wi-Fi"
	var problem := "Pair with PC" if link.status == 401 else "No server" if link.is_server() else "No PC"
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
## `without` is what can be done instead without a PC, if anything. A guest of a meeting is not `paired`.
func with_pc(then: Callable, without := Callable(), paired := true) -> void:
	var page := ui.show_progress("Connect to PC", "Looking for the PC")
	var found := await link.find()
	if page != ui.page:
		return
	if not found:
		_show_link(false)
		no_pc_page(then, without, paired)
		return
	var ok := await link.answers()
	if page != ui.page:
		return
	if ok and link.status == 401 and paired:
		_show_link(false)
		code_page(then, without)
	elif ok:
		_show_link(link.status != 401)
		then.call()
	else:
		no_pc_page(then, without, paired)


func no_pc_page(then: Callable, without := Callable(), paired := true) -> void:
	var buttons := [["Search again", with_pc.bind(then, without, paired)], ["Enter IP address", address_page.bind(then, without, paired)],
			["Use a server", server_address_page.bind(then, without, paired)]]
	if without.is_valid():
		buttons.push_back(["Record without PC", without])
	var what := "Start HoloFlat on the PC and plug the headset in over USB.\nWithout a cable, both must be in the same Wi-Fi."
	if phone:
		what = "Start HoloFlat on the PC. The phone must be in the same Wi-Fi."
	if link.is_server():
		what = "%s does not answer." % link.address()
	ui.show_message("No server" if link.is_server() else "No PC connected", what, buttons, main_menu, "pc")


func address_page(then: Callable, without := Callable(), paired := true) -> void:
	var start := link.address() if link.address() != "" and not link.is_server() else PcLink.address_start()
	ui.show_keypad("IP address of the PC", "It is shown in the HoloFlat window on the PC.", start, 15, true, "Connect",
			func(t: String) -> bool: return t.count(".") == 3 and t.is_valid_ip_address(),
			_connect_to.bind(address_page.bind(then, without, paired), then, without, paired), main_menu)


## HoloFlat on a computer that is somewhere else, see serve --users.
func server_address_page(then: Callable, without := Callable(), paired := true) -> void:
	ui.show_letters("Use a server", "Its address, for example scans.example.org. Whoever runs it gives you a code as well.",
			link.address() if link.is_server() else "", 60, "Connect",
			_connect_to.bind(server_address_page.bind(then, without, paired), then, without, paired), main_menu, true)


func _connect_to(t: String, again: Callable, then: Callable, without: Callable, paired: bool) -> void:
	var page := ui.show_progress("Connect", "Connecting to %s" % t)
	var ok := await link.use_address(t)
	if page != ui.page:
		return
	if ok:
		with_pc(then, without, paired)
		return
	_show_link(false)
	ui.show_message("No answer", "HoloFlat does not answer at %s. Is it running there?\nIf so, the Windows firewall is probably blocking the connection." % t, [
		["Change address", again], ["Main menu", main_menu]], main_menu)


func code_page(then: Callable, without := Callable()) -> void:
	var hint := "Enter the pairing code. The HoloFlat window on the PC shows it, or you got one for a server."
	if link.is_server():
		hint = "Enter the code with 12 digits that you got for %s. It works once." % link.address()
	ui.show_keypad("Pair with PC", hint, "", 12, false, "Pair",
			func(t: String) -> bool: return t.length() == 6 or t.length() == 12,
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
		var what := "The headset is connected by USB cable." if link.on_usb() else "Address: %s" % link.address()
		if link.user != "":
			what += "\nYou are %s there." % link.user
		ui.show_message("Server connected" if link.is_server() else "PC connected", what, [
			["Scans on the PC", pc_scans_page], ["Other IP address", address_page.bind(pc_page)],
			["Other server" if link.is_server() else "Use a server", server_address_page.bind(pc_page)]], main_menu, "pc")
		ui.select("pc"))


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
	if meeting:
		meeting.visible = not on


## Requests are refused until the session runs, so ask again until it worked.
func _hide_boundary(delta: float) -> void:
	_boundary_retry -= delta
	if _boundary and passthrough and _boundary_retry <= 0.0 and _boundary.is_boundary_visible():
		_boundary_retry = 2.0
		_boundary.set_boundary_visible(false)


## What makes a good recording, before the room opens.
func guide_page() -> void:
	ui.show_guide([
			["walk", "Walk slowly", "Photos are taken on their own. Take 1 to 2 minutes for a room."],
			["angles", "Several angles", "Look at things from two or three places. Turning on the spot is not enough."],
			["light", "Turn on the lights", "Bright rooms give sharper photos."]], [
			[QuestUi.BAD, "Red: photographed only once"],
			[QuestUi.WARN, "Yellow: needs a look from another side"],
			[QuestUi.ACCENT, "Gone: finished"]],
			[["Start", start_recording]], main_menu, Phone.NOTE if phone else "")


func start_recording() -> void:
	if phone:
		var problem := await phone.prepare_recording()
		if problem != "":
			notice(problem)
		else:
			with_pc(_record.bind(true), _record.bind(false))
		return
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
	if await switch_to(true, { "do": "record", "live": with_live }):
		return
	set_passthrough(true)
	_scan_origin = origin.transform
	origin.transform = Transform3D.IDENTITY
	if not recorder.start():
		origin.transform = _scan_origin
		return
	_hide_scan(true)
	if with_live:
		live.start(recorder.folder)
	ui.close()


## On a phone nothing else does it, as there is no room to be seen behind.
func _hide_scan(on: bool) -> void:
	if phone and cloud:
		cloud.visible = not on
	if phone and meeting:
		meeting.visible = not on


func _finish_recording() -> void:
	var share: float = recorder.coverage.share()
	if recorder.images < 10: # never gives a scan
		_ask_to_go_on("Not enough photos yet", "%d photos so far. A scan needs 1 to 2 minutes of walking through the room." % recorder.images,
				["Discard", _discard_recording])
	elif recorder.depths > 0 and share < ENOUGH_SHARE:
		_ask_to_go_on("Only %d%% finished" % int(share * 100.0),
				"The scan will be blurred where dots are left. Look at them from two or three places.", ["Finish anyway", _finish_now])
	else:
		_finish_now()


func _finish_now() -> void:
	var share: float = recorder.coverage.share()
	await _end_recording()
	# What is not on the PC yet is sent when the scan is computed.
	recorded_page(recorder.folder, recorder.images, share if recorder.depths > 0 else -1.0)


func _ask_to_go_on(title: String, text: String, otherwise: Array) -> void:
	recorder.pause(true)
	if hud:
		hud.visible = false
	ui.show_message(title, text, [["Keep recording", _go_on], otherwise], _go_on, "film")
	ui.select("")
	ui.open(camera.global_transform)


func _go_on() -> void:
	recorder.pause(false)
	ui.close()


func _discard_recording() -> void:
	await _end_recording()
	live.discard(recorder.folder)
	delete_recording(recorder.folder)
	main_menu()


func _end_recording() -> void:
	if hud:
		hud.visible = false
	ui.show_progress("One moment", "Saving the last photos")
	ui.select("")
	ui.open(camera.global_transform)
	await recorder.stop()
	live.finish()
	origin.transform = _scan_origin
	_hide_scan(false)
	ui.place(camera.global_transform)


## `share` is below 0 if there was no depth to tell.
func recorded_page(folder: String, photos: int, share: float) -> void:
	var photo := ""
	for r: Dictionary in recordings():
		if r.folder == folder:
			photo = r.photo
	var text := "%d photos, %d%% of what was seen is finished" % [photos, int(share * 100.0)]
	if share < 0.0:
		text = "%d photos, but no depth data. The scan will be worse than usual." % photos
	if recorder.is_dark():
		text += "\nIt was quite dark. More light makes the next scan better."
	ui.show_message("Recording finished", text, [
		["Compute on the PC", compute.bind(folder)], ["Record again", start_recording], ["Later", main_menu]], main_menu, "", photo)
	ui.select("" if hybrid else "recordings") # the other pages are in the window


func compute(folder: String) -> void:
	if _computing:
		notice("A transfer or computation is already running.")
		return
	if await switch_to(false, { "do": "compute", "folder": folder }): # takes long, so other apps can be used beside it
		return
	with_pc(_compute_now.bind(folder))


func _compute_now(folder: String) -> void:
	_computing = true
	var page := ui.show_progress("Compute scan", "Preparing", [["Continue in background", main_menu]])
	ui.select("recordings")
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
	elif in_window or phone: # the person may be doing something else beside it
		ui.show_message("The scan is ready", "Look around in it." if phone else "Step into it in full size.", [["Open the scan", open.bind(path)], ["Later", main_menu]], main_menu, "cube")
	else:
		open(path)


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
		cloud.update_order(camera.global_position)
	if in_vr:
		_hide_boundary(delta)
		_vr_controls(delta)
		_follow_floor(delta)
		detail.update(cloud if not (passthrough or ui.is_open() or _loading or _changing) else null)
		if recorder.running and not ui.is_open():
			hud.follow(camera.global_transform, delta, Hands.is_bare(left_hand))
	elif in_window:
		_watch_cable(delta)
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
		_go_on()
	elif recorder.running:
		_finish_recording()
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
		_watch_cable(delta)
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
