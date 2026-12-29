class_name Teleport
extends RefCounted
## Finds where a thrown arc lands and whether one may stand there. Every cell of the floor plan has its own heights,
## so stairs, galleries and floors below 0 work. Old files only know a few heights, which works as well.

const SNAP := 0.4 # metres beside a free cell that still count as standing on it
const RISER := 0.45 # an arc that runs into something this high lands on it; a floor this much higher is not the same one
const SAMPLE := 0.1 # metres between two places the arc looks at
const DEAD := 0.05 # a floor this close to the feet is the same one
const CLIMB := 0.6 # the highest step for somebody who walks; the feet may be a little behind, so more than RISER
const SLOPE := 0.8 # metres up or down for a metre walked, at most; a stair is about 0.65
const STILL := 0.15 # metres per second; a head is never quite still, also when nobody walks
const REAL := 0.12 # metres that the head has to go along with the floor of the scan until the stairs are real for certain
const TOGETHER := 2.0 # seconds in which the two are compared
const HEAL := 0.2 # metres per second by which a wrong count comes right
const UPRIGHT := 0.15 # a head this close to its usual height above the real floor is above that floor
const UPSTAIRS := 1.2 # metres above its usual height; no way of sitting or standing explains that

var climbed := 0.0 # how far somebody went up on real stairs, so the feet are that much above the play space

var _tall := NAN # head above the feet, from walking on the real floor
var _steps: Array[Vector3] = [] # time, floor of the scan and head above the play space, of the last seconds
var _cell := 0.25
var _floors := {} # Vector2i -> PackedFloat32Array of the heights of the cells there
var _near := {} # Vector2i -> places (Vector3) that are free within SNAP, the highest first
var _lowest := 0.0
var _highest := 0.0
var _start := Vector3.ZERO
var _flat: Array[Vector3] = [] # the only place of a file without a floor plan
var _rose_through := false # the arc that is followed came through a floor from below


func setup(manifest: Dictionary) -> void:
	_cell = manifest.walk_cell
	_floors.clear()
	_near.clear()
	climbed = 0.0
	_tall = NAN
	_steps.clear()
	var s: Array = manifest.spawn.position
	_start = Vector3(s[0], s[1], s[2])
	_lowest = _start.y
	_highest = _start.y
	_flat = [Vector3(0.0, _start.y, 0.0)]
	for c: Array in manifest.walkable:
		var k := _key(c[0], c[2])
		var list: PackedFloat32Array = _floors.get(k, PackedFloat32Array())
		list.push_back(c[1])
		_floors[k] = list
		_lowest = minf(_lowest, c[1])
		_highest = maxf(_highest, c[1])
	var reach := ceili(SNAP / _cell)
	var aside: Array[Vector2i] = []
	for x in range(-reach, reach + 1):
		for z in range(-reach, reach + 1):
			if Vector2(x, z).length() * _cell <= SNAP + 0.01:
				aside.push_back(Vector2i(x, z))
	# The closest come first, so that a place only has to be left out when a closer one is about as high.
	aside.sort_custom(func(a: Vector2i, b: Vector2i) -> bool: return a.length_squared() < b.length_squared())
	for by in aside:
		for k: Vector2i in _floors:
			var list: Array = _near.get_or_add(k + by, [])
			for y in _floors[k] as PackedFloat32Array:
				var new := true
				for p: Vector3 in list:
					if absf(p.y - y) <= RISER:
						new = false
						break
				if new:
					list.push_back(Vector3((k.x + 0.5) * _cell, y, (k.y + 0.5) * _cell))
	for list: Array in _near.values():
		list.sort_custom(func(a: Vector3, b: Vector3) -> bool: return a.y > b.y)


func _key(x: float, z: float) -> Vector2i:
	return Vector2i(floori(x / _cell), floori(z / _cell))


## Imported files do not know their floor plan; there the whole ground level is free.
func _places(p: Vector3) -> Array:
	if _floors.is_empty():
		return _flat
	return _near.get(_key(p.x, p.z), [])


## Returns { points, hit, valid }. The arc goes through everything where nobody walked, so from a gallery it comes
## to the floor below. `hit` is only meaningful when `valid` is true.
func aim(from: Vector3, direction: Vector3) -> Dictionary:
	_rose_through = false
	var points := PackedVector3Array([from])
	var p := from
	var v := direction.normalized() * 7.0
	while p.y > _lowest - 0.1 and points.size() < 120:
		var q := p + v * 0.02
		v.y -= 9.8 * 0.02
		var hit: Variant = null if p.y > _highest and q.y > _highest else _crossed(p, q)
		if hit != null:
			points.push_back(hit)
			return { "points": points, "hit": hit, "valid": true }
		points.push_back(q)
		p = q
	return { "points": points, "hit": p, "valid": false }


func _crossed(p: Vector3, q: Vector3) -> Variant:
	var n := ceili(p.distance_to(q) / SAMPLE)
	var a := p
	for i in n:
		var b := p.lerp(q, (i + 1.0) / n)
		for spot: Vector3 in _places(b):
			if b.y > spot.y:
				_rose_through = _rose_through or a.y <= spot.y + RISER and _is_below(a, spot.y)
			# From above, or from the side into the front of a step.
			elif a.y > spot.y or b.y > spot.y - RISER and _can_step(a, spot.y):
				var own := _key(b.x, b.z) == _key(spot.x, spot.z)
				return Vector3(b.x, spot.y, b.z) if own or _floors.is_empty() else spot # the middle of the cell
		a = b
	return null


## Whether the arc was above a floor before from which one can step up to this height. Otherwise it comes from below, and
## what it runs into is the ceiling. Floors are not quite even, so an arc on its way up through one can be above one cell and
## below the next.
func _can_step(a: Vector3, y: float) -> bool:
	return not _rose_through and _places(a).any(func(spot: Vector3) -> bool: return spot.y < y and spot.y >= y - RISER and a.y > spot.y)


