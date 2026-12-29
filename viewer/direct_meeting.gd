class_name DirectMeeting
extends Meeting
## A meeting over the internet. The meeting point (crates/holo-meet) only brings people together, see docs/FORMAT.md.
## The scan, heads and voices go from headset to headset over WebRTC, encrypted. Where that does not work directly, a
## TURN server passes the encrypted packets on.

signal waiting # for somebody inside to open the door
signal knocks_changed # see `knocking`
signal progress(text: String, fraction: float) # of the scan
signal fetched(path: String) # the scan is here

const LIVE := { "negotiated": true, "id": 1, "ordered": false, "maxRetransmits": 0 }
const SURE := { "negotiated": true, "id": 2 }
const TRY := 12.0 # seconds for a connection until it is tried again
const LOST := 5.0 # and for one that broke to heal by itself
const ALIVE := 8.0 # seconds between two signs of life for the meeting point
const PIECE := 16384
const AHEAD := 512 * 1024 # bytes that wait to be sent; more would only fill the memory
const BIGGEST := 1 << 31
const KEY_FILE := "res://meet_key.json" # only in an app built for one server, see packaging/quest.ps1
const KEY_NAME := "holoflat" # in the certificate of that server

static var _key: Variant # { server, certificate, token }, empty without a file, null before it was looked for

var knocking: Array[Dictionary] = [] # { id, name, color }, the first one came first

var _server := ""
var _hello := {} # the first message, until there is a place
var _token := ""
var _ice := []
var _socket: WebSocketPeer
var _greeted := false
var _had_server := false
var _time := 0.0 # since the connection to the meeting point began or ended, or since the last sign of life
var _peers := {} # number -> Peer
var _scan := "" # what others can have
var _about := {} # of that scan: { id, title, bytes, sha }
var _task := -1
var _wants := false # the scan
var _asked := {} # number -> attempt of the connection, for all who were asked whether they have it
var _from := 0 # who sends it
var _file: FileAccess
var _getting := {}
var _got := 0


## Whether this program can do it. The viewer for the PC is built without the plugin.
static func is_possible() -> bool:
	return ClassDB.class_exists("WebRTCLibPeerConnection")


## What lets this app into its server: the certificate it must have and the token it wants to see. Empty for all others.
static func key_for(server: String) -> Dictionary:
	return _key if has_own_server() and _key.server == server else {}


static func read_key(path: String) -> void:
	var key: Variant = JSON.parse_string(FileAccess.get_file_as_string(path)) if FileAccess.file_exists(path) else null
	_key = key if key is Dictionary else {}


## Whether the app was built for one server. Then there is nothing to type in, and what was typed in before does not count.
static func has_own_server() -> bool:
	if _key == null:
		read_key(KEY_FILE)
	return _key.has("server")


static func server() -> String:
	return str(_key.server if has_own_server() else Meeting.setting("server", ""))


## Digits. Where no other app gets in, nobody can guess, and a short code will do. Never as many as over the PC.
static func code_length() -> int:
	return 4 if has_own_server() else 9


## "meet.example.org" becomes the full address. A plain IP address has no certificate, unless the app was built for it.
static func url_of(server: String) -> String:
	if not server.contains("://"):
		var plain := server.get_slice(":", 0).is_valid_ip_address() and key_for(server).is_empty()
		server = ("ws://" if plain else "wss://") + server
	return server.trim_suffix("/") + "/meet"


## `path`: the scan that is open, for those who come.
func open(server: String, password: String, as_whom: Dictionary, head: Callable, path: String) -> void:
	_offer_scan(path)
	_begin(server, as_whom, head, { "do": "open", "password": password })


## Asks to be let in and fetches the scan. Nobody sees the person before hand_over() and back().
func knock(server: String, code_: String, as_whom: Dictionary) -> void:
	_wants = true
	_begin(server, as_whom, Callable(), { "do": "join", "code": code_ })


## Takes the place that hand_over() gave away.
func back(invitation: Dictionary, as_whom: Dictionary, head: Callable, path: String) -> void:
	_offer_scan(path)
	code = invitation.code
	_token = invitation.token
	_begin(invitation.server, as_whom, head, { "do": "back", "code": code, "token": _token, "fresh": true })


func hand_over() -> Dictionary:
	return { "server": _server, "code": code, "token": _token }


