extends Node3D
## godot --path viewer res://tests/ui_shots.tscn -- <folder>
## Saves a picture of every page of the headset window and types on the keypad.

var ui := QuestUi.new()
var folder := ""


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
	ui.set_pc("PC verbunden", QuestUi.GOOD)
	await shot("home_scan")
	var items := []
	for i in 7:
		items.push_back(["Raum 2026-12-25 21-52-17", "25.12.2026, 21:56 Uhr, 259 Tsd. Splats", no])
	ui.show_list("Scans", items, "", no, [["Auf dieser Brille", true, no], ["Auf dem PC", false, no]])
	ui.set_pc("Kein PC", QuestUi.WARN)
	await shot("list")
	ui.show_list("Scans", [], "Hier liegt noch kein Scan.\nLade einen vom PC oder nimm einen Raum auf.", no)
	await shot("empty")
	ui.show_message("Keine Antwort", "Unter 192.168.178.106 antwortet HoloFlat nicht. Läuft das Programm dort?\nWenn ja, blockiert vermutlich die Windows-Firewall die Verbindung.", [["Adresse ändern", no], ["Zum Menü", no]], no)
	await shot("message")
	ui.show_progress("Scan berechnen", "", [["Im Hintergrund weiter", no]])
	ui.set_progress("Der PC rechnet: 42 %", 0.42)
	await shot("progress")
	var got := [""]
	ui.show_keypad("IP-Adresse des PCs", "Sie steht auf dem PC im HoloFlat-Fenster.", "192.168.178.", 15, true, "Verbinden",
			func(t: String) -> bool: return t.count(".") == 3 and t.is_valid_ip_address(),
			func(t: String) -> void: got[0] = t, no)
	await shot("keypad")
	for name_: String in ["1", "0", "7", "erase", "6", "Verbinden"]:
		await click(name_)
	print(("ok   " if got[0] == "192.168.178.106" else "FAIL ") + "Tippen ergibt " + got[0])
	await shot("keypad_done")
	follows()
	ui.close()
	var hud := Hud.new()
	add_child(hud)
	hud.show_state(34, "Von hier ist alles aufgenommen. Geh weiter oder dreh dich.", QuestUi.WARN, "40 von 42 Dateien auf dem PC", true)
	hud.follow(camera.global_transform, 0.0)
	await shot("hud")
	get_tree().quit()


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)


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
	check(ui.global_position == start, "bleibt bei kleinen Kopfbewegungen stehen")
	var turned := head.rotated_local(Vector3.UP, PI * 0.9)
	var closest: float = walk.call(turned)
	var there := turned.affine_inverse() * ui.global_position
	check(there.distance_to(Vector3(0, -0.12, -1.2)) < 0.1, "folgt beim Umdrehen: %s" % there)
	check(closest > 1.1, "kommt dabei nicht näher: %.2f m" % closest)
	var away := Transform3D(turned.basis, Vector3(3, 1.2, 1))
	walk.call(away)
	there = away.affine_inverse() * ui.global_position
	check(there.distance_to(Vector3(0, -0.12, -1.2)) < 0.1, "folgt beim Gehen und Hinsetzen: %s" % there)
	check(ui.global_basis.z.dot((away.origin - ui.global_position).normalized()) > 0.99, "zeigt zur Person")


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
