extends Node
## Clicks through the headset app on the desktop, against a running PC program:
## godot --path viewer res://tests/flow.tscn -- --headset-ui --server <url> --code <code> --out <folder>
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
	await wait_for("Record a room")
	await until(func() -> bool: return not main.link._finding) # the search at the start
	main.link.key = ""
	main.link.url = server
	main.link._lan = server
	await click("View scans")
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
	await click(main.recordings()[0].title)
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
	check(main.recordings()[0].computed, "recording marked as computed")
	await click("Back to the scan")
	check(main.cloud.visible and not main.ui.is_open(), "back in the scan")
	await live_upload(server)
	get_tree().quit(int(failed))


## A recording that is sent while it grows, with an interrupted connection in between.
func live_upload(server: String) -> void:
	var link: PcLink = main.link
	link.usb = true # the server answers at 127.0.0.1, as it does through the cable
	link.url = ""
	check(await link.find() and link.on_usb(), "the cable is used first")
	var from: String = main.recordings()[-1].folder
	var to := "user://recordings/test-live"
	main.delete_recording(to)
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
	main.delete_recording(to)
	link.usb = false
	link._lan = "http://127.0.0.1:1"
	link.port = 1
	main.with_pc(func() -> void: pass, func() -> void: pass)
	await wait_for("Record without PC")
	await shot("no_pc")


func until(done: Callable) -> void:
	var t := Time.get_ticks_msec()
	while not done.call() and Time.get_ticks_msec() - t < 15000:
		await get_tree().process_frame


func find_text(text: String) -> Control:
	for c: Control in main.ui._view.find_children("*", "Control", true, false):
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


func click(text: String, quiet := false) -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	var best: Control = null
	for c: Control in main.ui._view.find_children("*", "Control", true, false):
		if c is Button and not c.disabled and c.is_visible_in_tree():
			var own: bool = c.text == text or (quiet and c.text.contains(text))
			var icon: bool = text == "erase" and c.icon != null and c.icon.resource_path.ends_with("erase.svg")
			var inner := c.find_children("*", "Label", true, false).any(func(l: Label) -> bool: return l.text == text)
			if own or icon or inner:
				best = c
	if best == null:
		if text != "erase":
			check(false, "button \"%s\" is missing" % text)
		return
	if DisplayServer.get_name() == "headless": # no mouse there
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
