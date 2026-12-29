class_name Meeting
extends Node3D
## Several people in the same scan. All others are eggs below this node, in the coordinates of the scan. How heads and
## voices get to them is up to PcMeeting (over the PC) and DirectMeeting (from headset to headset).

signal entered(place: int) # once; everybody starts at the same spot of the scan
signal changed # who is there, or the connection
signal over(why: String) # for good; everything else is tried again

const COLORS: Array[Color] = [Color("ff6b6b"), Color("ff9f45"), Color("fbd14b"), Color("7bd86b"), Color("2fc6a4"), Color("41b8f5"),
		Color("5b7cfa"), Color("9b6bf3"), Color("f06fc4"), Color("b98a63"), Color("f2f2ee"), Color("4a5163")]
const SETTINGS := "user://me.cfg"
const POSE := 1 # first byte of a message
const SPEECH := 2
const POSE_BYTES := 21
const PAUSE := 0.05 # seconds between two poses
const AGAIN := 2.0
const PATIENCE := 8.0

var code := ""
var people := 0 # with oneself, 0 without a connection
var voice := Voice.new()

var _self := {} # what me() returns
var _head := Callable() # where the own head is
var _me := 0
var _met := false
var _eggs := {} # number -> Egg
var _last_pose := 0.0


## How the others see and call the person: { color, name }. Without a name they get one.
static func me() -> Dictionary:
	return { "color": setting("color", COLORS[5]), "name": setting("name", "") }


static func setting(what: String, otherwise: Variant) -> Variant:
	var c := ConfigFile.new()
	c.load(SETTINGS)
	return c.get_value("me", what) if c.has_section_key("me", what) else otherwise


static func set_me(what: String, value: Variant) -> void:
	var c := ConfigFile.new()
	c.load(SETTINGS)
	c.set_value("me", what, value)
	c.save(SETTINGS)


## The code in groups of three digits, or a short one as it is.
static func readable(code_: String) -> String:
	if code_.length() < 6:
		return code_
	var parts := PackedStringArray()
	for i in range(0, code_.length(), 3):
		parts.push_back(code_.substr(i, 3))
	return " ".join(parts)


func _ready() -> void:
	add_child(voice)
	voice.said.connect(func(packet: PackedByteArray) -> void:
		if people > 0:
			_tell(PackedByteArray([SPEECH]) + packet))


## Of the others.
func names() -> PackedStringArray:
	var list := PackedStringArray()
	for id: int in _eggs:
		list.push_back(_eggs[id].title)
	return list


func _process(delta: float) -> void:
	_keep_up(delta)
	_last_pose += delta
	if people > 0 and _head.is_valid() and _last_pose >= PAUSE:
		_last_pose = 0.0
		_tell(PackedByteArray([POSE]) + pack(_head.call()))


## Cares for the connection.
func _keep_up(_delta: float) -> void:
	pass


## To all others.
func _tell(_message: PackedByteArray) -> void:
	pass


## The invitation for another process of the app, which takes the place over. Empty if that is not possible.
func hand_over() -> Dictionary:
	return {}


## The person leaves for good.
func leave() -> void:
	queue_free()


func _end(why: String) -> void:
	_set_people([])
	over.emit(why)


func _set_people(list: Array) -> void:
	people = list.size()
	var here := {}
	for p: Dictionary in list:
		var id := int(p.id)
		if id == _me:
			continue
		here[id] = true
		if not _eggs.has(id):
			_eggs[id] = Egg.new()
			add_child(_eggs[id])
		_eggs[id].color = Color.from_string(str(p.color), Color.WHITE)
		_eggs[id].title = str(p.name)
	for id: int in _eggs.keys():
		if not here.has(id):
			_eggs[id].queue_free()
			_eggs.erase(id)
	changed.emit()
	if not _met and here.size() < people:
		_met = true
		entered.emit(people)


func _hear(from: int, message: PackedByteArray) -> void:
	var egg: Egg = _eggs.get(from)
	if egg == null or message.is_empty():
		return
	var content := message.slice(1)
	if message[0] == POSE:
		var head: Variant = unpack(content)
		if head != null:
			egg.move_to(head)
	elif message[0] == SPEECH and content.size() == Voice.PACKET:
		egg.say(Voice.unpack(content))


static func pack(head: Transform3D) -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(POSE_BYTES - 1)
	var q := head.basis.get_rotation_quaternion()
	var turn := [q.x, q.y, q.z, q.w]
	for i in 3:
		bytes.encode_float(i * 4, head.origin[i])
	for i in 4:
		bytes.encode_s16(12 + i * 2, roundi(turn[i] * 32767.0))
	return bytes


## Null if this cannot be a head.
static func unpack(bytes: PackedByteArray) -> Variant:
	if bytes.size() < POSE_BYTES - 1:
		return null
	var at := Vector3(bytes.decode_float(0), bytes.decode_float(4), bytes.decode_float(8))
	var turn := Quaternion(bytes.decode_s16(12) / 32767.0, bytes.decode_s16(14) / 32767.0, bytes.decode_s16(16) / 32767.0, bytes.decode_s16(18) / 32767.0)
	if not at.is_finite() or at.length() > 10000.0 or turn.length() < 0.5:
		return null
	return Transform3D(Basis(turn.normalized()), at)
