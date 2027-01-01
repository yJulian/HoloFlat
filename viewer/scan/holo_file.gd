class_name HoloFile
extends RefCounted
## Reads .holo files, see docs/FORMAT.md. Runs on a worker thread.

const HEADER := 40
const RECORD := 20
const MOST := 1 << 24 # splats, more do not fit into the order of SplatCloud
## `lite` was trained for its number of splats, the levels are only merged from more. So a level has to have this many times as
## many to look better. On photos of one room both were the same at 1.1 times as many.
const TRAINED := 1.25
const BY_DISTANCE := -1 # as a budget: all levels at once, and SplatCloud takes what fits the distance
const MOST_BY_DISTANCE := 3_000_000 # splats of all levels together. Of larger scans the finest are left out

var manifest: Dictionary
var version := {} # what of the file is loaded, see choose()
var stopped := false # set by whoever does not need it any more
var positions := PackedVector3Array()
var position_data := PackedFloat32Array()
var rotation_data := PackedFloat32Array()
var scale_data := PackedFloat32Array()
var color_data := PackedByteArray()
var chunks := [] # [first splat, number of splats, AABB of their centres, level: 0 is the finest]
var progress := 0.0 # may be read while read() runs in a thread
var error := ""


## Loads at most `budget` splats, 0 for all.
static func load_file(path: String, budget: int) -> HoloFile:
	var h := HoloFile.new()
	h.read(path, budget)
	return h


## What a scan tells about itself, empty if it is none.
static func about(path: String) -> Dictionary:
	var zip := ZIPReader.new()
	if zip.open(path) != OK:
		return {}
	var m: Variant = JSON.parse_string(zip.read_file("manifest.json").get_string_from_utf8())
	zip.close()
	return m if m is Dictionary and m.get("format") == "holoflat" and int(m.get("version", 0)) == 1 and _are_parts(m.get("chunks")) else {}


static func has_levels(of: Dictionary) -> bool:
	return not of.is_empty() and of.chunks.map(_levels).min() > 0


## Large scans are in the file several times, with fewer and fewer splats. All of these as {"name", "count", "files"}.
static func versions(of: Dictionary) -> Array[Dictionary]:
	var all: Array[Dictionary] = [_version("full", of.chunks)]
	var levels: Variant = of.chunks.map(_levels).min()
	for n in (levels if levels != null else 0):
		all.push_back(_version("level %d" % (n + 1), of.chunks.map(func(c: Dictionary) -> Dictionary: return c.levels[n])))
	if of.get("lite") is Dictionary and _are_parts(of.lite.get("chunks")):
		all.push_back(_version("lite", of.lite.chunks))
	return all


## How many levels a chunk has. What comes after a strange one does not count.
static func _levels(c: Dictionary) -> int:
	var list: Variant = c.get("levels")
	if not list is Array:
		return 0
	for i in list.size():
		if not _is_part(list[i]):
			return i
	return list.size()


static func _is_part(p: Variant) -> bool:
	return p is Dictionary and p.get("file") is String and (p.get("count") is float or p.get("count") is int)


static func _are_parts(list: Variant) -> bool:
	return list is Array and list.all(_is_part)


static func _version(name_: String, parts: Array) -> Dictionary:
	var count := 0
	for p: Dictionary in parts:
		count += int(p.count)
	return { "name": name_, "count": count, "files": parts.map(func(p: Dictionary) -> String: return p.file) }


## The best of them for `budget` splats, 0 for all: the one with the most that fits. Only if none fits, some are left out,
## which looks a lot worse. Chunks hold the most important splats first, so the same `share` of each gives an evenly thinned scan.
static func choose(of: Dictionary, budget: int) -> Dictionary:
	if budget == BY_DISTANCE:
		if has_levels(of):
			return _all_levels(of)
		budget = Automatic.START # the levels were damaged
	budget = mini(budget, MOST) if budget > 0 else MOST
	var all := versions(of)
	var best := {}
	if all[0].count <= budget:
		best = all[0]
	else:
		var worth := 0.0
		for v in all:
			var w: float = v.count * (TRAINED if v.name == "lite" else 1.0)
			if v.count <= budget and w > worth:
				best = v
				worth = w
	if best.is_empty():
		best = all.reduce(func(a: Dictionary, b: Dictionary) -> Dictionary: return b if b.count < a.count else a)
	best.share = minf(1.0, float(budget) / maxf(1.0, best.count))
	return best


