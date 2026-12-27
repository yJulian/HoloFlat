class_name Teleport
extends RefCounted
## Finds where a thrown arc lands and whether one may stand there.

var _cell := 0.25
var _cells := {}
var _levels := PackedFloat32Array()


func setup(manifest: Dictionary) -> void:
	_cell = manifest.walk_cell
	_cells.clear()
	_levels.clear()
	for c: Array in manifest.walkable:
		_cells[Vector3i(floori(c[0] / _cell), roundi(c[1] * 100.0), floori(c[2] / _cell))] = true
		if not _levels.has(c[1]):
			_levels.push_back(c[1])
	if _levels.is_empty():
		# Imported files do not know their floor plan; allow the whole ground level.
		_levels.push_back(manifest.spawn.position[1])


func allowed(p: Vector3) -> bool:
	return _cells.is_empty() or _cells.has(
			Vector3i(floori(p.x / _cell), roundi(p.y * 100.0), floori(p.z / _cell)))


## Returns { points, hit, valid }. `hit` is only meaningful when `valid` is true.
func aim(from: Vector3, direction: Vector3) -> Dictionary:
	var points := PackedVector3Array([from])
	var p := from
	var v := direction.normalized() * 7.0
	for step in 90:
		var q := p + v * 0.02
		v.y -= 9.8 * 0.02
		for level in _levels:
			if p.y > level and q.y <= level:
				var hit := p.lerp(q, (p.y - level) / (p.y - q.y))
				hit.y = level
				points.push_back(hit)
				return { "points": points, "hit": hit, "valid": allowed(hit) }
		points.push_back(q)
		p = q
	return { "points": points, "hit": p, "valid": false }


## Where a straight line, such as the one below the mouse, first meets a floor from above, or null.
func floor_along(from: Vector3, direction: Vector3) -> Variant:
	var best := INF
	for level in _levels:
		if direction.y < -0.001 and from.y > level:
			best = minf(best, (level - from.y) / direction.y)
	return from + direction * best if best < INF else null


## The free place closest to `p` on its storey and at most `reach` away, or null.
func nearest(p: Vector3, reach: float) -> Variant:
	var at := Vector3(p.x, level_below(p.y), p.z)
	if allowed(at):
		return at
	var best: Variant = null
	for c: Vector3i in _cells:
		var spot := Vector3((c.x + 0.5) * _cell, c.y / 100.0, (c.z + 0.5) * _cell)
		if absf(spot.y - at.y) < 0.01 and spot.distance_to(at) < reach:
			reach = spot.distance_to(at)
			best = spot
	return best


## The floor of the storey that a height belongs to.
func level_below(y: float) -> float:
	var best := -INF
	for level in _levels:
		if level <= y + 0.05:
			best = maxf(best, level)
	return best if best > -INF else Array(_levels).min()
