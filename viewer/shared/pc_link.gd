class_name PcLink
extends Node
## Talks to the PC program, see docs/FORMAT.md. That is a PC in the home network over http, or a server on
## the internet over https. The key opens all scans, so it never goes to another server than its own.

signal progress(text: String, fraction: float) # negative while the length is unknown

const PORT := 47110
const SETTINGS := "user://pc.cfg"

var url := ""
var port := PORT # only tests change it
var settings := SETTINGS # only tests change it
## The PC program opens this port of the headset over the USB cable, see usb.rs. On a phone any other app
## could be listening there.
var usb := OS.get_name() == "Android" and not OS.has_feature("phone")
var _lan := "" # last address in the network or of the server, kept while the cable is used
var key := "" # belongs to `_lan`
## Whose scans these are on a server for several people, "" with a PC.
var user := ""
## Set when the last call failed, in words for the person.
var error := ""
## HTTP status of the last call, 0 if the PC did not answer.
var status := 0
var _finding := false
var _found := false


func _ready() -> void:
	read_settings()


func read_settings() -> void:
	var c := ConfigFile.new()
	if c.load(settings) == OK:
		_lan = c.get_value("pc", "url", "")
		url = _lan
		key = c.get_value("pc", "key", "")
		user = c.get_value("pc", "user", "")


## What a person types as an address, as the start of all URLs. "" if it cannot be one.
## An IP address is a PC in the same network, a name is a server on the internet.
static func to_url(text: String, default_port := PORT) -> String:
	var parts := RegEx.create_from_string("^(https?://)?([a-z0-9.-]+)(?::([0-9]{1,5}))?/*$").search(text.strip_edges().to_lower())
	if not parts:
		return ""
	var host := parts.get_string(2)
	var at := parts.get_string(3).to_int()
	if parts.get_string(3) != "" and (at < 1 or at > 65535):
		return ""
	var labels := host.split(".")
	var is_ip := labels[-1].left(1).is_valid_int() # no name ends like this
	if is_ip:
		if labels.size() != 4:
			return ""
		for i in 4:
			if not labels[i].is_valid_int() or labels[i].length() > 3 or labels[i].to_int() not in range(256):
				return ""
			labels[i] = str(labels[i].to_int())
		host = ".".join(labels)
	elif host.length() > 253:
		return ""
	for label in labels:
		if label == "" or label.length() > 63 or label.begins_with("-") or label.ends_with("-"):
			return ""
	var scheme := parts.get_string(1)
	if scheme == "":
		scheme = "http://" if is_ip or host == "localhost" else "https://"
	if scheme == "http://":
		return "http://%s:%d" % [host, at if at > 0 else default_port]
	return "https://" + host + ("" if at in [0, 443] else ":%d" % at)


## Whether the key for one address may be sent to the other. At home it is the same PC with a new IP
## address, on the internet it is somebody else.
static func same_owner(a: String, b: String) -> bool:
	return a == b or not (a.begins_with("https://") or b.begins_with("https://"))


## True if the saved address is a server on the internet. Nothing else is asked then.
func is_server() -> bool:
	return _lan.begins_with("https://")


func usb_url() -> String:
	return "http://127.0.0.1:%d" % port


func on_usb() -> bool:
	return usb and url == usb_url()


## Uses the cable if the PC answers there.
func try_usb() -> bool:
	if not usb or is_server() or not await answers(usb_url(), 2.0):
		return false
	if is_server(): # entered while the cable was tried
		return false
	url = usb_url()
	return true


## The cable comes first. Then the address used last, so a PC entered by hand is found again.
## A server is never replaced by whoever answers nearby.
func find() -> bool:
	if _finding:
		while _finding:
			await get_tree().process_frame
		return _found
	_finding = true
	_found = await try_usb()
	if not _found and _lan != "" and await answers(_lan):
		url = _lan
		_found = true
	if not _found and not is_server():
		_found = await discover()
	_finding = false
	return _found


