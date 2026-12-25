extends Node3D
## godot --path viewer res://tests/ui_shots.tscn -- <folder>
## Saves a picture of every page of the headset window and types on the keypad.

var ui := QuestUi.new()
var folder := ""
var failed := false


func _ready() -> void:
	folder = OS.get_cmdline_user_args()[0]
	add_child(ui)
	var camera := Camera3D.new()
	add_child(camera)
	ui.open(camera.global_transform)
	var no := func() -> void: pass
	var acts := { "record": no, "scans": no, "recordings": no, "file": no }
	ui.show_home(acts, { "scans": 2, "recordings": 3 }, Callable())
	await shot("home")
	ui.show_home(acts, { "scans": 2, "recordings": 3 }, no)
	ui.set_pc("PC over USB", QuestUi.GOOD)
	await shot("home_scan")
	var items := []
	for i in 7:
		items.push_back(["Room 2026-12-25 21-52-17", "25 Dec 2026, 21:56, 259k splats", no])
	ui.show_list("Scans", items, "", no, [["On this headset", true, no], ["On the PC", false, no]])
	ui.set_pc("No PC", QuestUi.WARN)
	await shot("list")
	ui.show_list("Scans", [], "There is no scan here yet.\nLoad one from the PC or record a room.", no)
	await shot("empty")
	ui.show_message("No answer", "HoloFlat does not answer at 192.168.1.106. Is it running there?\nIf so, the Windows firewall is probably blocking the connection.", [["Change address", no], ["Main menu", no]], no)
	await shot("message")
	ui.show_progress("Compute scan", "", [["Continue in background", no]])
	ui.set_progress("The PC is computing: 42%", 0.42)
	await shot("progress")
	var got := [""]
	ui.show_keypad("IP address of the PC", "It is shown in the HoloFlat window on the PC.", "192.168.1.", 15, true, "Connect",
			func(t: String) -> bool: return t.count(".") == 3 and t.is_valid_ip_address(),
			func(t: String) -> void: got[0] = t, no)
	await shot("keypad")
	for name_: String in ["1", "0", "7", "erase", "6", "Connect"]:
		await click(name_)
	check(got[0] == "192.168.1.106", "typing gives " + got[0])
	await shot("keypad_done")
	follows()
	ui.close()
	var hud := Hud.new()
	add_child(hud)
	hud.show_state(34, "Everything here is recorded. Move on or turn around.", QuestUi.WARN, "40 of 42 files on the PC", true)
	hud.follow(camera.global_transform, 0.0)
	await shot("hud")
	get_tree().quit(int(failed))


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func follows() -> void:
	var head := Transform3D(Basis.IDENTITY, Vector3(0, 1.6, 0))
	ui.place(head)
	var start := ui.global_position
	var walk := func(to: Transform3D) -> float:
		var closest := 9.0
		for i in 200:
			ui.follow(to, 0.0139)
			closest = minf(closest, ui.global_position.distance_to(to.origin))
		return closest
	walk.call(head.rotated_local(Vector3.UP, 0.3))
	check(ui.global_position == start, "stays put for small head movements")
	var turned := head.rotated_local(Vector3.UP, PI * 0.9)
	var closest: float = walk.call(turned)
	var there := turned.affine_inverse() * ui.global_position
	check(there.distance_to(Vector3(0, -0.12, -1.2)) < 0.1, "follows when turning around: %s" % there)
	check(closest > 1.1, "does not come closer meanwhile: %.2f m" % closest)
	var away := Transform3D(turned.basis, Vector3(3, 1.2, 1))
	walk.call(away)
	there = away.affine_inverse() * ui.global_position
	check(there.distance_to(Vector3(0, -0.12, -1.2)) < 0.1, "follows when walking and sitting down: %s" % there)
	check(ui.global_basis.z.dot((away.origin - ui.global_position).normalized()) > 0.99, "faces the person")


func click(text: String) -> void:
	for b: Button in ui._view.find_children("*", "Button", true, false):
		if b.text == text or (text == "erase" and b.icon and b.icon.resource_path.ends_with("erase.svg")):
			ui.move_pointer(b.get_global_rect().get_center())
			ui.press(null, true)
			ui.press(null, false)
	await get_tree().process_frame


func shot(name_: String) -> void:
	for i in 4:
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(folder.path_join(name_ + ".png"))
