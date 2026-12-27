class_name Desktop
extends Node
## The viewer as a program on the PC. Joins the settings, the pages (desktop_ui.gd) and the movement
## (desktop_controls.gd), and takes care of the window. Scans are loaded by main.gd.

signal open_wanted(path: String, stay: bool) # `stay`: it is open already and only has to be loaded again

const NORMAL_SIZE := Vector2(1280, 720)
const SMALLEST := Vector2(760, 520)
const RECENT := 12
const BACKGROUND_FPS := 10
const FLUENT_FPS := 60.0 # more is nice, but not worth a coarser picture
const COARSEST := 0.45

var settings: Settings
var ui: DesktopUi
var controls := DesktopControls.new()
var tape := Tape.new()
var pictures := OS.get_system_dir(OS.SYSTEM_DIR_PICTURES).path_join("HoloFlat") # where save_picture() puts them

var _camera: Camera3D
var _cloud: SplatCloud
var _file: HoloFile
var _path := ""
var _scans := ""
var _loading := false
var _reload_in := 0.0
var _greeted := false
var _background := false # another window is in use
var _keep_window := false
var _before_fullscreen := Window.MODE_WINDOWED
var _saved_in := 0.0
var _drawn := 0
var _still := 0.0 # seconds since a picture was drawn
var _counted := [0, 0] # pictures and time at the last look at the frame rate
var _share := 1.0 # of the resolution while the camera moves, less than 1 if the graphics card is too slow
var _seen_from := Transform3D.IDENTITY
var _stands := 0.0 # seconds since the camera moved
var _timed := [0, 0.0] # pictures and seconds of an uninterrupted movement
var _saving := false


## `scans` is a folder or empty. With an empty `settings_file` nothing is kept and the window stays as it is.
func setup(camera: Camera3D, teleport: Teleport, scans: String, settings_file: String) -> void:
	_camera = camera
	_scans = scans
	_keep_window = settings_file != ""
	settings = Settings.new(settings_file)
	ui = DesktopUi.new(settings)
	add_child(ui)
	controls.camera = camera
	controls.settings = settings
	controls.teleport = teleport
	add_child(controls)
	var below := CanvasLayer.new()
	below.layer = 0
	tape.camera = camera
	below.add_child(tape)
	add_child(below)

	ui.pressed.connect(_do)
	ui.scan_chosen.connect(func(path: String) -> void: open_wanted.emit(path, false))
	ui.mode_chosen.connect(controls.set_mode)
	ui.ceiling_chosen.connect(func(height: float) -> void: controls.ceiling = controls.ground() + height)
	controls.mode_changed.connect(_show_mode)
	controls.picked.connect(tape.add)
	controls.speed_changed.connect(func() -> void: ui.tell("Speed %.1f m/s" % settings.of("speed"), 1.2))
	settings.changed.connect(_apply)
	var w := get_window()
	w.files_dropped.connect(_dropped)
	w.dpi_changed.connect(_apply.bind("ui_size"))
	_restore_window()
	for name_: String in Settings.DEFAULTS:
		if name_ != "splats":
			_apply(name_)
	show_start()


## How many splats to load.
func budget() -> int:
	var n: int = settings.of("splats")
	return n if n > 0 else 1 << 24 # more do not fit into the order of SplatCloud


# --- what main.gd tells


func show_loading(text: String, share := -1.0) -> void:
	_loading = true
	controls.active = false
	_capture(false)
	ui.show_loading(text, share)


func show_problem(text: String) -> void:
	_loading = false
	ui.close_loading()
	ui.tell(text, 8.0, true)
	if _file == null:
		show_start()
	controls.active = not ui.is_start_open()


func show_scan(path: String, file: HoloFile, cloud: SplatCloud, stay: bool) -> void:
	_loading = false
	_file = file
	_cloud = cloud
	_path = path
	ui.close_loading()
	var title := Library.nice_title(file.manifest.title)
	var shown := file.positions.size()
	var all := int(file.manifest.splat_count)
	var splats := "%s splats" % DesktopUi.thousands(shown)
	if shown < all:
		splats = "%s of %s splats" % [DesktopUi.thousands(shown), DesktopUi.thousands(all)]
	ui.show_scan(title, splats if title != file.manifest.title else "%s, %s" % [Library.day(file.manifest.created_unix), splats])
	get_window().title = "%s - HoloFlat" % title
	_measure(false)
	controls.begin(file, stay)
	_share = 1.0
	_apply("brightness")
	_enter_scan()
	if stay:
		return
	ui.close_message()
	_remember(path)
	if not _greeted:
		_greeted = true
		ui.tell("Drag to look around, WASD to walk, click on the floor to go there", 7.0)
	_keep_picture(path)


