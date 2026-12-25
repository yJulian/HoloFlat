class_name PcLink
extends Node
## Talks to the PC program, see docs/FORMAT.md.

signal progress(text: String, fraction: float) # negative while the length is unknown

const PORT := 47110
const SETTINGS := "user://pc.cfg"

var url := ""
var port := PORT # only tests change it
var key := ""
## Set when the last call failed, in words for the person.
var error := ""
## HTTP status of the last call, 0 if the PC did not answer.
var status := 0
var _finding := false
var _found := false


func _ready() -> void:
	var c := ConfigFile.new()
	if c.load(SETTINGS) == OK:
		url = c.get_value("pc", "url", "")
		key = c.get_value("pc", "key", "")


## The address used last is tried first, so a PC entered by hand is found again.
func find() -> bool:
	if _finding:
		while _finding:
			await get_tree().process_frame
		return _found
	_finding = true
	_found = url != "" and await answers()
	if not _found:
		_found = await discover()
	_finding = false
	return _found


## True if HoloFlat answers at the current address, paired or not.
func answers() -> bool:
	await _send(HTTPClient.METHOD_GET, "/api/scans", PackedByteArray(), "", 4.0)
	return status == 200 or status == 401


## Takes an address typed in by hand.
func use_address(ip: String) -> bool:
	var before := url
	url = "http://%s:%d" % [ip, port]
	if await answers():
		_save()
		return true
	url = before
	return false


func address() -> String:
	return url.trim_prefix("http://").get_slice(":", 0)


## Start of the own address, which the PC in the same network nearly always shares.
static func address_start() -> String:
	for ip in IP.get_local_addresses():
		if ip.begins_with("192.168.") or ip.begins_with("10.") or (ip.begins_with("172.") and ip.count(".") == 3):
			return ip.left(ip.rfind(".") + 1)
	return "192.168."


func _save() -> void:
	var c := ConfigFile.new()
	c.set_value("pc", "url", url)
	c.set_value("pc", "key", key)
	c.save(SETTINGS)


## Asks the whole network and takes the first HoloFlat PC that answers.
func discover() -> bool:
	var udp := PacketPeerUDP.new()
	udp.set_broadcast_enabled(true)
	udp.bind(0)
	for attempt in 3:
		udp.set_dest_address("255.255.255.255", PORT)
		udp.put_packet("HOLOFLAT_DISCOVER".to_ascii_buffer())
		for wait in 10:
			await get_tree().create_timer(0.1).timeout
			while udp.get_available_packet_count() > 0:
				var data := udp.get_packet()
				var from := udp.get_packet_ip()
				var reply: Variant = JSON.parse_string(data.get_string_from_utf8())
				if reply is Dictionary and reply.get("service") == "holoflat":
					url = "http://%s:%d" % [from, int(reply.port)]
					return true
	error = "Kein PC gefunden. Läuft dort HoloFlat, und sind beide im selben WLAN?"
	return false


func pair(code: String) -> bool:
	var r: Variant = await call_json(HTTPClient.METHOD_POST, "/api/pair", { "code": code })
	if not r is Dictionary:
		if error == "":
			error = "Koppeln fehlgeschlagen."
		return false
	key = r.key
	_save()
	return true


func call_json(method: HTTPClient.Method, path: String, body: Variant = null) -> Variant:
	var data := PackedByteArray() if body == null else JSON.stringify(body).to_utf8_buffer()
	var r := await _send(method, path, data)
	if r.is_empty():
		return null
	var text: String = r.get_string_from_utf8()
	return JSON.parse_string(text)


func _send(method: HTTPClient.Method, path: String, data: PackedByteArray, target := "", timeout := 30.0) -> PackedByteArray:
	error = ""
	var http := HTTPRequest.new()
	http.use_threads = true
	http.timeout = 0.0 if target != "" else timeout
	http.download_file = target
	add_child(http)
	var headers := PackedStringArray(["Authorization: Bearer " + key, "Content-Type: application/json"])
	var r := [HTTPRequest.RESULT_CANT_CONNECT, 0, [], PackedByteArray()]
	if http.request_raw(url + path, headers, method, data) == OK:
		r = await http.request_completed
	http.queue_free()
	status = r[1] if r[0] == HTTPRequest.RESULT_SUCCESS else 0
	if r[0] != HTTPRequest.RESULT_SUCCESS:
		error = "PC nicht erreichbar."
	elif r[1] == 401:
		error = "Bitte zuerst mit dem PC koppeln."
	elif r[1] >= 300:
		var detail: String = r[3].get_string_from_utf8()
		var json := JSON.new() # errors from the web framework itself are plain text
		if json.parse(detail) == OK and json.data is Dictionary:
			detail = str(json.data.get("error", detail))
		error = "Der PC meldet: %s (%d)" % [detail.left(300), r[1]]
	return r[3] if error == "" else PackedByteArray()


## Finished scans on the PC, newest first; null when that failed.
func list_scans() -> Variant:
	return await call_json(HTTPClient.METHOD_GET, "/api/scans")


## Loads a scan and keeps it for use without the PC. Returns its path or "".
func fetch(id: String) -> String:
	DirAccess.make_dir_recursive_absolute("user://scans")
	var target := "user://scans/%s.holo" % id.validate_filename()
	await _send(HTTPClient.METHOD_GET, "/api/scans/" + id, PackedByteArray(), target + ".part")
	if error != "":
		return ""
	DirAccess.rename_absolute(target + ".part", target)
	return target


## Uploads a recording, waits for the result and returns the path of the scan or "".
func compute(folder: String, backend: String) -> String:
	var files := PackedStringArray()
	for sub: String in ["images", "depth"]:
		for f in DirAccess.get_files_at(folder.path_join(sub)):
			files.push_back(sub + "/" + f)
	files.push_back("frames.jsonl") # last: its presence marks the upload as complete
	# Sent as it is: parsing would turn the version number 1 into 1.0, which the PC refuses.
	var reply := await _send(HTTPClient.METHOD_POST, "/api/recordings?files=%d" % files.size(),
			FileAccess.get_file_as_bytes(folder.path_join("session.json")))
	var made: Variant = JSON.parse_string(reply.get_string_from_utf8()) if not reply.is_empty() else null
	if not made is Dictionary:
		return ""
	var base := "/api/recordings/%s" % made.id
	for i in files.size():
		progress.emit("Übertrage %d von %d" % [i + 1, files.size()], float(i) / files.size())
		for attempt in 3:
			await _send(HTTPClient.METHOD_PUT, base + "/files/" + files[i],
					FileAccess.get_file_as_bytes(folder.path_join(files[i])))
			if error == "":
				break
		if error != "":
			return ""
	if await call_json(HTTPClient.METHOD_POST, base + "/job", { "backend": backend }) == null:
		return ""
	var misses := 0
	while true:
		await get_tree().create_timer(2.0).timeout
		var s: Variant = await call_json(HTTPClient.METHOD_GET, base + "/job")
		if not s is Dictionary:
			misses += 1 # a short WLAN gap must not throw the scan away
			if misses > 15:
				return ""
			continue
		misses = 0
		match s.state:
			"done":
				return await fetch(made.id)
			"failed", "cancelled":
				error = "Berechnung fehlgeschlagen: " + s.message
				return ""
			_:
				var share: float = s.progress
				if s.state == "queued":
					progress.emit("Wartet, bis der PC mit einer anderen Berechnung fertig ist", -1.0)
				elif share > 0.0:
					progress.emit("Der PC rechnet: %d %%" % int(share * 100.0), share)
				else:
					progress.emit("Der PC rechnet", -1.0)
	return ""
