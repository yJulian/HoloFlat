extends "res://tests/meeting.gd"
## Three people meet over the internet way, one with the headset app and two made up. Needs crates/holo-meet running and
## the WebRTC plugin in addons/webrtc_native:
## godot --path viewer res://tests/direct.tscn -- --headset-ui [--relay] --at <ip:port> --password <password> --scan <file> [--out <folder>]
## With --relay only connections over the TURN server are allowed. With --key <app.json> instead of --at and --password, the
## app is one that was built for this server.

var at := ""


## Forgets every way but the one over TURN.
class Relayed:
	extends DirectMeeting

	func _signal_to(what: Dictionary, id: int) -> void:
		if not what.has("candidate") or str(what.candidate).contains("typ relay"):
			super(what, id)

	func _read_signal(id: int, what: Dictionary) -> void:
		if not what.has("candidate") or str(what.candidate).contains("typ relay"):
			super(id, what)


func person(relay: bool) -> DirectMeeting:
	var p: DirectMeeting = Relayed.new() if relay else DirectMeeting.new()
	add_child(p)
	return p


func type(text: String) -> void:
	var big := false
	for c in text:
		if c.to_lower() != c.to_upper() and big != (c == c.to_upper()):
			await click("abc" if big else "ABC")
			big = not big
		await click(c)


## Another app, like the one from GitHub, does not get into a server that wants a key.
func with_key(path: String) -> void:
	at = JSON.parse_string(FileAccess.get_file_as_string(path)).server
	var why := [""]
	var stranger := person(false)
	stranger.over.connect(func(w: String) -> void: why[0] = w)
	stranger.open(at, "", { "name": "Eve", "color": Color.RED }, func() -> Transform3D: return Transform3D(), "")
	await until(func() -> bool: return why[0] != "" or stranger.code != "")
	check(why[0].contains("does not answer") and stranger.code == "", "without the key nobody gets in")
	stranger.queue_free()
	DirectMeeting.read_key(path)
	check(DirectMeeting.url_of(at).begins_with("wss://"), "with it, everything is encrypted")


func type_server(password: String) -> void:
	await type(at)
	await shot("direct_server")
	await click("Next")
	await type("Wrong-1aB")
	check(find_text("Wrong-1aB") != null, "a password can have capital letters")
	await shot("direct_password")
	await click("Next")
	await until(func() -> bool: return find_text("password of the meeting server is wrong") != null)
	check(find_text("password of the meeting server is wrong") != null, "a wrong password is told")
	await click("Change the server")
	await click("Next")
	await type(password)
	await click("Next")


func value(name_: String) -> String:
	var args := OS.get_cmdline_user_args()
	return args[args.find(name_) + 1]


