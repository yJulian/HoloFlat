extends Node
## Uses the viewer on the PC like a person, with mouse and keyboard:
## godot --path viewer res://tests/desktop.tscn -- --scans <folder> --settings <new file> --out <folder>
## Saves a picture of every page. Expects at least one scan of a room in the folder. Do not touch the mouse meanwhile.

const MAIN := preload("res://main.tscn")

var main: Node
var desktop: Desktop
var controls: DesktopControls
var folder := ""
var failed := false


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	folder = args[args.find("--out") + 1]
	main = MAIN.instantiate()
	add_child(main)
	desktop = main.desktop
	controls = desktop.controls
	desktop.settings.put("slow_in_background", false) # the window may not be in front
	get_window().grab_focus() # without it the mouse is left alone
	await frames(10)
	await _run()
	get_tree().quit(int(failed))


func _run() -> void:
	check(desktop.ui.is_start_open() and not controls.active, "starts with the list of scans")
	await shot("start_empty_pictures")
	var cards: Array = desktop.ui.find_children("*", "Button", true, false) # nothing is owned by a scene
	cards = cards.filter(func(b: Button) -> bool: return b.has_meta("picture"))
	check(cards.size() == Library.scans(desktop._scans).size() and not cards.is_empty(), "%d cards" % cards.size())
	await click_on(cards[0])
	await until(func() -> bool: return controls.active, 20.0)
	check(controls.active and not desktop.ui.is_start_open(), "a click opens a scan")
	await until(func() -> bool: return main.cloud.is_sorted())
	await wait(0.5)
	check(FileAccess.file_exists(Library.picture_file(desktop._path)), "its picture is kept for the list")
	await shot("walk")
	await looking()
	await zooming()
	await walking()
	await stairs()
	await going()
	await overview()
	await flying()
	await measuring()
	await settings_page()
	await repairing()
	await tap(KEY_TAB)
	await wait(0.5)
	check(not desktop.ui._bars.visible, "Tab hides the controls")
	await tap(KEY_TAB)
	await wait(0.5)
	check(desktop.ui._bars.visible, "and shows them again")
	desktop.pictures = folder.path_join("saved")
	await tap(KEY_P)
	await until(func() -> bool: return not desktop._saving and DirAccess.dir_exists_absolute(desktop.pictures))
	var saved := DirAccess.get_files_at(desktop.pictures)
	var image := Image.load_from_file(desktop.pictures.path_join(saved[-1])) if not saved.is_empty() else null
	check(image != null and image.get_size() == get_window().size and desktop.ui.layer.visible, "P saves a picture")
	await shot("saved")
	await tap(KEY_H)
	await shot("help")
	await tap(KEY_ESCAPE)
	check(not desktop.ui.is_help_open() and controls.active, "Esc closes the help only")
	check(controls.captured, "and the mouse looks around again")
	await tap(KEY_ESCAPE)
	await tap(KEY_ESCAPE)
	check(desktop.ui.is_start_open() and not controls.active, "Esc goes back to the list")
	await wait(0.6)
	await shot("start")
	await tap(KEY_ESCAPE)
	check(not desktop.ui.is_start_open() and controls.active and controls.captured, "and from there to the scan")
	desktop._dropped(PackedStringArray(["photo.jpg"]))
	await shot("wrong_file")
	main.open("no such file.holo")
	await until(func() -> bool: return controls.active, 5.0)
	check(controls.active and main.cloud != null, "a missing file leaves the open scan alone")
	await shot("missing_file")
	await object()


func looking() -> void:
	check(controls.captured and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED, "walking: the mouse looks around at once")
	var before := controls._look
	await mouse_to(_at + Vector2(150, 40))
	check(controls._look.x < before.x and controls._look.y < before.y, "to the right and down")
	await shot("captured")
	await tap(KEY_ESCAPE)
	check(not controls.captured and controls.active and Input.mouse_mode == Input.MOUSE_MODE_VISIBLE, "Esc gives the mouse back")
	before = controls._look
	var eye := controls._eye
	await mouse_to(middle())
	check(controls._look == before, "and then it turns nothing")
	await wait(0.4)
	check(desktop.ui._bars.visible and not controls._marker.visible, "the controls are there again")
	await shot("mouse_free")
	await press_at(MOUSE_BUTTON_LEFT, middle(), true)
	await press_at(MOUSE_BUTTON_LEFT, middle(), false)
	check(controls.captured and controls._eye == eye and not controls.is_moving(), "a click takes it again and goes nowhere")


