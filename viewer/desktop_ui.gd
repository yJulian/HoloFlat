class_name DesktopUi
extends UiParts
## What the viewer shows on the PC: the start page with all scans, the bars around an open scan, the settings and the
## help. This file only knows how it looks; desktop.gd decides what happens.

signal pressed(action: String) # "back", "file", "measure", "picture", "fullscreen", "help", "settings", "reset"
signal scan_chosen(path: String)
signal mode_chosen(mode: int)
signal ceiling_chosen(height: float)

const GAP := 16
const CARD_WIDTH := 240.0
const SETTINGS_WIDTH := 344
const IDLE := 4.0 # seconds without the mouse until the bars disappear
const MODES := [["walk", "Walk", "On the floor, at eye height  (1)"], ["fly", "Fly", "In any direction  (2)"],
	["overview", "Overview", "The whole scan from outside  (3)"]]
const SETTINGS := {
	"Picture": [
		["fov", "Field of view", ""],
		["sharpness", "Resolution", "Lower is quicker, higher is finer"],
		["splats", "Detail", "How many splats are loaded at most"],
		["brightness", "Brightness", ""],
		["fixer", "Repair with NVIDIA Fixer", ""]],
	"Performance": [
		["vsync", "V-Sync", "No torn pictures. Off, the mouse reacts a little sooner"],
		["max_fps", "Frame limit", "Fewer frames keep the PC cool and quiet"],
		["fluent", "Coarser while moving", "Only if the PC is too slow for a smooth movement"],
		["draw_when_needed", "Rest while nothing moves", "Saves power"],
		["slow_in_background", "Slow down in the background", "While another window is in use"],
		["show_fps", "Show frames per second", "F3"]],
	"Movement": [
		["speed", "Speed", "Also with Ctrl and the wheel"],
		["eye_height", "Eye height", ""],
		["mouse", "Mouse sensitivity", "For walking, and the right button while flying"],
		["pull", "Left button pulls the picture", "While flying. Off, it turns the view like the right button"],
		["invert", "Swap up and down", "For walking, the right button and the gamepad"]],
	"Window": [
		["fullscreen", "Full screen", "F11"],
		["ui_size", "Size of the controls", ""],
		["hide_ui", "Hide the controls when idle", "Tab hides them at any time"]],
}
const HELP := {
	"Walking": [
		["Mouse", "Look around, as in a game"],
		["Esc", "Give the mouse back, a click takes it again"],
		["Wheel", "Zoom"],
		["Click", "Go there"]],
	"Fly, overview": [
		["Left, drag", "Pull the picture along, turn the overview"],
		["Right, drag", "Look around, move the overview"],
		["Click", "Go there. In the overview: step into the room"],
		["Wheel", "Step forward or back, zoom in the overview"]],
	"Move": [
		["W A S D", "Walk"],
		["Arrows", "Walk and turn"],
		["Shift", "Faster"],
		["Ctrl + wheel", "Change the speed"],
		["Q  E", "Lower and higher"],
		["1  2  3", "Walk, fly, overview"],
		["R", "Back to the first view"]],
	"More": [
		["F", "Take the mouse or give it back, also while flying"],
		["M", "Measure, Backspace takes back a point"],
		["P", "Save a picture"],
		["Tab", "Hide or show the controls"],
		["F3", "Frames per second"],
		["F11", "Full screen"],
		["Ctrl + O", "Open a file"],
		["Esc", "Back"]],
}

var settings: Settings
var layer := CanvasLayer.new()