func _is_below(a: Vector3, y: float) -> bool:
	return _places(a).any(func(spot: Vector3) -> bool: return absf(spot.y - y) <= RISER and a.y <= spot.y)


## Where a straight line, such as the one below the mouse, first comes down on a free place, or null.
func floor_along(from: Vector3, direction: Vector3) -> Variant:
	var d := direction.normalized()
	if d.y > -0.001:
		return null
	_rose_through = false
	var p := from
	for i in 60: # up to 30 m
		var q := p + d * 0.5
		var hit: Variant = _crossed(p, q)
		if hit != null:
			return hit
		if q.y < _lowest - 0.1:
			break
		p = q
	return null


## The free place closest to `p` and at most `reach` away, on the floor below it, or null.
func nearest(p: Vector3, reach: float) -> Variant:
	if _floors.is_empty():
		return Vector3(p.x, _start.y, p.z)
	var best: Variant = null
	var least := INF
	var k := _key(p.x, p.z)
	var cells := ceili(reach / _cell)
	for x in range(k.x - cells, k.x + cells + 1):
		for z in range(k.y - cells, k.y + cells + 1):
			for y in _floors.get(Vector2i(x, z), PackedFloat32Array()) as PackedFloat32Array:
				if y > p.y + 0.3 or y < p.y - 2.5:
					continue
				var inside := x == k.x and z == k.y
				var spot := Vector3(p.x, y, p.z) if inside else Vector3((x + 0.5) * _cell, y, (z + 0.5) * _cell)
				var far := Vector2(spot.x - p.x, spot.z - p.z).length()
				if far <= reach and far + (p.y - y) * 0.5 < least: # a floor far below counts as farther
					least = far + (p.y - y) * 0.5
					best = spot
	return best


## The floor below `p`: the highest one there, and where nobody walked, that of the closest place that is not higher.
func level_at(p: Vector3) -> float:
	for spot: Vector3 in _places(p):
		if spot.y <= p.y + DEAD:
			return spot.y
	var best := _lowest
	var least := INF
	for k: Vector2i in _floors:
		var far := Vector2((k.x + 0.5) * _cell - p.x, (k.y + 0.5) * _cell - p.z).length_squared()
		for y in _floors[k] as PackedFloat32Array:
			if y <= p.y + DEAD and (far < least or far == least and y > best):
				least = far
				best = y
	return best


## The height of the floor somebody on `floor_` comes to at `head`, at most a step up or down away.
## NAN if nobody walked there. It mixes the four cells around, so that a stair is smooth.
func follow(head: Vector3, floor_: float) -> float:
	var sum := 0.0
	var weight := 0.0
	var k := _key(head.x - _cell / 2.0, head.z - _cell / 2.0) # between the middles of four cells
	for x in 2:
		for z in 2:
			var at := Vector2((k.x + x + 0.5) * _cell, (k.y + z + 0.5) * _cell)
			var w := (1.0 - absf(head.x - at.x) / _cell) * (1.0 - absf(head.z - at.y) / _cell)
			var best := INF
			for y in _floors.get(k + Vector2i(x, z), PackedFloat32Array()) as PackedFloat32Array:
				if absf(y - floor_) < minf(CLIMB, absf(best - floor_)):
					best = y
			if best < INF:
				sum += best * w
				weight += w
	return sum / weight if weight > 0.05 else NAN


## Whether the head goes up or down together with the floor of the scan. Then the stairs are real, as when somebody looks at a
## scan in the place itself, and moving the scan as well would count each step twice. `head` is above the play space, and
## `walked` metres were walked in `delta` seconds.
func is_climbing(floor_: float, head: float, walked: float, delta: float) -> bool:
	if walked >= STILL * delta:
		if climbed == 0.0:
			_tall = head if is_nan(_tall) else lerpf(_tall, head, minf(delta / 5.0, 1.0))
		else: # the floor plan is not exact, and a head is not always above its feet
			if head - _tall - climbed > -RISER: # otherwise somebody crouches
				climbed = move_toward(climbed, head - _tall, HEAL * delta)
			if absf(climbed) < DEAD and absf(head - _tall) < DEAD:
				climbed = 0.0
	var now := Vector3(0.0 if _steps.is_empty() else _steps[-1].x + delta, floor_, head)
	_steps.push_back(now)
	while _steps[0].x < now.x - TOGETHER:
		_steps.pop_front()
	var by := floor_ - _steps[0].y
	if absf(by) < DEAD / 2.0 or (head - _steps[0].z) / by < 0.6: # a head goes up and down a little with each step anyway
		return false
	if absf(by) >= REAL and not is_nan(_tall):
		climbed += by
		_steps = [now]
	return true


## After a jump, or while the floor is not followed, there is nothing to compare with. Then only the head tells how far up
## somebody is on real stairs.
func forget(head: float) -> void:
	_steps.clear()
	var up := head - _tall # NAN before the first step
	if absf(up) < UPRIGHT:
		climbed = 0.0
	elif absf(up - climbed) > CLIMB and (climbed != 0.0 or up > UPSTAIRS or head < 0.0):
		climbed = up


## How far the floor under the feet moves when somebody walked `walked` metres sideways in `delta` seconds and the floor
## of the scan is `gap` higher (or lower). Differences of a few centimetres are left alone, so that sitting down moves nothing, and
## the height comes as quickly as the way goes, so that it does not swim.
static func lift(gap: float, walked: float, delta: float) -> float:
	if absf(gap) < DEAD or walked < STILL * delta:
		return 0.0
	return clampf(gap, -walked * SLOPE, walked * SLOPE)