func zooming() -> void:
	await tap(KEY_R)
	var eye := controls._eye
	var fov: float = main.camera.fov
	check(absf(fov - desktop.settings.of("fov")) < 0.01, "the field of view as in the settings")
	for i in 4:
		await wheel(MOUSE_BUTTON_WHEEL_UP)
	await until(func() -> bool: return not controls.is_moving())
	check(main.camera.fov < fov * 0.6 and controls._eye == eye, "the wheel zooms from %.0f to %.0f degrees" % [fov, main.camera.fov])
	var before := controls._look
	await mouse_to(_at + Vector2(100, 0))
	var usual := 100 * get_window().content_scale_factor * DesktopControls.LOOK
	check(absf(before.x - controls._look.x) < usual * 0.6, "zoomed in, the mouse turns slower")
	await shot("zoom")
	for i in 20:
		await wheel(MOUSE_BUTTON_WHEEL_UP)
	await until(func() -> bool: return not controls.is_moving())
	await shot("zoom_most")
	for i in 20:
		await wheel(MOUSE_BUTTON_WHEEL_DOWN)
	await until(func() -> bool: return not controls.is_moving())
	check(absf(main.camera.fov - fov) < 0.01, "and back, but not further")


## With the mouse free, as everywhere but in walking.
func dragging() -> void:
	var mid := middle()
	var before := controls._look
	var p := main.camera.project_ray_normal(mid) as Vector3
	await drag(MOUSE_BUTTON_LEFT, mid, mid + Vector2(150, 40))
	check(controls._look.x > before.x and controls._look.y > before.y, "dragging left pulls the picture to the right and down")
	var now: Vector2 = main.camera.unproject_position(main.camera.global_position + p)
	check(now.distance_to(mid + Vector2(150, 40)) < 12.0, "the picture stays below the mouse (%.1f pixels off)" % now.distance_to(mid + Vector2(150, 40)))
	before = controls._look
	await drag(MOUSE_BUTTON_RIGHT, mid, mid + Vector2(150, 0))
	check(controls._look.x < before.x, "dragging right turns the head to the right")
	check(Input.mouse_mode == Input.MOUSE_MODE_VISIBLE, "the mouse is free again")
	await tap(KEY_F)
	check(controls.captured, "F: the mouse looks around")
	await tap(KEY_ESCAPE)
	check(not controls.captured and controls.active, "Esc gives it back")


func walking() -> void:
	await tap(KEY_R)
	var start := controls._eye
	var ahead: Vector3 = -main.camera.global_basis.z
	await hold(KEY_W, 0.5)
	var way := controls._eye - start
	check(way.normalized().dot(ahead) > 0.99 and way.length() > 0.4 and way.length() < 1.2, "W walks ahead: %.2f m" % way.length())
	check(absf(controls._eye.y - start.y) < 0.01, "at the same height")
	await wait(0.5)
	check(not controls.is_moving(), "and stops")
	start = controls._eye
	await hold(KEY_Q, 0.4)
	check(controls._eye.y < start.y - 0.2, "Q goes lower")
	var speed: float = desktop.settings.of("speed")
	await wheel(MOUSE_BUTTON_WHEEL_UP, true)
	check(desktop.settings.of("speed") > speed, "Ctrl and wheel walk faster")
	desktop.settings.put("speed", speed)
	await tap(KEY_R)


## Walking over a stair that is only in the floor plan in memory, as if the scan had one.
func stairs() -> void:
	var manifest: Dictionary = controls.file.manifest
	var kept := [controls._eye, controls._look, controls.ground()]
	var at: Vector3 = controls._eye
	var way := signf(controls.file.core().get_center().x - at.x) # towards the middle, so that there is room
	controls._look = Vector2(-PI / 2.0 * way, 0.0) # forward is along x
	var first := floori(at.x / 0.25)
	var cells := []
	for x in range(first - 8, first + 8):
		for z in range(floori(at.z / 0.25) - 4, floori(at.z / 0.25) + 5):
			cells.push_back([(x + 0.5) * 0.25, maxf(0.0, (x - first) * way * 0.1) + controls.ground(), (z + 0.5) * 0.25])
	var stair: Dictionary = manifest.duplicate()
	stair.walkable = cells
	controls.teleport.setup(stair)
	var floor_ := controls.ground()
	await hold(KEY_W, 0.8)
	await wait(0.5)
	var rose: float = controls.ground() - floor_
	check(rose > 0.3, "a stair in the floor plan raises the floor while walking: %.2f m" % rose)
	check(absf(controls._eye.y - controls.ground() - desktop.settings.of("eye_height")) < 0.01, "and the eyes stay at the same height above it")
	controls.teleport.setup(manifest)
	controls._eye = kept[0]
	controls._look = kept[1]
	controls._floor = kept[2]
	await wait(0.3)


