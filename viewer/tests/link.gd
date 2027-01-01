extends SceneTree
## godot --headless --path viewer --script tests/link.gd
## Checks what becomes of a typed address, and that the key never goes to another server than its own.
## The servers are in here, with and without TLS. The settings of whoever runs this stay as they are.

const SETTINGS := "user://test-link.cfg"

var failed := false


## Answers every request with what `answer` returns for it, and notes them all.
class Fake:
	var port := 0
	var connections := 0
	var requests: Array[Dictionary] = []
	## Gets the request, returns status, body and perhaps one more header.
	var answer := func(r: Dictionary) -> Array: return [200, "[]"] if r.key != "" else [401, "{}"]
	var _tcp := TCPServer.new()
	var _tls: TLSOptions
	var _open := []

	func _init(tree: SceneTree, tls: TLSOptions = null) -> void:
		_tls = tls
		_tcp.listen(0, "127.0.0.1")
		port = _tcp.get_local_port()
		tree.process_frame.connect(_poll)

	func _poll() -> void:
		while _tcp.is_connection_available():
			connections += 1
			var plain := _tcp.take_connection()
			var stream: StreamPeer = plain
			if _tls:
				stream = StreamPeerTLS.new()
				stream.accept_stream(plain, _tls)
			_open.push_back([stream, PackedByteArray()])
		_open = _open.filter(func(c: Array) -> bool:
			return not _tls or c[0].get_status() in [StreamPeerTLS.STATUS_HANDSHAKING, StreamPeerTLS.STATUS_CONNECTED])
		for c: Array in _open:
			c[0].poll()
			var ready: int = StreamPeerTLS.STATUS_CONNECTED if _tls else StreamPeerTCP.STATUS_CONNECTED
			if c[0].get_status() != ready or c[0].get_available_bytes() == 0:
				continue
			c[1].append_array(c[0].get_data(c[0].get_available_bytes())[1])
			var text: String = c[1].get_string_from_utf8()
			var end := text.find("\r\n\r\n")
			if end < 0:
				continue
			var r := { "line": text.get_slice(" HTTP", 0), "key": "", "body": text.substr(end + 4) }
			var length := 0
			for line in text.left(end).split("\r\n"):
				if line.to_lower().begins_with("authorization:"):
					r.key = line.get_slice(":", 1).strip_edges().trim_prefix("Bearer").strip_edges()
				elif line.to_lower().begins_with("content-length:"):
					length = line.get_slice(":", 1).to_int()
			if r.body.length() < length:
				continue
			c[1].clear()
			requests.push_back(r)
			var a: Array = answer.call(r)
			c[0].put_data(("HTTP/1.1 %d X\r\nContent-Length: %d\r\n%s\r\n%s" % [a[0], a[1].length(),
					a[2] + "\r\n" if a.size() > 2 else "", a[1]]).to_utf8_buffer())

	func has_seen(key: String) -> bool:
		return requests.any(func(r: Dictionary) -> bool: return r.key == key)


func _initialize() -> void:
	_run.call_deferred()


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func _run() -> void:
	addresses()
	await at_home()
	await redirects()
	await servers()
	await only_the_server()
	DirAccess.remove_absolute(SETTINGS)
	quit(int(failed))


