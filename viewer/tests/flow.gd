extends Node
## Clicks through the headset app on the desktop, against a running PC program:
## godot --path viewer res://tests/flow.tscn -- --headset-ui --server <url> --code <code> --out <folder>
## With --window-ui instead of --headset-ui it tests the app as a 2D window.
## Expects a recording of more than 200 files in user://recordings and removes nothing.

const MAIN := preload("res://main.tscn")

var main: Node
var folder := ""
var failed := false


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	var server := args[args.find("--server") + 1]
	var code := args[args.find("--code") + 1]
	folder = args[args.find("--out") + 1]
	main = MAIN.instantiate()
	add_child(main)
	if args.has("--window-ui"):
		await window(server, code)
		return
	await wait_for("Record a room")
	await until(func() -> bool: return not main.link._finding) # the search at the start
	main.link.key = ""
	main.link.url = server
	main.link._lan = server
	await click("Scans")
	await click("On the PC")
	await wait_for("Pair with PC")
	for c in "999999":
		await click(c)
	await click("Pair")
	await wait_for("The code is wrong.")
	await click("Enter again")
	for c in code:
		await click(c)
	await click("Pair")
	await wait_for("On the PC")
	check(main.link.key != "", "paired")
	await click("PC on Wi-Fi", true)
	await wait_for("Other IP address")
	await click("Other IP address")
	await wait_for("IP address of the PC")
	for i in 15:
		await click("erase")
	for c in "127.0.0.9":
		await click(c)
	main.link.port = 1
	await click("Connect")
	await wait_for("No answer")
	main.link.port = server.get_slice(":", 2).to_int()
	check(main.link.url == server, "the old address is kept")
	await shot("no_answer")
	await click("Main menu")
	await click("Recordings")
	await shot("recordings")
	await click(Library.nice_title(main.recording.recordings()[0].title))
	await click("Compute on the PC")
	await wait_for("Continue in background")
	await shot("computing")
	var t := Time.get_ticks_msec()
	while main.cloud == null and Time.get_ticks_msec() - t < 90000:
		await get_tree().process_frame
	check(main.cloud != null and not main.ui.is_open(), "scan computed and opened")
	await get_tree().create_timer(1.0).timeout
	await shot("scan")
	main.main_menu()
	await wait_for("Back to the scan")
	check(main.recording.recordings()[0].computed, "recording marked as computed")
	await click("Back to the scan")
	check(main.cloud.visible and not main.ui.is_open(), "back in the scan")
	await too_short()
	await live_upload(server)
	get_tree().quit(int(failed))


## Finishing after a few photos asks instead of throwing them away.
func too_short() -> void:
	var r: Recorder = main.recorder
	r.set_process(false) # there are no cameras here
	r.running = true
	r.images = 4
	main._on_button("by_button", main.right_hand)
	await wait_for("Not enough photos yet")
	await shot("too_short")
	check(r.running and r.paused, "the recording only waits")
	await click("Keep recording")
	check(r.running and not r.paused and not main.ui.is_open(), "and goes on")
	main._on_button("by_button", main.right_hand)
	await wait_for("Not enough photos yet")
	main._on_button("by_button", main.right_hand)
	check(r.running and not r.paused and not main.ui.is_open(), "the same button goes on as well")
	r.images = 90
	r.depths = 45
	r.coverage._share = 0.28
	main._on_button("by_button", main.right_hand)
	await wait_for("Only 28% finished")
	await shot("unfinished")
	check(find_text("Finish anyway") != null and find_text("Discard") == null, "a recording with gaps can still be finished")
	await click("Keep recording")
	check(r.running and not r.paused and not main.ui.is_open(), "or go on")
	r.coverage._share = 0.0
	r.depths = 0
	r.running = false
	main.recording.recorded_page(main.recording.recordings()[0].folder, 84, 0.784)
	main.ui.open(main.camera.global_transform)
	await wait_for("84 photos, 78%")
	await until(func() -> bool: return main.ui._stereo.visible)
	await shot("recorded")
	check(find_text("It was quite dark") == null, "nothing about light in a bright room")
	r._measure_light(2000, 0.009)
	main.recording.recorded_page(main.recording.recordings()[0].folder, 84, 0.784)
	await wait_for("It was quite dark")
	await shot("recorded_dark")
	r._measured = 0
	main.main_menu()
	check(not main.ui._stereo.visible, "the 3D photo goes with its page")


## The same app as a 2D window: it only prepares and hands over to the room.
## Stands in for StereoWindow.kt.
class FakeStereo:
	var area := PackedInt32Array()
	var hidden := 0

	var files := ["", ""]

	func showStereo(left: String, right: String, _corners: PackedFloat32Array, where: PackedInt32Array, _radius: float) -> void:
		area = where
		files = [left, right]

	func hideStereo() -> void:
		hidden += 1


