class_name UiParts
extends Node3D
## Colours and building blocks that the pages of the headset (quest_ui.gd) and of the PC (desktop_ui.gd) share.

const BACKGROUND := Color("0c0f15f7")
const RAIL := Color("12161f")
const SURFACE := Color("191e29")
const SURFACE_HOVER := Color("252c3a")
const LINE := Color("ffffff12")
const LINE_HOVER := Color("ffffff38")
const ACCENT := Color("5eead4")
const INK := Color("06141a") # text on the accent colour
const TEXT := Color("f4f6fb")
const MUTED := Color("98a3b8")
const GOOD := Color("4ade80")
const WARN := Color("fbbf24")
const BAD := Color("ff6b6b")

static var _fonts := {}
static var _pictures := {} # file -> Texture2D
static var _loading: Array[int] = [] # tasks that load pictures


## What is static or still loading would outlive the graphics when the app ends, and crash then.
func _exit_tree() -> void:
	_collect(true)
	_pictures.clear()
	_fonts.clear()


static func font(weight: int) -> Font:
	if not _fonts.has(weight):
		var f := FontVariation.new()
		f.base_font = load("res://fonts/InterVariable.ttf")
		f.variation_opentype = { TextServerManager.get_primary_interface().name_to_tag("wght"): weight }
		_fonts[weight] = f
	return _fonts[weight]


static func box(color: Color, radius: int, margin := 0, border := Color.TRANSPARENT) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = color
	s.set_corner_radius_all(radius)
	s.corner_detail = 12
	s.set_content_margin_all(margin)
	if border.a > 0.0:
		s.border_color = border
		s.set_border_width_all(2)
	return s


static func label(text: String, size: int, color := TEXT, weight := 400) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_override("font", font(weight))
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", color)
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return l


static func _line(text: String, size: int, color := TEXT, weight := 400) -> Label:
	var l := label(text, size, color, weight)
	l.autowrap_mode = TextServer.AUTOWRAP_OFF
	l.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	return l


static func _icon(name_: String, size: int, color: Color) -> TextureRect:
	var t := TextureRect.new()
	t.texture = load("res://icons/%s.svg" % name_)
	t.custom_minimum_size = Vector2(size, size)
	t.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	t.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	t.modulate = color
	t.mouse_filter = Control.MOUSE_FILTER_IGNORE
	t.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	t.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	return t


## An icon on a tinted round square.
static func _badge(name_: String, size: int, color: Color) -> PanelContainer:
	var p := PanelContainer.new()
	p.add_theme_stylebox_override("panel", box(Color(color, 0.14), size / 3, size / 4))
	p.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	p.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	p.mouse_filter = Control.MOUSE_FILTER_IGNORE
	p.add_child(_icon(name_, size / 2, color))
	return p


static func _column(gap: int, parts := []) -> VBoxContainer:
	var c := VBoxContainer.new()
	c.add_theme_constant_override("separation", gap)
	c.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for p: Control in parts:
		c.add_child(p)
	return c


static func _row(gap: int, parts := []) -> HBoxContainer:
	var r := HBoxContainer.new()
	r.add_theme_constant_override("separation", gap)
	r.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for p: Control in parts:
		r.add_child(p)
	return r


static func _style(b: Button, normal: Color, hover: Color, radius: int, border := LINE, border_hover := LINE_HOVER, margin := 18) -> void:
	b.focus_mode = Control.FOCUS_NONE
	for s: Array in [["normal", normal, border], ["hover", hover, border_hover], ["pressed", hover.darkened(0.2), border_hover],
			["disabled", Color(normal, normal.a * 0.35), Color.TRANSPARENT]]:
		var look := box(s[1], radius, 18, s[2])
		look.content_margin_left = margin
		look.content_margin_right = margin
		b.add_theme_stylebox_override(s[0], look)


static func _text_colors(b: Button, color: Color, hover := color) -> void:
	b.add_theme_color_override("font_color", color)
	b.add_theme_color_override("icon_normal_color", color)
	for state: String in ["hover", "pressed"]:
		b.add_theme_color_override("font_%s_color" % state, hover)
		b.add_theme_color_override("icon_%s_color" % state, hover)


