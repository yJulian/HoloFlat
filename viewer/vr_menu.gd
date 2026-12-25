class_name VrMenu
extends Label3D
## A plain list in front of the person. Stick up and down selects, trigger or A confirms.

var _items := []
var _selected := 0
var _title := ""
var _moved := false
var _panel := MeshInstance3D.new()


func _init() -> void:
	pixel_size = 0.0012
	font_size = 40
	outline_size = 14
	no_depth_test = true
	render_priority = 20
	outline_render_priority = 19
	width = 900
	autowrap_mode = TextServer.AUTOWRAP_WORD
	visible = false
	# Dark panel, because white text alone is hard to read in front of a bright room.
	_panel.mesh = QuadMesh.new()
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_color = Color(0.04, 0.05, 0.07, 0.85)
	mat.no_depth_test = true
	mat.render_priority = 18
	_panel.material_override = mat
	_panel.position.z = -0.01
	add_child(_panel)


## `items` holds [text, Callable] pairs.
func open(title: String, items: Array, head: Transform3D) -> void:
	_title = title
	_items = items
	_selected = 0
	var ahead := -head.basis.z
	ahead.y = 0.0
	ahead = ahead.normalized() if ahead.length() > 0.1 else Vector3.FORWARD
	global_transform = Transform3D(Basis.looking_at(ahead), head.origin + ahead * 1.2)
	visible = true
	_draw_items()


func _draw_items() -> void:
	var lines := PackedStringArray([_title, ""])
	for i in _items.size():
		lines.push_back(("▶ %s ◀" if i == _selected else "%s") % _items[i][0])
	text = "\n".join(lines)
	(_panel.mesh as QuadMesh).size = Vector2(width * pixel_size + 0.1, (lines.size() + 2) * 0.068)


func steer(stick: Vector2) -> void:
	if absf(stick.y) < 0.3:
		_moved = false
	elif absf(stick.y) > 0.7 and not _moved and not _items.is_empty():
		_moved = true
		_selected = posmod(_selected - int(signf(stick.y)), _items.size())
		_draw_items()


func confirm() -> void:
	if visible and not _items.is_empty():
		visible = false
		(_items[_selected][1] as Callable).call()
