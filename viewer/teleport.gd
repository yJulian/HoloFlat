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
