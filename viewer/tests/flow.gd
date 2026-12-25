extends Node
## Clicks through the headset app on the desktop, against a running PC program:
## godot --path viewer res://tests/flow.tscn -- --headset-ui --server <url> --code <code> --out <folder>
## Expects a recording in user://recordings and removes nothing.

const MAIN := preload("res://main.tscn")

var main: Node
var folder := ""


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	var server := args[args.find("--server") + 1]
	var code := args[args.find("--code") + 1]
	folder = args[args.find("--out") + 1]
	main = MAIN.instantiate()
	add_child(main)
	await wait_for("Raum aufnehmen")
	main.link.key = ""
	main.link.url = server
	await click("Scans ansehen")
	await click("Auf dem PC")
	await wait_for("PC koppeln")
	for c in "999999":
		await click(c)
	await click("Koppeln")
	await wait_for("Der Code stimmt nicht.")
	await click("Nochmal eingeben")
	for c in code:
		await click(c)
	await click("Koppeln")
	await wait_for("Auf dem PC")
	check(main.link.key != "", "gekoppelt")
	await click("PC verbunden", true)
	await wait_for("Andere IP-Adresse")
	await click("Andere IP-Adresse")
	await wait_for("IP-Adresse des PCs")
	for i in 15:
		await click("erase")
	for c in "127.0.0.9":
		await click(c)
	main.link.port = 1
	await click("Verbinden")
	await wait_for("Keine Antwort")
	check(main.link.url == server, "alte Adresse bleibt erhalten")
	await shot("no_answer")
	await click("Zum Menü")
	await click("Aufnahmen")
	await shot("recordings")
	await click(main.recordings()[0].title)
	await click("Auf dem PC berechnen")
	await wait_for("Im Hintergrund weiter")
	await shot("computing")
	var t := Time.get_ticks_msec()
	while main.cloud == null and Time.get_ticks_msec() - t < 90000:
		await get_tree().process_frame
	check(main.cloud != null and not main.ui.is_open(), "Scan berechnet und geöffnet")
	await get_tree().create_timer(1.0).timeout
	await shot("scan")
	main.main_menu()
	await wait_for("Zurück zum Scan")
	check(main.recordings()[0].computed, "Aufnahme als berechnet markiert")
	await click("Zurück zum Scan")
	check(main.cloud.visible and not main.ui.is_open(), "zurück im Scan")
	get_tree().quit()


func find_text(text: String) -> Control:
	for c: Control in main.ui._view.find_children("*", "Control", true, false):
		if (c is Label or c is Button) and c.is_visible_in_tree() and c.text.contains(text):
			return c
		if text == "erase" and c is Button and c.icon and c.icon.resource_path.ends_with("erase.svg"):
			return c
	return null


func wait_for(text: String) -> void:
	var t := Time.get_ticks_msec()
	while find_text(text) == null and Time.get_ticks_msec() - t < 15000:
		await get_tree().process_frame
	check(find_text(text) != null, "Seite mit \"%s\"" % text)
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
			check(false, "Knopf \"%s\" fehlt" % text)
		return
	main.ui.move_pointer(best.get_global_rect().get_center())
	main.ui.press(null, true)
	main.ui.press(null, false)
	await get_tree().process_frame


func shot(name_: String) -> void:
	for i in 4:
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(folder.path_join(name_ + ".png"))