var _root := Control.new()
var _bars := MarginContainer.new()
var _hidden := false # with the Tab key
var _idle := 0.0
var _quiet := false # the mouse looks around and is not shown
var _title := Label.new()
var _about := Label.new()
var _modes: Array[Button] = []
var _tools := PanelContainer.new() # at the upper right
var _measure: Button
var _cut := PanelContainer.new()
var _cut_slider: HSlider
var _stats := PanelContainer.new()
var _stats_text: Label
var _start := PanelContainer.new()
var _start_body := VBoxContainer.new()
var _start_back: Button
var _grids: Array[GridContainer] = []
var _settings := PanelContainer.new()
var _refresh := {} # setting -> Callable
var _switches := {} # setting -> [switch, its row, hint]
var _help := ColorRect.new()
var _loading_page := ColorRect.new()
var _loading_text: Label
var _loading_bar := ProgressBar.new()
var _message := PanelContainer.new()
var _message_place := CenterContainer.new()
var _message_row: HBoxContainer
var _message_tween: Tween
var _cross := Panel.new()


func _init(settings_: Settings) -> void:
	settings = settings_
	_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	_root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS # the icons are much larger than shown
	_root.theme = _theme()
	layer.add_child(_root)
	add_child(layer)
	_build_bars()
	_build_start()
	_build_loading()
	_build_settings()
	_build_help()
	_build_message()
	settings.changed.connect(func(name_: String) -> void:
		if _refresh.has(name_):
			_refresh[name_].call())


# --- building blocks


static func _theme() -> Theme:
	var t := Theme.new()
	t.default_font = font(450)
	t.default_font_size = 14
	var tip := box(Color("060810f2"), 8, 0, LINE)
	tip.set_border_width_all(1)
	tip.content_margin_left = 10
	tip.content_margin_right = 10
	tip.content_margin_top = 6
	tip.content_margin_bottom = 6
	t.set_stylebox("panel", "TooltipPanel", tip)
	t.set_color("font_color", "TooltipLabel", TEXT)
	t.set_font_size("font_size", "TooltipLabel", 13)
	var track := box(Color.TRANSPARENT, 3, 0)
	track.content_margin_left = 6
	t.set_stylebox("scroll", "VScrollBar", track)
	for s: Array in [["grabber", 0.16], ["grabber_highlight", 0.3], ["grabber_pressed", 0.4]]:
		t.set_stylebox(s[0], "VScrollBar", box(Color(TEXT, s[1]), 3))
	return t


static func _thin(color: Color, radius: int, across: int, down: int, border := LINE) -> StyleBoxFlat:
	var s := box(color, radius, 0, border)
	if border.a > 0.0:
		s.set_border_width_all(1)
	s.content_margin_left = across
	s.content_margin_right = across
	s.content_margin_top = down
	s.content_margin_bottom = down
	return s


static func _panel(across := 6, down := 6) -> StyleBoxFlat:
	return _thin(Color(BACKGROUND, 0.88), 14, across, down)


static func _paint(b: Button, normal: Color, hover: Color, ink: Color, ink_hover: Color, across := 9) -> void:
	for s: Array in [["normal", normal], ["disabled", normal], ["hover", hover], ["pressed", hover.lightened(0.08)]]:
		b.add_theme_stylebox_override(s[0], _thin(s[1], 10, across, 8, Color.TRANSPARENT))
	_text_colors(b, ink, ink_hover)


static func _mark(b: Button, on: bool) -> void:
	_paint(b, Color(ACCENT, 0.16) if on else Color.TRANSPARENT, Color(ACCENT, 0.24) if on else SURFACE_HOVER,
			ACCENT if on else Color(TEXT, 0.82), ACCENT if on else TEXT)


## A small button with an icon, a text or both.
static func _tool(icon: String, text: String, tip: String, action: Callable) -> Button:
	var b := Button.new()
	b.focus_mode = Control.FOCUS_NONE # keys belong to walking
	b.text = text
	b.tooltip_text = tip
	b.add_theme_font_override("font", font(550))
	b.add_theme_constant_override("h_separation", 8)
	b.custom_minimum_size = Vector2(38, 38)
	if icon != "":
		b.icon = load("res://icons/%s.svg" % icon)
		b.icon_alignment = HORIZONTAL_ALIGNMENT_CENTER if text == "" else HORIZONTAL_ALIGNMENT_LEFT
		b.add_theme_constant_override("icon_max_width", 20)
	b.pressed.connect(action)
	_mark(b, false)
	return b


