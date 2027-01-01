class_name Coverage
extends Node3D
## Shows while recording where photos are still missing: small dots on the real surfaces. The depth map of
## every photo is sorted into cells on a worker thread. A cell remembers the directions it was photographed
## from, since only different ones tell how far away something is. Turning on the spot finishes nothing.
## Coordinates are those of the recording, so nothing may move the XR origin meanwhile.

const CELL := 0.15 # metres
# A cell is done after this many photos, from this many directions that are APART from each other. Measured on
# a real recording with examples/coverage.rs: up to here the errors in unseen photos shrink clearly.
const ENOUGH := 3
const NEED := 2
const APART := deg_to_rad(8.0)
const ACROSS := 80 # samples in one row of a depth map. Those of a phone are only half as wide as those of the headset
const LEAST_SAMPLES := 2 # in one photo
const LEAST_AREA := 0.5 # share of a full cell; less is noise or belongs to the cell next to it
const NEAR := 0.6 # metres; closer there are mostly hands and controllers
const FAR := 4.0
const SLANT := 0.3 # least cosine between surface and view, flatter ones show and measure badly
const THROUGH := 0.25 # a depth map that reaches this much further shows that nothing is there
const SAME_PLACE := 0.1 # metres between two dots that would show the same
const AROUND: Array[Vector3i] = [Vector3i.ZERO, Vector3i.LEFT, Vector3i.RIGHT, Vector3i.DOWN, Vector3i.UP, Vector3i.FORWARD, Vector3i.BACK]
const REACH := 5.5 # metres; dots further away are not even handed over, coverage.gdshader fades them before
const MOST_DOTS := 4000
const LOOK_AGAIN := 0.25 # seconds between two checks of what is in view
const FLASH := 1.2 # seconds a finished dot stays, a bit longer than in coverage.gdshader

enum State { NEW, ONCE, SAME, DONE } # as in coverage.gdshader


class Cell:
	var position: Vector3
	var normal: Vector3
	var area := 0.0 # of the surface in it, as a share of a full cell
	var samples := 0
	var photos := 0
	var latest := 0 # photo that showed it last
	var views := PackedVector3Array() # directions towards the photos, all at least APART
	var gone := 0
	var state := State.NEW
	var before := State.NEW
	var since := 0.0


## A depth map as it lies in the recording.
class Map:
	var pose: Transform3D
	var tan: Array # left, right, up, down
	var size: Vector2i
	var data: PackedByteArray

	## Distance measured in the direction of a point given in the frame of the sensor, 0 without one.
	func measured(p: Vector3) -> float:
		var x := int((p.x / -p.z - tan[0]) / (tan[1] - tan[0]) * size.x)
		var y := int((p.y / -p.z - tan[2]) / (tan[3] - tan[2]) * size.y)
		if x < 0 or y < 0 or x >= size.x or y >= size.y:
			return 0.0
		return data.decode_u16((y * size.x + x) * 2) * 0.001


var _dots := MultiMeshInstance3D.new()
var _material := ShaderMaterial.new()
var _maps := {} # by number, waiting for their photo
var _photos := {} # by number, pose of the lens and tangents of half its view
var _queue: Array[int] = []
var _clock := 0.0
var _task := -1
var _look_in := 0.0
var _view: Variant = null # pose of the lens, until it was used
# Only the task touches these while it runs.
var _cells: Dictionary[Vector4i, Cell] = {} # position in the grid, and side if both of a thin wall are seen
var _open: Array[Cell] = []
var _last: Map
var _drawn := Vector3.ZERO # where the dots were last chosen for
var _sorted := 0 # photos so far
var _buffer := PackedFloat32Array()
var _result := {} # new values for the variables below, taken over when the task is finished
var _share := 0.0
var _count := 0
var _wanted := 0
var _in_view := 0
var _shown := 0