func going() -> void:
	controls.look(Vector2(0, -35))
	var free := false
	for i in 12: # until the middle of the picture is where the floor is free
		await frames(2)
		var line := controls.sight(middle())
		free = controls._place_for(line, controls.file.distance_along(line[0], line[1])) != null
		if free:
			break
		controls.look(Vector2(30, 0))
	check(free, "there is a place to go to")
	var ground: Vector3 = controls._place_for(controls.sight(middle()), INF if not free else 100.0)
	var wall: Variant = controls._place_for([ground + Vector3(-2.0, 3.5, 0.0), Vector3.RIGHT], 2.6)
	check(wall != null and wall.distance_to(ground) < 0.3, "a click high up on a wall goes to the floor below it")
	# A gallery that ends 0.6 m before the wall, with ground floor below the wall.
	var plan: Dictionary = controls.file.manifest.duplicate()
	plan.walkable = [[0.125, 2.7, 0.125], [0.875, 0.0, 0.125], [0.125, 0.0, 0.125]]
	var kept := controls.teleport
	controls.teleport = Teleport.new()
	controls.teleport.setup(plan)
	wall = controls._place_for([Vector3(-1.0, 3.5, 0.125), Vector3.RIGHT], 2.475)
	check(wall != null and is_equal_approx(wall.y, 2.7), "and beside a gallery it stays on it")
	controls.teleport = kept
	await wait(0.3) # the ring follows a little later
	await until(func() -> bool: return controls._marker.visible, 2.0)
	check(controls._marker.visible, "a ring shows where a click goes")
	await shot("ring")
	var spot: Vector3 = controls._spot
	await press_at(MOUSE_BUTTON_LEFT, _at, true) # without moving, that would turn the head
	await press_at(MOUSE_BUTTON_LEFT, _at, false)
	await until(func() -> bool: return not controls.is_moving())
	var off := Vector2(controls._eye.x - spot.x, controls._eye.z - spot.z).length()
	check(off < 0.05, "and the click goes there (%.2f m off)" % off)


func overview() -> void:
	var before := controls._eye
	await tap(KEY_3)
	await until(func() -> bool: return not controls.is_moving())
	check(controls._eye.y > controls.top and controls.hidden_above() < INF, "the overview looks from above, without the ceiling")
	check(not controls.captured and Input.mouse_mode == Input.MOUSE_MODE_VISIBLE, "with a free mouse")
	await wait(0.3)
	await shot("overview")
	var size := controls._distance
	await wheel(MOUSE_BUTTON_WHEEL_UP)
	await wait(0.6)
	check(controls._distance < size, "the wheel zooms")
	await tap(KEY_1)
	await until(func() -> bool: return not controls.is_moving())
	check(controls._eye.distance_to(before) < 0.05 and controls.hidden_above() == INF, "and back to the same place")
	check(controls.captured, "where the mouse looks around again")
	await tap(KEY_3)
	await until(func() -> bool: return not controls.is_moving())
	var spot: Vector3 = Vector3(controls.file.manifest.spawn.position[0], controls.ground(), controls.file.manifest.spawn.position[2])
	var at: Vector2 = main.camera.unproject_position(spot)
	await press_at(MOUSE_BUTTON_LEFT, at, true)
	await press_at(MOUSE_BUTTON_LEFT, at, false)
	await until(func() -> bool: return not controls.is_moving())
	check(controls.mode == DesktopControls.WALK and controls._eye.distance_to(spot) < 2.5 and controls.captured, "a click steps into the room")


