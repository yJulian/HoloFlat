class_name RecordingPages
extends Node
## Everything about recordings: making one, the list of them, and having one computed.

const ENOUGH_SHARE := 0.5 # of what was seen; two minutes in a living room gave 0.6
const PERMISSIONS: Array[String] = ["horizonos.permission.HEADSET_CAMERA", "com.oculus.permission.USE_SCENE"]

var main: Main
var _scan_origin := Transform3D.IDENTITY
var _computing := false


func _init(main_: Main) -> void:
	main = main_


func recording_card(r: Dictionary) -> Array:
	return [Library.nice_title(r.title), "%d photos, %s" % [r.photos, "computed" if r.computed else "not computed"],
			recording_page.bind(r), r.photo, "film"]


## Recordings stay on the headset, so a missing PC never costs one.
func recordings() -> Array:
	var list := []
	for d in DirAccess.get_directories_at("user://recordings"):
		var folder := "user://recordings/" + d
		var s: Variant = JSON.parse_string(FileAccess.get_file_as_string(folder + "/session.json"))
		var photos := DirAccess.get_files_at(folder + "/images")
		if s is Dictionary and not photos.is_empty():
			var stamp := d.left(13) + d.substr(13).replace("-", ":") # folders cannot have a colon in the name
			list.push_front({ "folder": folder, "title": s.title, "photos": photos.size(), "created": Library.utc(stamp),
					"photo": folder + "/images/" + _preview(photos),
					"computed": FileAccess.file_exists(folder + "/computed") })
	return list


## A photo from the middle, if possible one that both cameras took.
static func _preview(photos: PackedStringArray) -> String:
	for i in photos.size():
		var name_ := photos[(photos.size() / 2 + i) % photos.size()]
		if photos.has(StereoPhoto.other(name_)):
			return name_
	return photos[photos.size() / 2]


func recordings_page() -> void:
	main.ui.show_grid("recordings", recordings().map(recording_card), ["No recording on this %s yet." % main.ui.device, "Record a room", guide_page])


func recording_page(r: Dictionary) -> void:
	var delete := func() -> void:
		main.ui.show_message("Delete recording?", "%s will be deleted from the %s for good." % [Library.nice_title(r.title), main.ui.device], [
			["Keep", recordings_page],
			["Delete for good", func() -> void:
				delete_recording(r.folder)
				recordings_page()]], recordings_page, "trash")
	var buttons := [["Compute on the PC", compute.bind(r.folder)], ["Delete", delete]]
	if main.in_window and main.ui.window_stereo == null: # an older system shows both eyes the same here
		buttons.insert(1, ["View in 3D", main.switch_to.bind(true, { "do": "look", "folder": r.folder })])
	main.ui.show_message(Library.nice_title(r.title), _about(r), buttons, recordings_page, "", r.photo)
	main.ui.select("recordings")


static func _about(r: Dictionary) -> String:
	return "%d photos, %s" % [r.photos, "already computed" if r.computed else "not computed yet"]


## Shows the photo of a recording in the room, where each eye can get its own.
func preview_page(folder: String) -> void:
	var back := main.switch_to.bind(false, { "do": "recordings", "folder": folder })
	for r: Dictionary in recordings():
		if r.folder == folder:
			main.set_passthrough(true)
			main.ui.show_message(Library.nice_title(r.title), _about(r), [["Compute on the PC", compute.bind(folder)], ["Close", back]], back, "", r.photo)
			main.ui.select("")
			main.ui.open(main.camera.global_transform)


func delete_recording(folder: String) -> void:
	for sub: String in ["/images", "/depth", ""]:
		for f in DirAccess.get_files_at(folder + sub):
			DirAccess.remove_absolute(folder + sub + "/" + f)
		DirAccess.remove_absolute(folder + sub)


## What makes a good recording, before the room opens.
func guide_page() -> void:
	main.ui.show_guide([
			["walk", "Walk slowly", "Photos are taken on their own. Take 1 to 2 minutes for a room."],
			["angles", "Several angles", "Look at things from two or three places. Turning on the spot is not enough."],
			["light", "Turn on the lights", "Bright rooms give sharper photos."]], [
			[QuestUi.BAD, "Red: photographed only once"],
			[QuestUi.WARN, "Yellow: needs a look from another side"],
			[QuestUi.ACCENT, "Gone: finished"]],
			[["Start", start_recording]], main.main_menu, Phone.NOTE if main.phone else "")


func start_recording() -> void:
	if main.phone:
		var problem := await main.phone.prepare_recording()
		if problem != "":
			main.notice(problem)
		else:
			main.pc.with_pc(record.bind(true), record.bind(false))
		return
	for p in PERMISSIONS:
		if not OS.get_granted_permissions().has(p):
			OS.request_permission(p)
			var r: Array = await get_tree().on_request_permissions_result
			if not r[1]:
				main.notice("The headset cannot record without access to the cameras and spatial data.")
				return
	main.pc.with_pc(record.bind(true), record.bind(false))


