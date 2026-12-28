class_name Meeting
extends Node3D
## Several people in the same scan. The PC program passes on what each of them sends, see docs/FORMAT.md. All others
## are eggs below this node, in the coordinates of the scan.

signal entered(place: int) # once, with the number of the own place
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

var _url := ""
var _key := ""
var _self := {} # what me() returns
var _head := Callable()
var _socket: WebSocketPeer
var _greeted := false
var _me := 0
var _met := false
var _eggs := {} # number -> Egg
var _time := 0.0 # since the last pose, or since the connection began or ended


## How the others see and call the person: { color, name }. Without a name the PC makes one up.
static func me() -> Dictionary:
	var c := ConfigFile.new()
	c.load(SETTINGS)
	return { "color": c.get_value("me", "color", COLORS[5]), "name": c.get_value("me", "name", "") }


static func set_me(what: String, value: Variant) -> void:
	var c := ConfigFile.new()
	c.load(SETTINGS)
	c.set_value("me", what, value)
	c.save(SETTINGS)


## `invitation` is the answer of the PC with its address as "url", `head` returns where the own head is.
func join(invitation: Dictionary, as_whom: Dictionary, head: Callable) -> void:
	code = invitation.code
	_url = invitation.url.replace("http://", "ws://").replace("https://", "wss://") + "/api/meetings/live"
	_key = invitation.key
	_self = as_whom
	_head = head
	add_child(voice)
	voice.said.connect(func(packet: PackedByteArray) -> void: _send(SPEECH, packet))
	_connect()


## Of the others.
func names() -> PackedStringArray:
	var list := PackedStringArray()
	for id: int in _eggs:
		list.push_back(_eggs[id].title)
	return list


func _connect() -> void:
	_socket = WebSocketPeer.new()
	_socket.handshake_headers = PackedStringArray(["Authorization: Bearer " + _key])
	_greeted = false
	_time = 0.0
	_socket.connect_to_url(_url)


func _exit_tree() -> void:
	if _socket:
		_socket.close()


func _process(delta: float) -> void:
	if _socket == null:
		return
	_time += delta
	_socket.poll()
	var state := _socket.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN and not _greeted:
		_greeted = true
		_socket.set_no_delay(true)
		_socket.send_text(JSON.stringify({ "color": _self.color.to_html(false), "name": _self.name }))
	while _socket and _socket.get_available_packet_count() > 0:
		var data := _socket.get_packet()
		if _socket.was_string_packet():
			_read_news(JSON.parse_string(data.get_string_from_utf8()))
		else:
			_read(data)
	if _socket == null: # it is over
		return
	if state == WebSocketPeer.STATE_OPEN:
		if people > 0 and _time >= PAUSE:
			_time = 0.0
			_send(POSE, pack(_head.call()))
	elif state == WebSocketPeer.STATE_CLOSED:
		if people > 0:
			_time = 0.0
			_set_people([])
		elif _time > AGAIN:
			_connect()
	elif _time > PATIENCE:
		_connect()


func _send(kind: int, data: PackedByteArray) -> void:
	if people > 0 and _socket.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_socket.send(PackedByteArray([kind]) + data)


func _read_news(news: Variant) -> void:
	if not news is Dictionary:
		return
	if news.has("error"):
		_socket.close()
		_socket = null
		_set_people([])
		over.emit(str(news.error))
		return
	_me = int(news.get("you", _me))
	if news.get("people") is Array:
		_set_people(news.people)
	if not _met and _me > 0:
		_met = true
		entered.emit(_me)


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


## The number of the sender comes first.
func _read(data: PackedByteArray) -> void:
	var egg: Egg = _eggs.get(data[0])
	if egg == null or data.size() < 2:
		return
	var content := data.slice(2)
	if data[1] == POSE:
		var head: Variant = unpack(content)
		if head != null:
			egg.move_to(head)
	elif data[1] == SPEECH and content.size() == Voice.PACKET:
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