func flying() -> void:
	await tap(KEY_2)
	await tap(KEY_ESCAPE)
	check(not controls.captured and controls.mode == DesktopControls.FLY, "flying with a free mouse")
	await dragging()
	var start := controls._eye
	await wheel(MOUSE_BUTTON_WHEEL_DOWN)
	await wait(0.7)
	check(absf(start.distance_to(controls._eye) - DesktopControls.STEP) < 0.02, "one notch of the wheel is one step")
	controls.look(Vector2(0, -90))
	controls.look(Vector2(0, 45 - rad_to_deg(controls._look.y))) # 45 degrees up
	var y := controls._eye.y
	await hold(KEY_S, 0.4)
	check(controls._eye.y < y - 0.1, "flying goes where one looks, here back and down")
	await tap(KEY_1)
	await wait(0.8)
	check(absf(controls._eye.y - controls.ground() - desktop.settings.of("eye_height")) < 0.01, "walking brings the feet back to the floor")


func measuring() -> void:
	await tap(KEY_R)
	await tap(KEY_M)
	check(controls.picking and desktop.tape.on and controls.captured, "M measures")
	for i in 2:
		await mouse_to(_at + [Vector2(-150, 40), Vector2(300, 0)][i])
		await frames(2)
		await press_at(MOUSE_BUTTON_LEFT, _at, true)
		await press_at(MOUSE_BUTTON_LEFT, _at, false)
		check(desktop.tape._points.size() == i + 1, "a click, a point")
		var p: Vector2 = main.camera.unproject_position(desktop.tape._points[i])
		check(p.distance_to(middle()) < 2.0, "which lies in the middle of the picture")
	await wait(0.3)
	await shot("measure")
	await tap(KEY_BACKSPACE)
	check(desktop.tape._points.size() == 1, "Backspace takes one back")
	await tap(KEY_ESCAPE)
	check(controls.picking and not controls.captured, "Esc gives the mouse back first")
	await tap(KEY_ESCAPE)
	check(not controls.picking and controls.active and not desktop.ui.is_start_open(), "and then ends it")


func settings_page() -> void:
	desktop._do("settings")
	await wait(0.2)
	check(not controls.captured and Input.mouse_mode == Input.MOUSE_MODE_VISIBLE, "the settings need the mouse")
	await shot("settings")
	for name_: String in Settings.DEFAULTS:
		if name_ != "splats" and not Settings.NOT_ON_PAGE.has(name_) and name_ != "slow_in_background":
			check(desktop.ui._refresh.has(name_), "on the page: " + name_)
	desktop.settings.put("max_fps", 30)
	desktop.settings.put("draw_when_needed", false)
	desktop.settings.put("vsync", false)
	desktop.settings.put("show_fps", true)
	await wait(1.5)
	check(Engine.max_fps == 30 and absi(measured() - 30) <= 3, "limit of 30: %d frames per second" % measured())
	desktop.settings.put("max_fps", 0)
	await wait(1.5)
	print("     without a limit: %d frames per second" % measured())
	check(DisplayServer.window_get_vsync_mode() == DisplayServer.VSYNC_DISABLED, "V-Sync off")
	desktop.settings.put("vsync", true)
	await wait(1.5)
	var hz := DisplayServer.screen_get_refresh_rate()
	check(DisplayServer.window_get_vsync_mode() == DisplayServer.VSYNC_ENABLED and measured() < hz + 5, "V-Sync on: %d frames per second at %.0f Hz" % [measured(), hz])
	desktop.settings.put("draw_when_needed", true)
	await wait(1.5)
	var drawn := Engine.get_frames_drawn()
	await wait(1.0)
	drawn = Engine.get_frames_drawn() - drawn
	check(drawn < 8, "at rest %d pictures per second are drawn" % drawn)
	await shot("at_rest")
	var splats: int = controls.file.positions.size()
	var eye := controls._eye
	desktop.settings.put("splats", 200_000)
	if splats > 200_000:
		await until(func() -> bool: return controls.active and controls.file.positions.size() < splats, 10.0)
		check(controls.file.positions.size() < splats and controls._eye.is_equal_approx(eye), "fewer splats, same place")
	desktop._do("reset")
	check(desktop.settings.of("splats") == 1_000_000 and not desktop.settings.of("show_fps"), "everything as at first")
	desktop.settings.put("slow_in_background", false)
	await until(func() -> bool: return controls.active and controls.file.positions.size() == splats, 10.0)
	desktop._do("settings")
	check(controls.captured, "without them the mouse looks around")
	desktop.settings.put("fullscreen", true)
	await wait(0.8)
	check(get_window().mode == Window.MODE_FULLSCREEN and controls.captured, "full screen, and the mouse still looks around")
	await shot("fullscreen")
	desktop.settings.put("fullscreen", false)
	await wait(0.5)
	check(get_window().mode != Window.MODE_FULLSCREEN, "and back")
	desktop.settings.save()
	check(Settings.new(desktop.settings._file).of("recent") == [desktop._path], "the settings are kept")