static func _solid(icon: String, text: String, action: Callable, primary := false) -> Button:
	var b := _tool(icon, text, "", action)
	if primary:
		_paint(b, ACCENT, ACCENT.lightened(0.35), INK, INK, 16)
	else:
		_paint(b, SURFACE, SURFACE_HOVER, TEXT, TEXT, 16)
	return b


static func _space(size := 0.0) -> Control:
	var c := Control.new()
	c.mouse_filter = Control.MOUSE_FILTER_IGNORE
	c.custom_minimum_size = Vector2(size, size)
	if size == 0.0:
		c.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		c.size_flags_vertical = Control.SIZE_EXPAND_FILL
	return c


## Like every slider here, it draws itself: the knob of Godot is a picture that gets blurred on large screens.
static func _slider(from: float, to: float, step: float, value: float, use: Callable) -> HSlider:
	var s := HSlider.new()
	s.focus_mode = Control.FOCUS_NONE
	s.scrollable = false # the wheel scrolls the page
	s.min_value = from
	s.max_value = to
	s.step = step
	s.value = value
	s.custom_minimum_size = Vector2(120, 22)
	s.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	s.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var none := ImageTexture.create_from_image(Image.create_empty(14, 14, false, Image.FORMAT_RGBA8))
	for icon: String in ["grabber", "grabber_highlight", "grabber_disabled"]:
		s.add_theme_icon_override(icon, none)
	for look: String in ["slider", "grabber_area", "grabber_area_highlight"]:
		s.add_theme_stylebox_override(look, StyleBoxEmpty.new())
	s.draw.connect(func() -> void:
		var y := s.size.y / 2.0
		var x := lerpf(7.0, s.size.x - 7.0, s.ratio)
		s.draw_style_box(box(Color(TEXT, 0.14), 2), Rect2(0, y - 2, s.size.x, 4))
		s.draw_style_box(box(ACCENT, 2), Rect2(0, y - 2, x, 4))
		s.draw_circle(Vector2(x, y), 7.0, Color.WHITE if s.get_global_rect().has_point(s.get_global_mouse_position()) else TEXT, true, -1.0, true))
	for change: Signal in [s.mouse_entered, s.mouse_exited]:
		change.connect(s.queue_redraw)
	s.value_changed.connect(use)
	return s


static func _switch(on: bool, use: Callable) -> Button:
	var b := Button.new()
	b.focus_mode = Control.FOCUS_NONE
	b.toggle_mode = true
	b.button_pressed = on
	b.flat = true
	b.custom_minimum_size = Vector2(40, 24)
	b.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	for look: String in ["normal", "hover", "pressed", "hover_pressed", "disabled"]:
		b.add_theme_stylebox_override(look, StyleBoxEmpty.new())
	b.draw.connect(func() -> void:
		var back := ACCENT if b.button_pressed else Color(TEXT, 0.26 if b.is_hovered() else 0.18)
		b.draw_style_box(box(back, 11), Rect2(0, 1, 40, 22))
		b.draw_circle(Vector2(29 if b.button_pressed else 11, 12), 8.0, INK if b.button_pressed else TEXT, true, -1.0, true))
	b.toggled.connect(use)
	return b


# --- around the scan


