class_name QuestUi
extends Node3D
## The floating window of the headset app. Normal Godot controls are drawn into a texture on a
## panel in the room, and the controllers point at it like a mouse. This file only knows how
## pages look; what they do comes in as Callables from main.gd.

signal pc_pressed

const PIXELS := Vector2i(1200, 800)
const WIDTH := 1.1 # metres, about 50 degrees wide at arm's length plus a bit
const DISTANCE := 1.2
const LOST_DISTANCE := 2.5
# The window stays still for small movements, so it can be aimed at, and glides along after bigger ones.
const FOLLOW_ANGLE := deg_to_rad(32.0)
const FOLLOW_DISTANCE := 0.45
const FOLLOW_SPEED := 4.0

const BACKGROUND := Color("0e1116f5")
const SURFACE := Color("1c222c")
const SURFACE_HOVER := Color("2c3542")
const ACCENT := Color("54d0b4")
const TEXT := Color("f2f5fa")
const MUTED := Color("a3afc2")
const GOOD := Color("5fd99a")
const WARN := Color("ffb454")

## Counts pages, so a slow answer can tell that the person has moved on.
var page := 0

var _view := SubViewport.new()
var _quad := MeshInstance3D.new()
var _title := Label.new()
var _back := Button.new()
var _pill := Button.new()
var _body := MarginContainer.new()
var _bar: ProgressBar
var _bar_text: Label
var _dot := MeshInstance3D.new()
var _ray := MeshInstance3D.new()
var _back_action := Callable()
var _active: XRController3D
var _hovered: Control
var _pointer := Vector2(-10, -10)
var _grabbed := false
var _grab := Transform3D.IDENTITY
var _following := false
var _pressed := false
var _place := Vector2(DISTANCE, -0.12) # distance and height relative to the head, changed by moving it


func _init() -> void:
	_view.size = PIXELS
	_view.transparent_bg = true
	_view.disable_3d = true
	_view.gui_embed_subwindows = true
	_view.render_target_update_mode = SubViewport.UPDATE_WHEN_VISIBLE
	add_child(_view)
	_quad.mesh = QuadMesh.new()
	(_quad.mesh as QuadMesh).size = Vector2(WIDTH, WIDTH * PIXELS.y / PIXELS.x)
	_quad.material_override = panel_material(_view, 20)
	add_child(_quad)
	_build_frame()

	var ball := SphereMesh.new()
	ball.radius = 0.006
	ball.height = 0.012
	_dot.mesh = ball
	_dot.material_override = _flat(ACCENT, 22)
	_dot.top_level = true
	add_child(_dot)
	var beam := BoxMesh.new()
	beam.size = Vector3(0.002, 0.002, 1)
	_ray.mesh = beam
	_ray.material_override = _flat(Color(ACCENT, 0.5), 21)
	_ray.top_level = true
	add_child(_ray)
	close()


## Shows a 2D viewport on a mesh, in front of everything else.
static func panel_material(view: SubViewport, priority: int) -> ShaderMaterial:
	var mat := ShaderMaterial.new()
	mat.shader = preload("res://panel.gdshader")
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


static func box(color: Color, radius: int, margin := 0, border := Color.TRANSPARENT) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = color
	s.set_corner_radius_all(radius)
	s.corner_detail = 12
	s.set_content_margin_all(margin)
	if border.a > 0.0:
		s.border_color = border
		s.set_border_width_all(3)
	return s


static func label(text: String, size: int, color := TEXT) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", color)
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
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


static func _style(b: Button, normal: Color, hover: Color, radius: int, border := ACCENT) -> void:
	b.focus_mode = Control.FOCUS_NONE
	b.add_theme_stylebox_override("normal", box(normal, radius, 20))
	b.add_theme_stylebox_override("hover", box(hover, radius, 20, border))
	b.add_theme_stylebox_override("pressed", box(hover.darkened(0.25), radius, 20, border))
	b.add_theme_stylebox_override("disabled", box(Color(normal, 0.4), radius, 20))


static func button(text: String, action: Callable, primary := false) -> Button:
	var b := Button.new()
	b.text = text
	b.custom_minimum_size = Vector2(220, 92)
	b.add_theme_font_size_override("font_size", 32)
	_style(b, ACCENT if primary else SURFACE, ACCENT.lightened(0.25) if primary else SURFACE_HOVER, 26,
			TEXT if primary else ACCENT)
	for state: String in ["font_color", "font_hover_color", "font_pressed_color"]:
		b.add_theme_color_override(state, Color("08131c") if primary else TEXT)
	b.pressed.connect(action)
	return b


## A button that holds any layout instead of a single line of text.
static func _card(content: Control, action: Callable, height: int) -> Button:
	var b := Button.new()
	b.custom_minimum_size.y = height
	b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_style(b, SURFACE, SURFACE_HOVER, 30)
	var m := MarginContainer.new()
	m.set_anchors_preset(Control.PRESET_FULL_RECT)
	m.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for side: String in ["left", "right"]:
		m.add_theme_constant_override("margin_" + side, 30)
	for side: String in ["top", "bottom"]:
		m.add_theme_constant_override("margin_" + side, 16)
	content.mouse_filter = Control.MOUSE_FILTER_IGNORE
	m.add_child(content)
	b.add_child(m)
	b.pressed.connect(action)
	return b


