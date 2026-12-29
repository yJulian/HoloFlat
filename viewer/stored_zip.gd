class_name StoredZip
extends RefCounted
## Reads the entries of an uncompressed ZIP, which .holo files are. The ZIPReader of Godot goes through the list of all
## entries for each file it reads: 16 s for a scan with 3300 of them. This one reads the list once. Everything that is not
## as HoloFlat writes it, for example packed again by hand, is left to ZIPReader. Checksums are not looked at, that would take
## too long here; `holoflat info` does it.

const END := 0x06054b50 # signatures
const ENTRY := 0x02014b50
const LOCAL := 0x04034b50

var _file: FileAccess
var _entries := {} # name -> [where its header is, bytes]
var _other: ZIPReader


func open(path: String) -> Error:
	_file = FileAccess.open(path, FileAccess.READ)
	if _file == null:
		return FileAccess.get_open_error()
	if _read_list():
		return OK
	_file = null
	_entries.clear()
	_other = ZIPReader.new()
	return _other.open(path)


func has(name_: String) -> bool:
	return _other.file_exists(name_) if _other else _entries.has(name_)


## Empty if there is no such entry, or if it is not whole.
func read(name_: String) -> PackedByteArray:
	if _other:
		return _other.read_file(name_) if _other.file_exists(name_) else PackedByteArray()
	if not _entries.has(name_):
		return PackedByteArray()
	var at: int = _entries[name_][0]
	var size: int = _entries[name_][1]
	_file.seek(at)
	var head := _file.get_buffer(30)
	if head.size() < 30 or head.decode_u32(0) != LOCAL:
		return PackedByteArray()
	_file.seek(at + 30 + head.decode_u16(26) + head.decode_u16(28))
	var d := _file.get_buffer(size)
	return d if d.size() == size else PackedByteArray()


func _read_list() -> bool:
	var length := _file.get_length()
	var tail := mini(length, 22 + 65535) # a comment may follow
	_file.seek(length - tail)
	var end := _file.get_buffer(tail)
	var at := end.size() - 22
	while at >= 0 and end.decode_u32(at) != END:
		at -= 1
	if at < 0:
		return false
	var count := end.decode_u16(at + 10)
	var size := end.decode_u32(at + 12)
	var from := end.decode_u32(at + 16)
	if count == 0xffff or from + size > length: # the first is a sign of ZIP64
		return false
	_file.seek(from)
	var list := _file.get_buffer(size)
	at = 0
	for i in count:
		if at + 46 > list.size() or list.decode_u32(at) != ENTRY or list.decode_u16(at + 10) != 0:
			return false # the last one: compressed
		var name_length := list.decode_u16(at + 28)
		var where := list.decode_u32(at + 42)
		var bytes := list.decode_u32(at + 24)
		if at + 46 + name_length > list.size() or where + bytes > length:
			return false
		_entries[list.slice(at + 46, at + 46 + name_length).get_string_from_utf8()] = [where, bytes]
		at += 46 + name_length + list.decode_u16(at + 30) + list.decode_u16(at + 32)
	return true
