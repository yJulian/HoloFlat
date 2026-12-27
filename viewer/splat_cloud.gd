class_name SplatCloud
extends MultiMeshInstance3D
## Draws splats as sorted, blended quads. Sorting runs on a worker thread.

const WIDTH := 1024
const RESORT_DISTANCE := 0.03

var last_sort_ms := 0.0
var _positions: PackedVector3Array
var _order_tex: ImageTexture
var _height := 1
var _sorted_from := Vector3.INF
var _task := -1
var _result: Image


func setup(file: HoloFile) -> void:
	_positions = file.positions
	var n := _positions.size()
	_height = ceili(float(n) / WIDTH)
	var mat := ShaderMaterial.new()
	mat.shader = preload("res://splat.gdshader")
	mat.set_shader_parameter("position_tex", _texture(file.position_data.to_byte_array(), Image.FORMAT_RGBAF, 16))
	mat.set_shader_parameter("rotation_tex", _texture(file.rotation_data.to_byte_array(), Image.FORMAT_RGBAF, 16))
	mat.set_shader_parameter("scale_tex", _texture(file.scale_data.to_byte_array(), Image.FORMAT_RGBAF, 16))
	mat.set_shader_parameter("color_tex", _texture(file.color_data, Image.FORMAT_RGBA8, 4))
	var order := PackedFloat32Array()
	order.resize(n)
	for i in n:
		order[i] = i
	_order_tex = _texture(order.to_byte_array(), Image.FORMAT_RF, 4)
	mat.set_shader_parameter("order_tex", _order_tex)
	material_override = mat

	var quad := QuadMesh.new()
	quad.size = Vector2(2, 2)
	multimesh = MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.mesh = quad
	multimesh.instance_count = n
	# New instances have an all-zero transform, which would collapse every splat.
	var identity := PackedFloat32Array([1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0])
	while identity.size() < n * 12: # much quicker than one after the other
		identity.append_array(identity)
	identity.resize(n * 12)
	multimesh.buffer = identity
	var lo := _vec(file.manifest.min)
	custom_aabb = AABB(lo, _vec(file.manifest.max) - lo).grow(1.0)


static func _vec(a: Array) -> Vector3:
	return Vector3(a[0], a[1], a[2])


func _texture(data: PackedByteArray, format: Image.Format, stride: int) -> ImageTexture:
	data.resize(WIDTH * _height * stride)
	return ImageTexture.create_from_image(Image.create_from_data(WIDTH, _height, false, format, data))


## The order depends on the distance to the eye, not on the view direction. Turning the
## head therefore never needs a new sort, only walking does.
func update_order(eye_global: Vector3) -> void:
	if _task != -1:
		if not WorkerThreadPool.is_task_completed(_task):
			return
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1
		_order_tex.update(_result)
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
	var order := PackedFloat32Array()
	order.resize(WIDTH * _height)
	for i in n:
		order[n - 1 - i] = keys[i] & 0xffffff
	_result = Image.create_from_data(WIDTH, _height, false, Image.FORMAT_RF, order.to_byte_array())
	last_sort_ms = (Time.get_ticks_usec() - t) / 1000.0


func _exit_tree() -> void:
	if _task != -1:
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1
