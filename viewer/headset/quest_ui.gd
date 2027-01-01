class_name QuestUi
extends UiParts
## The pages of the headset app. They are normal Godot controls, shown in one of two ways: as an
## ordinary 2D window of Horizon OS, or drawn into a texture on a panel in the room, at which the
## controllers point like a mouse. This file only knows how pages look; what they do comes in as
## Callables from main.gd.

signal section_chosen(name: String) # one of SECTIONS

const PIXELS := Vector2i(1200, 800)
const WIDTH := 1.1 # metres, about 50 degrees wide at arm's length plus a bit
const DISTANCE := 1.2
const LOST_DISTANCE := 2.5
# The window stays still for small movements, so it can be aimed at, and glides along after bigger ones.
const FOLLOW_ANGLE := deg_to_rad(32.0)
const FOLLOW_DISTANCE := 0.45
const FOLLOW_SPEED := 4.0

const SECTIONS := { "home": "Home", "scans": "Scans", "recordings": "Recordings", "meet": "Meet", "pc": "Computer",
		"settings": "Settings" }
const SECTION_ICONS := { "home": "home", "scans": "cube", "recordings": "film", "meet": "people", "pc": "pc", "settings": "settings" }
const COLUMNS := 3
const PULL := 28.0 # pixels until a pinch pulls the page instead of clicking

## Counts pages, so a slow answer can tell that the person has moved on.
var page := 0
var device := "headset" # what the pages call the thing the app runs on
var narrow := false # upright, so everything goes below each other, see phone_ui.gd
var columns := COLUMNS

var _flat_window := false
var _frame := PanelContainer.new() # everything on the pages is below this
var _view: SubViewport # only in the room, like the rest down to _place
var _quad := MeshInstance3D.new()
var _dot := MeshInstance3D.new()
var _ray := MeshInstance3D.new()
var _active: XRController3D
var _hovered: Control
var _pointer := Vector2(-10, -10)
var _grabbed := false
var _grab := Transform3D.IDENTITY
var _following := false
var _pressed := false
var _pinch := Vector2.INF # where a bare hand began to pinch
var _pulling := false
var _place := Vector2(DISTANCE, -0.12) # distance and height relative to the head, changed by moving it

var _rail := PanelContainer.new()
var _tabs := {} # section -> Button
var _tab_margin := 16
var _title := Label.new()
var _back := Button.new()
var _pill := Button.new()
var _body := MarginContainer.new()
var _bar: ProgressBar
var _bar_text: Label
var _bar_number: Label
var _detail_text: Label
var _back_action := Callable()
var _stereo: StereoPhoto # only in the room
var window_stereo: Object # does the same in the 2D window, see StereoWindow.kt; null if the headset cannot
var _show_again := Callable() # the photo of this page in 3D, for when the window changes its size


## `flat_window`: the app runs as a 2D window, so the pages fill it.
func _init(flat_window := false) -> void:
	_flat_window = flat_window
	_build_frame()
	if flat_window:
		var layer := CanvasLayer.new()
		layer.add_child(_frame)
		add_child(layer)
		ready.connect(func() -> void: get_viewport().size_changed.connect(func() -> void:
			if _show_again.is_valid():
				_show_again.call_deferred()))
		return
	_view = SubViewport.new()
	_view.size = PIXELS
	_view.transparent_bg = true
	_view.disable_3d = true
	_view.gui_embed_subwindows = true
	_view.render_target_update_mode = SubViewport.UPDATE_WHEN_VISIBLE
	_view.add_child(_frame)
	add_child(_view)
	_quad.mesh = QuadMesh.new()
	(_quad.mesh as QuadMesh).size = Vector2(WIDTH, WIDTH * PIXELS.y / PIXELS.x)
	_quad.material_override = panel_material(_view, 20)
	add_child(_quad)
	_stereo = StereoPhoto.new()
	add_child(_stereo)

	var ball := SphereMesh.new()
	ball.radius = 0.006
	ball.height = 0.012
	_dot.mesh = ball
	_dot.material_override = _flat(TEXT, 22)
	_dot.top_level = true
	add_child(_dot)
	var beam := BoxMesh.new()
	beam.size = Vector3(0.002, 0.002, 1)
	_ray.mesh = beam
	_ray.material_override = _flat(Color(TEXT, 0.35), 21)
	_ray.top_level = true
	add_child(_ray)
	close()


## Shows a 2D viewport on a mesh, in front of everything else.
static func panel_material(view: SubViewport, priority: int) -> ShaderMaterial:
	var mat := ShaderMaterial.new()
	mat.shader = preload("res://headset/panel.gdshader")
	mat.set_shader_parameter("tex", view.get_texture())
	mat.render_priority = priority
	return mat


static func _flat(color: Color, priority: int) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_color = color
	mat.no_depth_test = true
	mat.render_priority = priority
	return mat


# --- frame ----------------------------------------------------------------------------------