func _init() -> void:
	var mesh := MultiMesh.new()
	mesh.transform_format = MultiMesh.TRANSFORM_3D
	mesh.mesh = QuadMesh.new()
	(mesh.mesh as QuadMesh).size = Vector2(2, 2)
	mesh.instance_count = MOST_DOTS
	mesh.visible_instance_count = 0
	_dots.multimesh = mesh
	mesh.custom_aabb = AABB(Vector3.ONE * -500, Vector3.ONE * 1000) # spares computing it for each change
	_material.render_priority = -1 # below the strip and the panel, which ignore the depth as well
	_dots.material_override = _material
	add_child(_dots)
	visible = false


## Late, as the room hides the dots behind it and that needs globals which only exist with the headset plugin.
func _load_shader() -> void:
	var shader: Shader = load("res://record/coverage.gdshader")
	if Engine.has_singleton("OpenXRMetaEnvironmentDepthExtension"):
		var hiding := Shader.new()
		hiding.code = "#define ROOM\n" + shader.code
		shader = hiding
	_material.shader = shader


## Finished share of all cells seen so far, 0 to 1.
func share() -> float:
	return _share


func cells() -> int:
	return _count


## Unfinished cells in view.
func in_view() -> int:
	return _in_view


## Unfinished cells in view that need a photo from here.
func wanted() -> int:
	return _wanted


func clear() -> void:
	_wait()
	if _material.shader == null:
		_load_shader()
	_maps.clear()
	_photos.clear()
	_queue.clear()
	_cells.clear()
	_open.clear()
	_last = null
	_view = null
	_dots.multimesh.visible_instance_count = 0
	_share = 0.0
	_count = 0
	_wanted = 0
	_in_view = 0


## A photo that is part of the recording. `lens` is its pose, `reach` holds the tangents of half its view.
func add_photo(number: int, lens: Transform3D, reach: Vector2) -> void:
	if not _photos.has(number): # left and right see nearly the same
		_photos[number] = [lens, reach]
		_pair(number)


## Belongs to the photo with the same number, which may come later or not at all.
func add_depth(number: int, pose: Transform3D, tan: Array, size: Vector2i, data: PackedByteArray) -> void:
	var map := Map.new()
	map.pose = pose
	map.tan = tan
	map.size = size
	map.data = data
	_maps[number] = map
	_pair(number)


func _pair(number: int) -> void:
	if _photos.has(number) and _maps.has(number):
		_queue.push_back(number)
	for n: int in _maps.keys():
		if n < number - 5 and not _queue.has(n):
			_maps.erase(n)


## Tells where the lens is now, for wanted().
func look(view: Transform3D) -> void:
	_view = view


func _process(delta: float) -> void:
	_clock += delta
	_look_in -= delta
	_material.set_shader_parameter("now", _clock)
	if _task != -1:
		if not WorkerThreadPool.is_task_completed(_task):
			return
		_wait()
	if not _queue.is_empty():
		var number: int = _queue.pop_front()
		_task = WorkerThreadPool.add_task(_sort_in.bind(_maps[number], _photos[number][0], _photos[number][1]))
		_maps.erase(number)
	elif _view != null and _look_in <= 0.0:
		_look_in = LOOK_AGAIN
		_task = WorkerThreadPool.add_task(_look_around.bind(_view))
		_view = null


func _wait() -> void:
	if _task != -1:
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1
		_take_over()


func _take_over() -> void:
	for key: String in _result:
		set(key, _result[key])
	if _result.has("_shown"):
		_dots.multimesh.buffer = _buffer
		_dots.multimesh.visible_instance_count = _shown


func _exit_tree() -> void:
	_wait()