func _build_bars() -> void:
	_bars.set_anchors_preset(Control.PRESET_FULL_RECT)
	_bars.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for side: String in ["left", "right", "top", "bottom"]:
		_bars.add_theme_constant_override("margin_" + side, GAP)
	_root.add_child(_bars)

	for l: Array in [[_title, 14, TEXT, 650], [_about, 12, MUTED, 450]]:
		l[0].add_theme_font_override("font", font(l[3]))
		l[0].add_theme_font_size_override("font_size", l[1])
		l[0].add_theme_color_override("font_color", l[2])
	var names := _column(-2, [_title, _about])
	names.alignment = BoxContainer.ALIGNMENT_CENTER
	var left := PanelContainer.new()
	left.add_theme_stylebox_override("panel", _panel())
	left.add_child(_row(8, [_tool("back", "Scans", "All scans  (Esc)", pressed.emit.bind("back")), names, _space(4)]))
	_measure = _tool("ruler", "", "Measure  (M)", pressed.emit.bind("measure"))
	_tools.add_theme_stylebox_override("panel", _panel())
	_tools.add_child(_row(2, [_measure,
			_tool("camera", "", "Save a picture  (P)", pressed.emit.bind("picture")),
			_tool("fullscreen", "", "Full screen  (F11)", pressed.emit.bind("fullscreen")),
			_tool("help", "", "Mouse and keys  (H)", pressed.emit.bind("help")),
			_tool("settings", "", "Settings  (Ctrl + ,)", pressed.emit.bind("settings"))]))

	_cut.add_theme_stylebox_override("panel", _panel(14, 6))
	_cut_slider = _slider(0.0, 1.0, 0.01, 1.0, ceiling_chosen.emit)
	_cut_slider.custom_minimum_size.x = 190
	_cut_slider.tooltip_text = "Everything above is hidden, so that one can look into the room"
	_cut.add_child(_row(12, [_line_whole("Cut height", 13, MUTED, 500), _cut_slider]))
	var modes := _row(4)
	for i in MODES.size():
		var b := _tool(MODES[i][0], MODES[i][1], MODES[i][2], mode_chosen.emit.bind(i))
		_modes.push_back(b)
		modes.add_child(b)
	var bar := PanelContainer.new()
	bar.add_theme_stylebox_override("panel", _panel())
	bar.add_child(modes)
	var bottom := _column(8, [_cut, bar])
	for c: Control in [left, _tools]:
		c.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	for c: Control in [_cut, bar]:
		c.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_bars.add_child(_column(0, [_row(GAP, [left, _space(), _tools]), _space(), bottom]))

	_stats_text = _line("", 12, Color(TEXT, 0.85), 500)
	_stats_text.text_overrun_behavior = TextServer.OVERRUN_NO_TRIMMING
	_stats.add_theme_stylebox_override("panel", _thin(Color(BACKGROUND, 0.7), 8, 10, 5, Color.TRANSPARENT))
	_stats.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_stats.add_child(_stats_text)
	_stats.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_LEFT, Control.PRESET_MODE_MINSIZE, GAP)
	_stats.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_root.add_child(_stats)

	_cross.add_theme_stylebox_override("panel", _thin(Color(TEXT, 0.9), 3, 0, 0, Color(0, 0, 0, 0.5)))
	_cross.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_cross.set_anchors_preset(Control.PRESET_CENTER)
	_cross.offset_left = -3
	_cross.offset_top = -3
	_cross.offset_right = 3
	_cross.offset_bottom = 3
	_cross.visible = false
	_root.add_child(_cross)


func show_scan(title: String, about: String) -> void:
	_title.text = title
	_about.text = about
	_start.visible = false
	_idle = 0.0


## `highest` is INF where nothing needs to be hidden.
func show_mode(mode: int, ceiling: float, lowest: float, highest: float) -> void:
	for i in _modes.size():
		_mark(_modes[i], i == mode)
	_cut.visible = mode == DesktopControls.OVERVIEW and ceiling < INF
	if _cut.visible:
		_cut_slider.set_block_signals(true)
		_cut_slider.min_value = lowest
		_cut_slider.max_value = highest
		_cut_slider.value = ceiling
		_cut_slider.set_block_signals(false)
		_cut_slider.queue_redraw()
	_idle = 0.0


func show_measuring(on: bool) -> void:
	_mark(_measure, on)


## The mouse looks around and is not visible.
func show_captured(on: bool) -> void:
	_quiet = on
	_cross.visible = on
	_idle = IDLE if on else 0.0 # nobody can click on the bars meanwhile