func _build_frame() -> void:
	_frame.set_anchors_preset(Control.PRESET_FULL_RECT)
	# As a window, Horizon OS cuts the corners.
	_frame.add_theme_stylebox_override("panel", box(Color(BACKGROUND, 1.0), 0) if _flat_window else box(BACKGROUND, 48, 0, LINE))
	var look := Theme.new()
	look.default_font = font(400)
	_frame.theme = look
	var sides := _row(0, [_rail])
	_frame.add_child(sides)

	_rail.custom_minimum_size.x = 260
	var back := box(RAIL, 0 if _flat_window else 48, 24)
	back.corner_radius_top_right = 0
	back.corner_radius_bottom_right = 0
	_rail.add_theme_stylebox_override("panel", back)
	var name_ := _line("HoloFlat", 27, TEXT, 700)
	name_.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	name_.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var logo := _row(12, [_icon("cube", 38, ACCENT), name_])
	logo.custom_minimum_size.y = 72
	var items := _column(8, [logo])
	_rail.add_child(items)
	for s: String in SECTIONS:
		var b := Button.new()
		b.text = SECTIONS[s]
		b.icon = load("res://icons/%s.svg" % SECTION_ICONS[s])
		b.expand_icon = true
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		b.custom_minimum_size.y = 70
		b.add_theme_constant_override("icon_max_width", 32)
		b.add_theme_constant_override("h_separation", 16)
		b.add_theme_font_size_override("font_size", 25)
		b.pressed.connect(func() -> void: section_chosen.emit(s))
		items.add_child(b)
		_tabs[s] = b
	var gap := Control.new()
	gap.size_flags_vertical = Control.SIZE_EXPAND_FILL
	items.add_child(gap)
	_style(_pill, SURFACE, SURFACE_HOVER, 32)
	_pill.custom_minimum_size.y = 64
	_pill.add_theme_font_override("font", font(500))
	_pill.add_theme_font_size_override("font_size", 21)
	_pill.pressed.connect(func() -> void: section_chosen.emit("pc"))
	items.add_child(_pill)

	var inset := MarginContainer.new()
	inset.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for side: String in ["left", "right", "top", "bottom"]:
		inset.add_theme_constant_override("margin_" + side, 36)
	sides.add_child(inset)
	_style(_back, SURFACE, SURFACE_HOVER, 32)
	_back.custom_minimum_size = Vector2(64, 64)
	_back.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_back.icon = load("res://icons/back.svg")
	_back.expand_icon = true
	_back.pressed.connect(func() -> void: _back_action.call())
	_title.add_theme_font_override("font", font(650))
	_title.add_theme_font_size_override("font_size", 40)
	_title.add_theme_color_override("font_color", TEXT)
	_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_title.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	var head := _row(20, [_back, _title])
	head.custom_minimum_size.y = 64
	_body.size_flags_vertical = Control.SIZE_EXPAND_FILL
	inset.add_child(_column(28, [head, _body]))
	set_pc("Looking for PC", MUTED)
	select("home")


## Connection state at the lower left.
func set_pc(text: String, color: Color) -> void:
	_pill.text = "●  " + text
	_text_colors(_pill, color)


## Marks a section at the side. An empty name takes the whole side away, for the small menu in a scan.
func select(section: String) -> void:
	_rail.visible = section != ""
	for s: String in _tabs:
		var on := s == section
		var b: Button = _tabs[s]
		_style(b, Color(ACCENT, 0.13) if on else Color.TRANSPARENT, Color(ACCENT, 0.2) if on else SURFACE, 24, Color.TRANSPARENT, Color.TRANSPARENT, _tab_margin)
		b.add_theme_font_override("font", font(600 if on else 500))
		_text_colors(b, ACCENT if on else MUTED, ACCENT if on else TEXT)


func _start(title: String, content: Control, back := Callable()) -> int:
	page += 1
	if _stereo:
		_stereo.visible = false
	if _show_again.is_valid():
		_show_again = Callable()
		window_stereo.hideStereo()
	_title.text = title
	_back_action = back
	_back.visible = back.is_valid()
	_bar = null
	_bar_text = null
	_bar_number = null
	_detail_text = null
	for c in _body.get_children():
		_body.remove_child(c)
		c.queue_free()
	if narrow and content.find_children("*", "ScrollContainer", true, false).is_empty():
		content = _scrolling(content)
	_body.add_child(content)
	if is_inside_tree(): # new pages come up softly
		content.modulate.a = 0.0
		content.create_tween().tween_property(content, "modulate:a", 1.0, 0.16)
	return page


## Long pages can be pulled. Short ones still fill the whole height.
static func _scrolling(content: Control) -> ScrollContainer:
	var scroll := ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_SHOW_NEVER # there is the stick, the wheel and dragging
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	content.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	content.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.add_child(content)
	return scroll


## The back gesture of the headset. False if there is nothing to go back to.
func go_back() -> bool:
	if not _back_action.is_valid():
		return false
	_back_action.call()
	return true


# --- pages ----------------------------------------------------------------------------------