func repairing() -> void:
	var line: Array = desktop.ui._switches["fixer"] # switch, row, hint
	var fake := preload("res://tests/fake_fixer.gd").new()
	desktop.fixer.changed.disconnect(desktop._show_fixer)
	desktop.fixer.queue_free()
	desktop.fixer = fake
	desktop.repair.fixer = fake
	fake.changed.connect(desktop._show_fixer)
	desktop.add_child(fake)
	fake.cards = ""
	fake.check()
	await until(func() -> bool: return fake.state != Fixer.CHECKING)
	desktop._do("settings")
	check(line[0].disabled and line[1].modulate.a < 0.6, "Fixer is grey without NVIDIA: " + line[2].text)
	await shot("fixer_impossible")
	if not OS.has_feature("windows"):
		desktop._do("settings")
		return
	fake.cards = "NVIDIA GeForce RTX 5070 Ti, 16303\n"
	fake.there = false
	fake.check()
	await until(func() -> bool: return fake.state == Fixer.MISSING)
	desktop.settings.put("fixer", true)
	check(not desktop.settings.of("fixer") and desktop.ui._message.visible and fake.state == Fixer.MISSING, "Fixer is not loaded without a question")
	await shot("fixer_question")
	desktop.ui.close_message()
	fake.there = true
	fake.check()
	await until(func() -> bool: return fake.state == Fixer.OFF)
	desktop._do("settings")
	await wait(0.6)
	desktop.ui.layer.visible = false
	var before := await screen()
	desktop.settings.put("fixer", true)
	await until(func() -> bool: return desktop.repair.is_done(desktop._view()) and desktop.repair._cover.visible)
	check(desktop.repair._cover.visible, "Fixer repairs while the camera stands still")
	var after := await screen()
	var d := difference(before, after)
	check(d[0] > 0.002 and d[1] < 0.004, "the repair is visible (%.4f), the brightness stays (%.4f)" % d)
	after.save_png(folder.path_join("fixer_repaired.png"))
	await key(KEY_W, true)
	await frames(4)
	check(not desktop.repair._cover.visible, "moving takes it away at once")
	await key(KEY_W, false)
	await until(func() -> bool: return not controls.is_moving() and desktop.repair.is_done(desktop._view()) and desktop.repair._cover.visible)
	check(desktop.repair._cover.visible, "and it comes back at the new place")
	desktop.settings.put("fixer", false)
	await frames(3)
	check(not desktop.repair._cover.visible and fake.state == Fixer.OFF, "switched off")
	desktop.settings.put("fixer", true)
	await until(func() -> bool: return desktop.repair.is_done(desktop._view()) and desktop.repair._cover.visible)
	check(desktop.repair._cover.visible, "and on again without moving")
	fake.works = false
	controls._eye += Vector3(0.1, 0, 0)
	await until(func() -> bool: return fake.state == Fixer.BROKEN and not desktop.settings.of("fixer"))
	check(not desktop.settings.of("fixer") and not desktop.repair._cover.visible, "it switches itself off when Fixer breaks down")
	desktop.ui.layer.visible = true


func screen() -> Image:
	var rests := OS.low_processor_usage_mode
	OS.low_processor_usage_mode = false
	await RenderingServer.frame_post_draw
	OS.low_processor_usage_mode = rests
	return get_viewport().get_texture().get_image()


## How much single pixels differ on average, and how much the whole picture does.
static func difference(a: Image, b: Image) -> Array:
	var each := 0.0
	var all := 0.0
	var n := 0
	for y in range(0, a.get_height(), 5):
		for x in range(0, a.get_width(), 5):
			var v := b.get_pixel(x, y).get_luminance() - a.get_pixel(x, y).get_luminance()
			each += absf(v)
			all += v
			n += 1
	return [each / n, absf(all / n)]


