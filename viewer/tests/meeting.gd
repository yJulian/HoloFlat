extends Node
## Two people meet in a scan, one with the headset app and one made up, over a running PC program:
## godot --path viewer res://tests/meeting.tscn -- --headset-ui --server <url> --code <pairing code> [--out <folder>]
## The PC needs at least one scan.

const MAIN := preload("res://main.tscn")

var main: Node
var other := PcMeeting.new() # the second person
var head := Transform3D.IDENTITY
var failed := false


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func _ready() -> void:
	parts()
	var args := OS.get_cmdline_user_args()
	var server := args[args.find("--server") + 1]
	main = MAIN.instantiate()
	add_child(main)
	await until(func() -> bool: return not main.link._finding and main.ui.is_open()) # the search at the start
	var link: PcLink = main.link
	link.url = server
	link._lan = server
	link.port = server.get_slice(":", 2).to_int()
	check(await link.pair(args[args.find("--code") + 1]), "paired")
	var scans: Array = await link.list_scans()
	var scan: Dictionary = scans[-1]

	# The host opens the meeting from the menu of the scan.
	main.pc.open_remote(scan.id, scan.title)
	await until(func() -> bool: return main.cloud != null and not main.ui.is_open())
	main.scan_menu()
	await click("Meet here")
	if DirectMeeting.is_possible():
		await click("Over the PC")
	await until(func() -> bool: return main.meetings.meeting != null and main.meetings.meeting.people == 1)
	check(find_text("You are alone so far") != null and find_text("Code") != null, "the meeting is open and shows its code")
	await shot("alone")
	var code: String = main.meetings.meeting.code

	# The guest knows nothing but the code.
	var guest := PcLink.new()
	add_child(guest)
	guest.url = server
	guest.key = "of another PC"
	check(await guest.join("nobody") == null and guest.error.contains("no meeting with this code"), "a wrong code: " + guest.error)
	var invitation: Variant = await guest.join(code)
	check(invitation is Dictionary and invitation.scan == scan.id, "the code leads to the scan")
	var file := PcLink.scan_file(scan.id)
	DirAccess.remove_absolute(file)
	var steps := []
	guest.progress.connect(func(_t: String, f: float) -> void: steps.push_back(f))
	check(await guest.fetch_for(invitation) == file and FileAccess.file_exists(file), "it comes along: " + guest.error)
	steps.clear()
	check(await guest.fetch_for(invitation) == file and steps.is_empty(), "and only once")
	var alone: Transform3D = main.camera.global_transform
	head = Transform3D(alone.basis.rotated(Vector3.UP, PI), alone * Vector3(0.1, -0.05, -1.3))
	invitation.url = server
	add_child(other)
	other.join(invitation, { "color": Color("ff6b6b"), "name": "Ada" }, func() -> Transform3D: return head)
	await until(func() -> bool: return main.meetings.meeting.people == 2 and other.people == 2)
	check(find_text("With Ada") != null, "the menu tells who came")
	await shot("together")
	check(not main.meetings.meeting.is_visible_in_tree(), "where the real room is, there are no eggs")
	await click("Back to the scan")

	var egg: Egg = main.meetings.meeting._eggs.values()[0]
	await until(func() -> bool: return egg.visible)
	await wait(0.5)
	check(egg.is_visible_in_tree() and egg.global_position.distance_to(head.origin) < 0.01, "the egg is where the other head is")
	check(egg.color.is_equal_approx(Color("ff6b6b")) and egg.title == "Ada", "in the colour and with the name they chose")
	await shot("egg")
	var still := egg.global_position
	head.origin += Vector3(0.3, 0, 0)
	await wait(0.6)
	check(egg.global_position.distance_to(still) > 0.28, "and goes along")
	var mine: Egg = other._eggs.values()[0]
	check(mine.global_position.distance_to(main.camera.global_position) < 0.01, "the other one sees the own head")

	# Speaking. The piece of sound is as long as one from the microphone.
	check(egg.voice < 0.02, "a silent egg keeps its shape")
	var most := 0.0
	for i in 40:
		other.voice.hear(tone(0.3, i))
		await wait(0.04)
		most = maxf(most, egg.voice)
		if i == 25:
			await shot("speaking")
	check(most > 0.4, "the voice bends it: %.2f" % most)
	await until(func() -> bool: return egg.voice < 0.03)
	check(egg.voice < 0.03, "and then it calms down")
	other.voice.muted = true
	for i in 10:
		other.voice.hear(tone(0.3, i))
		await wait(0.04)
	check(egg.voice < 0.03, "nothing is heard of somebody who is muted")

	# Leaving, a broken connection, and the end.
	main.meetings.meeting._socket.close()
	await until(func() -> bool: return main.meetings.meeting.people == 0)
	await until(func() -> bool: return main.meetings.meeting.people == 2)
	check(main.meetings.meeting.people == 2, "a broken connection comes back")
	other.leave()
	await until(func() -> bool: return main.meetings.meeting.people == 1)
	check(main.meetings.meeting._eggs.is_empty(), "whoever leaves is gone")
	main.meetings.meeting._key = "old"
	main.meetings.meeting._socket.close()
	await until(func() -> bool: return main.meetings.meeting == null)
	await wait(0.1)
	check(find_text("This meeting is over.") != null, "the end is told")

	# The pages before.
	var before := Meeting.me()
	main.meetings.meet_page()
	await wait(0.3)
	await shot("meet")
	await click("Change the name")
	for i in 12:
		await click("erase")
	for c in "BO B":
		await click("Space" if c == " " else c)
	await shot("name")
	await click("Save")
	check(Meeting.me().name == "Bo B", "the name is kept: " + Meeting.me().name)
	await click("Enter the code of a meeting")
	for c in "000000":
		await click(c)
	await click("Join")
	await until(func() -> bool: return find_text("Enter again") != null)
	check(find_text("There is no meeting with this code") != null, "a wrong code can be entered again")
	await shot("wrong_code")
	main.meetings.join_page()
	for c in code:
		await click(c)
	await click("Join")
	await until(func() -> bool: return main.meetings.meeting != null and main.meetings.meeting.people == 1)
	check(main.meetings.meeting != null and not main.ui.is_open(), "the right one leads into the scan")
	Meeting.set_me("name", before.name)
	get_tree().quit(int(failed))


