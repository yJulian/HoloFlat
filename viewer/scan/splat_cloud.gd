class_name SplatCloud
extends MultiMeshInstance3D
## Draws splats as sorted, blended quads. Sorting runs on a worker thread.

const WIDTH := 1024
const RESORT_DISTANCE := 0.03

var last_sort_ms := 0.0
var manifest: Dictionary # of the file the splats are from
var version: Dictionary # which of its versions they are, see HoloFile.choose()
var has_order := false # false: not sorted even once, so there is nothing to look at yet
var _positions: PackedVector3Array
var _order_tex: ImageTexture
var _height := 1
var _sorted_from := Vector3.INF
var _task := -1
var _result: Image
var _images := {} # name in the shader -> Image, between prepare() and setup()
var _transforms := PackedFloat32Array()


## The part of setup() that takes long. Can run on another thread before it, so that nothing stands still meanwhile.
func prepare(file: HoloFile) -> void:
	_positions = file.positions
	var n := _positions.size()
	_height = ceili(float(n) / WIDTH)
	var order := PackedInt32Array()
	order.resize(n)
	for i in n:
		order[i] = i
	# Nothing with 32 bits: on phones such as the Galaxy S26 Godot makes 16 bits of them by itself.
	var position_image := _half(file.position_data)
	_images = {
		"position_tex": position_image,
		"rest_tex": _half(_rest(file.position_data, position_image)),
		"rotation_tex": _half(file.rotation_data),
		"scale_tex": _half(file.scale_data),
		"color_tex": _image(file.color_data, Image.FORMAT_RGBA8, 4),
		"order_tex": _image(order.to_byte_array(), Image.FORMAT_RGBA8, 4),
	}
	# New instances have an all-zero transform, which would collapse every splat.
	_transforms = PackedFloat32Array([1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0])
	while _transforms.size() < n * 12: # much quicker than one after the other
		_transforms.append_array(_transforms)
	_transforms.resize(n * 12)


func setup(file: HoloFile) -> void:
	if _images.is_empty():
		prepare(file)
	manifest = file.manifest
	version = file.version
	var mat := ShaderMaterial.new()
	mat.shader = preload("res://scan/splat.gdshader")
	for name_: String in _images:
		var tex := ImageTexture.create_from_image(_images[name_])
		mat.set_shader_parameter(name_, tex)
		if name_ == "order_tex":
			_order_tex = tex
	_images.clear()
	material_override = mat

	var quad := QuadMesh.new()
	quad.size = Vector2(2, 2)
	multimesh = MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.mesh = quad
	multimesh.instance_count = _positions.size()
	multimesh.buffer = _transforms
	_transforms = PackedFloat32Array()
	var lo := _vec(file.manifest.min)
	custom_aabb = AABB(lo, _vec(file.manifest.max) - lo).grow(1.0)


static func _vec(a: Array) -> Vector3:
	return Vector3(a[0], a[1], a[2])


func _image(data: PackedByteArray, format: Image.Format, stride: int) -> Image:
	data.resize(WIDTH * _height * stride)
	return Image.create_from_data(WIDTH, _height, false, format, data)


func _half(data: PackedFloat32Array) -> Image:
	var image := _image(data.to_byte_array(), Image.FORMAT_RGBAF, 16)
	image.convert(Image.FORMAT_RGBAH)
	return image


## What 16 bits leave out, which would be millimetres a few metres away.
static func _rest(data: PackedFloat32Array, half: Image) -> PackedFloat32Array:
	var back: Image = half.duplicate()
	back.convert(Image.FORMAT_RGBAF)
	var rest := back.get_data().to_float32_array()
	for i in data.size():
		rest[i] = data[i] - rest[i]
	return rest


## The order depends on the distance to the eye, not on the view direction. Turning the
## head therefore never needs a new sort, only walking does.
func update_order(eye_global: Vector3) -> void:
	if _task != -1:
		if not WorkerThreadPool.is_task_completed(_task):
			return
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1
		_order_tex.update(_result)
		has_order = true
	var eye := to_local(eye_global)
	if eye.distance_to(_sorted_from) > RESORT_DISTANCE:
		_sorted_from = eye
		_task = WorkerThreadPool.add_task(_sort.bind(eye))


func is_sorted() -> bool:
	return _task == -1 and _sorted_from != Vector3.INF


func _sort(eye: Vector3) -> void:
	var t := Time.get_ticks_usec()
	var n := _positions.size()
	var keys := PackedInt64Array()
	keys.resize(n)
	for i in n:
		keys[i] = (int(eye.distance_squared_to(_positions[i]) * 65536.0) << 24) | i
	keys.sort()
	var order := PackedInt32Array()
	order.resize(WIDTH * _height)
	for i in n:
		order[n - 1 - i] = keys[i] & 0xffffff
	_result = Image.create_from_data(WIDTH, _height, false, Image.FORMAT_RGBA8, order.to_byte_array())
	last_sort_ms = (Time.get_ticks_usec() - t) / 1000.0


func _exit_tree() -> void:
	if _task != -1:
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1