static func button(text: String, action: Callable, primary := false) -> Button:
	var b := Button.new()
	b.text = text
	b.custom_minimum_size = Vector2(200, 80)
	b.add_theme_font_override("font", font(600))
	b.add_theme_font_size_override("font_size", 27)
	if primary:
		_style(b, ACCENT, ACCENT.lightened(0.35), 40, Color.TRANSPARENT, Color.TRANSPARENT, 32)
	else:
		_style(b, SURFACE, SURFACE_HOVER, 40, LINE, LINE_HOVER, 32)
	_text_colors(b, INK if primary else TEXT)
	b.pressed.connect(action)
	return b


## A button that holds any layout instead of a single line of text.
static func _card(content: Control, action: Callable, margin := 24, radius := 28) -> Button:
	var b := Button.new()
	b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	b.mouse_filter = Control.MOUSE_FILTER_PASS # so that lists can be dragged at their cards
	_style(b, SURFACE, SURFACE_HOVER, radius)
	var m := MarginContainer.new()
	m.set_anchors_preset(Control.PRESET_FULL_RECT)
	m.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for side: String in ["left", "right", "top", "bottom"]:
		m.add_theme_constant_override("margin_" + side, margin)
	m.add_child(content)
	b.add_child(m)
	# A button does not grow with its children by itself.
	var fit := func() -> void: b.custom_minimum_size = m.get_combined_minimum_size()
	m.minimum_size_changed.connect(fit)
	b.ready.connect(fit)
	b.pressed.connect(action)
	return b


## A photo with round corners. It appears once it is loaded; until then, and without a photo, there is an icon.
static func _picture(file: String, fallback: String, size: Vector2, radius := 20) -> Control:
	var holder := PanelContainer.new()
	holder.custom_minimum_size = size
	holder.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var tint := box(Color("1e2636"), radius)
	holder.add_theme_stylebox_override("panel", tint)
	var icon := _icon(fallback, int(size.y * 0.36), Color(ACCENT, 0.55))
	icon.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	holder.add_child(icon)
	if file == "":
		return holder
	var photo := TextureRect.new()
	photo.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	photo.stretch_mode = TextureRect.STRETCH_SCALE
	photo.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var mat := ShaderMaterial.new()
	mat.shader = preload("res://shared/thumb.gdshader")
	mat.set_shader_parameter("radius", float(radius))
	photo.material = mat
	photo.resized.connect(func() -> void: mat.set_shader_parameter("size", photo.size))
	holder.add_child(photo)
	var show := func(t: Texture2D) -> void:
		photo.texture = t
		icon.visible = false
	if _pictures.has(file):
		show.call(_pictures[file])
	else:
		photo.ready.connect(_load_picture.bind(file, size.x / size.y, photo, show), CONNECT_ONE_SHOT)
	return holder


## Decoding a photo takes too long for the main thread.
static func _load_picture(file: String, aspect: float, owner_: Node, show: Callable) -> void:
	var id := owner_.get_instance_id()
	_in_background(func() -> void:
		var image := Image.load_from_file(file)
		if image == null or image.is_empty():
			return
		var h := mini(image.get_height(), int(image.get_width() / aspect))
		image = image.get_region(Rect2i(0, (image.get_height() - h) / 2, image.get_width(), h))
		image.resize(560, int(560 / aspect), Image.INTERPOLATE_BILINEAR)
		image.generate_mipmaps()
		(func() -> void:
			_pictures[file] = ImageTexture.create_from_image(image)
			if is_instance_id_valid(id): # the page may be gone by now
				show.call(_pictures[file])).call_deferred())


static func _in_background(work: Callable) -> void:
	_collect(false)
	_loading.push_back(WorkerThreadPool.add_task(work))


## Godot keeps a task until somebody waits for it.
static func _collect(all: bool) -> void:
	for id: int in _loading.duplicate():
		if all or WorkerThreadPool.is_task_completed(id):
			WorkerThreadPool.wait_for_task_completion(id)
			_loading.erase(id)
