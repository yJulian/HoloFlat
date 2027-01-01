class_name PhoneHud
extends CanvasLayer
## What lies over the camera while recording, and over a scan while looking at it.

signal finish_wanted
signal menu_wanted
signal overview_wanted

var _strip := PanelContainer.new() # while recording
var _ring := Hud.Ring.new()
var _share := UiParts.label("0%", 26, UiParts.TEXT, 650)
var _hint := UiParts.label("", 24, UiParts.TEXT, 600)
var _pc := UiParts.label("", 18, UiParts.MUTED)
var _buttons := HBoxContainer.new() # in a scan
var _overview: Button


func _init() -> void:
	layer = 0 # below the pages
	_strip.add_theme_stylebox_override("panel", UiParts.box(UiParts.BACKGROUND, 36, 22, UiParts.LINE))
	_strip.set_anchors_preset(Control.PRESET_BOTTOM_WIDE)
	_strip.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_ring.custom_minimum_size = Vector2(112, 112)
	_ring.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_share.set_anchors_preset(Control.PRESET_FULL_RECT)
	_share.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_share.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_ring.add_child(_share)
	var words := UiParts._column(6, [_hint, _pc])
	words.alignment = BoxContainer.ALIGNMENT_CENTER
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var finish := UiParts.button("Finish", finish_wanted.emit, true)
	finish.custom_minimum_size = Vector2(0, 76)
	_strip.add_child(UiParts._column(16, [UiParts._row(20, [_ring, words]), finish]))
	add_child(_strip)
	_buttons.add_theme_constant_override("separation", 14)
	_buttons.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for b: Array in [["home", menu_wanted], ["overview", overview_wanted]]:
		var button := UiParts.button("", (b[1] as Signal).emit)
		button.icon = load("res://icons/%s.svg" % b[0])
		button.expand_icon = true
		button.custom_minimum_size = Vector2(76, 76)
		UiParts._style(button, Color(UiParts.BACKGROUND, 0.7), UiParts.SURFACE_HOVER, 38)
		_buttons.add_child(button)
		_overview = button
	add_child(_buttons)
	show_for(false, false)


func show_for(recording: bool, scan: bool) -> void:
	_strip.visible = recording
	_buttons.visible = scan


## The icon tells where the button leads.
func set_overview(on: bool) -> void:
	_overview.icon = load("res://icons/%s.svg" % ("walk" if on else "overview"))


## What the screen cuts off at its edges: left, top, right, bottom.
func keep_inside(edges: Vector4) -> void:
	_strip.offset_left = edges.x + 16
	_strip.offset_right = -edges.z - 16
	_strip.offset_bottom = -edges.w - 16
	_strip.offset_top = _strip.offset_bottom
	_buttons.position = Vector2(edges.x + 16, edges.y + 16)


## As in hud.gd.
func show_state(photos: int, share: float, hint: String, good: bool, pc: String, pc_ok: bool) -> void:
	_share.text = "%d%%" % int(share * 100.0)
	_ring.show_share(share, UiParts.ACCENT if good else UiParts.WARN)
	_hint.text = hint
	_hint.add_theme_color_override("font_color", UiParts.TEXT if good else UiParts.WARN)
	_pc.text = "%d photos  ·  PC: %s" % [photos, pc]
	_pc.add_theme_color_override("font_color", UiParts.MUTED if pc_ok else UiParts.WARN)