## Everything below runs on the worker thread.
func _sort_in(map: Map, lens: Transform3D, reach: Vector2) -> void:
	_last = map
	_sorted += 1
	var every := maxi(1, map.size.x / ACROSS)
	var w := map.size.x / every
	var h := map.size.y / every
	var across := PackedFloat32Array()
	for x in w:
		across.push_back(lerpf(map.tan[0], map.tan[1], (x * every + 0.5) / map.size.x))
	var points := PackedVector3Array()
	points.resize(w * h)
	var i := 0
	for y in h:
		var up := lerpf(map.tan[2], map.tan[3], (y * every + 0.5) / map.size.y)
		var row := y * every * map.size.x
		for x in w:
			var z := map.data.decode_u16((row + x * every) * 2) * 0.001
			points[i] = Vector3(across[x] * z, up * z, -z)
			i += 1

	var slots := {}
	var sums := PackedVector3Array()
	var normals := PackedVector3Array()
	var counts := PackedInt32Array()
	var to_photo := lens.affine_inverse() * map.pose
	for y in range(1, h - 1):
		for x in range(1, w - 1):
			i = y * w + x
			var p := points[i]
			if p.z > -NEAR or p.z < -FAR:
				continue
			var a := points[i - 1]
			var b := points[i + 1]
			var c := points[i - w]
			var d := points[i + w]
			var flat := 0.04 - 0.04 * p.z
			if absf(a.z + b.z - 2.0 * p.z) > flat or absf(c.z + d.z - 2.0 * p.z) > flat:
				continue # the edge of something
			var q := to_photo * p
			if absf(q.x) > -q.z * reach.x or absf(q.y) > -q.z * reach.y:
				continue
			var n := (d - c).cross(b - a).normalized()
			if n.dot(p) > -SLANT * p.length():
				continue
			var key := Vector3i((map.pose * p / CELL).floor())
			var slot: int = slots.get(key, -1)
			if slot < 0:
				slots[key] = sums.size()
				sums.push_back(p)
				normals.push_back(n)
				counts.push_back(1)
			else:
				sums[slot] += p
				normals[slot] += n
				counts[slot] += 1

	var pixel: float = (map.tan[1] - map.tan[0]) / w / CELL
	for key: Vector3i in slots:
		var slot: int = slots[key]
		var p := sums[slot] / counts[slot]
		var n := normals[slot].normalized()
		var area := counts[slot] * pixel * pixel * p.z * p.z * p.z / n.dot(p)
		if counts[slot] >= LEAST_SAMPLES and area >= LEAST_AREA:
			_add(key, map.pose * p, map.pose.basis * n, minf(1.0, area), counts[slot], lens.origin)
	_forget(map)
	_arrange(lens.origin)


func _add(key: Vector3i, position_: Vector3, normal: Vector3, area: float, samples: int, from: Vector3) -> void:
	var cell := _find(key, position_, normal)
	if cell == null:
		return
	cell.area = maxf(cell.area, area)
	cell.samples += samples
	cell.photos += int(cell.latest != _sorted) # two cells of the photo may end up in this one
	cell.latest = _sorted
	cell.gone = 0
	var part := float(samples) / cell.samples
	cell.position = cell.position.lerp(position_, part)
	cell.normal = cell.normal.lerp(normal, part).normalized()
	var view := (from - position_).normalized()
	if cell.views.size() < NEED and _is_apart(cell, view):
		cell.views.push_back(view)
	var done := cell.views.size() >= NEED and cell.photos >= ENOUGH
	var state := State.DONE if done or cell.state == State.DONE else State.SAME if cell.photos > 1 else State.ONCE
	if state != cell.state:
		cell.before = cell.state
		cell.state = state
		cell.since = _clock


## Whether a photo from there shows more of the cell than it has already.
static func _gains(cell: Cell, view: Vector3) -> bool:
	return cell.views.size() >= NEED or _is_apart(cell, view)


static func _is_apart(cell: Cell, view: Vector3) -> bool:
	for v in cell.views:
		if v.dot(view) > cos(APART):
			return false
	return true