## True if HoloFlat answers there or at the current address, paired or not.
func answers(base := "", timeout := 4.0) -> bool:
	var list := await _send(HTTPClient.METHOD_GET, "/api/scans", PackedByteArray(), "", timeout, base)
	if status == 200 and not list.get_string_from_utf8().begins_with("["): # some other website
		error = "There is no HoloFlat at this address."
		return false
	return status == 200 or status == 401


## Takes an address typed in by hand, see to_url().
func use_address(text: String) -> bool:
	var base := to_url(text, port)
	if base == "":
		status = 0
		error = "This is not an address."
		return false
	if not await answers(base):
		return false
	_settle(base)
	return true


## From now on this is the address. The key for another server is of no use here and is forgotten.
func _settle(base: String) -> void:
	if not same_owner(_lan, base):
		key = ""
		user = ""
	url = base
	_lan = base
	_save()


## The saved address for people to read. to_url() understands it.
func address() -> String:
	var short := _lan.trim_prefix("https://") if is_server() else _lan.trim_prefix("http://").get_slice(":", 0)
	var same_kind := to_url(short).begins_with("https://") == is_server()
	return short if same_kind else _lan


## Start of the own address, which the PC in the same network nearly always shares.
static func address_start() -> String:
	for ip in IP.get_local_addresses():
		if ip.begins_with("192.168.") or ip.begins_with("10.") or (ip.begins_with("172.") and ip.count(".") == 3):
			return ip.left(ip.rfind(".") + 1)
	return "192.168."


func _save() -> void:
	var c := ConfigFile.new()
	c.set_value("pc", "url", _lan)
	c.set_value("pc", "key", key)
	c.set_value("pc", "user", user)
	c.save(settings)


## Asks the whole network and takes the first HoloFlat PC that answers.
func discover() -> bool:
	if is_server():
		return false
	var udp := PacketPeerUDP.new()
	udp.set_broadcast_enabled(true)
	udp.bind(0)
	for attempt in 3:
		udp.set_dest_address("255.255.255.255", port)
		udp.put_packet("HOLOFLAT_DISCOVER".to_ascii_buffer())
		for wait in 10:
			await get_tree().create_timer(0.1).timeout
			if is_server(): # entered while searching
				return false
			while udp.get_available_packet_count() > 0:
				var data := udp.get_packet()
				var from := udp.get_packet_ip()
				var reply: Variant = JSON.parse_string(data.get_string_from_utf8())
				if reply is Dictionary and reply.get("service") == "holoflat":
					url = "http://%s:%d" % [from, int(reply.port)]
					_lan = url
					return true
	error = "No PC found. Is HoloFlat running there, and is the headset connected by USB or Wi-Fi?"
	return false


## Exchanges the code for a key. `status` is 401 if the code is wrong.
func pair(code: String) -> bool:
	var base := url
	var reply := await _send(HTTPClient.METHOD_POST, "/api/pair", JSON.stringify({ "code": code }).to_utf8_buffer(), "", 30.0, base, "")
	if status == 429:
		error = "Too many wrong codes. Wait a minute, then try again."
	var r: Variant = null if reply.is_empty() else JSON.parse_string(reply.get_string_from_utf8())
	if not r is Dictionary or str(r.get("key", "")) == "":
		if error == "":
			error = "Pairing failed."
		return false
	if not same_owner(_lan, base): # `url` was set from outside
		url = base
		_lan = base
	key = str(r.key)
	user = str(r.get("name", ""))
	_save()
	return true


func call_json(method: HTTPClient.Method, path: String, body: Variant = null) -> Variant:
	var data := PackedByteArray() if body == null else JSON.stringify(body).to_utf8_buffer()
	var r := await _send(method, path, data)
	if r.is_empty():
		return null
	var text: String = r.get_string_from_utf8()
	return JSON.parse_string(text)


