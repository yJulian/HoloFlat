class_name Tape
extends Control
## Measures distances in a scan. Two clicks set the ends, the lines stay on the picture until measuring ends.

const DOT := 4.5

var camera: Camera3D
var on := false
var next: Variant = null # the point below the mouse, or null

var _points := PackedVector3Array() # two for each line
var _seen_from := [] # place and field of view of the camera


func _init() -> void:
	set_anchors_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE


func switch(to: bool) -> void:
	on = to
	next = null
	_points.clear()
	queue_redraw()


func add(point: Vector3) -> void:
	_points.push_back(point)
	queue_redraw()


## Takes back the last point.
func undo() -> void:
	if not _points.is_empty():
		_points.remove_at(_points.size() - 1)
		queue_redraw()


func is_empty() -> bool:
	return _points.is_empty()


static func words(metres: float) -> String:
	return "%.2f m" % metres if metres >= 0.995 else "%d cm" % roundi(metres * 100.0)


func update(point: Variant) -> void:
	var from := [camera.global_transform, camera.fov]
	if not on or point == next and from == _seen_from:
		return
	next = point
	_seen_from = from
	queue_redraw()


func _draw() -> void:
	if not on:
		return
	for i in range(0, _points.size() - 1, 2):
		_line(_points[i], _points[i + 1], 1.0)
	if _points.size() % 2 == 1:
		if next != null:
			_line(_points[-1], next, 0.6)
		else:
			_dot(_points[-1], 1.0)
	elif next != null:
		_dot(next, 0.6)


func _line(a: Vector3, b: Vector3, strength: float) -> void:
	# What is behind the camera cannot be drawn, so the line ends just before it.
	var to_camera := camera.global_transform.affine_inverse()
	var za := (to_camera * a).z + camera.near * 2.0
	var zb := (to_camera * b).z + camera.near * 2.0
	if za > 0.0 and zb > 0.0:
		return
	var from := a.lerp(b, za / (za - zb)) if za > 0.0 else a
	var to := b.lerp(a, zb / (zb - za)) if zb > 0.0 else b
	var p := camera.unproject_position(from)
	var q := camera.unproject_position(to)
	draw_line(p, q, Color(0, 0, 0, 0.45 * strength), 5.0, true)
	draw_line(p, q, Color(UiParts.ACCENT, strength), 2.0, true)
	_dot(a, strength)
	_dot(b, strength)
	var text := words(a.distance_to(b))
	var font_ := UiParts.font(600)
	var size_ := font_.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, 14)
	var at := ((p + q) / 2.0 - size_ / 2.0).round()
	draw_style_box(UiParts.box(UiParts.BACKGROUND, 8), Rect2(at, size_).grow_individual(8, 3, 8, 3))
	draw_string(font_, at + Vector2(0, font_.get_ascent(14)), text, HORIZONTAL_ALIGNMENT_LEFT, -1, 14, UiParts.TEXT)


func _dot(point: Vector3, strength: float) -> void:
	if camera.is_position_behind(point):
		return
	var p := camera.unproject_position(point)
	draw_circle(p, DOT + 2.0, Color(0, 0, 0, 0.45 * strength), true, -1.0, true)
	draw_circle(p, DOT, Color(UiParts.ACCENT, strength), true, -1.0, true)