func show_start() -> void:
	controls.active = false
	_capture(false)
	var here := Library.scans(_scans) if _scans != "" else []
	var known := here.map(func(s: Dictionary) -> String: return s.path)
	var before := []
	for path: String in settings.of("recent"):
		var s := Library.about(path) if not known.has(path) else {}
		if not s.is_empty():
			before.push_back(s)
	ui.show_start([["Scans", here.map(_card)], ["Opened before", before.map(_card)]], _file != null)


static func _card(s: Dictionary) -> Array:
	var title := Library.nice_title(s.title)
	var size := "%s splats" % DesktopUi.thousands(int(s.splats))
	return [title, size if title != s.title else "%s, %s" % [Library.day(s.created), size], s.path, Library.picture(s.path)]


func _enter_scan() -> void:
	ui.close_start()
	controls.active = true


func _remember(path: String) -> void:
	var list: Array = settings.of("recent").duplicate()
	if list.has(path):
		list.remove_at(list.find(path))
	list.insert(0, path)
	settings.put("recent", list.slice(0, RECENT))


# --- actions


func _do(action: String) -> void:
	match action:
		"back":
			if ui.is_start_open() and _file:
				_enter_scan()
			elif _file:
				show_start()
		"file": _pick()
		"measure": _measure(not tape.on)
		"picture": save_picture()
		"capture": _capture(not controls.captured)
		"fullscreen": settings.put("fullscreen", not settings.of("fullscreen"))
		"help": ui.toggle_help()
		"settings":
			_capture(false)
			ui.toggle_settings()
		"reset":
			settings.reset()
			ui.tell("All settings are as they were at first", 2.5)


func _unhandled_key_input(event: InputEvent) -> void:
	var key := event as InputEventKey
	if key == null or not key.pressed or key.echo or _loading:
		return
	if key.is_command_or_control_pressed():
		match key.keycode:
			KEY_O: _pick()
			KEY_COMMA: _do("settings")
		return
	match key.keycode:
		KEY_ESCAPE: _escape()
		KEY_F11: _do("fullscreen")
		KEY_ENTER, KEY_KP_ENTER:
			if key.alt_pressed:
				_do("fullscreen")
		KEY_F3: settings.put("show_fps", not settings.of("show_fps"))
		KEY_H, KEY_F1: _do("help")
		_:
			if controls.active and not key.alt_pressed:
				_scan_key(key.keycode)


func _scan_key(key: Key) -> void:
	match key:
		KEY_1, KEY_KP_1: controls.set_mode(DesktopControls.WALK)
		KEY_2, KEY_KP_2: controls.set_mode(DesktopControls.FLY)
		KEY_3, KEY_KP_3: controls.set_mode(DesktopControls.OVERVIEW)
		KEY_R, KEY_HOME: controls.start_again()
		KEY_F: _do("capture")
		KEY_M: _do("measure")
		KEY_P, KEY_F12: _do("picture")
		KEY_TAB: ui.toggle_bars()
		KEY_BACKSPACE, KEY_DELETE: tape.undo()


## Leaves whatever was opened last, and at the end the scan. Never the program.
func _escape() -> void:
	if ui.is_help_open():
		ui.toggle_help()
	elif controls.captured:
		_capture(false)
	elif ui.is_settings_open():
		ui.toggle_settings()
	elif tape.on:
		_measure(false)
	else:
		_do("back")


func _capture(on: bool) -> void:
	if on == controls.captured:
		return
	controls.capture(on)
	ui.show_captured(controls.captured)
	if controls.captured:
		ui.tell("The mouse looks around now. Esc or F gives it back", 3.0)


func _measure(on: bool) -> void:
	tape.switch(on)
	controls.picking = on
	ui.show_measuring(on)
	if on:
		ui.tell("Click on two points to measure the distance. Esc ends it", 4.0)


func _show_mode() -> void:
	var g := controls.ground()
	ui.show_mode(controls.mode, controls.ceiling - g, 0.2, controls.top - g)


func _pick() -> void:
	_capture(false)
	var folder := _path.get_base_dir() if _path != "" else _scans
	DisplayServer.file_dialog_show("Open a scan", folder, "", false, DisplayServer.FILE_DIALOG_MODE_OPEN_FILE,
			["*.holo;HoloFlat scans"], func(ok: bool, paths: PackedStringArray, _filter: int) -> void:
				if ok and not paths.is_empty():
					open_wanted.emit(paths[0], false))