## The same scan as an object without a floor plan, as after an import.
func object() -> void:
	var from := ZIPReader.new()
	from.open(desktop._path)
	var path := folder.path_join("object.holo")
	var to := ZIPPacker.new()
	to.open(path)
	for name_ in from.get_files():
		var data := from.read_file(name_)
		if name_ == "manifest.json":
			var m: Dictionary = JSON.parse_string(data.get_string_from_utf8())
			m.merge({ "kind": "object", "walkable": [], "title": "Object" }, true)
			data = JSON.stringify(m).to_utf8_buffer()
		to.start_file(name_)
		to.write_file(data)
		to.close_file()
	to.close()
	desktop._dropped(PackedStringArray([path]))
	await until(func() -> bool: return controls.active and desktop._path == path, 20.0)
	await until(func() -> bool: return main.cloud.is_sorted())
	check(controls.mode == DesktopControls.OVERVIEW and controls.hidden_above() == INF, "an object is seen from outside, as a whole")
	await shot("object")
	await tap(KEY_1)
	await wait(0.8)
	check(absf(controls._eye.y - controls.ground() - desktop.settings.of("eye_height")) < 0.01, "one can walk around it")
	controls.look(Vector2(0, -40))
	await press_at(MOUSE_BUTTON_LEFT, middle(), true)
	await press_at(MOUSE_BUTTON_LEFT, middle(), false)
	check(not controls._glide.is_empty(), "and go anywhere without a floor plan")
	await until(func() -> bool: return not controls.is_moving())
	desktop.show_start()
	check(desktop.settings.of("recent")[0] == path, "a file from elsewhere is remembered")
	await wait(0.6)
	await shot("start_with_other_files")


func measured() -> int:
	return desktop.ui._stats_text.text.get_slice(" ", 0).to_int()


# --- a person at the PC


func middle() -> Vector2:
	return (get_viewport().get_visible_rect().size / 2.0).round()


func frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame


func wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func until(done: Callable, seconds := 8.0) -> void:
	var t := Time.get_ticks_msec()
	await frames(2)
	while not done.call() and Time.get_ticks_msec() - t < seconds * 1000.0:
		await get_tree().process_frame


func send(e: InputEvent) -> void:
	Input.parse_input_event(e)
	Input.flush_buffered_events()
	await frames(2)


var _at := Vector2.ZERO


func mouse_to(at: Vector2, held := 0) -> void:
	var e := InputEventMouseMotion.new()
	var by := get_window().content_scale_factor
	e.position = at * by
	e.global_position = e.position
	e.relative = (at - _at) * by
	e.screen_relative = e.relative
	e.button_mask = held
	_at = at
	await send(e)


func press_at(button: MouseButton, at: Vector2, down: bool, ctrl := false) -> void:
	await mouse_to(at)
	var e := InputEventMouseButton.new()
	e.button_index = button
	e.pressed = down
	e.factor = 1.0
	e.ctrl_pressed = ctrl
	e.position = at * get_window().content_scale_factor
	e.global_position = e.position
	await send(e)


func drag(button: MouseButton, from: Vector2, to: Vector2) -> void:
	await press_at(button, from, true)
	for i in range(1, 11):
		await mouse_to(from.lerp(to, i / 10.0))
	await press_at(button, to, false)


func wheel(button: MouseButton, ctrl := false) -> void:
	await press_at(button, middle(), true, ctrl)
	await press_at(button, middle(), false, ctrl)


func click_on(c: Control) -> void:
	var at := c.get_global_rect().get_center()
	await press_at(MOUSE_BUTTON_LEFT, at, true)
	await press_at(MOUSE_BUTTON_LEFT, at, false)


func key(code: Key, down: bool) -> void:
	var e := InputEventKey.new()
	e.keycode = code
	e.physical_keycode = code
	e.pressed = down
	await send(e)


func tap(code: Key) -> void:
	await key(code, true)
	await key(code, false)


func hold(code: Key, seconds: float) -> void:
	await key(code, true)
	await wait(seconds)
	await key(code, false)


func shot(name_: String) -> void:
	await wait(0.25)
	var rests := OS.low_processor_usage_mode
	OS.low_processor_usage_mode = false # otherwise there may be no next frame
	await RenderingServer.frame_post_draw
	OS.low_processor_usage_mode = rests
	get_viewport().get_texture().get_image().save_png(folder.path_join(name_ + ".png"))
