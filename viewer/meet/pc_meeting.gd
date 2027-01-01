class_name PcMeeting
extends Meeting
## A meeting in the same network. The PC program passes on what each person sends, see docs/FORMAT.md.

var _url := ""
var _key := ""
var _socket: WebSocketPeer
var _greeted := false
var _time := 0.0 # since the connection began or ended


## `invitation` is the answer of the PC with its address as "url", `head` returns where the own head is.
func join(invitation: Dictionary, as_whom: Dictionary, head: Callable) -> void:
	code = invitation.code
	_url = invitation.url.replace("http://", "ws://").replace("https://", "wss://") + "/api/meetings/live"
	_key = invitation.key
	_self = as_whom
	_head = head
	_connect()


func _connect() -> void:
	_socket = WebSocketPeer.new()
	_socket.handshake_headers = PackedStringArray(["Authorization: Bearer " + _key])
	_greeted = false
	_time = 0.0
	_socket.connect_to_url(_url)


func _exit_tree() -> void:
	if _socket:
		_socket.close()


func _keep_up(delta: float) -> void:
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
		elif data.size() > 1:
			_hear(data[0], data.slice(1)) # the number of the sender comes first
	if _socket == null: # it is over
		return
	if state == WebSocketPeer.STATE_CLOSED:
		if people > 0:
			_time = 0.0
			_set_people([])
		elif _time > AGAIN:
			_connect()
	elif state != WebSocketPeer.STATE_OPEN and _time > PATIENCE:
		_connect()


func _tell(message: PackedByteArray) -> void:
	if _socket and _socket.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_socket.send(message)


func _read_news(news: Variant) -> void:
	if not news is Dictionary:
		return
	if news.has("error"):
		_socket.close()
		_socket = null
		_end(str(news.error))
		return
	_me = int(news.get("you", _me))
	if news.get("people") is Array:
		_set_people(news.people)