## `latest` holds what show_grid takes; `resume` is only valid while a scan is open.
func show_home(record: Callable, latest: Array, file: Callable, resume := Callable()) -> int:
	var words := _column(14, [label("Turn a room into a hologram", 34, TEXT, 700),
			label("Walk through it once with the %s. The PC computes the scan, and you can %s." % [device, "look around in it" if narrow else "step into it in full size"], 24, Color(TEXT, 0.72))])
	words.alignment = BoxContainer.ALIGNMENT_CENTER
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var go := _buttons([["Record a room", record]] + ([["Back to the scan", resume]] if resume.is_valid() else []))
	if not narrow:
		go.get_child(0).alignment = BoxContainer.ALIGNMENT_BEGIN
	var space := Control.new()
	space.custom_minimum_size.y = 6
	words.add_child(space)
	words.add_child(go)
	var art := _icon("hero", 0, Color.WHITE)
	art.custom_minimum_size = Vector2(230 if resume.is_valid() else 300, 250)
	var hero := PanelContainer.new()
	var glow := _glow()
	if narrow:
		glow.content_margin_top = 32
		glow.content_margin_bottom = 28
		glow.content_margin_right = 40
	hero.add_theme_stylebox_override("panel", glow)
	hero.size_flags_vertical = Control.SIZE_FILL if narrow else Control.SIZE_EXPAND_FILL
	art.visible = not narrow
	hero.add_child(_row(8, [words, art]))

	var head := _row(16, [_line("Latest", 26, TEXT, 600)])
	head.get_child(0).size_flags_horizontal = Control.SIZE_EXPAND_FILL
	head.get_child(0).size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var open := button("Open file", file)
	open.custom_minimum_size = Vector2(150, 56)
	open.add_theme_font_size_override("font_size", 21)
	_style(open, SURFACE, SURFACE_HOVER, 28)
	head.add_child(open)
	var column := _column(20, [hero, head])
	if latest.is_empty():
		var l := label("Your recordings and scans will appear here.", 24, MUTED)
		l.custom_minimum_size.y = 120
		l.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		column.add_child(l)
	else:
		column.add_child(_grid(latest.slice(0, columns), 150 if narrow else 118))
	select("home")
	return _start("Home", column)


## The background of the big card on the first page.
static func _glow() -> StyleBoxTexture:
	var g := Gradient.new()
	g.set_color(0, Color("123c46"))
	g.set_color(1, Color("1c1d3f"))
	var t := GradientTexture2D.new()
	t.gradient = g
	t.width = 256
	t.height = 128
	t.fill_to = Vector2(1, 1)
	# Drawn once with round corners, as a style box cannot cut a gradient.
	var image := t.get_image()
	image.resize(1024, 512)
	image.convert(Image.FORMAT_RGBA8)
	var r := 36.0
	for i in int(r):
		for k in int(r):
			var a := clampf(r + 0.5 - Vector2(r, r).distance_to(Vector2(i + 0.5, k + 0.5)), 0.0, 1.0)
			for at: Vector2i in [Vector2i(i, k), Vector2i(1023 - i, k), Vector2i(i, 511 - k), Vector2i(1023 - i, 511 - k)]:
				image.set_pixelv(at, Color(image.get_pixelv(at), a))
	var s := StyleBoxTexture.new()
	s.texture = ImageTexture.create_from_image(image)
	s.set_texture_margin_all(r)
	s.content_margin_left = 40
	s.content_margin_right = 20
	s.content_margin_top = 12
	s.content_margin_bottom = 12
	return s


## Cards with pictures. `items` holds [title, subtitle, Callable, photo or "", icon].
func _grid(items: Array, height: int) -> GridContainer:
	var grid := GridContainer.new()
	grid.columns = columns
	grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grid.add_theme_constant_override("h_separation", 18)
	grid.add_theme_constant_override("v_separation", 18)
	for i: Array in items:
		var words := _column(2, [_line(i[0], 23, TEXT, 600), _line(i[1], 19, MUTED)])
		var card := _card(_column(12, [_picture(i[3], i[4], Vector2(200, height)), words]), i[2], 12, 28)
		grid.add_child(card)
	for i in range(items.size(), columns): # a single card must not become as wide as the page
		var none := Control.new()
		none.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		grid.add_child(none)
	return grid


## `items` as in _grid; `tabs` holds [text, selected, Callable]; `empty` is [text, button text, Callable].
func show_grid(section: String, items: Array, empty: Array, tabs := []) -> int:
	var column := _column(24)
	if not tabs.is_empty():
		var bar := PanelContainer.new()
		bar.add_theme_stylebox_override("panel", box(RAIL, 36, 6, LINE))
		bar.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
		var row := _row(6)
		bar.add_child(row)
		for t: Array in tabs:
			var b := button(t[0], t[2])
			b.custom_minimum_size = Vector2(220, 58)
			b.add_theme_font_size_override("font_size", 23)
			_style(b, SURFACE_HOVER if t[1] else Color.TRANSPARENT, SURFACE_HOVER, 29, Color.TRANSPARENT, Color.TRANSPARENT)
			_text_colors(b, TEXT if t[1] else MUTED, TEXT)
			row.add_child(b)
		column.add_child(bar)
	if items.is_empty():
		var l := label(empty[0], 26, MUTED)
		l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		var badge := _badge(SECTION_ICONS[section], 104, ACCENT)
		badge.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		var middle := _column(26, [badge, l])
		middle.alignment = BoxContainer.ALIGNMENT_CENTER
		middle.size_flags_vertical = Control.SIZE_EXPAND_FILL
		if empty.size() > 1:
			middle.add_child(_buttons([[empty[1], empty[2]]]))
		column.add_child(middle)
	else:
		var grid := _grid(items, 170)
		column.add_child(_scrolling(grid))
		grid.size_flags_vertical = Control.SIZE_FILL
	select(section)
	return _start(SECTIONS[section], column)