## A recording of one photo for each eye, 6 cm apart. Returns the left one.
func photo_pair(photo: String) -> String:
	var folder := "user://test-pair" # like a recording of the app
	DirAccess.make_dir_recursive_absolute(folder + "/images")
	var lines := FileAccess.open(folder + "/frames.jsonl", FileAccess.WRITE)
	for eye: String in ["left", "right"]:
		var name_ := "images/000001_%s.jpg" % eye
		DirAccess.copy_absolute(photo, folder + "/" + name_)
		lines.store_line(JSON.stringify({ "type": "image", "file": name_, "w": 100, "h": 100, "fx": 70, "fy": 70, "cx": 50, "cy": 50,
				"pos": [0.06 if eye == "right" else 0.0, 0, 0], "rot": [0, 0, 0, 1] }))
	return folder + "/images/000001_left.jpg"


func window(server: String, code: String) -> void:
	await wait_for("Record a room")
	check(main.in_window and not main.in_vr, "starts as a window")
	await until(func() -> bool: return not main.link._finding)
	main.link.key = ""
	main.link.url = server
	main.link._lan = server
	await shot("window_home")
	await click("Record a room")
	await wait_for("Several angles")
	main.pc.with_pc(main.recording.record.bind(true), main.recording.record.bind(false)) # what comes after the permissions
	await wait_for("Pair with PC")
	for c in code:
		await click(c)
	await click("Pair")
	await until(func() -> bool: return not main.switched.is_empty())
	check(main.switched == [true, { "do": "record", "live": true }], "recording moves to the room: %s" % [main.switched])
	var r: Dictionary = main.recording.recordings()[0]
	main.carry_on({ "do": "recordings" })
	await wait_for(Library.nice_title(r.title))
	await click(Library.nice_title(r.title))
	await wait_for("View in 3D")
	await shot("window_recording")
	main.switched = []
	await click("View in 3D")
	await until(func() -> bool: return not main.switched.is_empty())
	check(main.switched == [true, { "do": "look", "folder": r.folder }], "the 3D photo opens in the room")
	main.switched = []
	var stereo := FakeStereo.new()
	main.ui.window_stereo = stereo
	main.carry_on({ "do": "recordings" })
	await wait_for(Library.nice_title(r.title))
	await click(Library.nice_title(r.title))
	await wait_for("Delete")
	check(find_text("View in 3D") == null and stereo.area.is_empty(), "no need for the room, and no 3D without a second photo")
	main.ui.show_message("3D", "", [["OK", main.main_menu]], Callable(), "", photo_pair(r.photo))
	await until(func() -> bool: return not stereo.area.is_empty())
	if stereo.area.size() == 4:
		check(stereo.area[2] > 200 and absf(float(stereo.area[2]) / stereo.area[3] - 600.0 / 362.0) < 0.02,
				"the window shows the photo in 3D itself: %s" % stereo.area)
		check(stereo.files.all(func(f: String) -> bool: return f.is_absolute_path() and not f.contains("://") and FileAccess.file_exists(f)),
				"with paths that Android understands: %s" % stereo.files[0])
	else:
		check(false, "the window shows the photo in 3D itself")
	var before := stereo.hidden
	await click("OK")
	check(stereo.hidden == before + 1, "and takes it away with its page")
	main.ui.window_stereo = null
	main.carry_on({ "do": "compute", "folder": r.folder }) # chosen in the room
	var t := Time.get_ticks_msec()
	while find_text("Open the scan") == null and Time.get_ticks_msec() - t < 90000:
		await get_tree().process_frame
	check(main.switched.is_empty(), "stays a window while computing")
	await shot("window_ready")
	await click("Open the scan")
	await until(func() -> bool: return not main.switched.is_empty())
	check(main.switched[0] and main.switched[1].do == "open" and FileAccess.file_exists(main.switched[1].path), "the scan opens in the room")
	check(main.cloud == null, "nothing is loaded in the window")
	main.carry_on({ "do": "scans" })
	await wait_for("On this headset")
	await shot("window_scans")
	check(main.ui.go_back() == false, "nothing to go back to on a main page")
	await click("Recordings")
	await click(Library.nice_title(r.title))
	await wait_for("View in 3D")
	check(main.ui.go_back(), "back gesture")
	await click("Home")
	await wait_for("Turn a room into a hologram")
	get_tree().quit(int(failed))