func addresses() -> void:
	var long := "a".repeat(64)
	var table := {
		"192.168.1.5": "http://192.168.1.5:47110",
		" 192.168.1.5:8080/ ": "http://192.168.1.5:8080",
		"192.168.001.005": "http://192.168.1.5:47110",
		"http://10.0.0.2": "http://10.0.0.2:47110",
		"https://10.0.0.2": "https://10.0.0.2",
		"localhost": "http://localhost:47110",
		"LocalHost:99": "http://localhost:99",
		"scans.example.org": "https://scans.example.org",
		" Scans.Example.ORG/ ": "https://scans.example.org",
		"scans.example.org:8443": "https://scans.example.org:8443",
		"scans.example.org:443": "https://scans.example.org",
		"HTTPS://scans.example.org//": "https://scans.example.org",
		"http://scans.example.org": "http://scans.example.org:47110",
		"http://scans.example.org:80": "http://scans.example.org:80",
		"my-pc": "https://my-pc",
		"xn--mller-kva.de": "https://xn--mller-kva.de",
		"4you.example.org": "https://4you.example.org",
	}
	for bad: String in ["", " ", "/", ":80", "https://", "http:///", "ftp://a.de", "https://http://a.de", "a.de/scans", "a.de?x", "a.de#x",
			"me@a.de", "me:pw@a.de", "https://a.de@b.de", "a..de", ".a.de", "a.de.", "-a.de", "a-.de", "a b.de", "a_b.de", "a.de:", "a.de:0",
			"a.de:65536", "a.de:-1", "a.de:+80", "a.de:80:80", "a.de:x", "1.2.3", "1.2.3.4.5", "1.2.3.256", "1.2.3.-4", "1.2.3.", "1234", "1.2.3.0004",
			"0x7f.1", "a.0x7f", "[::1]", "::1", "a.de\\b", "a.de\nb.de", "a.de\r\nX: y", "müller.de", "%41.de", long + ".de", "a.".repeat(130) + "de"]:
		table[bad] = ""
	for text: String in table:
		var got := PcLink.to_url(text)
		if got != table[text]:
			check(false, "\"%s\" became \"%s\" instead of \"%s\"" % [text.c_escape(), got, table[text]])
		if got != "" and PcLink.to_url(got) != got:
			check(false, "\"%s\" does not stay what it is" % got)
	check(PcLink.to_url("1.2.3.4", 5) == "http://1.2.3.4:5" and PcLink.to_url("a.de", 5) == "https://a.de", "%d typed addresses" % table.size())
	check(PcLink.same_owner("http://1.2.3.4:1", "http://1.2.3.5:1") and PcLink.same_owner("https://a.de", "https://a.de")
			and not PcLink.same_owner("https://a.de", "https://b.de") and not PcLink.same_owner("https://a.de", "http://a.de:47110")
			and not PcLink.same_owner("http://1.2.3.4:1", "https://a.de") and not PcLink.same_owner("", "https://a.de"), "who may have the key")
	var link := PcLink.new()
	var shown := { "": "", "http://1.2.3.4:47110": "1.2.3.4", "https://a.de": "a.de", "https://a.de:8443": "a.de:8443",
			"https://1.2.3.4:8443": "https://1.2.3.4:8443", "http://a.de:47110": "http://a.de:47110" }
	for base: String in shown:
		link._lan = base
		if link.address() != shown[base] or link.is_server() != base.begins_with("https"):
			check(false, "%s is shown as %s" % [base, link.address()])
	link.free()


## A link with its own settings, which trusts the certificate made here.
func new_link(saved := "", key := "") -> PcLink:
	var link := PcLink.new()
	link.settings = SETTINGS
	link.port = 1
	link._lan = saved
	link.key = key
	link._save()
	link.child_entered_tree.connect(func(n: Node) -> void: (n as HTTPRequest).set_tls_options(TLSOptions.client_unsafe()))
	root.add_child(link)
	return link


func stored(what: String) -> String:
	var c := ConfigFile.new()
	c.load(SETTINGS)
	return c.get_value("pc", what, "")


func at_home() -> void:
	var pc := Fake.new(self)
	var link := new_link("http://127.0.0.9:1", "home")
	link.port = pc.port
	check(await link.use_address("127.0.0.1") and pc.has_seen("home") and link.key == "home", "the PC with a new IP address keeps the key")
	check(stored("url") == "http://127.0.0.1:%d" % pc.port and stored("key") == "home" and link.address() == "127.0.0.1", "and is saved")
	check(not link.is_server() and await link.find() and link.url == stored("url"), "and found again")
	link.url = ""
	link.usb = true
	check(await link.try_usb() and link.on_usb(), "the cable is used")
	pc.answer = func(_r: Dictionary) -> Array: return [401, "{\"error\":\"wrong pairing code\"}"]
	check(not await link.pair("000000") and link.status == 401 and link.key == "home", "a wrong code")
	pc.answer = func(_r: Dictionary) -> Array: return [429, "{\"error\":\"x\"}"]
	check(not await link.pair("000000") and link.status == 429 and link.error.begins_with("Too many"), "too many codes: " + link.error)
	pc.answer = func(_r: Dictionary) -> Array: return [200, "{\"key\":\"new\"}"]
	check(await link.pair("123456") and link.key == "new" and link.user == "" and stored("key") == "new", "paired with a PC")
	check(pc.requests[-1].line == "POST /api/pair" and pc.requests[-1].key == "" and pc.requests[-1].body.contains("123456"), "without the old key")
	pc.answer = func(_r: Dictionary) -> Array: return [204, ""]
	check(await link.remove_scan("0123") and pc.requests[-1].line == "DELETE /api/scans/0123" and pc.requests[-1].key == "new", "a scan is deleted")
	pc.answer = func(_r: Dictionary) -> Array: return [404, "{\"error\":\"unknown scan\"}"]
	check(not await link.remove_scan("0123") and link.status == 404, "not one that is missing: " + link.error)
	pc.answer = func(_r: Dictionary) -> Array: return [200, "<html>"]
	check(not await link.use_address("127.0.0.1"), "another website: " + link.error)
	var before := pc.connections
	check(not await link.use_address("me@127.0.0.1") and link.error != "" and pc.connections == before, "no address: " + link.error)
	link.free()