## What to do in the room, before the recording starts. `spots` explains the dots: [colour, text].
func show_guide(tips: Array, spots: Array, buttons: Array, back: Callable, note := "") -> int:
	var row: BoxContainer = _column(18) if narrow else _row(18)
	for t: Array in tips:
		var p := PanelContainer.new()
		p.add_theme_stylebox_override("panel", box(SURFACE, 28, 26, LINE))
		p.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		if narrow:
			var words := _column(6, [label(t[1], 25, TEXT, 600), label(t[2], 21, MUTED)])
			words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			p.add_child(_row(20, [_badge(t[0], 72, ACCENT), words]))
		else:
			p.add_child(_column(16, [_badge(t[0], 72, ACCENT), label(t[1], 25, TEXT, 600), label(t[2], 21, MUTED)]))
		row.add_child(p)
	var legend := PanelContainer.new()
	legend.add_theme_stylebox_override("panel", box(SURFACE, 28, 26, LINE))
	var lines := _column(14, [_line("The dots in the room show what is missing", 25, TEXT, 600)])
	for s: Array in spots:
		var dot := Panel.new()
		dot.custom_minimum_size = Vector2(22, 22)
		dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		dot.add_theme_stylebox_override("panel", box(s[0], 11))
		var l := _line(s[1], 21, MUTED)
		l.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		lines.add_child(_row(16, [dot, l]))
	legend.add_child(lines)
	var column := _column(20, [row, legend, _buttons(buttons)])
	if note != "":
		column.add_child(label(note, 17, MUTED))
	column.alignment = BoxContainer.ALIGNMENT_CENTER
	select("home")
	return _start("Record a room", column, back)


## `buttons` holds [text, Callable]; the first one is the recommended choice.
func show_message(title: String, text: String, buttons: Array, back := Callable(), icon := "", photo := "") -> int:
	var l := label(text, 27, MUTED if icon != "" or photo != "" else TEXT)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var column := _column(32)
	column.alignment = BoxContainer.ALIGNMENT_CENTER
	var p: Control
	if photo != "":
		p = _picture(photo, "film", Vector2(480, 480) if narrow else Vector2(600, 362) if _flat_window else Vector2(640, 420))
		p.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		column.add_child(p)
	elif icon != "":
		var badge := _badge(icon, 116, ACCENT)
		badge.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		column.add_child(badge)
	column.add_child(l)
	column.add_child(_buttons(buttons))
	_start(title, column, back)
	if p and _stereo:
		_show_stereo(photo, p, page)
	elif p and window_stereo:
		_show_again = _show_stereo_in_window.bind(photo, p, page)
		_show_again.call_deferred() # the page gets its layout first
	return page


## Puts the photo in 3D over the flat one as soon as it is loaded.
func _show_stereo(photo: String, area: Control, for_page: int) -> void:
	var id := get_instance_id()
	var aspect := area.custom_minimum_size.x / area.custom_minimum_size.y
	_in_background(func() -> void:
		var view := StereoPhoto.read(photo, aspect)
		(func() -> void:
			if is_instance_id_valid(id) and page == for_page and not view.is_empty():
				_stereo.present(view, area.get_global_rect(), PIXELS, WIDTH)).call_deferred())


func _show_stereo_in_window(photo: String, area: Control, for_page: int) -> void:
	if page != for_page:
		return
	var view := StereoPhoto.find(photo, area.size.x / area.size.y)
	if view.is_empty():
		return
	var to_pixels := area.get_viewport().get_final_transform() * area.get_global_transform_with_canvas()
	var r := to_pixels * Rect2(Vector2.ZERO, area.size)
	var corners := PackedFloat32Array()
	for p in StereoPhoto.corners(view, view.half):
		corners.append_array([p.x, p.y])
	# Android knows nothing of user://
	window_stereo.showStereo(ProjectSettings.globalize_path(photo), ProjectSettings.globalize_path(StereoPhoto.other(photo)), corners,
			PackedInt32Array([roundi(r.position.x), roundi(r.position.y), roundi(r.size.x), roundi(r.size.y)]),
			20.0 * to_pixels.get_scale().x)


## More than four get two rows.
func _buttons(buttons: Array) -> VBoxContainer:
	var column := _column(18)
	if narrow:
		for i in buttons.size():
			column.add_child(button(buttons[i][0], buttons[i][1], i == 0))
		return column
	var across := buttons.size() if buttons.size() <= 4 else ceili(buttons.size() / 2.0)
	var row: HBoxContainer
	for i in buttons.size():
		if i % across == 0:
			row = _row(18)
			row.alignment = BoxContainer.ALIGNMENT_CENTER
			column.add_child(row)
		row.add_child(button(buttons[i][0], buttons[i][1], i == 0))
	return column


