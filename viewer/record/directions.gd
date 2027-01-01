class_name Directions
extends Node3D
## Shows while recording where nobody has looked yet. The dots of Coverage lie on surfaces that a photo has seen,
## so a wall that was never in view would stay a hole in the scan without any notice. A ring marks the middle of
## the largest such part, and an arrow at the edge of the view points there.
## Coordinates are those of the recording, so nothing may move the XR origin meanwhile.

const TURNS := 24 # directions around
const TILTS: Array[float] = [-35.0, -12.0, 11.0, 34.0] # degrees up; straight up and down are not worth a detour
const AWAY := 2.5 # metres to the point that stands for a direction, about where the walls are
const FIRST := 15 # photos before anything is shown; at the start everything is missing
const LEAST := 4 # missing directions next to each other, itself included, before one is worth showing
const PER_FRAME := 2 # directions checked in each frame
const ASIDE := deg_to_rad(22.0) # beyond this angle the target is not in view and the arrow shows
const RING := 0.34 # metres
const ARROW := 0.09
const EDGE := 0.24 # metres from the middle of the view to the arrow, one metre away

var _photos: Array[Transform3D] = [] # from the recording to the lens
var _reach := PackedVector2Array() # tangents of half the view
var _numbers := {}
var _missing := PackedByteArray()
var _next := 0
var _rounds := 0
var _target: Variant = null # a point of the recording
var _ring := _quad(RING, "ring")
var _arrow := _quad(ARROW, "arrow")


func _init() -> void:
	add_child(_ring)
	add_child(_arrow)
	visible = false
	_missing.resize(TURNS * TILTS.size())
	clear()


static func _quad(size: float, shape: String) -> MeshInstance3D:
	var m := MeshInstance3D.new()
	m.mesh = QuadMesh.new()
	(m.mesh as QuadMesh).size = Vector2(size, size)
	var material := ShaderMaterial.new()
	material.shader = load("res://record/directions.gdshader")
	material.set_shader_parameter("arrow", shape == "arrow")
	material.render_priority = 5 # above the dots, below the strip and the panel
	m.material_override = material
	m.visible = false
	return m


func clear() -> void:
	_photos.clear()
	_reach.clear()
	_numbers.clear()
	_missing.fill(1)
	_next = 0
	_rounds = 0
	_target = null
	_ring.visible = false
	_arrow.visible = false


## A photo that is part of the recording, as for Coverage. Left and right see nearly the same.
func add_photo(number: int, lens: Transform3D, reach: Vector2) -> void:
	if not _numbers.has(number):
		_numbers[number] = true
		_photos.push_back(lens.affine_inverse())
		_reach.push_back(reach)


## Whether there is something to show.
func points_somewhere() -> bool:
	return _target != null


## What to do about it, in words.
func hint() -> String:
	return "Follow the arrow, nobody has looked there yet" if _arrow.visible else "Look at the ring, that part is still missing"


## Share of the directions that nobody has looked at, 0 to 1, as seen from the last place.
func missing() -> float:
	if _rounds == 0:
		return 0.0 # not known yet
	var sum := 0.0
	var all := 0.0
	for i in _missing.size():
		var size := cos(deg_to_rad(TILTS[i / TURNS]))
		all += size
		sum += size * _missing[i]
	return sum / all


## To be called for each frame of the recording with the pose of the head.
func update(head: Transform3D) -> void:
	for i in PER_FRAME:
		_missing[_next] = int(not _was_seen(head.origin + _direction(_next) * AWAY))
		_next += 1
		if _next == _missing.size():
			_next = 0
			_rounds += 1
	if _target != null and _was_seen(_target):
		_target = null
	if _target == null and _rounds > 0 and _photos.size() >= FIRST and _next == 0:
		_target = _choose(head)
	_show(head)


static func _direction(i: int) -> Vector3:
	var up := deg_to_rad(TILTS[i / TURNS])
	var around := TAU * (i % TURNS) / TURNS
	return Vector3(sin(around) * cos(up), sin(up), -cos(around) * cos(up))


func _was_seen(point: Vector3) -> bool:
	for i in range(_photos.size() - 1, -1, -1): # the latest ones were taken nearby
		var p := _photos[i] * point
		if p.z < 0.0 and absf(p.x) < -p.z * _reach[i].x and absf(p.y) < -p.z * _reach[i].y:
			return true
	return false


## Middle of the largest missing part; of equal ones the one that needs the least turning.
func _choose(head: Transform3D) -> Variant:
	var best := -1.0
	var at := -1
	for i in _missing.size():
		if _missing[i] == 0:
			continue
		var around := 0
		for up: int in [-1, 0, 1]:
			var row := i / TURNS + up
			for side: int in [-1, 0, 1]:
				if row >= 0 and row < TILTS.size():
					around += _missing[row * TURNS + posmod(i % TURNS + side, TURNS)]
		if around < LEAST:
			continue
		var worth := around + _direction(i).dot(-head.basis.z)
		if worth > best:
			best = worth
			at = i
	return head.origin + _direction(at) * AWAY if at >= 0 else null


func _show(head: Transform3D) -> void:
	_ring.visible = _target != null
	_arrow.visible = false
	if _target == null:
		return
	var to: Vector3 = _target - head.origin
	if to.length() < 0.5: # walked right up to it
		_target = null
		_ring.visible = false
		return
	_ring.transform = Transform3D(Basis.looking_at(to), _target)
	if to.angle_to(-head.basis.z) < ASIDE:
		return
	var turn := side(head, _target)
	_arrow.visible = true
	_arrow.transform = head * Transform3D(Basis(Vector3.BACK, turn), Vector3(cos(turn), sin(turn), 0.0) * EDGE + Vector3(0, 0, -1))


## Where a point lies as seen from the head: 0 on the right, a quarter turn is up. Behind the back it is
## always a side, as nobody looks over the top of the head.
static func side(head: Transform3D, point: Vector3) -> float:
	var p := head.affine_inverse() * point
	if p.z > 0.0:
		p.y = 0.0
	return atan2(p.y, p.x)