static func _row_card(icon: String, title: String, sub: String, action: Callable, height: int) -> Button:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 26)
	if icon != "":
		row.add_child(_icon(icon, 60, ACCENT))
	var words := VBoxContainer.new()
	words.mouse_filter = Control.MOUSE_FILTER_IGNORE
	words.alignment = BoxContainer.ALIGNMENT_CENTER
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for l: Label in [label(title, 34), label(sub, 25, MUTED)]:
		l.autowrap_mode = TextServer.AUTOWRAP_OFF
		l.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		if l.text != "":
			words.add_child(l)
	row.add_child(words)
	row.add_child(_icon("next", 36, MUTED))
	return _card(row, action, height)


func _build_frame() -> void:
	var panel := PanelContainer.new()
	panel.set_anchors_preset(Control.PRESET_FULL_RECT)
	panel.add_theme_stylebox_override("panel", box(BACKGROUND, 48, 44))
	_view.add_child(panel)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 32)
	panel.add_child(column)
	var head := HBoxContainer.new()
	head.custom_minimum_size.y = 76
	head.add_theme_constant_override("separation", 24)
	column.add_child(head)
	_style(_back, SURFACE, SURFACE_HOVER, 38)
	_back.custom_minimum_size = Vector2(76, 76)
	_back.icon = load("res://icons/back.svg")
	_back.expand_icon = true
	_back.pressed.connect(func() -> void: _back_action.call())
	head.add_child(_back)
	_title.add_theme_font_size_override("font_size", 46)
	_title.add_theme_color_override("font_color", TEXT)
	_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_title.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	head.add_child(_title)
	_style(_pill, SURFACE, SURFACE_HOVER, 38)
	_pill.custom_minimum_size = Vector2(0, 76)
	_pill.add_theme_font_size_override("font_size", 26)
	_pill.pressed.connect(func() -> void: pc_pressed.emit())
	head.add_child(_pill)
	_body.size_flags_vertical = Control.SIZE_EXPAND_FILL
	column.add_child(_body)
	set_pc("Looking for PC", MUTED)


## Connection state in the top right corner.
func set_pc(text: String, color: Color) -> void:
	_pill.text = "●  " + text
	for state: String in ["font_color", "font_hover_color", "font_pressed_color"]:
		_pill.add_theme_color_override(state, color)


func _start(title: String, content: Control, back := Callable()) -> int:
	page += 1
	_title.text = title
	_back_action = back
	_back.visible = back.is_valid()
	_bar = null
	_bar_text = null
	for c in _body.get_children():
		_body.remove_child(c)
		c.queue_free()
	_body.add_child(content)
	return page


## counts: Dictionary with "scans" and "recordings"; `resume` is only valid while a scan is open.
func show_home(actions: Dictionary, counts: Dictionary, resume: Callable) -> int:
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 24)
	var row := HBoxContainer.new()
	row.size_flags_vertical = Control.SIZE_EXPAND_FILL
	row.add_theme_constant_override("separation", 24)
	column.add_child(row)

	var big := VBoxContainer.new()
	big.alignment = BoxContainer.ALIGNMENT_CENTER
	big.add_theme_constant_override("separation", 18)
	big.add_child(_icon("camera", 130, ACCENT))
	big.add_child(label("Record a room", 44))
	big.add_child(label("Walk slowly through the room. Photos are taken on their own whenever there is something new to see.", 27, MUTED))
	row.add_child(_card(big, actions.record, 0))

	var side := VBoxContainer.new()
	side.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	side.add_theme_constant_override("separation", 24)
	row.add_child(side)
	for c: Button in [
			_row_card("cube", "View scans", "%d on this headset" % counts.scans, actions.scans, 0),
			_row_card("film", "Recordings", "%d not computed yet" % counts.recordings, actions.recordings, 0),
			_row_card("folder", "Open file", "Storage or USB stick", actions.file, 0)]:
		c.size_flags_vertical = Control.SIZE_EXPAND_FILL
		side.add_child(c)
	if resume.is_valid():
		column.add_child(button("Back to the scan", resume, true))
	return _start("HoloFlat", column)


## `items` holds [title, subtitle, Callable]; `tabs` holds [text, selected, Callable].
func show_list(title: String, items: Array, empty: String, back: Callable, tabs := []) -> int:
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 24)
	if not tabs.is_empty():
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 16)
		for t: Array in tabs:
			var b := button(t[0], t[2], t[1])
			b.custom_minimum_size.y = 76
			b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			row.add_child(b)
		column.add_child(row)
	if items.is_empty():
		var l := label(empty, 32, MUTED)
		l.size_flags_vertical = Control.SIZE_EXPAND_FILL
		l.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		column.add_child(l)
	else:
		var scroll := ScrollContainer.new()
		scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
		scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
		var list := VBoxContainer.new()
		list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		list.add_theme_constant_override("separation", 16)
		for i: Array in items:
			list.add_child(_row_card("", i[0], i[1], i[2], 116))
		var inset := MarginContainer.new() # keeps the rows clear of the scroll bar
		inset.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		inset.add_theme_constant_override("margin_right", 20)
		inset.add_child(list)
		scroll.add_child(inset)
		column.add_child(scroll)
	return _start(title, column, back)