func show_progress(title: String, text: String, buttons := []) -> int:
	var number := label("", 92, TEXT, 650)
	number.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var l := label(text, 26, MUTED)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var bar := ProgressBar.new()
	bar.custom_minimum_size = Vector2(480 if narrow else 560, 14)
	bar.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	bar.show_percentage = false
	bar.max_value = 1.0
	bar.step = 0.001
	bar.add_theme_stylebox_override("background", box(SURFACE_HOVER, 7))
	bar.add_theme_stylebox_override("fill", box(ACCENT, 7))
	var column := _column(26, [number, bar, l])
	column.alignment = BoxContainer.ALIGNMENT_CENTER
	if not buttons.is_empty():
		var row := _buttons(buttons)
		for b: Button in row.find_children("*", "Button", true, false): # nothing here is what one should press
			_style(b, SURFACE, SURFACE_HOVER, 40, LINE, LINE_HOVER, 32)
			_text_colors(b, TEXT)
		column.add_child(row)
	var n := _start(title, column)
	_bar = bar
	_bar_text = l
	_bar_number = number
	set_progress(text, -1.0)
	return n


## A negative fraction means the length is unknown.
func set_progress(text: String, fraction: float) -> void:
	if _bar:
		_bar_text.text = text
		_bar_number.text = "%d%%" % int(fraction * 100.0)
		_bar_number.visible = fraction >= 0.0
		_bar.indeterminate = fraction < 0.0
		_bar.value = maxf(0.0, fraction)


## Digits only: `done` gets the text once `complete` accepts it and the person confirms.
func show_keypad(title: String, hint: String, value: String, length: int, dot: bool, confirm: String,
		complete: Callable, done: Callable, back: Callable) -> int:
	var shown := _line("", 46, TEXT, 600)
	shown.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var field := PanelContainer.new()
	field.add_theme_stylebox_override("panel", box(RAIL, 24, 22, LINE_HOVER))
	field.add_child(shown)
	var text := [value] # an array, because lambdas copy plain values
	var ok := button(confirm, func() -> void: done.call(text[0]), true)
	var left := _column(26, [label(hint, 25, MUTED), field, ok])
	left.alignment = BoxContainer.ALIGNMENT_CENTER
	left.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var refresh := func() -> void:
		shown.text = text[0] if text[0] != "" else " "
		ok.disabled = not complete.call(text[0])
	var grid := GridContainer.new()
	grid.columns = 3
	grid.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	grid.add_theme_constant_override("h_separation", 14)
	grid.add_theme_constant_override("v_separation", 14)
	for k: String in ["1", "2", "3", "4", "5", "6", "7", "8", "9", "." if dot else "", "0", "erase"]:
		var b := button("" if k == "erase" else k, func() -> void:
			if k == "erase":
				text[0] = text[0].left(-1)
			elif text[0].length() < length:
				text[0] += k
			refresh.call())
		b.custom_minimum_size = Vector2(118, 104)
		b.add_theme_font_size_override("font_size", 36)
		_style(b, SURFACE, SURFACE_HOVER, 28)
		if k == "erase":
			b.icon = load("res://icons/erase.svg")
			b.expand_icon = true
		elif k == "":
			b.disabled = true
			b.modulate.a = 0.0
		grid.add_child(b)
	refresh.call()
	if narrow:
		grid.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		left.remove_child(ok)
		var all := _column(28, [left, grid, ok])
		all.alignment = BoxContainer.ALIGNMENT_CENTER
		return _start(title, all, back)
	return _start(title, _row(44, [left, grid]), back)


## Letters instead of digits. Nothing at all is fine as well. `address`: small letters, digits and what else a server
## or its password needs. `capitals`: with a button that changes between small and capital letters.
func show_letters(title: String, hint: String, value: String, length: int, confirm: String, done: Callable, back: Callable,
		address := false, capitals := false) -> int:
	if narrow:
		return _show_field(title, hint, value, length, confirm, done, back, address)
	var shown := _line("", 32 if address else 46, TEXT, 600)
	shown.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var field := PanelContainer.new()
	field.add_theme_stylebox_override("panel", box(RAIL, 24, 18, LINE_HOVER))
	field.add_child(shown)
	var text := [value] # an array, because lambdas copy plain values
	var big := [false]
	shown.text = value if value != "" else " "
	var keys := ("1234567890abcdefghijklmnopqrstuvwxyz.-:" if address else "ABCDEFGHIJKLMNOPQRSTUVWXYZ").split("")
	keys.push_back("erase")
	var type := func(k: String) -> void:
		if k == "erase":
			text[0] = text[0].left(-1)
		elif text[0].length() < length and not (k == " " and (text[0] == "" or text[0].ends_with(" "))):
			if address:
				text[0] += k.to_upper() if big[0] else k
			else:
				text[0] += k if text[0] == "" or text[0].ends_with(" ") else k.to_lower()
		shown.text = text[0] if text[0] != "" else " "
	var grid := GridContainer.new()
	grid.columns = 10 if address else 9
	grid.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	grid.add_theme_constant_override("h_separation", 10)
	grid.add_theme_constant_override("v_separation", 10)
	for k in keys:
		var b := button(k if k != "erase" else "", type.bind(k))
		b.custom_minimum_size = Vector2(72, 74) if address else Vector2(84, 84)
		b.add_theme_font_size_override("font_size", 32)
		_style(b, SURFACE, SURFACE_HOVER, 24)
		if k == "erase":
			b.icon = load("res://icons/erase.svg")
			b.expand_icon = true
		grid.add_child(b)
	var last := _row(18)
	if not address:
		var space := button("Space", type.bind(" "))
		space.custom_minimum_size.x = 360
		last.add_child(space)
	if capitals:
		var other := button("ABC", func() -> void: big[0] = not big[0])
		other.pressed.connect(func() -> void:
			for b: Button in grid.get_children():
				b.text = b.text.to_upper() if big[0] else b.text.to_lower()
			other.text = "abc" if big[0] else "ABC")
		last.add_child(other)
	last.add_child(button(confirm, func() -> void: done.call(text[0].strip_edges()), true))
	last.alignment = BoxContainer.ALIGNMENT_CENTER
	var column := _column(20, [label(hint, 25, MUTED), field, grid, last])
	column.alignment = BoxContainer.ALIGNMENT_CENTER
	return _start(title, column, back)


