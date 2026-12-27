class_name HoloFile
extends RefCounted
## Reads .holo files, see docs/FORMAT.md. Runs on a worker thread.

const HEADER := 40
const RECORD := 20

var manifest: Dictionary
var positions := PackedVector3Array()
var position_data := PackedFloat32Array()
var rotation_data := PackedFloat32Array()
var scale_data := PackedFloat32Array()
var color_data := PackedByteArray()
var chunks := [] # [first splat, number of splats, AABB of their centres]
var progress := 0.0 # may be read while read() runs in a thread
var error := ""


## Loads at most `budget` splats. Chunks hold the most important splats first, so taking
## the same share of each chunk gives an evenly thinned scan. Large scans also contain a version
## that was computed for few splats, which looks better than leaving some out.
static func load_file(path: String, budget: int) -> HoloFile:
	var h := HoloFile.new()
	h.read(path, budget)
	return h


func read(path: String, budget: int) -> void:
	var zip := ZIPReader.new()
	if zip.open(path) != OK:
		error = "Cannot open the file: " + path
		return
	var parsed: Variant = JSON.parse_string(zip.read_file("manifest.json").get_string_from_utf8())
	if not parsed is Dictionary or parsed.get("format") != "holoflat":
		error = "This is not a HoloFlat file."
	elif int(parsed.get("version", 0)) != 1:
		error = "The file needs a newer version of HoloFlat."
	else:
		manifest = parsed
		var level: Dictionary = parsed
		if parsed.splat_count > budget and parsed.get("lite") is Dictionary:
			level = parsed.lite
		var share := minf(1.0, float(budget) / maxf(1.0, level.splat_count))
		for c: Dictionary in level.chunks:
			if not _decode(zip.read_file(c.file), share):
				error = "The file is damaged (%s)." % c.file
				break
			progress += 1.0 / level.chunks.size()
		if error == "" and positions.is_empty():
			error = "The file contains no splats."
	zip.close()


func _decode(d: PackedByteArray, share: float) -> bool:
	if d.size() < HEADER or d.slice(0, 4).get_string_from_ascii() != "HSP1":
		return false
	var count := d.decode_u32(4)
	if d.size() < HEADER + count * RECORD:
		return false
	count = ceili(count * share)
	var lo := Vector3(d.decode_float(8), d.decode_float(12), d.decode_float(16))
	var size := Vector3(d.decode_float(20), d.decode_float(24), d.decode_float(28)) - lo
	var slo := d.decode_float(32)
	var srange := d.decode_float(36) - slo
	chunks.push_back([positions.size(), count, AABB(lo, size)])
	var limit := sqrt(0.5)
	for i in count:
		var o := HEADER + i * RECORD
		var p := lo + size * Vector3(d.decode_u16(o), d.decode_u16(o + 2), d.decode_u16(o + 4)) / 65535.0
		positions.push_back(p)
		position_data.append_array([p.x, p.y, p.z, d[o + 15] / 255.0])
		var bits := d.decode_u32(o + 6) | (d.decode_u16(o + 10) << 32)
		var a := ((bits >> 30) & 0x7fff) / 32767.0 * 2.0 * limit - limit
		var b := ((bits >> 15) & 0x7fff) / 32767.0 * 2.0 * limit - limit
		var c := (bits & 0x7fff) / 32767.0 * 2.0 * limit - limit
		var l := sqrt(maxf(0.0, 1.0 - a * a - b * b - c * c))
		match (bits >> 45) & 3:
			0: rotation_data.append_array([l, a, b, c])
			1: rotation_data.append_array([a, l, b, c])
			2: rotation_data.append_array([a, b, l, c])
			3: rotation_data.append_array([a, b, c, l])
		scale_data.append_array([
			exp(slo + d[o + 16] / 255.0 * srange),
			exp(slo + d[o + 17] / 255.0 * srange),
			exp(slo + d[o + 18] / 255.0 * srange), 0.0])
		color_data.append_array([d[o + 12], d[o + 13], d[o + 14], 255])
	return true


## How far one sees from `from` along `dir` (length 1) until something is in the way, INF if nothing is.
## Splats are soft, so this is where half of the view is covered. Takes some milliseconds. Everything above
## `ceiling` is left out.
func distance_along(from: Vector3, dir: Vector3, ceiling := INF) -> float:
	var found := []
	for c: Array in chunks:
		if (c[2] as AABB).grow(0.2).intersects_ray(from, dir) == null:
			continue
		for i in range(c[0], c[0] + c[1]):
			var to := positions[i] - from
			var ahead := to.dot(dir)
			var k := i * 4
			var reach := maxf(scale_data[k], maxf(scale_data[k + 1], scale_data[k + 2])) * 2.5
			if ahead < 0.1 or to.length_squared() - ahead * ahead > reach * reach or positions[i].y > ceiling:
				continue
			# Where the splat is a ball of size 1, the closest point of the line is easy to find.
			var turn := Quaternion(rotation_data[k], rotation_data[k + 1], rotation_data[k + 2], rotation_data[k + 3]).inverse()
			var size := Vector3(scale_data[k], scale_data[k + 1], scale_data[k + 2]).maxf(0.0005)
			var o := turn * to / size
			var d := turn * dir / size
			var at := o.dot(d) / d.length_squared()
			var alpha := position_data[k + 3] * exp(-0.5 * (o - d * at).length_squared())
			if alpha > 0.01:
				found.push_back([at, alpha])
	found.sort()
	var left := 1.0
	for f: Array in found:
		left *= 1.0 - f[1]
		if left < 0.5:
			return f[0]
	return INF


## Where nearly everything is. The bounds in the manifest include the few splats that float far outside.
func core() -> AABB:
	var axes := [PackedFloat32Array(), PackedFloat32Array(), PackedFloat32Array()]
	for i in range(0, positions.size(), maxi(1, positions.size() / 5000)):
		for a in 3:
			axes[a].push_back(positions[i][a])
	var lo := Vector3.ZERO
	var hi := Vector3.ZERO
	for a in 3:
		axes[a].sort()
		lo[a] = axes[a][int(axes[a].size() * 0.02)]
		hi[a] = axes[a][int(axes[a].size() * 0.98)]
	return AABB(lo, hi - lo)
