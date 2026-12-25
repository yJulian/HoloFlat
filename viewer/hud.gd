class_name Hud
extends Node3D
## Small strip at the lower edge of the view while recording. It follows the head softly, so it
## never blocks the way and never sticks to the eye.

const PIXELS := Vector2i(760, 200)
const WIDTH := 0.5

var _view := SubViewport.new()
var _count := QuestUi.label("0", 60)
var _hint := QuestUi.label("", 29)
var _pc := QuestUi.label("", 22, QuestUi.MUTED)
var _stripe := Panel.new()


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
	panel.add_theme_stylebox_override("panel", QuestUi.box(QuestUi.BACKGROUND, 36, 26))
	_view.add_child(panel)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 26)
	panel.add_child(row)
	_stripe.custom_minimum_size.x = 12
	row.add_child(_stripe)
	var photos := VBoxContainer.new()
	photos.alignment = BoxContainer.ALIGNMENT_CENTER
	photos.add_theme_constant_override("separation", -8)
	photos.custom_minimum_size.x = 130
	photos.add_child(_count)
	photos.add_child(QuestUi.label("Fotos", 24, QuestUi.MUTED))
	row.add_child(photos)
	var words := VBoxContainer.new()
	words.alignment = BoxContainer.ALIGNMENT_CENTER
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	words.add_child(_hint)
	words.add_child(QuestUi.label("Y oder B beendet die Aufnahme", 22, QuestUi.MUTED))
	words.add_child(_pc)
	row.add_child(words)


func show_state(photos: int, hint: String, color: Color, pc: String, pc_ok: bool) -> void:
	_count.text = str(photos)
	_hint.text = hint
	_pc.text = "Übertragung: " + pc
	_pc.add_theme_color_override("font_color", QuestUi.MUTED if pc_ok else QuestUi.WARN)
	_stripe.add_theme_stylebox_override("panel", QuestUi.box(color, 6))


func follow(head: Transform3D, delta: float) -> void:
	var target := head * Transform3D(Basis.IDENTITY, Vector3(0, -0.32, -1.0))
	var away := target.origin - head.origin
	target.basis = Basis.looking_at(away)
	global_transform = global_transform.interpolate_with(target, 1.0 - exp(-5.0 * delta)) if visible else target
	visible = true