func _ready() -> void:
	var keyed := OS.get_cmdline_user_args().has("--key")
	DirectMeeting.read_key("") # not the one of this PC
	if keyed:
		await with_key(value("--key"))
	else:
		at = value("--at")
	var password := "" if keyed else value("--password")
	var relay := OS.get_cmdline_user_args().has("--relay")
	var before := { "server": Meeting.setting("server", null), "password": Meeting.setting("password", null) }
	Meeting.set_me("server", "10.0.0.1:1" if keyed else null) # from an app before, does not count any more
	Meeting.set_me("password", null)
	check(DirectMeeting.is_possible(), "the plugin is there")
	check(DirectMeeting.url_of("meet.example.org") == "wss://meet.example.org/meet" and DirectMeeting.url_of("10.0.0.1:5") == "ws://10.0.0.1:5/meet",
			"addresses are completed")
	main = MAIN.instantiate()
	add_child(main)
	await until(func() -> bool: return not main.link._finding and main.ui.is_open())
	var scan := value("--scan")
	var file := PcLink.scan_file(scan.get_file().get_basename())
	DirAccess.remove_absolute(file)
	main.open(scan)
	await until(func() -> bool: return main.cloud != null and not main.ui.is_open())

	# The host types in the server and its password once.
	main.scan_menu()
	await click("Meet here")
	await shot("direct_choice")
	await click("Over the internet")
	if not keyed:
		await type_server(password)
	await until(func() -> bool: return main.meetings.meeting != null and main.meetings.meeting.people == 1)
	check(main.meetings.meeting != null and main.meetings.meeting.code.length() == (4 if keyed else 9), "the meeting is open")
	var code: String = main.meetings.meeting.code
	await wait(0.2)
	check(find_text("Code  " + Meeting.readable(code)) != null, "and shows its code: " + Meeting.readable(code))
	await shot("direct_open")
	await click("Back to the scan")

	# Knocking.
	var ada := { "name": "Ada", "color": Color("ff6b6b") }
	var why := [""]
	var guest := person(relay)
	guest.over.connect(func(w: String) -> void: why[0] = w)
	guest.knock(at, code, ada)
	await until(func() -> bool: return find_text("Ada is at the door") != null)
	check(find_text("Ada is at the door") != null and main.cloud.visible, "somebody knocks, and the scan stays visible")
	await shot("direct_door")
	await click("Turn away")
	await until(func() -> bool: return why[0] != "")
	check(why[0] == "Nobody let you in." and not main.ui.is_open(), "whoever is turned away stays outside")
	guest.queue_free()

	guest = person(relay)
	var got := [""]
	var steps := []
	guest.fetched.connect(func(p: String) -> void: got[0] = p)
	guest.progress.connect(func(_t: String, f: float) -> void: steps.push_back(f))
	guest.knock(at, code, ada)
	await until(func() -> bool: return not main.meetings.meeting.knocking.is_empty())
	check(steps.is_empty(), "nothing happens while waiting at the door")
	await click("Let in")
	var start := Time.get_ticks_msec()
	await until(func() -> bool: return got[0] != "")
	check(got[0] == file and FileAccess.get_sha256(file) == FileAccess.get_sha256(scan),
			"the scan comes from the host, %.1f MB in %d ms with connecting" % [steps.size() * DirectMeeting.PIECE / 1e6, Time.get_ticks_msec() - start])

	# From the window to the room.
	var place := guest.hand_over()
	guest.queue_free()
	await wait(0.5)
	check(main.meetings.meeting.people == 2, "the others do not notice the way into the room")
	guest = person(relay)
	var alone: Transform3D = main.camera.global_transform
	head = Transform3D(alone.basis.rotated(Vector3.UP, PI), alone * Vector3(0.1, -0.05, -1.3))
	guest.back(JSON.parse_string(JSON.stringify(place)), ada, func() -> Transform3D: return head, file)
	await until(func() -> bool: return main.meetings.meeting._eggs.size() == 1 and main.meetings.meeting._eggs.values()[0].visible)
	var egg: Egg = main.meetings.meeting._eggs.values()[0]
	await wait(0.5)
	check(egg.is_visible_in_tree() and egg.global_position.distance_to(head.origin) < 0.01, "the egg is where the other head is")
	check(egg.title == "Ada" and egg.color.is_equal_approx(ada.color), "with name and colour")
	var most := 0.0
	for i in 40:
		guest.voice.hear(tone(0.3, i))
		await wait(0.04)
		most = maxf(most, egg.voice)
	check(most > 0.4, "the voice arrives: %.2f" % most)
	if relay:
		check(guest._peers.values()[0].is_on(), "all of this over the TURN server")

	# A third one, let in by the host, who already has the scan.
	var third := person(relay)
	got[0] = ""
	third.fetched.connect(func(p: String) -> void: got[0] = p)
	third.knock(at, code, { "name": "Bo", "color": Color("7bd86b") })
	await until(func() -> bool: return not main.meetings.meeting.knocking.is_empty())
	await click("Let in")
	await until(func() -> bool: return got[0] != "")
	check(got[0] == file, "whoever has the scan does not load it again")
	await until(func() -> bool: return guest.people == 3 and guest.missing().is_empty() and third.missing().is_empty())
	check(guest.missing().is_empty() and third.missing().is_empty() and third._peers.size() == 2, "everybody is connected with everybody")

	# Interruptions.
	guest._socket.close()
	await wait(3.0)
	check(guest._socket.get_ready_state() == WebSocketPeer.STATE_OPEN and main.meetings.meeting.missing().is_empty(), "without the server for a moment, all goes on")
	guest._peers[1].link.close()
	await until(func() -> bool: return not guest._peers[1].is_on())
	start = Time.get_ticks_msec()
	while Time.get_ticks_msec() - start < 40000 and not (guest._peers[1].is_on() and main.meetings.meeting.missing().is_empty()):
		await get_tree().process_frame
	check(guest._peers[1].is_on() and main.meetings.meeting.missing().is_empty(), "a broken connection is made again, after %.1f s" % ((Time.get_ticks_msec() - start) / 1000.0))

	# The host goes, the others stay. Then the app comes back as a guest.
	main.scan_menu()
	await wait(0.2)
	check(find_text("With Ada, Bo") != null, "the menu tells who is there")
	await shot("direct_together")
	await click("Leave the meeting")
	await until(func() -> bool: return guest.people == 2)
	check(guest.people == 2 and guest.missing().is_empty(), "the others can stay without the host")
	main.meetings.join_page()
	await type(code)
	await shot("direct_join")
	await click("Join")
	await until(func() -> bool: return not guest.knocking.is_empty())
	await shot("direct_waiting")
	check(guest.knocking.size() == 1, "the app knocks as well")
	if not guest.knocking.is_empty():
		guest.answer(guest.knocking[0], true)
	# Bo is still at the point where the scan is fetched and has none to give.
	await until(func() -> bool: return main.meetings.meeting != null and main.meetings.meeting.people == 3 and main.meetings.meeting.missing().is_empty())
	check(main.meetings.meeting != null and main.meetings.meeting.people == 3 and not main.ui.is_open(), "the app comes in as a guest and stands in the scan, whoever has it")
	third.leave()
	await until(func() -> bool: return main.meetings.meeting.people == 2)
	check(main.meetings.meeting._eggs.size() == 1, "whoever leaves is gone")
	main.meetings.leave()
	guest.leave()
	await wait(0.5)
	main.meetings.join_page()
	await type("0".repeat(code.length()))
	await click("Join")
	await until(func() -> bool: return find_text("Not joined") != null)
	check(find_text("There is no meeting with this code.") != null, "a wrong code can be entered again")
	for k: String in before:
		Meeting.set_me(k, before[k])
	get_tree().quit(int(failed))