## For devices with a keyboard of their own.
func _show_field(title: String, hint: String, value: String, length: int, confirm: String, done: Callable, back: Callable,
		address: bool) -> int:
	var field := LineEdit.new()
	field.text = value
	field.max_length = length
	field.custom_minimum_size.y = 84
	field.add_theme_font_size_override("font_size", 30)
	field.add_theme_stylebox_override("normal", box(RAIL, 24, 20, LINE_HOVER))
	field.add_theme_stylebox_override("focus", box(Color.TRANSPARENT, 24, 20, ACCENT))
	if address:
		field.virtual_keyboard_type = LineEdit.KEYBOARD_TYPE_URL # without capitals and corrections
	var go := func() -> void:
		field.release_focus()
		done.call(field.text.strip_edges())
	field.text_submitted.connect(func(_t: String) -> void: go.call())
	var column := _column(26, [label(hint, 25, MUTED), field, button(confirm, go, true)]) # at the top, above the keyboard
	field.ready.connect(field.grab_focus.call_deferred)
	return _start(title, column, back)


## How the others see the person, `me` as in Meeting.me(), and the way into a meeting. `others` are more buttons.
func show_meet(me: Dictionary, colors: Array[Color], choose: Callable, rename: Callable, join: Callable, others := []) -> int:
	var egg := EggPicture.new()
	egg.color = me.color
	egg.custom_minimum_size = Vector2(190, 230)
	egg.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	var name_ := _line(me.name if me.name != "" else "Guest", 30, TEXT, 600)
	name_.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var left := _column(14, [name_, egg])
	left.custom_minimum_size.x = 250
	left.alignment = BoxContainer.ALIGNMENT_CENTER
	var grid := GridContainer.new()
	grid.columns = 6
	grid.add_theme_constant_override("h_separation", 14)
	grid.add_theme_constant_override("v_separation", 14)
	var spots: Array[Button] = []
	var mark := func() -> void:
		for i in spots.size():
			var ring := TEXT if colors[i].is_equal_approx(egg.color) else Color.TRANSPARENT
			_style(spots[i], colors[i], colors[i].lightened(0.2), 36, ring, TEXT)
	for c in colors:
		var b := button("", func() -> void:
			egg.color = c
			mark.call()
			choose.call(c))
		b.custom_minimum_size = Vector2(72, 72)
		spots.push_back(b)
		grid.add_child(b)
	mark.call()
	var right := _column(22, [_line("This is how the others see you", 25, MUTED), grid, button("Change the name", rename)])
	right.alignment = BoxContainer.ALIGNMENT_CENTER
	var card := PanelContainer.new()
	card.add_theme_stylebox_override("panel", box(SURFACE, 28, 26, LINE))
	card.add_child(_column(24, [right, left]) if narrow else _row(30, [left, right]))
	var column := _column(26, [card, label("To open a meeting, step into a scan and choose \"Meet here\" in its menu. Everybody else enters the code from there. The scan comes along.", 23, MUTED),
			_buttons([["Enter the code of a meeting", join]] + others)])
	column.alignment = BoxContainer.ALIGNMENT_CENTER
	select("meet")
	return _start(SECTIONS.meet, column)


## `splats` is one of Settings.CHOICES.headset_splats and `follows` whether the height follows the floor. `choose` and
## `follow` get what the person picks instead. `about` tells what is shown right now, see tell_detail().
## `aim` gets the pictures per second that Automatic wants, `fps` are those now. Without it there is no choice.
func show_settings(splats: int, follows: bool, about: String, choose: Callable, follow: Callable, back := Callable(), fps := 72, aim := Callable()) -> int:
	var names := { -1: "Automatic", 0: "Everything", 1_000_000: "1 million" }
	for n: int in Settings.CHOICES.headset_splats:
		names[n] = names.get(n, with_commas(n))
	var grid := _choice(Settings.CHOICES.headset_splats, names, splats, choose)
	var text := label("", 21, ACCENT)
	var card := PanelContainer.new()
	card.add_theme_stylebox_override("panel", box(SURFACE, 28, 26, LINE))
	card.add_child(_column(18, [_line("Splats in a scan", 25, TEXT, 600), label("More of them look finer, but the picture may judder. "
			+ "Automatic finds out how many this %s draws smoothly." % device, 21, MUTED), grid, text]))

	var on := [follows] # an array, because lambdas copy plain values
	var switch := Control.new()
	switch.custom_minimum_size = Vector2(84, 48)
	switch.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	switch.mouse_filter = Control.MOUSE_FILTER_IGNORE
	switch.draw.connect(func() -> void:
		switch.draw_style_box(box(ACCENT if on[0] else Color(TEXT, 0.18), 24), Rect2(Vector2.ZERO, switch.size))
		switch.draw_circle(Vector2(60 if on[0] else 24, 24), 18.0, INK if on[0] else TEXT, true, -1.0, true))
	var words := _column(8, [_line("Follow the floor", 25, TEXT, 600),
			label("Your height follows the floor of the scan while you walk, for example on stairs.", 21, MUTED)])
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var walking := _card(_row(24, [words, switch]), func() -> void:
		on[0] = not on[0]
		switch.queue_redraw()
		follow.call(on[0]), 26)
	walking.visible = follow.is_valid()
	var aims := PanelContainer.new()
	aims.add_theme_stylebox_override("panel", box(SURFACE, 28, 26, LINE))
	aims.add_child(_column(18, [_line("What Automatic aims for", 25, TEXT, 600), _choice(Settings.CHOICES.headset_fps,
			{ 45: "Quality, 45 fps", 72: "Balanced, 72 fps", 90: "Smooth, 90 fps" }, fps, aim)]))
	aims.visible = aim.is_valid()
	var column := _column(20, [card, aims, walking])
	column.alignment = BoxContainer.ALIGNMENT_CENTER
	select("settings")
	_start(SECTIONS.settings, column, back)
	_detail_text = text
	tell_detail(about)
	return page