func show_stats(text: String) -> void:
	_stats.visible = text != ""
	if _stats_text.text != text:
		_stats_text.text = text
		_stats.reset_size()


func toggle_bars() -> void:
	_hidden = not _hidden
	_idle = 0.0
	if _hidden:
		tell("Press Tab to show the controls again", 2.5)


func _input(event: InputEvent) -> void:
	if event is InputEventMouseMotion and not _quiet and event.relative != Vector2.ZERO:
		_idle = 0.0


func _process(delta: float) -> void:
	_idle += delta
	var over := not _quiet and _root.is_inside_tree() and get_viewport().gui_get_hovered_control() != null
	var off: bool = _hidden or settings.of("hide_ui") and _idle > IDLE and not over and not _settings.visible
	var want := 0.0 if off or _start.visible else 1.0
	if _bars.modulate.a != want: # otherwise the picture would be drawn again and again
		_bars.modulate.a = move_toward(_bars.modulate.a, want, delta * 6.0)
		_bars.visible = _bars.modulate.a > 0.0


# --- start page


func _build_start() -> void:
	_start.set_anchors_preset(Control.PRESET_FULL_RECT)
	_start.add_theme_stylebox_override("panel", box(Color(BACKGROUND, 1.0), 0))
	_root.add_child(_start)
	_start_back = _solid("back", "Back to the scan", pressed.emit.bind("back"))
	var name_ := _line("HoloFlat", 20, TEXT, 700)
	name_.text_overrun_behavior = TextServer.OVERRUN_NO_TRIMMING
	var head := _row(10, [_icon("cube", 28, ACCENT), name_, _space(6), _start_back, _space(),
			_tool("help", "", "Mouse and keys  (H)", pressed.emit.bind("help")),
			_tool("settings", "", "Settings  (Ctrl + ,)", pressed.emit.bind("settings")), _space(4),
			_solid("folder", "Open file", pressed.emit.bind("file"), true)])
	name_.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var top := MarginContainer.new()
	var inset := MarginContainer.new()
	for side: String in ["left", "right"]:
		top.add_theme_constant_override("margin_" + side, 32)
		inset.add_theme_constant_override("margin_" + side, 32)
	top.add_theme_constant_override("margin_top", 22)
	top.add_theme_constant_override("margin_bottom", 14)
	inset.add_theme_constant_override("margin_top", 10)
	inset.add_theme_constant_override("margin_bottom", 32)
	top.add_child(head)
	_start_body.add_theme_constant_override("separation", 14)
	_start_body.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_start_body.size_flags_vertical = Control.SIZE_EXPAND_FILL
	inset.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	inset.size_flags_vertical = Control.SIZE_EXPAND_FILL
	inset.add_child(_start_body)
	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.add_child(inset)
	_start.add_child(_column(0, [top, scroll]))
	_start_body.resized.connect(_fit_cards)


## `groups` holds [title, cards], and a card is [title, text, path, picture or ""]. `resume`: a scan is open.
func show_start(groups: Array, resume: bool) -> void:
	_start_back.visible = resume
	_start.visible = true
	_grids.clear()
	for c in _start_body.get_children():
		_start_body.remove_child(c)
		c.queue_free()
	for g: Array in groups:
		if g[1].is_empty():
			continue
		_start_body.add_child(_row(8, [_line_whole(g[0], 16, TEXT, 650), _line_whole(str(g[1].size()), 14, MUTED, 500)]))
		var grid := GridContainer.new()
		grid.add_theme_constant_override("h_separation", GAP)
		grid.add_theme_constant_override("v_separation", GAP)
		for card: Array in g[1]:
			grid.add_child(_scan_card(card))
		_start_body.add_child(grid)
		_start_body.add_child(_space(6))
		_grids.push_back(grid)
	if _grids.is_empty():
		_start_body.add_child(_nothing())
	_fit_cards()


func is_start_open() -> bool:
	return _start.visible


func close_start() -> void:
	_start.visible = false
	_idle = 0.0