## `buttons` holds [text, Callable]; the first one is the recommended choice.
func show_message(title: String, text: String, buttons: Array, back := Callable()) -> int:
	var column := VBoxContainer.new()
	column.alignment = BoxContainer.ALIGNMENT_CENTER
	column.add_theme_constant_override("separation", 40)
	var l := label(text, 34)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	column.add_child(l)
	column.add_child(_button_row(buttons))
	return _start(title, column, back)


func _button_row(buttons: Array) -> HBoxContainer:
	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.add_theme_constant_override("separation", 24)
	for i in buttons.size():
		row.add_child(button(buttons[i][0], buttons[i][1], i == 0))
	return row


func show_progress(title: String, text: String, buttons := []) -> int:
	var column := VBoxContainer.new()
	column.alignment = BoxContainer.ALIGNMENT_CENTER
	column.add_theme_constant_override("separation", 40)
	var l := label(text, 34)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	column.add_child(l)
	var bar := ProgressBar.new()
	bar.custom_minimum_size = Vector2(0, 22)
	bar.show_percentage = false
	bar.max_value = 1.0
	bar.step = 0.001
	bar.add_theme_stylebox_override("background", box(SURFACE, 11))
	bar.add_theme_stylebox_override("fill", box(ACCENT, 11))
	column.add_child(bar)
	if not buttons.is_empty():
		column.add_child(_button_row(buttons))
	var n := _start(title, column)
	_bar = bar
	_bar_text = l
	set_progress(text, -1.0)
	return n


## A negative fraction means the length is unknown.
func set_progress(text: String, fraction: float) -> void:
	if _bar:
		_bar_text.text = text
		_bar.indeterminate = fraction < 0.0
		_bar.value = maxf(0.0, fraction)


## Digits only: `done` gets the text once `complete` accepts it and the person confirms.
func show_keypad(title: String, hint: String, value: String, length: int, dot: bool, confirm: String,
		complete: Callable, done: Callable, back: Callable) -> int:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 48)
	var left := VBoxContainer.new()
	left.alignment = BoxContainer.ALIGNMENT_CENTER
	left.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	left.add_theme_constant_override("separation", 32)
	row.add_child(left)
	left.add_child(label(hint, 29, MUTED))
	var field := PanelContainer.new()
	field.add_theme_stylebox_override("panel", box(SURFACE, 24, 24))
	var shown := label("", 50)
	shown.autowrap_mode = TextServer.AUTOWRAP_OFF
	shown.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	field.add_child(shown)
	left.add_child(field)
	var text := [value] # an array, because lambdas copy plain values
	var ok := button(confirm, func() -> void: done.call(text[0]), true)
	left.add_child(ok)
	var refresh := func() -> void:
		shown.text = text[0] if text[0] != "" else " "
		ok.disabled = not complete.call(text[0])
	var grid := GridContainer.new()
	grid.columns = 3
	grid.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	grid.add_theme_constant_override("h_separation", 16)
	grid.add_theme_constant_override("v_separation", 16)
	row.add_child(grid)
	for k: String in ["1", "2", "3", "4", "5", "6", "7", "8", "9", "." if dot else "", "0", "erase"]:
		var b := button("" if k == "erase" else k, func() -> void:
			if k == "erase":
				text[0] = text[0].left(-1)
			elif text[0].length() < length:
				text[0] += k
			refresh.call())
		b.custom_minimum_size = Vector2(128, 116)
		b.add_theme_font_size_override("font_size", 42)
		if k == "erase":
			b.icon = load("res://icons/erase.svg")
			b.expand_icon = true
		elif k == "":
			b.disabled = true
			b.modulate.a = 0.0
		grid.add_child(b)
	refresh.call()
	return _start(title, row, back)


# --- the window in the room ---------------------------------------------------------------


func is_open() -> bool:
	return visible


func open(head: Transform3D) -> void:
	if not visible or global_position.distance_to(head.origin) > LOST_DISTANCE:
		place(head)
	visible = true


func close() -> void:
	visible = false
	_grabbed = false
	_following = false
	_pressed = false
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
	move_pointer(_to_pixels(hit) if hit != null else Vector2(-10, -10))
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


func press(hand: XRController3D, down: bool) -> void:
	if down and hand != null and hand != _active:
		if _hit(hand) == null:
			return
		_active = hand
		move_pointer(_to_pixels(_hit(hand)))
	elif hand != _active and hand != null:
		return
	_pressed = down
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
	var c: Node = from
	while c and not c is ScrollContainer:
		c = c.get_parent()
	if c:
		(c as ScrollContainer).scroll_vertical += int(amount * 14.0)