## Buttons for some numbers, of which one is chosen.
func _choice(numbers: Array, names: Dictionary, chosen: int, choose: Callable) -> GridContainer:
	var grid := GridContainer.new()
	grid.columns = columns
	grid.add_theme_constant_override("h_separation", 14)
	grid.add_theme_constant_override("v_separation", 14)
	var spots := {} # number -> Button
	var mark := func(now: int) -> void:
		for n: int in spots:
			var on := n == now
			_style(spots[n], Color(ACCENT, 0.13) if on else SURFACE, Color(ACCENT, 0.2) if on else SURFACE_HOVER, 40,
					ACCENT if on else LINE, ACCENT if on else LINE_HOVER)
			_text_colors(spots[n], ACCENT if on else TEXT)
	for n: int in numbers:
		var b := button(names[n], func() -> void:
			mark.call(n)
			choose.call(n))
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		spots[n] = b
		grid.add_child(b)
	mark.call(chosen)
	return grid


func tell_detail(about: String) -> void:
	if _detail_text:
		_detail_text.text = about
		_detail_text.visible = about != ""


static func with_commas(n: int) -> String:
	var s := str(n)
	for at in range(s.length() - 3, 0, -3):
		s = s.insert(at, ",")
	return s


class EggPicture:
	extends Control

	var color := Color.WHITE:
		set(c):
			color = c
			queue_redraw()

	func _init() -> void:
		mouse_filter = Control.MOUSE_FILTER_IGNORE

	## The same shape as in egg.gdshader, darker towards the bottom.
	func _draw() -> void:
		var points := PackedVector2Array()
		var colors := PackedColorArray()
		for i in 72:
			var a := i * TAU / 72.0
			points.push_back(size / 2.0 + Vector2(cos(a) * 0.76 * (1.0 - 0.16 * sin(a)), -sin(a)) * size.y / 2.0)
			colors.push_back(color * Color(1, 1, 1) * (0.72 + 0.28 * sin(a)) + Color(0, 0, 0, 1))
		draw_polygon(points, colors)
		points.push_back(points[0])
		colors.push_back(colors[0])
		draw_polyline_colors(points, colors, 2.0, true)


# --- the panel in the room ------------------------------------------------------------------


func is_open() -> bool:
	return visible


func open(head: Transform3D) -> void:
	if not _flat_window and (not visible or global_position.distance_to(head.origin) > LOST_DISTANCE):
		place(head)
	visible = true


## A window always shows its page.
func close() -> void:
	if _flat_window:
		return
	visible = false
	_grabbed = false
	_following = false
	_pressed = false
	_pinch = Vector2.INF
	_dot.visible = false
	_ray.visible = false


func place(head: Transform3D) -> void:
	_place = Vector2(DISTANCE, -0.12)
	_following = false
	var at: Variant = _target(head)
	_face(at if at != null else head.origin + Vector3.FORWARD * DISTANCE, head.origin)


## Where the window belongs for this head pose, or null while the person looks straight up or down.
func _target(head: Transform3D) -> Variant:
	var ahead := -head.basis.z
	ahead.y = 0.0
	if ahead.length() < 0.3:
		return null
	return head.origin + ahead.normalized() * _place.x + Vector3.UP * _place.y


func follow(head: Transform3D, delta: float) -> void:
	var at: Variant = _target(head)
	if at == null:
		return
	var now := global_position - head.origin
	var want: Vector3 = at - head.origin
	var angle := Vector2(now.x, now.z).angle_to(Vector2(want.x, want.z))
	var off := maxf(absf(Vector2(now.x, now.z).length() - _place.x), absf(now.y - want.y))
	if absf(angle) > FOLLOW_ANGLE or off > FOLLOW_DISTANCE:
		_following = true
	elif absf(angle) < deg_to_rad(1.5) and off < 0.02:
		_following = false
	if not _following:
		return
	# Around the person instead of straight, so it never comes closer on the way.
	var k := 1.0 - exp(-FOLLOW_SPEED * delta)
	var side := Vector2(now.x, now.z).rotated(angle * k).normalized() * lerpf(Vector2(now.x, now.z).length(), _place.x, k)
	_face(head.origin + Vector3(side.x, lerpf(now.y, want.y, k), side.y), head.origin)