## `other_key` takes the place of the own key, which nobody but the own PC or server may see.
func _send(method: HTTPClient.Method, path: String, data: PackedByteArray, target := "", timeout := 30.0,
		base := "", other_key: Variant = null) -> PackedByteArray:
	error = ""
	var http := HTTPRequest.new()
	http.use_threads = true
	http.timeout = 0.0 if target != "" else timeout
	http.download_file = target
	http.max_redirects = 0 # Godot would send the key along to wherever it is sent
	add_child(http)
	var to := url if base == "" else base # still empty until the PC is found
	var own_key := key if same_owner(_lan, to) else ""
	var headers := PackedStringArray(["Authorization: Bearer " + (own_key if other_key == null else str(other_key)), "Content-Type: application/json"])
	var r := [HTTPRequest.RESULT_CANT_CONNECT, 0, [], PackedByteArray()]
	if to != "" and http.request_raw(to + path, headers, method, data) == OK:
		var done := []
		http.request_completed.connect(func(result: int, code: int, answer_headers: PackedStringArray, answer: PackedByteArray) -> void:
			done.append_array([result, code, answer_headers, answer]))
		while done.is_empty():
			if target != "" and http.get_body_size() > 0:
				progress.emit("Loading the scan", float(http.get_downloaded_bytes()) / http.get_body_size())
			await get_tree().process_frame
		r = done
	http.queue_free()
	status = r[1] if r[0] == HTTPRequest.RESULT_SUCCESS else 0
	var server := to.trim_prefix("https://") if to.begins_with("https://") else ""
	if r[0] == HTTPRequest.RESULT_REDIRECT_LIMIT_REACHED:
		error = "There is no HoloFlat at this address, it leads to another one."
	elif r[0] != HTTPRequest.RESULT_SUCCESS:
		error = "Cannot reach the PC." if server == "" else "Cannot reach %s. Is there a connection to the internet?" % server
	elif r[1] == 401:
		error = "Pair with %s first." % ("the PC" if server == "" else server)
	elif r[1] >= 300:
		var detail: String = r[3].get_string_from_utf8()
		var json := JSON.new() # errors from the web framework itself are plain text
		if json.parse(detail) == OK and json.data is Dictionary:
			detail = str(json.data.get("error", detail))
		error = "%s reports: %s (%d)" % ["The PC" if server == "" else server, detail.left(300), r[1]]
	return r[3] if error == "" else PackedByteArray()


## Finished scans on the PC, newest first; null when that failed.
func list_scans() -> Variant:
	return await call_json(HTTPClient.METHOD_GET, "/api/scans")


## Deletes a scan on the PC. What is kept here stays.
func remove_scan(id: String) -> bool:
	await _send(HTTPClient.METHOD_DELETE, "/api/scans/" + id, PackedByteArray())
	return error == ""


## Loads a scan and keeps it for use without the PC. Returns its path or "".
func fetch(id: String) -> String:
	return await _fetch(id, "/api/scans/" + id)


## The invitation to the meeting with this code, see docs/FORMAT.md. Null if there is none. Needs no pairing.
func join(code: String) -> Variant:
	var r := await _send(HTTPClient.METHOD_POST, "/api/meetings/join", JSON.stringify({ "code": code }).to_utf8_buffer(), "", 10.0, "", "")
	var invitation: Variant = null if r.is_empty() else JSON.parse_string(r.get_string_from_utf8())
	if status == 401:
		error = "There is no meeting with this code at %s." % address()
	return invitation


## The scan of a meeting, only loaded if it is not here yet. Returns its path or "".
func fetch_for(invitation: Dictionary) -> String:
	error = ""
	var here := FileAccess.open(scan_file(invitation.scan), FileAccess.READ)
	if here and here.get_length() == int(invitation.bytes):
		return scan_file(invitation.scan)
	here = null # a file that is open cannot be replaced
	return await _fetch(invitation.scan, "/api/meetings/scan", invitation.key)


static func scan_file(id: String) -> String:
	return "user://scans/%s.holo" % id.validate_filename()


func _fetch(id: String, path: String, with: Variant = null) -> String:
	DirAccess.make_dir_recursive_absolute("user://scans")
	var target := scan_file(id)
	await _send(HTTPClient.METHOD_GET, path, PackedByteArray(), target + ".part", 30.0, "", with)
	if error != "":
		return ""
	DirAccess.rename_absolute(target + ".part", target)
	return target