static func _line_whole(text: String, size: int, color: Color, weight: int) -> Label:
	var l := _line(text, size, color, weight)
	l.text_overrun_behavior = TextServer.OVERRUN_NO_TRIMMING
	l.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	return l


func _scan_card(card: Array) -> Button:
	var picture := _picture(card[3], "cube", Vector2(CARD_WIDTH - 20, 140), 10)
	var words := _column(1, [_line(card[0], 14, TEXT, 600), _line(card[1], 12, MUTED, 450)])
	var b := _card(_column(9, [picture, words]), scan_chosen.emit.bind(card[2]), 10, 16)
	b.tooltip_text = card[2]
	for look: String in ["normal", "hover", "pressed"]:
		(b.get_theme_stylebox(look) as StyleBoxFlat).set_border_width_all(1)
	b.set_meta("picture", picture)
	return b


## As many cards in a row as fit, all of the same size.
func _fit_cards() -> void:
	var width := _start_body.size.x
	var columns := maxi(1, int((width + GAP) / (CARD_WIDTH + GAP)))
	var each := floorf((width - GAP * (columns - 1)) / columns)
	for grid in _grids:
		grid.columns = columns
		for b: Button in grid.get_children():
			b.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
			(b.get_meta("picture") as Control).custom_minimum_size = Vector2(each - 20, roundf((each - 20) / 1.6))


func _nothing() -> Control:
	var badge := _badge("cube", 84, ACCENT)
	badge.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	var open := _solid("folder", "Open file", pressed.emit.bind("file"), true)
	open.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	var lines := [label("Drop a scan here", 22, TEXT, 650), label("Files end in .holo. Those from this PC are in the folder data/scans.", 14, MUTED)]
	for l: Label in lines:
		l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var middle := _column(14, [badge, lines[0], lines[1], _space(2), open])
	middle.alignment = BoxContainer.ALIGNMENT_CENTER
	var zone := PanelContainer.new()
	zone.size_flags_vertical = Control.SIZE_EXPAND_FILL
	zone.add_theme_stylebox_override("panel", _thin(Color(SURFACE, 0.5), 20, 24, 24, LINE_HOVER))
	zone.add_child(middle)
	return zone


# --- loading


func _build_loading() -> void:
	_loading_page.color = Color(0.02, 0.025, 0.035, 0.6)
	_loading_page.set_anchors_preset(Control.PRESET_FULL_RECT)
	_loading_page.visible = false
	_root.add_child(_loading_page)
	_loading_text = _line_whole("", 15, TEXT, 600)
	_loading_text.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_loading_bar.custom_minimum_size = Vector2(300, 6)
	_loading_bar.show_percentage = false
	_loading_bar.max_value = 1.0
	_loading_bar.step = 0.001
	_loading_bar.add_theme_stylebox_override("background", box(Color(TEXT, 0.14), 3))
	_loading_bar.add_theme_stylebox_override("fill", box(ACCENT, 3))
	var card := PanelContainer.new()
	card.add_theme_stylebox_override("panel", _thin(Color(BACKGROUND, 1.0), 18, 32, 26))
	card.add_child(_column(16, [_loading_text, _loading_bar]))
	_center(card, _loading_page)


static func _center(c: Control, on: Control) -> void:
	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	center.add_child(c)
	on.add_child(center)


## A negative share means that nobody knows how long it takes.
func show_loading(text: String, share := -1.0) -> void:
	_loading_page.visible = true
	_loading_text.text = text
	_loading_bar.indeterminate = share < 0.0
	_loading_bar.value = maxf(0.0, share)


func close_loading() -> void:
	_loading_page.visible = false


# --- settings