func _dropped(files: PackedStringArray) -> void:
	for f in files:
		if f.get_extension().to_lower() == "holo":
			open_wanted.emit(f, false)
			return
	ui.tell("Only files that end in .holo can be opened here", 5.0, true)


# --- pictures


## Saves what is on the screen, without the controls but with the lines of the tape.
func save_picture() -> void:
	if _file == null or _saving:
		return
	var stamp := Time.get_datetime_string_from_system(false, true).replace(":", "-")
	var path := pictures.path_join("%s %s.png" % [str(_file.manifest.title).validate_filename(), stamp])
	var view := get_viewport()
	var mask := _camera.cull_mask
	ui.layer.visible = false
	_camera.cull_mask = 1 # without the ring on the floor
	_saving = true
	view.scaling_3d_scale = maxf(1.0, settings.of("sharpness"))
	await RenderingServer.frame_post_draw
	var image := view.get_texture().get_image()
	_saving = false
	ui.layer.visible = true
	_camera.cull_mask = mask
	DirAccess.make_dir_recursive_absolute(pictures)
	if image.save_png(path) == OK:
		ui.tell("Saved in Pictures/HoloFlat", 5.0, false, "Show", OS.shell_show_in_file_manager.bind(path))
	else:
		ui.tell("The picture could not be saved in %s" % pictures, 6.0, true)


## The start page shows what a scan looks like, which is only known once it was open.
func _keep_picture(path: String) -> void:
	var to := Library.picture_file(path)
	if not _keep_window or FileAccess.file_exists(to):
		return
	var cloud := _cloud
	while is_instance_valid(cloud) and not cloud.is_sorted():
		await get_tree().process_frame
	if not is_instance_valid(cloud):
		return
	var view := SubViewport.new()
	view.size = Vector2i(640, 400)
	view.render_target_update_mode = SubViewport.UPDATE_ONCE
	var eye := Camera3D.new()
	eye.fov = _camera.fov
	eye.near = _camera.near
	eye.cull_mask = 1
	view.add_child(eye)
	add_child(view)
	eye.global_transform = _camera.global_transform
	eye.current = true
	await RenderingServer.frame_post_draw
	DirAccess.make_dir_recursive_absolute(to.get_base_dir())
	view.get_texture().get_image().save_jpg(to, 0.88)
	view.queue_free()


# --- settings and window


func _apply(name_: String) -> void:
	var w := get_window()
	match name_:
		"fov": _camera.fov = settings.of("fov")
		"sharpness", "fluent": _share = 1.0
		"splats": _reload_in = 0.5
		"brightness":
			if _cloud:
				(_cloud.material_override as ShaderMaterial).set_shader_parameter("gain", settings.of("brightness"))
		"vsync":
			DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_ENABLED if settings.of("vsync") else DisplayServer.VSYNC_DISABLED)
		"max_fps", "draw_when_needed", "slow_in_background": _apply_speed()
		"show_fps": _counted = [Engine.get_frames_drawn(), Time.get_ticks_msec()]
		"fullscreen":
			var full: bool = w.mode == Window.MODE_FULLSCREEN
			if settings.of("fullscreen") and not full:
				_before_fullscreen = w.mode
				w.mode = Window.MODE_FULLSCREEN
			elif not settings.of("fullscreen") and full:
				w.mode = _before_fullscreen
		"ui_size":
			var scale_ := _screen_scale() * float(settings.of("ui_size"))
			w.content_scale_factor = scale_
			if _keep_window:
				w.min_size = Vector2i(SMALLEST * scale_)


func _apply_speed() -> void:
	var limit: int = settings.of("max_fps")
	if _background and settings.of("slow_in_background"):
		limit = BACKGROUND_FPS
	Engine.max_fps = limit
	OS.low_processor_usage_mode = settings.of("draw_when_needed")


## Large on screens with small pixels, as chosen in Windows.
func _screen_scale() -> float:
	if not _keep_window:
		return 1.0
	var screen := get_window().current_screen
	return DisplayServer.screen_get_dpi(screen) / 96.0 if OS.has_feature("windows") else DisplayServer.screen_get_scale(screen)


func _restore_window() -> void:
	if not _keep_window:
		return
	var w := get_window()
	var last: Rect2i = settings.of("window")
	var visible_ := false # the screen it was on may be gone
	for s in DisplayServer.get_screen_count():
		visible_ = visible_ or DisplayServer.screen_get_usable_rect(s).has_point(last.position + Vector2i(last.size.x / 2, 20))
	if last.has_area() and visible_:
		w.size = last.size
		w.position = last.position
	else:
		var room := DisplayServer.screen_get_usable_rect(w.current_screen)
		w.size = Vector2i((NORMAL_SIZE * _screen_scale()).min(Vector2(room.size) * 0.9))
		w.position = room.position + (room.size - w.size) / 2
	if settings.of("maximized"):
		w.mode = Window.MODE_MAXIMIZED
	_before_fullscreen = w.mode