## `from` is the finest level in it, `parts` how many files each level has.
static func _all_levels(of: Dictionary) -> Dictionary:
	var all := versions(of).filter(func(v: Dictionary) -> bool: return v.name != "lite")
	var count := 0
	for v: Dictionary in all:
		count += v.count
	var from := 0
	while count > MOST_BY_DISTANCE and from + 1 < all.size():
		count -= all[from].count
		from += 1
	var files := []
	for v: Dictionary in all.slice(from):
		files.append_array(v.files)
	return { "name": "by distance", "count": count, "files": files, "share": minf(1.0, float(MOST_BY_DISTANCE) / maxf(1.0, count)),
			"from": from, "parts": of.chunks.size(), "finest": all[from].count }


## The numbers of splats that make a difference, from few to many.
static func offers(of: Dictionary) -> Array[int]:
	var found: Array[int] = []
	if not of.is_empty():
		for v in versions(of):
			if v.count > 0 and v.count <= MOST and choose(of, v.count).name == v.name:
				found.push_back(v.count)
	found.sort()
	return found


func read(path: String, budget: int) -> void:
	var zip := StoredZip.new()
	if zip.open(path) != OK:
		error = "Cannot open the file: " + path
		return
	var parsed: Variant = JSON.parse_string(zip.read("manifest.json").get_string_from_utf8())
	if not parsed is Dictionary or parsed.get("format") != "holoflat":
		error = "This is not a HoloFlat file."
	elif int(parsed.get("version", 0)) != 1:
		error = "The file needs a newer version of HoloFlat."
	elif not _are_parts(parsed.get("chunks")):
		error = "The file is damaged (manifest.json)."
	else:
		manifest = parsed
		error = _read_version(zip, budget)
		if error != "" and not stopped and version.name != "full":
			# A smaller version that is damaged does not cost the scan. Without them in the manifest nobody chooses them again.
			manifest.erase("lite")
			for c: Dictionary in manifest.chunks:
				c.erase("levels")
			error = _read_version(zip, budget)


## Returns what went wrong.
func _read_version(zip: StoredZip, budget: int) -> String:
	for list: Variant in [positions, position_data, rotation_data, scale_data, color_data, chunks]:
		list.clear()
	progress = 0.0
	version = choose(manifest, budget)
	for i: int in version.files.size():
		var f: String = version.files[i]
		if stopped:
			return "Not needed any more."
		if not _decode(zip.read(f), version.share, i / version.parts if version.has("parts") else 0):
			return "The file is damaged (%s)." % f
		progress += 1.0 / version.files.size()
	return "" if not positions.is_empty() else "The file contains no splats."


func _decode(d: PackedByteArray, share: float, level: int) -> bool:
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
	chunks.push_back([positions.size(), count, AABB(lo, size), level])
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
			exp(slo + d[o + 18] / 255.0 * srange), float(level)])
		color_data.append_array([d[o + 12], d[o + 13], d[o + 14], 255])
	return true


## How far one sees from `from` along `dir` (length 1) until something is in the way, INF if nothing is.
## Splats are soft, so this is where half of the view is covered. Takes some milliseconds. Everything above
## `ceiling` is left out.
func distance_along(from: Vector3, dir: Vector3, ceiling := INF) -> float:
	var found := []
	for c: Array in chunks:
		if c[3] > 0 or (c[2] as AABB).grow(0.2).intersects_ray(from, dir) == null:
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