## A recording that is sent while it grows, with an interrupted connection in between.
func live_upload(server: String) -> void:
	var link: PcLink = main.link
	link.usb = true # the server answers at 127.0.0.1, as it does through the cable
	link.url = ""
	check(await link.find() and link.on_usb(), "the cable is used first")
	var from: String = main.recording.recordings()[-1].folder
	var to := "user://recordings/test-live"
	main.recording.delete_recording(to)
	for sub: String in ["/images", "/depth"]:
		DirAccess.make_dir_recursive_absolute(to + sub)
	DirAccess.copy_absolute(from + "/session.json", to + "/session.json")
	var lines := FileAccess.get_file_as_string(from + "/frames.jsonl").split("\n", false).slice(0, 200)
	var files := PcLink.files_of(from).slice(0, 200)
	main.live.start(to)
	for i in files.size():
		DirAccess.copy_absolute(from + "/" + files[i], to + "/" + files[i])
		main.live.add(files[i])
		if i == 20:
			await until(func() -> bool: return main.live.sent == 21)
			check(main.live.sent == 21, "sends while recording: " + main.live.text())
			link.url = "http://127.0.0.1:1" # the cable is pulled
			link.usb = false
			link._lan = ""
		elif i == 30:
			await until(func() -> bool: return main.live.state == LiveUpload.WAITING)
			check(main.live.state == LiveUpload.WAITING and main.live.sent == 21, main.live.text())
			link.usb = true
	await until(func() -> bool: return main.live.sent == files.size())
	check(main.live.sent == files.size(), "catches up after the interruption: " + main.live.text())
	var index := FileAccess.open(to + "/frames.jsonl", FileAccess.WRITE)
	index.store_string("\n".join(lines) + "\n")
	index.close()
	main.live.finish()
	await main.live.settle(to)
	main.live.discard("user://recordings/made-without-pc") # must not touch the one sent before
	await get_tree().create_timer(0.5).timeout
	var there: Variant = await link.call_json(HTTPClient.METHOD_GET, "/api/recordings/%s/files" % PcLink.remote_id(to))
	check(there is Array and there.has("frames.jsonl") and there.size() == files.size() + 2, "everything is on the PC")
	var uploads := []
	var note := func(t: String, _f: float) -> void:
		if t.begins_with("Sending"):
			uploads.push_back(t)
	link.progress.connect(note)
	check(await link.compute(to, "preview") != "", "computed " + link.error)
	check(uploads.is_empty(), "nothing sent twice")
	# Another PC does not know the recording, so everything is sent again.
	var f := FileAccess.open(to + "/pc-id.txt", FileAccess.WRITE)
	f.store_string("0123456789abcdef")
	f.close()
	check(await link.compute(to, "preview") != "" and uploads.size() == files.size() + 1, "another PC: %d files sent again" % uploads.size())
	main.recording.delete_recording(to)
	link.usb = false
	link._lan = "http://127.0.0.1:1"
	link.port = 1
	main.pc.with_pc(func() -> void: pass, func() -> void: pass)
	await wait_for("Record without PC")
	await shot("no_pc")


func until(done: Callable) -> void:
	var t := Time.get_ticks_msec()
	while not done.call() and Time.get_ticks_msec() - t < 15000:
		await get_tree().process_frame


func find_text(text: String) -> Control:
	for c: Control in main.ui._frame.find_children("*", "Control", true, false):
		if (c is Label or c is Button) and c.is_visible_in_tree() and c.text.contains(text):
			return c
		if text == "erase" and c is Button and c.icon and c.icon.resource_path.ends_with("erase.svg"):
			return c
	return null


func wait_for(text: String) -> void:
	var t := Time.get_ticks_msec()
	while find_text(text) == null and Time.get_ticks_msec() - t < 40000:
		await get_tree().process_frame
	check(find_text(text) != null, "page with \"%s\"" % text)
	await get_tree().process_frame


func find_button(text: String, quiet: bool) -> Control:
	var best: Control = null
	for c: Control in main.ui._frame.find_children("*", "Control", true, false):
		if c is Button and not c.disabled and c.is_visible_in_tree():
			var own: bool = c.text == text or (quiet and c.text.contains(text))
			var icon: bool = text == "erase" and c.icon != null and c.icon.resource_path.ends_with("erase.svg")
			var inner := c.find_children("*", "Label", true, false).any(func(l: Label) -> bool: return l.text == text)
			if own or icon or inner:
				best = c
	return best


func click(text: String, quiet := false) -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	var t := Time.get_ticks_msec()
	var best := find_button(text, quiet)
	while best == null and text != "erase" and Time.get_ticks_msec() - t < 2000: # a page may still be on its way
		await get_tree().process_frame
		best = find_button(text, quiet)
	if best == null:
		if text != "erase":
			check(false, "button \"%s\" is missing" % text)
		return
	if DisplayServer.get_name() == "headless": # no mouse there
		best.pressed.emit()
		await get_tree().process_frame
		return
	if main.in_window:
		best.pressed.emit()
		await get_tree().process_frame
		return
	main.ui.move_pointer(best.get_global_rect().get_center())
	main.ui.press(null, true)
	main.ui.press(null, false)
	await get_tree().process_frame


func shot(name_: String) -> void:
	if DisplayServer.get_name() == "headless":
		return
	for i in 4:
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(folder.path_join(name_ + ".png"))
