class_name Library
extends CanvasLayer
## Desktop panel: finished scans of this PC and a file dialog.

signal chosen(path: String)

var _folder := ""
var _list := VBoxContainer.new()


func setup(folder: String) -> void:
	_folder = folder
	var panel := PanelContainer.new()
	panel.position = Vector2(12, 12)
	add_child(panel)
	var box := VBoxContainer.new()
	panel.add_child(box)
	_button(box, "Datei öffnen …", _pick)
	if folder != "":
		_button(box, "Aktualisieren", refresh)
		var scroll := ScrollContainer.new()
		scroll.custom_minimum_size = Vector2(260, 220)
		scroll.add_child(_list)
		box.add_child(scroll)
		refresh()


func refresh() -> void:
	for c in _list.get_children():
		c.queue_free()
	var found := []
	for f in DirAccess.get_files_at(_folder):
		if f.get_extension() == "holo":
			var m := manifest_of(_folder.path_join(f))
			if not m.is_empty():
				found.push_back([m.created_unix, m.title, f])
	found.sort_custom(func(a: Array, b: Array) -> bool: return a[0] > b[0])
	for e: Array in found:
		var day := Time.get_date_string_from_unix_time(int(e[0]))
		_button(_list, "%s (%s)" % [e[1], day], func() -> void: chosen.emit(_folder.path_join(e[2])))
	if found.is_empty():
		var empty := Label.new()
		empty.text = "Noch keine fertigen Scans"
		_list.add_child(empty)


static func manifest_of(path: String) -> Dictionary:
	var zip := ZIPReader.new()
	if zip.open(path) != OK:
		return {}
	var m: Variant = JSON.parse_string(zip.read_file("manifest.json").get_string_from_utf8())
	zip.close()
	return m if m is Dictionary and m.get("format") == "holoflat" else {}


func _button(parent: Node, text: String, action: Callable) -> void:
	var b := Button.new()
	b.text = text
	b.alignment = HORIZONTAL_ALIGNMENT_LEFT
	b.focus_mode = Control.FOCUS_NONE # keys belong to walking
	b.pressed.connect(action)
	parent.add_child(b)


func _pick() -> void:
	DisplayServer.file_dialog_show("Scan öffnen", _folder, "", false,
			DisplayServer.FILE_DIALOG_MODE_OPEN_FILE, ["*.holo;HoloFlat-Scan"],
			func(ok: bool, paths: PackedStringArray, _filter: int) -> void:
				if ok:
					chosen.emit(paths[0]))