## `guest` is one of `knocking`.
func answer(guest: Dictionary, welcome: bool) -> void:
	_say({ "do": "answer", "to": guest.id, "welcome": welcome })
	knocking.erase(guest)
	knocks_changed.emit()


func leave() -> void:
	_say({ "do": "leave" })
	if _socket:
		_socket.poll() # sends it
	queue_free()


## Those who are there but cannot be heard or seen yet.
func missing() -> PackedStringArray:
	var list := PackedStringArray()
	for id: int in _eggs:
		if not _peers.has(id) or not _peers[id].is_on():
			list.push_back(_eggs[id].title)
	return list


func _begin(server: String, as_whom: Dictionary, head: Callable, hello: Dictionary) -> void:
	_server = server
	_self = as_whom
	_head = head
	_hello = hello
	_hello.merge({ "name": as_whom.name, "color": as_whom.color.to_html(false) })
	_connect()


func _connect() -> void:
	_socket = WebSocketPeer.new()
	_socket.heartbeat_interval = ALIVE # notices when the network is gone
	_greeted = false
	_time = 0.0
	var key := key_for(_server)
	var tls: TLSOptions = null # the usual certificates
	if not key.is_empty():
		var own := X509Certificate.new()
		own.load_from_string(key.certificate)
		tls = TLSOptions.client(own, KEY_NAME)
		_socket.handshake_headers = PackedStringArray(["Authorization: Bearer %s" % key.token])
	if _socket.connect_to_url(url_of(_server), tls) != OK:
		_stop("\"%s\" is not an address." % _server)


func _exit_tree() -> void:
	if _socket:
		_socket.close()
	for id: int in _peers:
		_peers[id].close()
	_peers.clear() # Godot does not end while there is one
	if _task >= 0:
		WorkerThreadPool.wait_for_task_completion(_task)
	if _file:
		_file = null
		DirAccess.remove_absolute(_part())


func _stop(why: String) -> void:
	if _socket:
		_socket.close()
	_socket = null
	for id: int in _peers:
		_peers[id].close()
	_peers.clear()
	_end(why)


# --- the meeting point


func _keep_up(delta: float) -> void:
	_time += delta
	if _socket:
		_attend()
	for id: int in _peers.keys():
		if _peers.has(id):
			_care_for(id, _peers[id], delta)
	if _wants and _token != "":
		_ask_for_scan()


func _attend() -> void:
	_socket.poll()
	var state := _socket.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN and not _greeted:
		_greeted = true
		_had_server = true
		_socket.send_text(JSON.stringify(_hello))
	while _socket and _socket.get_available_packet_count() > 0:
		var news: Variant = JSON.parse_string(_socket.get_packet().get_string_from_utf8())
		if news is Dictionary:
			_read_news(news)
	if _socket == null: # it is over
		return
	if state == WebSocketPeer.STATE_CLOSED and _time > AGAIN or state == WebSocketPeer.STATE_CONNECTING and _time > PATIENCE:
		if not _had_server:
			_stop("The meeting server %s does not answer." % _server)
		elif _token == "": # still waiting at the door
			_stop("The connection to the meeting server broke.")
		else:
			_hello = { "do": "back", "code": code, "token": _token, "fresh": false }
			_connect()
	elif state == WebSocketPeer.STATE_OPEN and _time > ALIVE:
		_time = 0.0
		_say({ "do": "alive" })


func _say(what: Dictionary) -> void:
	if _socket and _socket.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_socket.send_text(JSON.stringify(what))


func _read_news(news: Dictionary) -> void:
	if news.has("error"):
		# The meeting point started again and knows nobody. Those who are connected do not need it.
		if news.get("why") == "over" and _peers.values().any(func(p: Peer) -> bool: return p.is_on()):
			_socket.close()
			_socket = null
		else:
			_stop(str(news.error))
		return
	if news.has("waiting"):
		waiting.emit()
	if news.has("knock"):
		news.knock.id = int(news.knock.id)
		if not knocking.any(func(g: Dictionary) -> bool: return g.id == news.knock.id):
			knocking.push_back(news.knock)
			knocks_changed.emit()
	if news.has("answered"):
		var before := knocking.size()
		knocking = knocking.filter(func(g: Dictionary) -> bool: return g.id != int(news.answered))
		if knocking.size() != before:
			knocks_changed.emit()
	if news.has("signal") and news.signal is Dictionary:
		_read_signal(int(news.from), news.signal)
	if news.has("you"):
		_me = int(news.you)
		code = str(news.code)
		_token = str(news.token)
		_ice = news.ice
	if news.get("people") is Array:
		_meet(news.people, news.has("you"))


