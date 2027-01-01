class_name SplatCloud
extends MultiMeshInstance3D
## Draws splats as sorted, blended quads. Sorting runs on a worker thread.

const WIDTH := 1024
const RESORT_DISTANCE := 0.03
const FADE := 0.15 # of `reach`: so far beyond its ring a level is still there, fainter and fainter
const LEAST := 0.5 # metres that `reach` has at least, also where that is more than `budget`
const MOST := 30.0 # and at most. All of a scan is there in full then
const SAMPLES := 10_000 # so many splats tell how many are how far away
const AHEAD := 0.05 # metres; the head goes on while the splats are sorted, and the eyes are beside its middle

var last_sort_ms := 0.0
var manifest: Dictionary # of the file the splats are from
var version: Dictionary # which of its versions they are, see HoloFile.choose()
var budget := Automatic.FIRST # so many splats are wanted, if the file was read BY_DISTANCE
var reach := 0.0 # metres: everything up to here has the finest level, and each further ring this wide the next one. As far as
		# `budget` goes at the place where one stands
var shown := 0 # splats that are drawn now
var is_finest := true # no ring is shown with fewer splats than there are
var has_order := false # false: not sorted even once, so there is nothing to look at yet
var _positions: PackedVector3Array
var _order_tex: ImageTexture
var _height := 1
var _sorted_from := Vector3.INF
var _sorted_budget := 0
var _reach := 0.0 # what belongs to _result
var _samples := PackedVector3Array() # of the finest level
var _shares: Array[float] = [] # how many splats of each level one of them stands for
var _parts := [] # the chunks of all levels, empty if there is only one
var _last := 0 # the coarsest level
var _room := 0 # so many can be drawn
var _count := 0 # what belongs to _result
var _finest := true
var _task := -1
var _result: Image
var _images := {} # name in the shader -> Image, between prepare() and setup()
var _transforms := PackedFloat32Array()


## The part of setup() that takes long. Can run on another thread before it, so that nothing stands still meanwhile.
func prepare(file: HoloFile) -> void:
	_positions = file.positions
	var n := _positions.size()
	_height = ceili(float(n) / WIDTH)
	_room = n
	if file.version.get("name") == "by distance":
		_parts = file.chunks
		_last = _parts[-1][3]
		_room = mini(n, int(file.version.finest * 1.2)) # never all levels at once
		_take_samples()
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
	while _transforms.size() < _room * 12: # much quicker than one after the other
		_transforms.append_array(_transforms)
	_transforms.resize(_room * 12)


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
	multimesh.instance_count = _room
	multimesh.visible_instance_count = _room if _parts.is_empty() else 0
	shown = _room
	mat.set_shader_parameter("last_level", _last)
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
		if not _parts.is_empty():
			multimesh.visible_instance_count = _count
			(material_override as ShaderMaterial).set_shader_parameter("reach", 0.0 if _reach >= MOST else _reach)
			reach = _reach
			shown = _count
			is_finest = _finest
		has_order = true
	var eye := to_local(eye_global)
	if eye.distance_to(_sorted_from) > RESORT_DISTANCE or not _parts.is_empty() and budget != _sorted_budget:
		_sorted_from = eye
		_sorted_budget = budget
		_task = WorkerThreadPool.add_task(_sort.bind(eye, budget))


func is_sorted() -> bool:
	return _task == -1 and _sorted_from != Vector3.INF


func _sort(eye: Vector3, budget_: int) -> void:
	var t := Time.get_ticks_usec()
	var keys := PackedInt64Array()
	if not _parts.is_empty():
		_reach = _reach_for(eye, budget_)
		keys = _by_distance(eye, _reach)
	if _parts.is_empty():
		keys.resize(_positions.size())
		for i in keys.size():
			keys[i] = (int(eye.distance_squared_to(_positions[i]) * 65536.0) << 24) | i
	keys.sort()
	var n := mini(keys.size(), _room) # if there were more, the farthest would be missing
	_count = n
	var order := PackedInt32Array()
	order.resize(WIDTH * _height)
	for i in n:
		order[n - 1 - i] = keys[i] & 0xffffff
	_result = Image.create_from_data(WIDTH, _height, false, Image.FORMAT_RGBA8, order.to_byte_array())
	last_sort_ms = (Time.get_ticks_usec() - t) / 1000.0


func _take_samples() -> void:
	var counts: Array[int] = []
	counts.resize(_last + 1)
	counts.fill(0)
	for part: Array in _parts:
		counts[part[3]] += part[1]
	var every := maxi(1, counts[0] / SAMPLES)
	for i in range(0, counts[0], every): # the finest level comes first in the file
		_samples.push_back(_positions[i])
	for n in counts:
		_shares.push_back(float(n) / _samples.size())


## How far the finest level reaches from `eye` with so many splats. Where there is little around, that is further.
func _reach_for(eye: Vector3, budget_: int) -> float:
	var away := PackedFloat32Array()
	away.resize(_samples.size())
	for i in away.size():
		away[i] = eye.distance_to(_samples[i])
	away.sort()
	if _shares[0] * away.size() <= budget_:
		return MOST
	var low := LEAST
	var high := MOST
	while high - low > 0.02:
		var middle := (low + high) / 2.0
		if _about(away, middle) <= budget_:
			low = middle
		else:
			high = middle
	return low


## How many splats are drawn then, more or less. `away`: how far the samples are, sorted.
func _about(away: PackedFloat32Array, reach_: float) -> float:
	var sum := 0.0
	for level in _last + 1:
		var from := 0 if level == 0 else away.bsearch(_ring(level, reach_).x)
		var to := away.size() if level == _last else away.bsearch(_ring(level, reach_).y)
		sum += (to - from) * _shares[level]
	return sum


## From where to where there are splats of a level, with what splat.gdshader fades around its ring.
static func _ring(level: int, reach_: float) -> Vector2:
	return Vector2(level * reach_ - reach_ * FADE - AHEAD, (level + 1) * reach_ + reach_ * FADE + AHEAD)


## The splats of each level that are in its ring, and a little around it, where splat.gdshader fades them. Not sorted yet.
func _by_distance(eye: Vector3, reach_: float) -> PackedInt64Array:
	var keys := PackedInt64Array()
	_finest = true
	for part: Array in _parts:
		var level: int = part[3]
		if level > 0 and reach_ >= MOST:
			break # the finest level comes first
		var box: AABB = part[2]
		var from := 0.0 if level == 0 else _ring(level, reach_).x
		var to := INF if level == _last or reach_ >= MOST else _ring(level, reach_).y
		var near := eye.distance_to(eye.clamp(box.position, box.end))
		var far := (eye - box.get_center()).abs() + box.size / 2.0
		if near > to or far.length() < from:
			continue
		if level > 0:
			_finest = false
		if near >= from and far.length() <= to:
			for i in range(part[0], part[0] + part[1]):
				keys.push_back((int(eye.distance_squared_to(_positions[i]) * 65536.0) << 24) | i)
			continue
		from = maxf(from, 0.0) ** 2
		to = to * to
		for i in range(part[0], part[0] + part[1]):
			var d := eye.distance_squared_to(_positions[i])
			if d >= from and d <= to:
				keys.push_back((int(d * 65536.0) << 24) | i)
	return keys


func _exit_tree() -> void:
	if _task != -1:
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1