## With a PC the photos are sent while recording, so there is no long upload at the end.
func record(with_live: bool) -> void:
	if await main.switch_to(true, { "do": "record", "live": with_live }):
		return
	main.set_passthrough(true)
	_scan_origin = main.origin.transform
	main.origin.transform = Transform3D.IDENTITY
	if not main.recorder.start():
		main.origin.transform = _scan_origin
		return
	_hide_scan(true)
	if with_live:
		main.live.start(main.recorder.folder)
	main.ui.close()


## On a phone nothing else does it, as there is no room to be seen behind.
func _hide_scan(on: bool) -> void:
	if main.phone and main.cloud:
		main.cloud.visible = not on
	if main.phone and main.meetings.meeting:
		main.meetings.meeting.visible = not on


func finish() -> void:
	var share: float = main.recorder.coverage.share()
	if main.recorder.images < 10: # never gives a scan
		_ask_to_go_on("Not enough photos yet", "%d photos so far. A scan needs 1 to 2 minutes of walking through the room." % main.recorder.images,
				["Discard", _discard_recording])
	elif main.recorder.depths > 0 and share < ENOUGH_SHARE:
		_ask_to_go_on("Only %d%% finished" % int(share * 100.0),
				"The scan will be blurred where dots are left. Look at them from two or three places.", ["Finish anyway", finish_now])
	else:
		finish_now()


func finish_now() -> void:
	var share: float = main.recorder.coverage.share()
	await _end_recording()
	# What is not on the PC yet is sent when the scan is computed.
	recorded_page(main.recorder.folder, main.recorder.images, share if main.recorder.depths > 0 else -1.0)


func _ask_to_go_on(title: String, text: String, otherwise: Array) -> void:
	main.recorder.pause(true)
	if main.hud:
		main.hud.visible = false
	main.ui.show_message(title, text, [["Keep recording", go_on], otherwise], go_on, "film")
	main.ui.select("")
	main.ui.open(main.camera.global_transform)


func go_on() -> void:
	main.recorder.pause(false)
	main.ui.close()


func _discard_recording() -> void:
	await _end_recording()
	main.live.discard(main.recorder.folder)
	delete_recording(main.recorder.folder)
	main.main_menu()


func _end_recording() -> void:
	if main.hud:
		main.hud.visible = false
	main.ui.show_progress("One moment", "Saving the last photos")
	main.ui.select("")
	main.ui.open(main.camera.global_transform)
	await main.recorder.stop()
	main.live.finish()
	main.origin.transform = _scan_origin
	_hide_scan(false)
	main.ui.place(main.camera.global_transform)


## `share` is below 0 if there was no depth to tell.
func recorded_page(folder: String, photos: int, share: float) -> void:
	var photo := ""
	for r: Dictionary in recordings():
		if r.folder == folder:
			photo = r.photo
	var text := "%d photos, %d%% of what was seen is finished" % [photos, int(share * 100.0)]
	if share < 0.0:
		text = "%d photos, but no depth data. The scan will be worse than usual." % photos
	if main.recorder.is_dark():
		text += "\nIt was quite dark. More light makes the next scan better."
	main.ui.show_message("Recording finished", text, [
		["Compute on the PC", compute.bind(folder)], ["Record again", start_recording], ["Later", main.main_menu]], main.main_menu, "", photo)
	main.ui.select("" if main.hybrid else "recordings") # the other pages are in the window


func compute(folder: String) -> void:
	if _computing:
		main.notice("A transfer or computation is already running.")
		return
	if await main.switch_to(false, { "do": "compute", "folder": folder }): # takes long, so other apps can be used beside it
		return
	main.pc.with_pc(_compute_now.bind(folder))


func _compute_now(folder: String) -> void:
	_computing = true
	var page := main.ui.show_progress("Compute scan", "Preparing", [["Continue in background", main.main_menu]])
	main.ui.select("recordings")
	var show := func(text: String, fraction: float) -> void:
		if page == main.ui.page:
			main.ui.set_progress(text, fraction)
	main.link.progress.connect(show)
	show.call("Sending the last photos", -1.0)
	await main.live.settle(folder)
	var path := ""
	var problem := ""
	var backends: Variant = await main.link.call_json(HTTPClient.METHOD_GET, "/api/backends")
	if backends is Array:
		# The preview is always there; prefer anything better that works on this PC.
		var choice := "preview"
		for b: Dictionary in backends:
			if b.available and b.id != "preview":
				choice = b.id
				break
		path = await main.link.compute(folder, choice)
	if path == "":
		problem = main.link.error
	else:
		FileAccess.open(folder + "/computed", FileAccess.WRITE).close()
	main.link.progress.disconnect(show)
	_computing = false
	# Someone who went on to do something else finds the scan in the list instead.
	if page != main.ui.page:
		return
	if path == "":
		main.notice(problem)
	elif main.in_window or main.phone: # the person may be doing something else beside it
		main.ui.show_message("The scan is ready", "Look around in it." if main.phone else "Step into it in full size.", [["Open the scan", main.open.bind(path)], ["Later", main.main_menu]], main.main_menu, "cube")
	else:
		main.open(path)
