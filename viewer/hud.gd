class_name Hud
extends Node3D
## Small strip at the lower edge of the view while recording. It follows the head softly, so it
## never blocks the way and never sticks to the eye.

const PIXELS := Vector2i(860, 220)
const WIDTH := 0.54

var _view := SubViewport.new()
var _ring := Ring.new()
var _share := QuestUi.label("0%", 34, QuestUi.TEXT, 650)
var _hint := QuestUi.label("", 29, QuestUi.TEXT, 600)
var _pc := QuestUi.label("", 21, QuestUi.MUTED)
var _end := QuestUi.label("", 21, QuestUi.MUTED)


func _init() -> void:
	_view.size = PIXELS
	_view.transparent_bg = true
	_view.disable_3d = true
	_view.render_target_update_mode = SubViewport.UPDATE_WHEN_VISIBLE
	add_child(_view)
	var quad := MeshInstance3D.new()
	quad.mesh = QuadMesh.new()
	(quad.mesh as QuadMesh).size = Vector2(WIDTH, WIDTH * PIXELS.y / PIXELS.x)
	quad.material_override = QuestUi.panel_material(_view, 20)
	add_child(quad)
	top_level = true
	visible = false

	var panel := PanelContainer.new()
	panel.set_anchors_preset(Control.PRESET_FULL_RECT)
	var back := QuestUi.box(QuestUi.BACKGROUND, 110, 26, QuestUi.LINE)
	back.content_margin_right = 56
	panel.add_theme_stylebox_override("panel", back)
	_view.add_child(panel)
	_ring.custom_minimum_size = Vector2(168, 168)
	_share.set_anchors_preset(Control.PRESET_FULL_RECT)
	_share.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_share.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_ring.add_child(_share)
	var words := QuestUi._column(8, [_hint, _pc, _end])
	words.alignment = BoxContainer.ALIGNMENT_CENTER
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	panel.add_child(QuestUi._row(30, [_ring, words]))


## `share` is how much of what was seen is finished.
func show_state(photos: int, share: float, hint: String, good: bool, pc: String, pc_ok: bool) -> void:
	_share.text = "%d%%" % int(share * 100.0)
	_ring.show_share(share, QuestUi.ACCENT if good else QuestUi.WARN)
	_hint.text = hint
	_hint.add_theme_color_override("font_color", QuestUi.TEXT if good else QuestUi.WARN)
	_pc.text = "%d photos  ·  PC: %s" % [photos, pc]
	_pc.add_theme_color_override("font_color", QuestUi.MUTED if pc_ok else QuestUi.WARN)


## `bare`: without controllers.
func follow(head: Transform3D, delta: float, bare := false) -> void:
	_end.text = "Left palm to your face and pinch to finish" if bare else "Press Y or B to finish"
	var target := head * Transform3D(Basis.IDENTITY, Vector3(0, -0.32, -1.0))
	var away := target.origin - head.origin
	target.basis = Basis.looking_at(away)
	global_transform = global_transform.interpolate_with(target, 1.0 - exp(-5.0 * delta)) if visible else target
	visible = true


class Ring:
	extends Control

	var _part := 0.0
	var _color := Color.WHITE

	func show_share(part: float, color: Color) -> void:
		if absf(part - _part) > 0.002 or color != _color:
			_part = part
			_color = color
			queue_redraw()

	func _draw() -> void:
		var r := size.x / 2.0 - 9.0
		draw_arc(size / 2.0, r, 0.0, TAU, 72, Color(1, 1, 1, 0.09), 13.0, true)
		if _part > 0.005:
			var from := -PI / 2.0
			var to := from + TAU * _part
			draw_arc(size / 2.0, r, from, to, maxi(3, int(72 * _part)), _color, 13.0, true)
			for a: float in [from, to]:
				draw_circle(size / 2.0 + Vector2.from_angle(a) * r, 6.5, _color, true, -1.0, true)
