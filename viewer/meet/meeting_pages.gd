class_name MeetingPages
extends Node
## Meeting others in a scan: the pages for it, the ways in and out, and the meeting that runs.

const MICROPHONE := "android.permission.RECORD_AUDIO"
const PC_CODE: Array[int] = [6, 12] # digits of a meeting over the PC, and over a server for several people

var main: Main
var meeting: Meeting # with others in the scan that is open
var _meeting_page := -1 # the menu that shows who is there
var _door_page := -1 # the one that asks whether somebody may come in


func _init(main_: Main) -> void:
	main = main_


func meet_page() -> void:
	var others := _to_server(meet_page, meet_page) if DirectMeeting.is_possible() else []
	main.ui.show_meet(Meeting.me(), Meeting.COLORS, func(c: Color) -> void: Meeting.set_me("color", c), name_page, join_page, others)


func name_page() -> void:
	main.ui.show_letters("Your name", "It hangs above your egg, where the others can see it.", Meeting.me().name, 12, "Save", func(t: String) -> void:
		Meeting.set_me("name", t)
		meet_page(), meet_page)


func join_page() -> void:
	var lengths := PC_CODE + ([DirectMeeting.code_length()] as Array[int] if DirectMeeting.is_possible() else [] as Array[int])
	main.ui.show_keypad("Join a meeting", "Enter the code. Whoever opened the meeting can see it.", "", lengths.max(), false, "Join",
			func(t: String) -> bool: return lengths.has(t.length()), _join, meet_page)


## The length of the code tells which way it is. Whoever has one needs no pairing.
func _join(code: String) -> void:
	if PC_CODE.has(code.length()):
		main.pc.with_pc(_join_now.bind(code), Callable(), false)
	else:
		_knock(code)


## Over the internet. The scan is fetched here, and the room then takes the place in the meeting over.
func _knock(code: String) -> void:
	if DirectMeeting.server() == "":
		server_page(_knock.bind(code), join_page)
		return
	var page := main.ui.show_progress("Join a meeting", "Connecting to the meeting server", [["Cancel", meet_page]])
	var way := DirectMeeting.new()
	var end := { "path": "", "why": "" }
	var show := func(text: String, fraction: float) -> void:
		if page == main.ui.page:
			main.ui.set_progress(text, fraction)
	way.waiting.connect(show.bind("Waiting for somebody to let you in", -1.0))
	way.progress.connect(show)
	way.fetched.connect(func(path: String) -> void: end.path = path)
	way.over.connect(func(why: String) -> void: end.why = why)
	main.add_child(way)
	way.knock(DirectMeeting.server(), code, Meeting.me())
	while page == main.ui.page and end.path == "" and end.why == "":
		await get_tree().process_frame
	if page != main.ui.page:
		way.leave()
	elif end.why != "":
		way.queue_free()
		main.ui.show_message("Not joined", end.why, [["Enter again", join_page]] + _to_server(_knock.bind(code), join_page), meet_page, "people")
	else:
		var invitation := way.hand_over()
		way.queue_free()
		meet(end.path, invitation)


## The button for the page below, unless the app only knows its own server.
func _to_server(then: Callable, back: Callable) -> Array:
	return [] if DirectMeeting.has_own_server() else [["Meeting server", server_page.bind(then, back)]]


## Where people find each other over the internet. Everybody types it in once.
func server_page(then: Callable, back: Callable) -> void:
	main.ui.show_letters("Meeting server", "The address that all of you use, for example meet.example.org.", DirectMeeting.server(), 50, "Next",
			func(t: String) -> void:
				if t == "":
					return
				if t != DirectMeeting.server():
					Meeting.set_me("password", null)
				Meeting.set_me("server", t)
				then.call(), back, true)


func password_page(then: Callable, back: Callable) -> void:
	main.ui.show_letters("Password", "Whoever opens meetings on %s needs it. Guests do not." % DirectMeeting.server(), "", 40, "Next",
			func(t: String) -> void:
				Meeting.set_me("password", t)
				then.call(), back, true, true)