## A surface at the border between cells would fall into one or the other by chance. So a neighbour that
## already holds this very place is taken instead of a new cell.
func _find(key: Vector3i, position_: Vector3, normal: Vector3) -> Cell:
	var free := Vector4i.MAX
	for step: Vector3i in AROUND:
		for side in 2:
			var at := Vector4i(key.x + step.x, key.y + step.y, key.z + step.z, side)
			var cell: Cell = _cells.get(at)
			if cell == null:
				if step == Vector3i.ZERO and free == Vector4i.MAX:
					free = at
			elif step == Vector3i.ZERO and cell.normal.dot(normal) > 0.0 \
					or cell.normal.dot(normal) > 0.7 and cell.position.distance_to(position_) < SAME_PLACE:
				return cell
	if free == Vector4i.MAX:
		return null
	var cell := Cell.new()
	cell.position = position_
	cell.normal = normal
	_cells[free] = cell
	return cell


## Drops unfinished cells that a depth map looked right through: hands, people, doors that moved.
func _forget(map: Map) -> void:
	var to_sensor := map.pose.affine_inverse()
	for key: Vector4i in _cells.keys():
		var cell := _cells[key]
		if cell.state != State.DONE:
			var p := to_sensor * cell.position
			if p.z < -NEAR and p.z > -FAR and map.measured(p) > THROUGH - p.z:
				cell.gone += 1
				if cell.gone >= 2:
					_cells.erase(key)


## Prepares what is drawn. Each dot is a transform whose unused third column tells the shader the rest.
func _arrange(from: Vector3) -> void:
	_open.clear()
	_drawn = from
	var area := 0.0
	var done := 0.0
	var shown: Array[Cell] = []
	for cell: Cell in _cells.values():
		area += cell.area
		if cell.state == State.DONE:
			done += cell.area
			if _clock - cell.since < FLASH:
				shown.push_back(cell)
		else:
			_open.push_back(cell)
			if cell.position.distance_to(from) < REACH:
				shown.push_back(cell)
	if shown.size() > MOST_DOTS: # the nearest ones; sorting the cells themselves would take far longer
		var far := PackedFloat32Array()
		for cell in shown:
			far.push_back(cell.position.distance_squared_to(from))
		far.sort()
		var most := far[MOST_DOTS]
		shown.assign(shown.filter(func(cell: Cell) -> bool: return cell.position.distance_squared_to(from) < most))
	var count := shown.size()
	_result = { "_count": _cells.size(), "_share": done / maxf(1.0, area), "_shown": count }
	_buffer.resize(MOST_DOTS * 12)
	var i := 0
	for n in count:
		var cell := shown[n]
		var x := cell.normal.cross(Vector3.UP if absf(cell.normal.y) < 0.9 else Vector3.RIGHT).normalized()
		var y := cell.normal.cross(x)
		var p := cell.position
		_buffer[i] = x.x
		_buffer[i + 1] = y.x
		_buffer[i + 2] = cell.state
		_buffer[i + 3] = p.x
		_buffer[i + 4] = x.y
		_buffer[i + 5] = y.y
		_buffer[i + 6] = cell.before
		_buffer[i + 7] = p.y
		_buffer[i + 8] = x.z
		_buffer[i + 9] = y.z
		_buffer[i + 10] = cell.since
		_buffer[i + 11] = p.z
		i += 12


func _look_around(view: Transform3D) -> void:
	var to_lens := view.affine_inverse()
	var to_sensor := _last.pose.affine_inverse() if _last else Transform3D.IDENTITY
	var seen := 0
	var gain := 0
	for cell in _open:
		var q := to_lens * cell.position
		if q.z > -NEAR or q.z < -FAR or maxf(absf(q.x), absf(q.y)) > -q.z * 0.65:
			continue
		var away := (view.origin - cell.position).normalized()
		if away.dot(cell.normal) < SLANT:
			continue
		# Something nearer in the latest depth map covers it.
		var p := to_sensor * cell.position
		if p.z < -NEAR:
			var z := _last.measured(p)
			if z > 0.0 and z < -p.z - THROUGH:
				continue
		seen += 1
		gain += int(_gains(cell, away))
	_result = {}
	if view.origin.distance_to(_drawn) > 1.0: # walked on without a photo
		_arrange(view.origin)
	_result.merge({ "_in_view": seen, "_wanted": gain })