## Stands at `at`, turned so that the person at `eye` looks straight at it.
func _face(at: Vector3, eye: Vector3) -> void:
	var away := at - eye
	if Vector2(away.x, away.z).length() > 0.05:
		global_transform = Transform3D(Basis.looking_at(away), at)


## Called every frame with both controllers.
func update(hands: Array[XRController3D], head: Transform3D, delta: float) -> void:
	if not visible:
		return
	if global_position.distance_to(head.origin) > LOST_DISTANCE:
		place(head)
	if _active == null:
		_active = hands[-1]
	if _grabbed:
		_face((_active.global_transform * _grab).origin, head.origin)
		var off := global_position - head.origin
		_place = Vector2(clampf(Vector2(off.x, off.z).length(), 0.5, 2.2), clampf(off.y, -0.8, 0.6))
	elif not _pressed: # a click must land where it was aimed
		follow(head, delta)
	var hit: Variant = _hit(_active)
	if hit == null and not _grabbed:
		for h in hands: # the other hand takes over by pointing at the window
			var other: Variant = _hit(h)
			if other != null:
				_active = h
				hit = other
	_ray.visible = _active.get_has_tracking_data()
	_dot.visible = hit != null
	var from := _active.global_position
	var to: Vector3 = to_global(Vector3(hit.x, hit.y, 0)) if hit != null else from - _active.global_basis.z * 0.6
	if from.distance_to(to) > 0.01:
		var dir := (to - from).normalized()
		var up := Vector3.UP if absf(dir.y) < 0.99 else Vector3.RIGHT
		_ray.global_transform = Transform3D(Basis.looking_at(dir, up).scaled_local(Vector3(1, 1, from.distance_to(to))), (from + to) / 2.0)
		_dot.global_position = to
	var before := _pointer
	move_pointer(_to_pixels(hit) if hit != null else Vector2(-10, -10))
	if _pinch != Vector2.INF and hit != null:
		if _pulling:
			_scroll_by(_hovered, before.y - _pointer.y)
			return # what was grabbed stays grabbed
		_pulling = absf(_pointer.y - _pinch.y) > PULL
	var now := _view.gui_get_hovered_control()
	if now != _hovered:
		_hovered = now
		if now is Button:
			_active.trigger_haptic_pulse("haptic", 0.0, 0.2, 0.015, 0.0)
	var stick := _active.get_vector2("primary").y
	if absf(stick) > 0.3:
		_scroll(_hovered, -stick)


## Where the controller points on the window, in metres from its middle, or null.
func _hit(hand: XRController3D) -> Variant:
	if not hand.get_has_tracking_data():
		return null
	var from := to_local(hand.global_position)
	var dir := global_basis.inverse() * -hand.global_basis.z
	if from.z <= 0.0 or dir.z >= -0.01:
		return null
	var p := from - dir * (from.z / dir.z)
	var half := (_quad.mesh as QuadMesh).size / 2.0
	return Vector2(p.x, p.y) if absf(p.x) <= half.x and absf(p.y) <= half.y else null


func _to_pixels(p: Vector2) -> Vector2:
	var size := (_quad.mesh as QuadMesh).size
	return Vector2(p.x / size.x + 0.5, 0.5 - p.y / size.y) * Vector2(PIXELS)


func move_pointer(at: Vector2) -> void:
	if at.distance_to(_pointer) < 0.5:
		return
	var e := InputEventMouseMotion.new()
	e.position = at
	e.global_position = at
	e.relative = at - _pointer
	_pointer = at
	_view.push_input(e, true)


## A bare hand shakes while it pinches, and it has no stick. So it clicks when it lets go, where it began, or pulls the
## page along.
func press(hand: XRController3D, down: bool, bare := false) -> void:
	if down and hand != null and hand != _active:
		if _hit(hand) == null:
			return
		_active = hand
		move_pointer(_to_pixels(_hit(hand)))
	elif hand != _active and hand != null:
		return
	_pressed = down
	if bare and down:
		_pinch = _pointer
		_pulling = false
		return
	if _pinch != Vector2.INF:
		var at := _pinch
		_pinch = Vector2.INF
		if not _pulling:
			move_pointer(at)
			_click(true)
			_click(false)
		return
	_click(down)


func _click(down: bool) -> void:
	var e := InputEventMouseButton.new()
	e.button_index = MOUSE_BUTTON_LEFT
	e.pressed = down
	e.position = _pointer
	e.global_position = _pointer
	_view.push_input(e, true)


## Holding the grip button moves the window.
func grab(hand: XRController3D, down: bool) -> void:
	if not down:
		_grabbed = _grabbed and hand != _active
	elif visible and _hit(hand) != null:
		_active = hand
		_grab = hand.global_transform.affine_inverse() * global_transform
		_grabbed = true


func _scroll(from: Control, amount: float) -> void:
	_scroll_by(from, amount * 14.0)


func _scroll_by(from: Control, pixels: float) -> void:
	var c: Node = from
	while c and not c is ScrollContainer:
		c = c.get_parent()
	if c:
		(c as ScrollContainer).scroll_vertical += int(pixels)
