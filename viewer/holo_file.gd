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
var error := ""


## Loads at most `budget` splats. Chunks hold the most important splats first, so taking
## the same share of each chunk gives an evenly thinned scan. Large scans also contain a version
## that was computed for few splats, which looks better than leaving some out.
static func load_file(path: String, budget: int) -> HoloFile:
	var h := HoloFile.new()
	var zip := ZIPReader.new()
	if zip.open(path) != OK:
		h.error = "Cannot open the file: " + path
		return h
	var parsed: Variant = JSON.parse_string(zip.read_file("manifest.json").get_string_from_utf8())
	if not parsed is Dictionary or parsed.get("format") != "holoflat":
		h.error = "This is not a HoloFlat file."
	elif int(parsed.get("version", 0)) != 1:
		h.error = "The file needs a newer version of HoloFlat."
	else:
		h.manifest = parsed
		var level: Dictionary = parsed
		if parsed.splat_count > budget and parsed.get("lite") is Dictionary:
			level = parsed.lite
		var share := minf(1.0, float(budget) / maxf(1.0, level.splat_count))
		for c: Dictionary in level.chunks:
			if not h._decode(zip.read_file(c.file), share):
				h.error = "The file is damaged (%s)." % c.file
				break
		if h.error == "" and h.positions.is_empty():
			h.error = "The file contains no splats."
	zip.close()
	return h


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