func _build_settings() -> void:
	_settings.set_anchors_preset(Control.PRESET_RIGHT_WIDE)
	_settings.offset_left = -SETTINGS_WIDTH - GAP
	_settings.offset_right = -GAP
	_settings.offset_top = GAP
	_settings.offset_bottom = -GAP
	_settings.add_theme_stylebox_override("panel", _thin(Color(BACKGROUND, 1.0), 16, 0, 0))
	_settings.visible = false
	_root.add_child(_settings)
	var list := _column(14)
	list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for group: String in SETTINGS:
		list.add_child(_line(group, 12, ACCENT, 650))
		for s: Array in SETTINGS[group]:
			list.add_child(_setting(s[0], s[1], s[2]))
		list.add_child(_space(4))
	list.add_child(_solid("", "Reset all settings", pressed.emit.bind("reset")))
	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	var inset := MarginContainer.new()
	inset.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for side: Array in [["left", 20], ["right", 14], ["top", 4], ["bottom", 20]]:
		inset.add_theme_constant_override("margin_" + side[0], side[1])
	inset.add_child(list)
	scroll.add_child(inset)
	var head := MarginContainer.new()
	for side: Array in [["left", 20], ["right", 10], ["top", 10], ["bottom", 6]]:
		head.add_theme_constant_override("margin_" + side[0], side[1])
	var title := _line_whole("Settings", 17, TEXT, 650)
	head.add_child(_row(8, [title, _space(), _tool("close", "", "Close  (Esc)", pressed.emit.bind("settings"))]))
	_settings.add_child(_column(0, [head, scroll]))


## One line of the page. What kind of control it gets follows from what the setting can be.
func _setting(name_: String, title: String, hint: String) -> Control:
	var words := _column(0, [_line(title, 14, TEXT, 500)])
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var below := label(hint, 12, MUTED, 400)
	below.visible = hint != ""
	words.add_child(below)
	if settings.of(name_) is bool:
		var b := _switch(settings.of(name_), func(on: bool) -> void: settings.put(name_, on))
		_refresh[name_] = func() -> void: b.set_pressed_no_signal(settings.of(name_)); b.queue_redraw()
		var row := _row(12, [words, b])
		_switches[name_] = [b, row, below]
		return row
	var value := _line_whole(words_for(name_, settings.of(name_)), 13, Color(TEXT, 0.85), 550)
	value.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	var all: Array = Settings.CHOICES.get(name_, [])
	var s: HSlider
	if name_ == "ui_size": # only at the end, or the slider would run away from the mouse
		var r: Array = Settings.RANGES[name_]
		s = _slider(r[0], r[1], r[2], settings.of(name_), func(v: float) -> void: value.text = words_for(name_, v))
		s.drag_ended.connect(func(_changed: bool) -> void: settings.put(name_, s.value))
	elif all.is_empty():
		var r: Array = Settings.RANGES[name_]
		s = _slider(r[0], r[1], r[2], settings.of(name_), func(v: float) -> void: settings.put(name_, v))
	else:
		s = _slider(0, all.size() - 1, 1, all.find(settings.of(name_)), func(v: float) -> void: settings.put(name_, all[int(v)]))
	_refresh[name_] = func() -> void:
		value.text = words_for(name_, settings.of(name_))
		s.set_value_no_signal(settings.of(name_) if all.is_empty() else float(all.find(settings.of(name_))))
		s.queue_redraw()
	return _column(3, [_row(12, [words, value]), s])


## Greys out a switch that this PC cannot offer. `hint` tells why, or how it is going.
func limit(name_: String, possible: bool, hint: String) -> void:
	var s: Array = _switches[name_]
	s[0].disabled = not possible
	s[1].modulate.a = 1.0 if possible else 0.45
	s[2].text = hint
	s[2].visible = hint != ""


static func words_for(name_: String, value: Variant) -> String:
	match name_:
		"fov": return "%d°" % roundi(value)
		"sharpness", "brightness", "mouse", "ui_size": return "%d%%" % roundi(value * 100.0)
		"splats": return "Everything" if value == 0 else thousands(value)
		"max_fps": return "No limit" if value == 0 else "%d fps" % value
		"speed": return "%.1f m/s" % value
		"eye_height": return "%.2f m" % value
	return str(value)