func _join_now(code: String) -> void:
	var page := main.ui.show_progress("Join a meeting", "Looking for the meeting")
	var invitation: Variant = await main.link.join(code)
	if page != main.ui.page:
		return
	if not invitation is Dictionary:
		main.ui.show_message("Not joined", main.link.error, [["Enter again", join_page],
				["Other IP address", main.pc.address_page.bind(_join.bind(code), Callable(), false)]], meet_page, "people")
		return
	var show := func(text: String, fraction: float) -> void:
		if page == main.ui.page:
			main.ui.set_progress(text, fraction)
	main.link.progress.connect(show)
	var path := await main.link.fetch_for(invitation)
	main.link.progress.disconnect(show)
	if page != main.ui.page:
		return
	if path == "":
		main.notice(main.link.error)
	else:
		meet(path, invitation)


func join_from_desktop(server: String, code: String) -> void:
	main.show_message("Joining the meeting …")
	main.link.url = server
	var invitation: Variant = await main.link.join(code)
	var path := await main.link.fetch_for(invitation) if invitation is Dictionary else ""
	if path == "":
		main.fail(main.link.error)
	else:
		meet(path, invitation)


func meet(path: String, invitation: Dictionary) -> void:
	if await main.switch_to(true, { "do": "meet", "path": path, "meeting": invitation }):
		return
	await main.open(path)
	if main.cloud and main.scan_path == path:
		_enter(invitation)


func open_meeting() -> void:
	if not DirectMeeting.is_possible():
		_open_over_pc()
		return
	main.ui.show_message("Meet here", "Over the internet, the devices connect directly and yours sends the scan.\nIn the same network, all of that can go over your PC.", [
			["Over the internet", _open_direct], ["Over the PC", _open_over_pc]], main.scan_menu, "people")


func _open_direct() -> void:
	var server := DirectMeeting.server()
	if server == "":
		server_page(_open_direct, open_meeting)
	elif Meeting.setting("password", null) == null and not DirectMeeting.has_own_server():
		password_page(_open_direct, open_meeting)
	else:
		_enter({ "server": server })
		main.scan_menu()


## The PC must have the scan, because the others get it from there.
func _open_over_pc() -> void:
	main.pc.with_pc(func() -> void:
		var page := main.ui.show_progress("Meet here", "Opening the meeting")
		var invitation: Variant = await main.link.call_json(HTTPClient.METHOD_POST, "/api/meetings", { "scan": main.scan_path.get_file().get_basename() })
		if page != main.ui.page:
			return
		if invitation is Dictionary:
			_enter(invitation)
			main.scan_menu()
		else:
			main.notice("This scan is not on the PC, so the others cannot get it." if main.link.status == 404 else main.link.error))


## `invitation` comes from the PC, or from DirectMeeting.hand_over(), or has only the server for a new meeting.
func _enter(invitation: Dictionary) -> void:
	leave()
	var direct := invitation.has("server")
	var head := func() -> Transform3D: return main.camera.global_transform
	meeting = DirectMeeting.new() if direct else PcMeeting.new()
	main.add_child(meeting)
	meeting.visible = not main.passthrough
	meeting.entered.connect(_stand_apart)
	meeting.changed.connect(func() -> void:
		if main.ui and main.ui.is_open() and main.ui.page == _meeting_page:
			show_meeting())
	meeting.over.connect(_on_meeting_over)
	if not direct:
		invitation.url = main.link.url
		(meeting as PcMeeting).join(invitation, Meeting.me(), head)
	else:
		var way := meeting as DirectMeeting
		way.knocks_changed.connect(_look_at_door)
		if invitation.has("token"):
			way.back(invitation, Meeting.me(), head, main.scan_path)
		else:
			way.open(invitation.server, str(Meeting.setting("password", "")), Meeting.me(), head, main.scan_path)
	_ask_for_microphone(meeting)