## Whoever comes calls all others. `arrived`: that is the own person.
func _meet(list: Array, arrived: bool) -> void:
	_set_people(list)
	var here := {}
	for p: Dictionary in list:
		var id := int(p.id)
		if id == _me:
			continue
		here[id] = true
		var peer: Peer = _peers.get(id)
		if peer and peer.session == int(p.session):
			continue
		if peer:
			peer.close()
		_peers[id] = Peer.new(int(p.session))
		if arrived:
			_call(id)
	for id: int in _peers.keys():
		if not here.has(id):
			_peers[id].close()
			_peers.erase(id)


# --- direct connections


func _call(id: int) -> void:
	var peer: Peer = _peers[id]
	peer.start(_ice, randi() & 0x7fffffff, _signal_to.bind(id))
	peer.calling = true
	peer.link.create_offer()


func _signal_to(what: Dictionary, id: int) -> void:
	_say({ "do": "signal", "to": id, "data": what })


func _read_signal(id: int, what: Dictionary) -> void:
	var peer: Peer = _peers.get(id)
	if peer == null:
		return
	var attempt := int(what.get("try", 0))
	if what.get("type") == "offer":
		if peer.calling and not peer.answered and _me > id: # both call at once
			return
		peer.start(_ice, attempt, _signal_to.bind(id))
		peer.link.set_remote_description("offer", str(what.sdp))
	elif attempt != peer.attempt or peer.link == null:
		return # belongs to an earlier try
	elif what.get("type") == "answer":
		peer.answered = true
		peer.link.set_remote_description("answer", str(what.sdp))
	elif what.has("candidate"):
		peer.link.add_ice_candidate(str(what.mid), int(what.index), str(what.candidate))


func _care_for(id: int, peer: Peer, delta: float) -> void:
	peer.poll()
	if peer.is_on():
		if not peer.was_on:
			peer.was_on = true
			changed.emit()
		peer.time = 0.0
		while peer.live.get_available_packet_count() > 0:
			_hear(id, peer.live.get_packet())
		while _peers.has(id) and peer.is_on() and peer.sure.get_available_packet_count() > 0:
			var data := peer.sure.get_packet()
			if peer.sure.was_string_packet():
				_read_about(id, peer, JSON.parse_string(data.get_string_from_utf8()))
			else:
				_take(id, data)
		peer.send_more()
		return
	if peer.was_on:
		peer.was_on = false
		peer.time = TRY - LOST
		changed.emit()
	peer.time += delta
	# One of the two begins again. The other one only does if nothing comes.
	if peer.time > (TRY if _me > id else TRY * 2.0):
		peer.time = 0.0
		_call(id)


func _tell(message: PackedByteArray) -> void:
	for id: int in _peers:
		var peer: Peer = _peers[id]
		if peer.is_on():
			peer.live.put_packet(message)


# --- the scan


func _offer_scan(path: String) -> void:
	_scan = path
	_task = WorkerThreadPool.add_task(func() -> void: # reads the whole file
		var file := FileAccess.open(path, FileAccess.READ)
		if file == null: # deleted meanwhile, somebody else may still have it
			return
		var about := { "id": path.get_file().get_basename(), "title": str(Library.about(path).get("title", "")), "sha": FileAccess.get_sha256(path),
				"bytes": file.get_length() }
		set_deferred("_about", about))


func _ask_for_scan() -> void:
	if _from != 0 and (not _peers.has(_from) or not _peers[_from].is_on()):
		_from = 0 # gone in the middle of it
		_file = null
		_asked.clear()
	for id: int in _peers:
		var peer: Peer = _peers[id]
		if peer.is_on() and _asked.get(id, -1) != peer.attempt:
			_asked[id] = peer.attempt
			peer.say({ "ask": "scan" })
	if _from == 0:
		progress.emit("Connecting", -1.0)


