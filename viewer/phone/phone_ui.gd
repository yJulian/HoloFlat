class_name PhoneUi
extends QuestUi
## The same pages on a phone that is held upright: one below the other what the headset shows side by side, and the sections
## at the bottom, where the thumb is.

const WIDTH_UNITS := 640.0 # the shorter side of every phone is this wide for the layout

var _inset := MarginContainer.new()
var _all := VBoxContainer.new()


func _init() -> void:
	device = "phone"
	narrow = true
	columns = 2
	super(true)


func _build_frame() -> void:
	_frame.set_anchors_preset(Control.PRESET_FULL_RECT)
	_frame.add_theme_stylebox_override("panel", box(Color(BACKGROUND, 1.0), 0))
	var look := Theme.new()
	look.default_font = font(400)
	_frame.theme = look
	_all.add_theme_constant_override("separation", 0)
	_frame.add_child(_all)

	_inset.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_style(_back, SURFACE, SURFACE_HOVER, 28)
	_back.custom_minimum_size = Vector2(56, 56)
	_back.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_back.icon = load("res://icons/back.svg")
	_back.expand_icon = true
	_back.pressed.connect(func() -> void: _back_action.call())
	_title.add_theme_font_override("font", font(650))
	_title.add_theme_font_size_override("font_size", 34)
	_title.add_theme_color_override("font_color", TEXT)
	_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_title.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_style(_pill, SURFACE, SURFACE_HOVER, 24, LINE, LINE_HOVER, 14)
	_pill.custom_minimum_size.y = 48
	_pill.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_pill.add_theme_font_override("font", font(500))
	_pill.add_theme_font_size_override("font_size", 18)
	_pill.pressed.connect(func() -> void: section_chosen.emit("pc"))
	var head := _row(16, [_back, _title, _pill])
	head.custom_minimum_size.y = 64
	_body.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_inset.add_child(_column(20, [head, _body]))
	_all.add_child(_inset)

	var items := _row(0)
	_rail.add_child(items)
	for s: String in SECTIONS:
		var b := Button.new()
		b.text = SECTIONS[s]
		b.icon = load("res://icons/%s.svg" % SECTION_ICONS[s])
		b.expand_icon = true
		b.icon_alignment = HORIZONTAL_ALIGNMENT_CENTER
		b.vertical_icon_alignment = VERTICAL_ALIGNMENT_TOP
		b.clip_text = true
		b.custom_minimum_size.y = 96
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		b.add_theme_constant_override("icon_max_width", 32)
		b.add_theme_font_size_override("font_size", 17)
		b.pressed.connect(func() -> void: section_chosen.emit(s))
		items.add_child(b)
		_tabs[s] = b
	_tab_margin = 2
	_all.add_child(_rail)
	keep_inside(Vector4.ZERO)
	set_pc("Looking for PC", MUTED)
	select("home")


## What the screen cuts off at its edges: left, top, right, bottom.
func keep_inside(edges: Vector4) -> void:
	for side: Array in [["left", edges.x + 24], ["top", edges.y + 16], ["right", edges.z + 24], ["bottom", 16]]:
		_inset.add_theme_constant_override("margin_" + side[0], int(side[1]))
	var bar := box(RAIL, 0, 8)
	bar.content_margin_bottom = 8 + edges.w
	_rail.add_theme_stylebox_override("panel", bar)


func is_open() -> bool:
	return _frame.visible


func open(_head: Transform3D) -> void:
	_frame.visible = true


func close() -> void:
	_frame.visible = false