func _note_window() -> void:
	if not _keep_window:
		return
	var w := get_window()
	if w.mode == Window.MODE_WINDOWED:
		settings.put("window", Rect2i(w.position, w.size))
	if w.mode in [Window.MODE_WINDOWED, Window.MODE_MAXIMIZED]:
		settings.put("maximized", w.mode == Window.MODE_MAXIMIZED)


func _notification(what: int) -> void:
	if settings == null:
		return
	match what:
		NOTIFICATION_APPLICATION_FOCUS_IN, NOTIFICATION_APPLICATION_FOCUS_OUT:
			_background = what == NOTIFICATION_APPLICATION_FOCUS_OUT
			_apply_speed()
			if _background:
				ui.show_captured(false) # the controls let the mouse go by themselves
		NOTIFICATION_EXIT_TREE:
			_note_window()
			settings.save()


# --- every frame


func _process(delta: float) -> void:
	_rest(delta)
	_keep_fluent(delta)
	tape.update(controls.target)
	if _cloud:
		_cut_ceiling()
	if _reload_in > 0.0:
		_reload_in -= delta
		if _reload_in <= 0.0:
			_reload()
	if settings.of("show_fps"):
		_count_frames()
	elif _counted[0] >= 0:
		_counted = [-1, 0]
		ui.show_stats("")
	_saved_in += delta
	if _saved_in > 2.0: # in case the program gets no chance to do it at the end
		_saved_in = 0.0
		_note_window()
		settings.save()


func _cut_ceiling() -> void:
	var mat := _cloud.material_override as ShaderMaterial
	var above := minf(controls.hidden_above(), 1e9)
	if mat.get_shader_parameter("ceiling") != above:
		mat.set_shader_parameter("ceiling", above)


func _reload() -> void:
	if _file == null:
		return
	if _loading:
		_reload_in = 0.2
	elif budget() < _file.positions.size() or _file.positions.size() < int(_file.manifest.splat_count):
		open_wanted.emit(_path, true)


## While nothing is drawn, looking for news a hundred times per second is enough.
func _rest(delta: float) -> void:
	var drawn := Engine.get_frames_drawn()
	_still = _still + delta if drawn == _drawn else 0.0
	_drawn = drawn
	OS.low_processor_usage_mode_sleep_usec = 10000 if _still > 0.3 else 2000


## A slow graphics card draws fewer pixels while the camera moves, and all of them as soon as it stands still.
func _keep_fluent(delta: float) -> void:
	if _saving:
		return
	var from := _camera.global_transform
	_stands = 0.0 if from != _seen_from else _stands + delta
	_seen_from = from
	if _stands > 0.0:
		_timed = [0, 0.0]
	else:
		_timed = [_timed[0] + 1, _timed[1] + delta]
	if _timed[1] > 0.3 and settings.of("fluent"):
		var wanted := minf(FLUENT_FPS, DisplayServer.screen_get_refresh_rate())
		if Engine.max_fps > 0:
			wanted = minf(wanted, Engine.max_fps)
		var fps: float = _timed[0] / _timed[1]
		_timed = [0, 0.0]
		if fps < wanted * 0.85:
			_share = maxf(COARSEST, snappedf(_share * clampf(sqrt(fps / wanted), 0.6, 0.93), 0.01))
	var scale_: float = settings.of("sharpness") * (_share if _stands < 0.2 else 1.0)
	if not is_equal_approx(get_viewport().scaling_3d_scale, scale_): # each change costs a little
		get_viewport().scaling_3d_scale = scale_


func _count_frames() -> void:
	var now := Time.get_ticks_msec()
	if _counted[0] < 0:
		_counted = [Engine.get_frames_drawn(), now]
	var since: int = now - _counted[1]
	if since < 500:
		return
	var fps := roundi((Engine.get_frames_drawn() - _counted[0]) * 1000.0 / since)
	_counted = [Engine.get_frames_drawn(), now]
	var size := Vector2(get_window().size) * get_viewport().scaling_3d_scale
	var text := "%d fps" % fps
	if settings.of("draw_when_needed") and fps < 6 and not controls.is_moving():
		text = "At rest"
	if _file:
		text += "   %s splats   %d x %d" % [DesktopUi.thousands(_file.positions.size()), size.x, size.y]
	ui.show_stats(text)