## What needs no PC.
func parts() -> void:
	var t := Transform3D(Basis.from_euler(Vector3(0.4, -2.0, 0.1)), Vector3(12.5, 1.61, -3.25))
	var back: Transform3D = Meeting.unpack(Meeting.pack(t))
	check(back.origin.is_equal_approx(t.origin) and back.basis.z.distance_to(t.basis.z) < 0.001, "a pose survives")
	var broken := Meeting.pack(t)
	broken.encode_float(4, NAN)
	check(Meeting.unpack(broken) == null and Meeting.unpack(PackedByteArray([1, 2])) == null, "nonsense is no pose")
	for rate: float in [44100.0, 48000.0]:
		var there := Voice.unpack(Voice.pack(tone(0.3, 0, rate)))
		check(there.size() == Voice.PACKET and absf(Voice.loudness(there) - 0.3 / sqrt(2.0)) < 0.02, "sound survives from %d per second" % rate)
	var voice := Voice.new()
	var count := [0]
	voice.said.connect(func(_p: PackedByteArray) -> void: count[0] += 1)
	for i in 50:
		voice.hear(tone(0.002, i))
	check(count[0] == 0, "silence is not sent")
	voice.hear(tone(0.2, 0))
	check(count[0] == 2, "a word is, with the moment before it")
	for i in 50:
		voice.hear(tone(0.002, i))
	check(count[0] == 1 + Voice.GO_ON, "and the moment after it: %d" % count[0])
	voice.free()


func tone(height: float, piece: int, rate := 48000.0) -> PackedVector2Array:
	var samples := PackedVector2Array()
	var n := int(rate * Voice.SECONDS)
	for i in n:
		var s := sin((piece * n + i) * TAU * 200.0 / rate) * height
		samples.push_back(Vector2(s, s))
	return samples


func wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func until(done: Callable) -> void:
	var t := Time.get_ticks_msec()
	while not done.call() and Time.get_ticks_msec() - t < 15000:
		await get_tree().process_frame


func find_text(text: String) -> Control:
	for c: Control in main.ui._frame.find_children("*", "Control", true, false):
		if (c is Label or c is Button) and c.is_visible_in_tree() and c.text.contains(text):
			return c
	return null


func click(text: String) -> void:
	var found: Array[Button] = []
	var look := func() -> bool:
		for c: Button in main.ui._frame.find_children("*", "Button", true, false):
			var erase: bool = text == "erase" and c.icon != null and c.icon.resource_path.ends_with("erase.svg")
			if c.is_visible_in_tree() and not c.disabled and (c.text == text or erase):
				found.push_back(c)
		return not found.is_empty()
	await get_tree().process_frame
	await until(look)
	if found.is_empty():
		check(false, "button \"%s\" is missing" % text)
		return
	found[-1].pressed.emit()
	await get_tree().process_frame


func shot(name_: String) -> void:
	var args := OS.get_cmdline_user_args()
	if not args.has("--out"):
		return
	for i in 4:
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(args[args.find("--out") + 1].path_join(name_ + ".png"))
