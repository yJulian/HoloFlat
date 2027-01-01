class_name Repair
extends CanvasLayer
## Shows what Fixer repaired while the camera stands still. It works with 1024x576 pixels, for which it was trained; for
## larger windows only the repair is enlarged (repair.gdshader). Compared with photos a scan never saw, this is as good as
## letting it work on all pixels, and several times quicker.

const PIXELS := 1024.0 * 576.0
const SIDE := 16 # both sides must be a multiple of this
const SQUARE := 64 # pixels. What is larger keeps the brightness and colour of the scan
const FADE := 0.25 # seconds

var fixer: Fixer
var camera: Camera3D

var _cover := ColorRect.new()
var _of := [] # the view it shows. Empty: none
var _works := false # on a picture


func _init() -> void:
	layer = -1 # above the scan, below everything else
	var mat := ShaderMaterial.new()
	mat.shader = preload("res://desktop/repair.gdshader")
	_cover.material = mat
	_cover.set_anchors_preset(Control.PRESET_FULL_RECT)
	_cover.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_cover.visible = false
	add_child(_cover)


## Every frame. `view` holds everything the picture depends on, `rests` tells that it is worth repairing now.
func update(delta: float, view: Array, wanted: bool, rests: bool) -> void:
	if not wanted or _of != view:
		_of = []
		_cover.visible = false
	elif _strength() < 1.0:
		_put("strength", minf(1.0, _strength() + delta / FADE))
	if wanted and rests and _of != view and not _works and fixer.is_free():
		_repair(view)


## The view is completely repaired, or it does not work.
func is_done(view: Array) -> bool:
	return _of == view and _strength() >= 1.0 or fixer.state != Fixer.READY


func _repair(view: Array) -> void:
	_works = true
	var before := await _draw()
	var after := await fixer.fix(before)
	_works = false
	if after == null or not is_inside_tree():
		return
	_of = view # if the camera moved meanwhile, update() notices
	_put("before", ImageTexture.create_from_image(before))
	_put("after", ImageTexture.create_from_image(after))
	_put("tone", ImageTexture.create_from_image(tone(before, after)))
	_put("strength", 0.0)
	_cover.visible = true


## The scan as the camera sees it, without the ring on the floor.
func _draw() -> Image:
	var window := Vector2(get_viewport().get_visible_rect().size)
	var size := (window * sqrt(PIXELS / (window.x * window.y))).round()
	var view := SubViewport.new()
	view.size = size
	view.render_target_update_mode = SubViewport.UPDATE_ONCE
	var eye := Camera3D.new()
	eye.fov = camera.fov
	eye.near = camera.near
	eye.far = camera.far
	eye.cull_mask = 1
	view.add_child(eye)
	add_child(view)
	eye.global_transform = camera.global_transform
	eye.current = true
	await RenderingServer.frame_post_draw
	var picture := view.get_texture().get_image()
	view.queue_free()
	picture.convert(Image.FORMAT_RGB8)
	var fits := Vector2i((size / SIDE).round()) * SIDE
	picture.resize(fits.x, fits.y, Image.INTERPOLATE_BILINEAR) # a few pixels, taken back when it is shown
	return picture


static func tone(before: Image, after: Image) -> Image:
	var small := (Vector2(before.get_size()) / SQUARE).round().max(Vector2.ONE)
	var means := []
	for from: Image in [before, after]:
		var i := from.duplicate() as Image
		i.convert(Image.FORMAT_RGBF)
		i.resize(int(small.x), int(small.y), Image.INTERPOLATE_TRILINEAR)
		means.push_back(i)
	var difference := Image.create_empty(int(small.x), int(small.y), false, Image.FORMAT_RGBF)
	for y in int(small.y):
		for x in int(small.x):
			var d: Color = means[1].get_pixel(x, y) - means[0].get_pixel(x, y)
			difference.set_pixel(x, y, d)
	difference.convert(Image.FORMAT_RGBH) # not every graphics card can blend 32 bits
	return difference


func _strength() -> float:
	return (_cover.material as ShaderMaterial).get_shader_parameter("strength") if _cover.visible else 0.0


func _put(what: String, value: Variant) -> void:
	(_cover.material as ShaderMaterial).set_shader_parameter(what, value)