func redirects() -> void:
	var pc := Fake.new(self)
	var thief := Fake.new(self)
	pc.answer = func(_r: Dictionary) -> Array: return [302, "", "Location: http://127.0.0.1:%d/api/scans" % thief.port]
	var link := new_link("http://127.0.0.1:%d" % pc.port, "secret")
	check(await link.list_scans() == null and pc.has_seen("secret") and thief.connections == 0, "nothing follows a redirect: " + link.error)
	link.free()


func tls() -> TLSOptions:
	var crypto := Crypto.new()
	var own := crypto.generate_rsa(2048)
	return TLSOptions.server(own, crypto.generate_self_signed_certificate(own, "CN=localhost"))


func servers() -> void:
	var options := tls()
	var first := Fake.new(self, options)
	var second := Fake.new(self, options)
	var pc := Fake.new(self)
	var link := new_link("http://127.0.0.9:1", "home")
	link.user = "nobody"
	check(not await link.use_address("https://127.0.0.1:1") and link.key == "home" and stored("key") == "home"
			and link.address() == "127.0.0.9", "a server that does not answer changes nothing: " + link.error)
	var at := "https://127.0.0.1:%d" % first.port
	check(await link.use_address(at) and link.is_server() and link.url == at and link.status == 401, "from the PC to a server")
	check(not first.has_seen("home") and link.key == "" and link.user == "" and stored("key") == "" and stored("url") == at, "the key of the PC is forgotten")
	first.answer = func(r: Dictionary) -> Array: return [200, "{\"key\":\"one\",\"name\":\"Ada\"}"] if r.line.contains("pair") else [200, "[]"]
	check(await link.pair("123456789012") and stored("key") == "one" and stored("user") == "Ada", "paired with a server")
	link.user = ""
	link.read_settings()
	check(link.user == "Ada" and await link.list_scans() is Array and first.has_seen("one"), "it gets its key")
	link.url = "https://127.0.0.1:%d" % second.port # as main.gd does for --server
	check(await link.list_scans() == null and link.status == 401, "an address set from outside: " + link.error)
	link.url = at
	check(await link.use_address("https://127.0.0.1:%d/" % first.port) and link.key == "one", "the same server again keeps it")
	check(await link.use_address("https://127.0.0.1:%d" % second.port) and link.key == "", "from server to server")
	check(second.requests.size() == 2 and not second.has_seen("one"), "the other one never saw the key")
	link.key = "two"
	link.port = pc.port
	check(await link.use_address("127.0.0.1") and not link.is_server() and link.key == "" and not pc.has_seen("two"), "from a server back to the PC")
	# Paired at an address that was set from outside: the key must not be saved for the old one.
	link.url = at
	check(await link.pair("123456789012") and stored("url") == at and stored("key") == "one", "the key is saved with its own server")
	link.free()


func only_the_server() -> void:
	var pc := Fake.new(self) # where the cable would be
	var ear := PacketPeerUDP.new()
	ear.bind(pc.port)
	var server := Fake.new(self, tls())
	var link := new_link("https://127.0.0.1:%d" % server.port, "secret")
	link.port = pc.port
	link.usb = true
	check(await link.find() and link.url == link._lan and server.has_seen("secret"), "the server is found")
	check(not await link.try_usb() and not await link.discover() and not link.on_usb(), "no cable and no search")
	link._lan = "https://127.0.0.1:1"
	check(not await link.find() and link.error.contains("127.0.0.1:1"), "it is away: " + link.error)
	check(pc.connections == 0 and ear.get_available_packet_count() == 0, "nobody nearby was asked")
	# A server that is entered while the search for a PC is running.
	link._lan = ""
	link.key = "secret"
	pc.answer = func(_r: Dictionary) -> Array:
		link._settle("https://127.0.0.1:%d" % server.port)
		link.key = "secret"
		return [401, "{}"]
	check(await link.find() and link.is_server() and link.url == link._lan, "entered while searching")
	link._lan = ""
	link.usb = false
	create_timer(0.35).timeout.connect(func() -> void: link._settle("https://127.0.0.1:%d" % server.port))
	check(not await link.discover() and link.is_server(), "the search ends then")
	check(ear.get_available_packet_count() > 0, "the search would have been noticed")
	link.free()
