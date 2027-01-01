class_name Library
extends RefCounted
## Finds scans and tells what is in them, without loading them.

const MONTHS: Array[String] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]


## All scans in a folder, newest first.
static func scans(folder: String) -> Array:
	var list := []
	for f in DirAccess.get_files_at(folder):
		if f.get_extension().to_lower() == "holo":
			var s := about(folder.path_join(f))
			if not s.is_empty():
				list.push_back(s)
	list.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a.created > b.created)
	return list


## Empty if there is no such file or if it is something else.
static func about(path: String) -> Dictionary:
	var zip := ZIPReader.new()
	if not FileAccess.file_exists(path) or zip.open(path) != OK:
		return {}
	var m: Variant = JSON.parse_string(zip.read_file("manifest.json").get_string_from_utf8())
	zip.close()
	if not m is Dictionary or m.get("format") != "holoflat":
		return {}
	return { "path": path, "title": m.title, "created": m.created_unix, "splats": m.splat_count }


## Where the picture of a scan belongs. A scan that was computed again gets a new one.
static func picture_file(path: String) -> String:
	return "user://pictures/%s.jpg" % ("%s %d" % [path, FileAccess.get_modified_time(path)]).md5_text()


## A picture of a scan: what it looked like when it was opened, or else a photo of the recording, which the PC
## program keeps beside the scans. Empty if there is neither.
static func picture(path: String) -> String:
	if FileAccess.file_exists(picture_file(path)):
		return picture_file(path)
	var photos := path.get_base_dir().get_base_dir().path_join("recordings").path_join(path.get_file().get_basename()).path_join("images")
	if not DirAccess.dir_exists_absolute(photos):
		return ""
	var all := DirAccess.get_files_at(photos)
	return "" if all.is_empty() else photos.path_join(all[all.size() / 2])


# --- names and dates


## Recordings are named after their time. "Room 2026-12-26 13-46-31" reads better as "Today, 13:46".
static func nice_title(title: String) -> String:
	var r := RegEx.create_from_string("(\\d{4}-\\d\\d-\\d\\d)[ T](\\d\\d)-(\\d\\d)-\\d\\d$").search(title)
	if r == null:
		return title
	return "%s, %s:%s" % [day(utc(r.get_string(1) + "T00:00:00")), r.get_string(2), r.get_string(3)]


static func _bias() -> int:
	return int(Time.get_time_zone_from_system().bias) * 60


static func utc(local: String) -> int:
	return Time.get_unix_time_from_datetime_string(local) - _bias()


static func day(unix: float) -> String:
	var now := (int(Time.get_unix_time_from_system()) + _bias()) / 86400
	var then := (int(unix) + _bias()) / 86400
	if then == now or then == now - 1:
		return "Today" if then == now else "Yesterday"
	var d := Time.get_date_dict_from_unix_time(then * 86400)
	var year := "" if d.year == Time.get_date_dict_from_system().year else " %d" % d.year
	return "%d %s%s" % [d.day, MONTHS[d.month - 1], year]