func _read_about(id: int, peer: Peer, what: Variant) -> void:
	if not what is Dictionary:
		return
	if what.get("ask") == "scan":
		peer.wants_to_know = true
	elif what.get("ask") == "file" and not _about.is_empty():
		peer.file = FileAccess.open(_scan, FileAccess.READ)
	elif what.get("scan") is Dictionary and _wants and _from == 0: # whoever answers first
		_from = id
		_got = 0
		_getting = what.scan
		var bytes := int(_getting.get("bytes", 0))
		if bytes <= 0 or bytes > BIGGEST or str(_getting.get("sha", "")).length() != 64:
			_stop("The others have no scan that this app can read.")
		elif _is_here(_place()):
			_have(_place())
		else:
			DirAccess.make_dir_recursive_absolute("user://scans")
			_file = FileAccess.open(_part(), FileAccess.WRITE)
			peer.say({ "ask": "file" })
	if peer.wants_to_know and not _about.is_empty():
		peer.wants_to_know = false
		peer.say({ "scan": _about })


## The own scans are never replaced: another one with the same name is called after its content.
func _place() -> String:
	var id := str(_getting.id)
	var sha := str(_getting.sha)
	var path := PcLink.scan_file(id)
	if id.length() != 16 or not id.is_valid_hex_number() or (FileAccess.file_exists(path) and not _is_here(path)):
		path = PcLink.scan_file(sha.left(16))
	return path


func _is_here(path: String) -> bool:
	return FileAccess.file_exists(path) and FileAccess.get_sha256(path) == str(_getting.sha)


func _part() -> String:
	return "user://scans/coming.part"


func _take(id: int, data: PackedByteArray) -> void:
	if _file == null or id != _from:
		return
	var bytes := int(_getting.bytes)
	_file.store_buffer(data)
	_got += data.size()
	progress.emit("Loading the scan", minf(1.0, float(_got) / bytes))
	if _got < bytes:
		return
	_file = null # closes it
	if _got != bytes or FileAccess.get_sha256(_part()) != str(_getting.sha):
		DirAccess.remove_absolute(_part())
		_stop("The scan arrived damaged.")
		return
	var path := _place()
	DirAccess.rename_absolute(_part(), path)
	_have(path)


func _have(path: String) -> void:
	_wants = false
	fetched.emit(path)


## The line to one other person.
class Peer:
	var session := 0
	var link: WebRTCPeerConnection
	var live: WebRTCDataChannel # heads and voices: what gets lost is not sent again
	var sure: WebRTCDataChannel # the scan
	var attempt := 0
	var calling := false
	var answered := false
	var was_on := false
	var time := 0.0 # without a connection
	var file: FileAccess # goes to them
	var wants_to_know := false
	var _signal := Callable()

	func _init(session_: int) -> void:
		session = session_

	func start(ice: Array, attempt_: int, signal_to: Callable) -> void:
		close()
		attempt = attempt_
		calling = false
		answered = false
		time = 0.0
		_signal = signal_to
		link = WebRTCPeerConnection.new()
		link.initialize({ "iceServers": ice })
		live = link.create_data_channel("live", LIVE)
		sure = link.create_data_channel("sure", SURE)
		# Bound to the peer only weakly, or neither would ever be freed.
		var me: WeakRef = weakref(self)
		link.session_description_created.connect(func(type: String, sdp: String) -> void:
			var p: Peer = me.get_ref()
			if p and p.link:
				p.link.set_local_description(type, sdp)
				p._signal.call({ "try": p.attempt, "type": type, "sdp": sdp }))
		link.ice_candidate_created.connect(func(mid: String, index: int, candidate: String) -> void:
			var p: Peer = me.get_ref()
			if p:
				p._signal.call({ "try": p.attempt, "mid": mid, "index": index, "candidate": candidate }))

	func close() -> void:
		file = null
		if link:
			link.close()
		link = null
		live = null
		sure = null

	func poll() -> void:
		if link:
			link.poll()

	func is_on() -> bool:
		return link != null and link.get_connection_state() == WebRTCPeerConnection.STATE_CONNECTED \
				and live.get_ready_state() == WebRTCDataChannel.STATE_OPEN and sure.get_ready_state() == WebRTCDataChannel.STATE_OPEN

	func say(what: Dictionary) -> void:
		sure.write_mode = WebRTCDataChannel.WRITE_MODE_TEXT
		sure.put_packet(JSON.stringify(what).to_utf8_buffer())

	func send_more() -> void:
		while file and sure.get_buffered_amount() < AHEAD:
			var piece := file.get_buffer(PIECE)
			if piece.is_empty():
				file = null
				return
			sure.write_mode = WebRTCDataChannel.WRITE_MODE_BINARY
			sure.put_packet(piece)