## Id of a recording on the PC, "" if it was never sent.
static func remote_id(folder: String) -> String:
	var path := folder.path_join("pc-id.txt")
	return FileAccess.get_file_as_string(path) if FileAccess.file_exists(path) else ""


## Announces a recording to the PC unless that has happened already. Returns its id or "".
func create(folder: String, query: String) -> String:
	var id := remote_id(folder)
	if id != "":
		return id
	# Sent as it is: parsing would turn the version number 1 into 1.0, which the PC refuses.
	var reply := await _send(HTTPClient.METHOD_POST, "/api/recordings?" + query,
			FileAccess.get_file_as_bytes(folder.path_join("session.json")))
	var made: Variant = JSON.parse_string(reply.get_string_from_utf8()) if not reply.is_empty() else null
	if not made is Dictionary:
		return ""
	var f := FileAccess.open(folder.path_join("pc-id.txt"), FileAccess.WRITE)
	if f:
		f.store_string(made.id)
		f.close()
	return made.id


func send(folder: String, file: String) -> bool:
	await _send(HTTPClient.METHOD_PUT, "/api/recordings/%s/files/%s" % [remote_id(folder), file],
			FileAccess.get_file_as_bytes(folder.path_join(file)), "", 10.0) # short, to notice a pulled cable
	return error == ""


## Deletes a recording on the PC.
func drop(id: String) -> void:
	await _send(HTTPClient.METHOD_DELETE, "/api/recordings/" + id, PackedByteArray())


## The files a recording consists of, the index last: its presence marks the upload as complete.
static func files_of(folder: String) -> PackedStringArray:
	var files := PackedStringArray()
	for line in FileAccess.get_file_as_string(folder.path_join("frames.jsonl")).split("\n", false):
		var m: Variant = JSON.parse_string(line)
		if m is Dictionary and m.has("file"):
			files.push_back(m.file)
	files.push_back("frames.jsonl")
	return files


## Uploads what the PC does not have yet, waits for the result and returns the path of the scan or "".
func compute(folder: String, backend: String) -> String:
	var files := files_of(folder)
	var id := remote_id(folder)
	if id != "":
		var there: Variant = await call_json(HTTPClient.METHOD_GET, "/api/recordings/%s/files" % id)
		if there is Array:
			var missing := PackedStringArray()
			for f in files:
				if not there.has(f):
					missing.push_back(f)
			files = missing
		elif status == 404: # another PC, or deleted there
			DirAccess.remove_absolute(folder.path_join("pc-id.txt"))
		else:
			return ""
	id = await create(folder, "files=%d" % files.size())
	if id == "":
		return ""
	var base := "/api/recordings/%s" % id
	for i in files.size():
		progress.emit("Sending %d of %d" % [i + 1, files.size()], float(i) / files.size())
		for attempt in 3:
			if await send(folder, files[i]):
				break
			if status == 0: # perhaps the cable was pulled and the Wi-Fi still works
				var problem := error
				await get_tree().create_timer(1.0).timeout
				await find()
				error = problem
		if error != "":
			return ""
	if await call_json(HTTPClient.METHOD_POST, base + "/job", { "backend": backend }) == null:
		return ""
	var misses := 0
	while true:
		await get_tree().create_timer(2.0).timeout
		var s: Variant = await call_json(HTTPClient.METHOD_GET, base + "/job")
		if not s is Dictionary:
			misses += 1 # a short Wi-Fi gap must not throw the scan away
			if misses > 15:
				return ""
			if status == 0:
				await find()
			continue
		misses = 0
		match s.state:
			"done":
				return await fetch(id)
			"failed", "cancelled":
				error = "The computation failed: " + s.message
				return ""
			_:
				var share: float = s.progress
				if s.state == "queued":
					progress.emit("Waiting for the PC to finish another computation", -1.0)
				elif share > 0.0:
					progress.emit("The PC is computing: %d%%" % int(share * 100.0), share)
				else:
					progress.emit("The PC is computing", -1.0)
	return ""