func _on_meeting_over(why: String) -> void:
	var never_open := meeting is DirectMeeting and meeting.code == ""
	leave()
	if main.ui == null:
		main.desktop.ui.tell(why)
	elif never_open:
		main.set_passthrough(true)
		var ways := [["Try again", _open_direct]]
		if not DirectMeeting.has_own_server():
			ways.push_back(["Change the server", func() -> void:
				Meeting.set_me("password", null)
				server_page(_open_direct, main.scan_menu)])
		main.ui.show_message("No meeting", why, ways, main.scan_menu, "people")
		main.ui.open(main.camera.global_transform)
	else:
		main.notice(why)


## Somebody wants to come in. The scan stays visible meanwhile.
func _look_at_door() -> void:
	var way := meeting as DirectMeeting
	if way.knocking.is_empty():
		if main.ui and main.ui.is_open() and main.ui.page == _door_page:
			if main.passthrough:
				show_meeting() # its menu was open before
			else:
				main.ui.close()
		return
	var guest := way.knocking[0]
	if main.ui == null:
		main.desktop.ui.tell("%s wants to come in" % guest.name, 60.0, false, "Let in", way.answer.bind(guest, true))
		return
	_door_page = main.ui.show_message("%s is at the door" % guest.name, "Whoever comes in sees this scan and gets a copy of it.", [
			["Let in", way.answer.bind(guest, true)], ["Turn away", way.answer.bind(guest, false)]], Callable(), "people")
	main.ui.select("")
	main.ui.open(main.camera.global_transform)


func leave() -> void:
	if meeting:
		meeting.leave()
		meeting = null


## Only the headset speaks. On a PC and a phone the loudspeakers would send everybody their own voice back.
func _ask_for_microphone(for_: Meeting) -> void:
	if not OS.has_feature("android") or main.phone:
		return
	if not OS.get_granted_permissions().has(MICROPHONE):
		OS.request_permission(MICROPHONE)
		await get_tree().on_request_permissions_result
	if is_instance_valid(for_) and OS.get_granted_permissions().has(MICROPHONE):
		for_.voice.listen()
		for_.changed.emit()


## Everybody starts at the same spot of the scan, so whoever comes later steps aside.
func _stand_apart(place: int) -> void:
	if place < 2:
		return
	var aside := Vector3.RIGHT.rotated(Vector3.UP, main.camera.global_rotation.y) * 0.8 * (place / 2) * (1 if place % 2 == 0 else -1)
	var spot: Variant = main.teleport.nearest(main.camera.global_position + aside, 1.5)
	if spot == null:
		return
	if main.desktop:
		main.desktop.controls.go_to(spot)
	elif main.phone:
		main.phone.touch.go_to(spot)
	else:
		main.stand_at(spot)


## Takes the place of the menu of the scan. It also comes again when somebody arrives or leaves.
func show_meeting() -> void:
	var direct := meeting as DirectMeeting
	if direct and not direct.knocking.is_empty():
		_look_at_door()
		return
	var who := "Connecting to the meeting server" if direct else "Connecting to the PC"
	if meeting.people > 0:
		who = "You are alone so far" if meeting.people == 1 else "With %s" % ", ".join(meeting.names())
		if direct and not direct.missing().is_empty():
			who += ".\nStill connecting to %s" % ", ".join(direct.missing())
	var voice := meeting.voice
	var sound := "You can hear the others. On a phone they cannot hear you." if main.phone else "The others cannot hear you, because the app may not use the microphone."
	if voice.can_hear():
		sound = "Your microphone is off." if voice.muted else "The others can hear you."
	var buttons := [["Back to the scan", main.resume_scan], ["Back to the start", func() -> void:
		main.to_start()
		main.resume_scan()], ["Settings", main.detail_page]]
	if voice.can_hear():
		buttons.push_back(["Speak again" if voice.muted else "Mute me", func() -> void:
			voice.muted = not voice.muted
			show_meeting()])
	buttons.push_back(["Leave the meeting", func() -> void:
		leave()
		main.scan_menu()])
	var title := "Code  " + Meeting.readable(meeting.code) if meeting.code != "" else "Meet here"
	_meeting_page = main.ui.show_message(title, who + ".\n" + sound, buttons, main.resume_scan, "people")
	main.ui.select("")
	main.ui.open(main.camera.global_transform)
