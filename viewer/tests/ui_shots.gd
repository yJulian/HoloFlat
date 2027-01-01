extends Node3D
## godot --path viewer res://tests/ui_shots.tscn -- <folder> [photo]
## Saves a picture of every page, as a window and on the panel in the room, and types on the keypad.

var ui: QuestUi
var folder := ""
var photo := ""
var failed := false


func _ready() -> void:
	folder = OS.get_cmdline_user_args()[0]
	if OS.get_cmdline_user_args().size() > 1:
		photo = OS.get_cmdline_user_args()[1]
	var w := get_window()
	w.size = QuestUi.PIXELS
	ui = QuestUi.new(true)
	add_child(ui)
	await pages("window_")
	ui.queue_free()
	var camera := Camera3D.new()
	camera.fov = 48.0
	add_child(camera)
	ui = QuestUi.new()
	add_child(ui)
	ui.open(camera.global_transform)
	await pages("room_")
	follows()
	ui.close()
	var hud := Hud.new()
	add_child(hud)
	hud.show_state(84, 0.62, "Look at the red spots from another side", true, "160 of 162 files", true)
	hud.follow(camera.global_transform, 0.0)
	await shot("hud")
	hud.show_state(84, 0.62, "A little slower, or the photos will be blurred", false, "cannot be reached, recording continues", false)
	await shot("hud_warn")
	get_tree().quit(int(failed))


func pages(kind: String) -> void:
	var no := func() -> void: pass
	var cards := []
	for t: String in ["Today, 13:46", "Yesterday, 23:04", "Living room with a name that is too long", "24 Dec, 18:20", "23 Dec, 09:12", "20 Dec, 21:40", "2 Nov, 10:00"]:
		cards.push_back([t, "36 photos, not computed" if cards.size() == 0 else "259k splats", no, photo if cards.size() % 3 < 2 else "", "cube"])
	ui.set_pc("PC over USB", QuestUi.GOOD)
	ui.show_home(no, cards, no)
	await shot(kind + "home")
	if kind == "room_": # the rest looks the same
		ui.show_message("Scan", "Push the right stick forward to aim and let go to jump there.\nTurn with the stick to the sides.",
				[["Back to the scan", no], ["Back to the start", no], ["Meet here", no], ["Settings", no], ["Other scans", no], ["Close", no]], no, "cube")
		ui.select("")
		await shot(kind + "scan")
		ui.show_message("Code  123 456", "With Anna, Ben\nThe others can hear you.",
				[["Back to the scan", no], ["Back to the start", no], ["Settings", no], ["Mute me", no], ["Leave the meeting", no]], no, "people")
		ui.select("")
		await shot(kind + "meeting")
		ui.show_settings(500_000, false, "491,440 of the 982,830 splats of this scan are shown", func(_n: int) -> void: pass, func(_on: bool) -> void: pass, no, 45, func(_n: int) -> void: pass)
		ui.select("")
		await shot(kind + "detail")
		ui.show_message("Recording finished", "84 photos, 78% of what was seen is finished", [["Compute on the PC", no], ["Record again", no], ["Later", no]], no, "", photo)
		await shot(kind + "recorded") # in 3D, if there is a photo of each camera
		ui.select("home")
	else:
		ui.show_home(no, [], no, no)
		ui.set_pc("No PC", QuestUi.WARN)
		await shot(kind + "home_first")
		ui.show_grid("scans", cards, [""], [["On this headset", true, no], ["On the PC", false, no]])
		await shot(kind + "grid")
		ui.show_grid("scans", [], ["There is no scan here yet.\nLoad one from the PC or record a room.", "Record a room", no], [["On this headset", true, no], ["On the PC", false, no]])
		await shot(kind + "empty")
		ui.show_guide([["walk", "Walk slowly", "Photos are taken on their own. Take 1 to 2 minutes for a room."],
				["angles", "Several angles", "Look at things from two or three places. Turning on the spot is not enough."],
				["light", "Turn on the lights", "Bright rooms give sharper photos."]],
				[[QuestUi.BAD, "Red: photographed only once"], [QuestUi.WARN, "Yellow: needs a look from another side"], [QuestUi.ACCENT, "Gone: finished"]],
				[["Start", no]], no)
		await shot(kind + "guide")
		ui.show_message("Recording finished", "84 photos, 78% of what was seen is finished", [["Compute on the PC", no], ["Record again", no], ["Later", no]], no, "", photo)
		await shot(kind + "recorded")
		ui.show_message("No PC connected", "Start HoloFlat on the PC and plug the headset in over USB.\nWithout a cable, both must be in the same Wi-Fi.", [["Search again", no], ["Enter IP address", no], ["Record without PC", no]], no, "pc")
		await shot(kind + "message")
		ui.show_progress("Compute scan", "", [["Continue in background", no]])
		ui.set_progress("The PC is computing", 0.42)
		await shot(kind + "progress")
		ui.show_settings(-1, true, "", func(_n: int) -> void: pass, func(_on: bool) -> void: pass, Callable(), 72, func(_n: int) -> void: pass)
		await shot(kind + "settings")
	var got := [""]
	ui.show_keypad("IP address of the PC", "It is shown in the HoloFlat window on the PC.", "192.168.1.", 15, true, "Connect",
			func(t: String) -> bool: return t.count(".") == 3 and t.is_valid_ip_address(),
			func(t: String) -> void: got[0] = t, no)
	await shot(kind + "keypad")
	for name_: String in ["1", "0", "7", "erase", "6", "Connect"]:
		await click(name_)
	check(got[0] == "192.168.1.106", "typing gives " + got[0])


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
	for b: Button in ui._frame.find_children("*", "Button", true, false):
		if b.text == text or (text == "erase" and b.icon and b.icon.resource_path.ends_with("erase.svg")):
			if ui._view == null:
				b.pressed.emit()
				continue
			ui.move_pointer(b.get_global_rect().get_center())
			ui.press(null, true)
			ui.press(null, false)
	await get_tree().process_frame


func shot(name_: String) -> void:
	await get_tree().create_timer(0.5).timeout # photos load, pages fade in
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(folder.path_join(name_ + ".png"))