static func thousands(n: int) -> String:
	return ("%.1f" % (n / 1e6)).trim_suffix(".0") + " M" if n >= 1_000_000 else "%d k" % roundi(n / 1000.0)


func toggle_settings() -> void:
	_settings.visible = not _settings.visible
	_tools.visible = not _settings.visible
	_bars.offset_right = -SETTINGS_WIDTH if _settings.visible else 0 # everything else moves aside
	_message_place.offset_right = _bars.offset_right
	_idle = 0.0


func is_settings_open() -> bool:
	return _settings.visible


# --- help


func _build_help() -> void:
	_help.color = Color(0.02, 0.025, 0.035, 0.6)
	_help.set_anchors_preset(Control.PRESET_FULL_RECT)
	_help.visible = false
	_help.gui_input.connect(func(e: InputEvent) -> void:
		if e is InputEventMouseButton and e.pressed and e.button_index == MOUSE_BUTTON_LEFT:
			pressed.emit("help"))
	_root.add_child(_help)
	var groups := {}
	for g: String in HELP:
		var column := _column(9, [_line_whole(g, 12, ACCENT, 650)])
		for h: Array in HELP[g]:
			var key := PanelContainer.new()
			key.add_theme_stylebox_override("panel", _thin(SURFACE_HOVER, 6, 8, 3))
			key.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
			key.size_flags_vertical = Control.SIZE_SHRINK_CENTER
			key.add_child(_line_whole(h[0], 12, TEXT, 600))
			var place := MarginContainer.new() # so that all texts start at the same place
			place.custom_minimum_size.x = 98
			place.add_child(key)
			column.add_child(_row(8, [place, _line_whole(h[1], 13, Color(TEXT, 0.85), 450)]))
		groups[g] = column
	var pad := label("A gamepad works too: sticks to walk and look, triggers to go up and down.", 12, MUTED)
	var left := _column(24, [groups["Walking"], groups["Move"]])
	var right := _column(24, [groups["Fly, overview"], groups["More"]])
	var title := _row(8, [_line_whole("Mouse and keys", 18, TEXT, 650), _space(), _tool("close", "", "Close  (Esc)", pressed.emit.bind("help"))])
	var card := PanelContainer.new()
	card.add_theme_stylebox_override("panel", _thin(Color(BACKGROUND, 1.0), 18, 28, 20))
	card.mouse_filter = Control.MOUSE_FILTER_PASS # a click anywhere closes it
	card.add_child(_column(14, [title, _row(44, [left, right]), pad]))
	_center(card, _help)


func toggle_help() -> void:
	_help.visible = not _help.visible


func is_help_open() -> bool:
	return _help.visible


# --- messages


func close_message() -> void:
	_message.visible = false


func _build_message() -> void:
	_message_row = _row(14)
	_message.add_theme_stylebox_override("panel", _thin(Color(BACKGROUND, 0.94), 12, 16, 10))
	_message.add_child(_message_row)
	_message.visible = false
	_message.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_message_place.set_anchors_preset(Control.PRESET_TOP_WIDE)
	_message_place.offset_top = 82
	_message_place.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_message_place.add_child(_message)
	_root.add_child(_message_place)


## A short text at the top. `button` is a text and `action` what it does.
func tell(text: String, seconds := 4.0, bad := false, button := "", action := Callable()) -> void:
	for c in _message_row.get_children():
		_message_row.remove_child(c)
		c.queue_free()
	_message_row.add_child(_line_whole(text, 14, WARN if bad else TEXT, 500))
	if button != "":
		var b := _solid("", button, action)
		b.custom_minimum_size.y = 30
		_message_row.add_child(b)
	_message.visible = true
	_message.modulate.a = 1.0
	if _message_tween:
		_message_tween.kill()
	if not is_inside_tree():
		return
	_message_tween = create_tween()
	_message_tween.tween_interval(seconds)
	_message_tween.tween_property(_message, "modulate:a", 0.0, 0.3)
	_message_tween.tween_callback(_message.hide)
