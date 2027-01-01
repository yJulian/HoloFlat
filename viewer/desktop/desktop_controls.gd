class_name DesktopControls
extends Node
## Moves the camera on the PC with mouse, keyboard and gamepad. Walking keeps the eyes at the same height above the
## floor, flying goes in any direction, and the overview turns around the whole scan, seen from outside.
## Walking is like a game: the mouse always looks around (`captured`) and the wheel zooms. While the mouse is free, a
## click only captures it again.
## A click on the floor goes there, and a click on anything else goes as close to it as somebody has walked.

signal mode_changed
signal picked(point: Vector3) # a click while `picking`
signal speed_changed
signal capture_wanted # a click into the scan while walking with a free mouse

enum { WALK, FLY, OVERVIEW }

const CLICK := 6.0 # pixels; whoever moves the mouse further wants to look around
const LOOK := 0.003 # radians per pixel
const FAST := 2.5
const STEP := 0.4 # metres for one notch of the wheel, while flying
const ZOOM := 5.0 # how much closer the wheel gets at most, while walking
const AGILITY := 12.0 # how quickly a movement starts and ends, per second
const REACH := 1.5 # how far from a click the free floor may be
const CEILING := 1.9 # metres above the floor; what is higher would hide a room from above

var camera: Camera3D
var settings: Settings
var teleport: Teleport
var file: HoloFile
var active := false: # false while a page covers the scan
	set(on):
		active = on
		if not on:
			_rest()
var picking := false: # clicks choose a point instead of going there
	set(on):
		picking = on
		_asked = []
var mode := WALK
var ceiling := INF # everything above is hidden in the overview
var top := INF # and this is as high as that can be
var captured := false # the mouse looks around without a button
var target: Variant = null # the point on a surface below the mouse, while picking

var _eye := Vector3.ZERO
var _look := Vector2.ZERO # turn and tilt
var _floor := 0.0
var _lift := 0.0 # eyes higher or lower than usual, until the next jump
var _velocity := Vector3.ZERO
var _push := Vector3.ZERO # what is left of the steps of the wheel
var _glide := {}
var _zoom := 1.0
var _zoom_to := 1.0
var _pivot := Vector3.ZERO # overview: what it turns around, and from how far away
var _distance := 5.0
var _distance_to := 5.0
var _core := AABB()
var _inside := {} # where one was before the overview

var _button := 0 # held down over the scan
var _pressed_at := Vector2.ZERO
var _dragged := false
var _mouse := Vector2.ZERO
var _outside := true # the mouse is somewhere else
var _woken := 0 # when the window came to the front
var _marker := MeshInstance3D.new()
var _spot: Variant = null # where a click would go
var _task := -1
var _asked := [] # what the search below the mouse was started for
var _found := INF


func _ready() -> void:
	var ring := Gradient.new()
	ring.offsets = PackedFloat32Array([0.0, 0.7, 0.74, 0.84, 0.88, 1.0])
	ring.colors = PackedColorArray([Color(UiParts.ACCENT, 0.15), Color(UiParts.ACCENT, 0.3), Color.WHITE, Color.WHITE, Color(0, 0, 0, 0.35), Color(0, 0, 0, 0)])
	var picture := GradientTexture2D.new()
	picture.gradient = ring
	picture.width = 256
	picture.height = 256
	picture.fill = GradientTexture2D.FILL_RADIAL
	picture.fill_from = Vector2(0.5, 0.5)
	picture.fill_to = Vector2(1.0, 0.5)
	var plane := PlaneMesh.new()
	plane.size = Vector2(0.5, 0.5)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_texture = picture
	mat.no_depth_test = true
	mat.render_priority = 10
	_marker.mesh = plane
	_marker.material_override = mat
	_marker.layers = 2 # not on pictures of the scan
	_marker.visible = false
	add_child(_marker)


func _exit_tree() -> void:
	_wait()


func _wait() -> void:
	if _task != -1:
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1


## A scan was opened. With `stay` it is the same one as before, only loaded differently.
func begin(file_: HoloFile, stay := false) -> void:
	_forget_search()
	file = file_
	if stay:
		return
	_core = file.core()
	var spawn: Dictionary = file.manifest.spawn
	var at := Vector3(spawn.position[0], spawn.position[1], spawn.position[2])
	_floor = teleport.level_at(at)
	_lift = 0.0
	_look = Vector2(spawn.yaw, 0.0)
	_eye = at + Vector3.UP * settings.of("eye_height")
	_stop()
	_zoom = 1.0
	_zoom_to = 1.0
	apply_fov()
	_inside = {}
	top = _core.end.y + 0.3
	var object: bool = file.manifest.kind == "object"
	ceiling = INF if object or _floor + CEILING > top else _floor + CEILING
	mode = WALK
	if object:
		_frame_all(deg_to_rad(-20.0))
		_eye = _overview_eye()
		mode = OVERVIEW
	mode_changed.emit()
	_apply()


## Back to the first view of the scan, whatever happened since.
func start_again() -> void:
	begin(file)


func set_mode(to: int) -> void:
	if to == mode or file == null:
		return
	var from := mode
	mode = to
	_velocity = Vector3.ZERO
	_push = Vector3.ZERO
	_zoom_to = 1.0
	if to == OVERVIEW:
		_inside = { "eye": _eye, "look": _look, "floor": _floor }
		_frame_all(deg_to_rad(-52.0) if ceiling < INF else deg_to_rad(-20.0))
		_glide_to(_overview_eye(), _look, 0.8, _inside.look)
	elif from == OVERVIEW:
		if _inside.is_empty(): # an object: in front of it, looking at it
			_look.y = 0.0
			_eye.y = _floor + settings.of("eye_height")
		else:
			_floor = _inside.floor
			_glide_to(_inside.eye, _inside.look, 0.8)
			_glide.outside = true
	elif to == WALK:
		_floor = teleport.level_at(_eye)
		_lift = 0.0
	mode_changed.emit()


## Goes to a place on the floor.
func go_to(spot: Vector3) -> void:
	_floor = spot.y
	_lift = 0.0
	_zoom_to = 1.0
	var eye: Vector3 = spot + Vector3.UP * settings.of("eye_height")
	if mode == OVERVIEW:
		mode = WALK
		_glide_to(eye, Vector2(_look.x, 0.0), 1.0)
		_glide.outside = true
		mode_changed.emit()
	else:
		if mode == FLY: # at the same height, unless that is above the room
			eye.y = minf(_eye.y, maxf(eye.y, top - 0.5))
		_glide_to(eye, null, clampf(0.25 + _eye.distance_to(eye) * 0.08, 0.3, 0.9))


func capture(on: bool) -> void:
	if on == captured or on and not active:
		return
	captured = on
	_let_go()
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED if on else Input.MOUSE_MODE_VISIBLE


func is_moving() -> bool:
	return not _glide.is_empty() or _velocity != Vector3.ZERO or _push != Vector3.ZERO or _button != 0 \
			or absf(_distance - _distance_to) > 0.001 or _zoom != _zoom_to


## The field of view follows from the setting and the zoom.
func apply_fov() -> void:
	camera.fov = rad_to_deg(2.0 * atan(_opening() / _zoom))


## How far one sees up from the middle without zoom, for each metre ahead.
func _opening() -> float:
	return tan(deg_to_rad(settings.of("fov")) / 2.0)


## The height of the floor one stands on, or stood on last.
func ground() -> float:
	return _floor


## Turns the view, in degrees.
func look(by: Vector2) -> void:
	_look += Vector2(deg_to_rad(by.x), deg_to_rad(by.y))
	_apply()


## Line of sight below a point of the window: [from, direction].
func sight(at: Vector2) -> Array:
	return [camera.project_ray_origin(at), camera.project_ray_normal(at)]


# --- mouse


func _unhandled_input(event: InputEvent) -> void:
	if not active or file == null:
		return
	if event is InputEventMouseMotion:
		_mouse = event.position
		_outside = false
	elif event is InputEventMouseButton and event.pressed:
		_mouse = event.position
		match event.button_index:
			MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_MIDDLE:
				if mode == WALK:
					capture_wanted.emit()
				# A click that brings the window to the front should do nothing else.
				elif _button == 0 and Time.get_ticks_msec() - _woken > 150:
					_button = event.button_index
					_pressed_at = event.position
					_dragged = false
			MOUSE_BUTTON_WHEEL_UP: _wheel(event.factor if event.factor > 0.0 else 1.0, event.ctrl_pressed)
			MOUSE_BUTTON_WHEEL_DOWN: _wheel(-event.factor if event.factor > 0.0 else -1.0, event.ctrl_pressed)


## While the mouse is captured or a button is held, the panels must not get in the way.
func _input(event: InputEvent) -> void:
	if captured:
		if event is InputEventMouseMotion or event is InputEventMouseButton and event.pressed:
			if file != null:
				_look_around(event)
			get_viewport().set_input_as_handled()
		return
	if _button == 0:
		return
	if event is InputEventMouseMotion:
		if not _dragged and event.position.distance_to(_pressed_at) > CLICK:
			_dragged = true
			if _button == MOUSE_BUTTON_RIGHT and mode != OVERVIEW:
				Input.mouse_mode = Input.MOUSE_MODE_CAPTURED # so that it does not stop at the edge of the screen
		if _dragged:
			_drag(event.screen_relative)
		get_viewport().set_input_as_handled()
	elif event is InputEventMouseButton and event.pressed and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
		_wheel(1.0 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1.0, true)
		get_viewport().set_input_as_handled()
	elif event is InputEventMouseButton and event.button_index == _button and not event.pressed:
		var click := not _dragged and _button == MOUSE_BUTTON_LEFT
		_let_go()
		_mouse = event.position
		get_viewport().set_input_as_handled()
		if click:
			_click(event.position)


## The mouse as in a game: it turns the head, and what is in the middle of the picture counts for a click.
func _look_around(event: InputEventMouse) -> void:
	if event is InputEventMouseMotion:
		_turn(event.screen_relative * LOOK * settings.of("mouse") / _zoom, settings.of("invert"))
		return
	var button := event as InputEventMouseButton
	match button.button_index:
		MOUSE_BUTTON_LEFT: _click(get_viewport().get_visible_rect().size / 2.0)
		MOUSE_BUTTON_WHEEL_UP: _wheel(button.factor if button.factor > 0.0 else 1.0, button.ctrl_pressed)
		MOUSE_BUTTON_WHEEL_DOWN: _wheel(-button.factor if button.factor > 0.0 else -1.0, button.ctrl_pressed)


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_MOUSE_EXIT:
		_outside = true
	elif what == NOTIFICATION_APPLICATION_FOCUS_IN:
		_woken = Time.get_ticks_msec()
	elif what == NOTIFICATION_APPLICATION_FOCUS_OUT:
		capture(false)
		_let_go()


## The scan is not active any more. For controls that have to forget something then.
func _rest() -> void:
	pass


func _let_go() -> void:
	if _button != 0 and _dragged and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED and not captured:
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		get_viewport().warp_mouse(_pressed_at)
	_button = 0
	_dragged = false


## One pixel on the screen, as an angle in the middle of the picture.
func _angle_per_pixel() -> float:
	return 2.0 * tan(deg_to_rad(camera.fov) / 2.0) / get_window().size.y


func _drag(by: Vector2) -> void:
	if not _glide.is_empty() and _glide.look_to != null:
		return
	if mode == OVERVIEW:
		if _button == MOUSE_BUTTON_LEFT:
			_look.x -= by.x * 0.005
			_look.y = clampf(_look.y - by.y * 0.005, -1.55, 0.4)
		else:
			var step := _angle_per_pixel() * _distance
			_pivot += Basis.from_euler(Vector3(_look.y, _look.x, 0.0)) * Vector3(-by.x, by.y, 0.0) * step
			_keep_near()
	elif _button == MOUSE_BUTTON_LEFT and settings.of("pull"):
		_turn(-by * _angle_per_pixel(), false)
	elif _button != MOUSE_BUTTON_MIDDLE:
		_turn(by * LOOK * settings.of("mouse"), settings.of("invert"))


func _turn(by: Vector2, upside_down: bool) -> void:
	_look.x = wrapf(_look.x - by.x, -PI, PI)
	_look.y = clampf(_look.y + (by.y if upside_down else -by.y), -1.5, 1.5)


func _wheel(notches: float, change_speed: bool) -> void:
	if mode == OVERVIEW:
		_distance_to = clampf(_distance_to * pow(0.86, notches), 0.5, _core.size.length() * 4.0 + 2.0)
	elif change_speed:
		settings.put("speed", settings.of("speed") * pow(1.15, notches))
		speed_changed.emit()
	elif mode == WALK:
		_zoom_to = clampf(_zoom_to * pow(1.2, notches), 1.0, ZOOM)
	else:
		_push += Basis.from_euler(Vector3(_look.y, _look.x, 0.0)) * Vector3.FORWARD * STEP * notches


func _click(at: Vector2) -> void:
	var line := sight(at)
	var far := file.distance_along(line[0], line[1], hidden_above())
	if picking:
		if far < INF:
			picked.emit(line[0] + line[1] * far)
		return
	var spot: Variant = _place_for(line, far)
	if spot != null:
		go_to(spot)


## Where a click on something goes, or null. `far` is how far away that is.
func _place_for(line: Array, far: float) -> Variant:
	var floor_: Variant = teleport.floor_along(line[0], line[1])
	if floor_ != null and line[0].distance_to(floor_) < far + 0.4:
		return teleport.nearest(floor_, REACH)
	if far == INF:
		return null
	# Something is in the way: go next to it.
	var p: Vector3 = line[0] + line[1] * maxf(far - 0.6, 0.0)
	var beside: Variant = teleport.nearest(p, REACH)
	return beside if beside != null else teleport.nearest(Vector3(p.x, teleport.level_at(p), p.z), REACH) # high up on a wall


## Splats above this height hide the room from outside, also on the way back into it.
func hidden_above() -> float:
	return ceiling if mode == OVERVIEW or _glide.get("outside", false) else INF


# --- every frame


func _process(delta: float) -> void:
	if file == null:
		return
	delta = minf(delta, 0.1) # after a pause
	if active:
		_keys(delta)
	else:
		_velocity = Vector3.ZERO
	_distance = lerpf(_distance, _distance_to, 1.0 - exp(-AGILITY * delta))
	if _zoom != _zoom_to:
		_zoom = _zoom_to if absf(_zoom - _zoom_to) < 0.002 else lerpf(_zoom, _zoom_to, 1.0 - exp(-AGILITY * delta))
		apply_fov()
	if not _glide.is_empty():
		_go_on(delta)
	elif mode == OVERVIEW:
		_eye = _overview_eye()
	elif mode == WALK:
		var want := _eye_level()
		_eye.y = want if absf(want - _eye.y) < 0.001 else lerpf(_eye.y, want, 1.0 - exp(-AGILITY * delta))
	_apply()
	_search()


## How high the eyes should be while walking.
func _eye_level() -> float:
	return _floor + clampf(settings.of("eye_height") + _lift, 0.3, 2.4)


func _keys(delta: float) -> void:
	var held := func(key: Key) -> float: return float(Input.is_physical_key_pressed(key))
	var axis := func(a: JoyAxis) -> float:
		var v := Input.get_joy_axis(0, a)
		return 0.0 if absf(v) < 0.15 else v
	var way := Vector3.ZERO
	var turn := Vector2.ZERO
	if not Input.is_key_pressed(KEY_CTRL) and not Input.is_key_pressed(KEY_ALT): # these are other commands
		way = Vector3(held.call(KEY_D) - held.call(KEY_A), held.call(KEY_E) - held.call(KEY_Q),
				held.call(KEY_S) - held.call(KEY_W) + held.call(KEY_DOWN) - held.call(KEY_UP))
		turn.x = held.call(KEY_RIGHT) - held.call(KEY_LEFT)
	way += Vector3(axis.call(JOY_AXIS_LEFT_X), axis.call(JOY_AXIS_TRIGGER_RIGHT) - axis.call(JOY_AXIS_TRIGGER_LEFT), axis.call(JOY_AXIS_LEFT_Y))
	turn += Vector2(axis.call(JOY_AXIS_RIGHT_X), axis.call(JOY_AXIS_RIGHT_Y))
	way = way.limit_length()
	if (way != Vector3.ZERO or turn != Vector2.ZERO) and not _glide.is_empty() and _glide.look_to == null:
		_glide = {} # whoever steers decides
	if turn != Vector2.ZERO:
		_turn(turn * delta * 2.0 / _zoom, settings.of("invert"))
	var speed: float = settings.of("speed") * (FAST if Input.is_key_pressed(KEY_SHIFT) or Input.is_joy_button_pressed(0, JOY_BUTTON_LEFT_STICK) else 1.0)
	var go := Vector3.ZERO
	var flat := Basis(Vector3.UP, _look.x)
	match mode:
		WALK:
			go = flat * Vector3(way.x, 0.0, way.z)
			_lift = clampf(_lift + way.y * delta, 0.3 - settings.of("eye_height"), 2.4 - settings.of("eye_height"))
		FLY:
			go = Basis.from_euler(Vector3(_look.y, _look.x, 0.0)) * Vector3(way.x, 0.0, way.z) + Vector3.UP * way.y
		OVERVIEW:
			go = flat * way * maxf(1.0, _distance * 0.4)
	_velocity = _velocity.lerp(go * speed, 1.0 - exp(-AGILITY * delta))
	if go == Vector3.ZERO and _velocity.length() < 0.01:
		_velocity = Vector3.ZERO
	var step := _push * (1.0 - exp(-AGILITY * delta))
	_push = Vector3.ZERO if _push.length() < 0.002 else _push - step
	step += _velocity * delta
	if step != Vector3.ZERO:
		_step(step)


func _step(step: Vector3) -> void:
	if mode == OVERVIEW:
		_pivot += step
		_keep_near()
	else:
		_eye += step
		_keep_near()
		if mode == WALK: # the floor of the scan is the floor, also on stairs
			var below := teleport.follow(_eye, _floor)
			if not is_nan(below):
				_floor = below


## Nobody gets lost far outside of the scan.
func _keep_near() -> void:
	var m := file.manifest
	var lo := Vector3(m.min[0], m.min[1], m.min[2])
	var hi := Vector3(m.max[0], m.max[1], m.max[2])
	if mode == OVERVIEW:
		_pivot = _pivot.clamp(lo, hi)
	else:
		var room := Vector3.ONE * (0.5 if mode == WALK and m.kind != "object" else 4.0)
		var height := _eye.y
		_eye = _eye.clamp(lo - room, hi + room)
		if mode == WALK:
			_eye.y = height


func _apply() -> void:
	var t := Transform3D(Basis.from_euler(Vector3(_look.y, _look.x, 0.0)), _eye)
	if not camera.global_transform.is_equal_approx(t): # an unchanged camera needs no new picture
		camera.global_transform = t


# --- overview


func _overview_eye() -> Vector3:
	return _pivot + Basis.from_euler(Vector3(_look.y, _look.x, 0.0)) * Vector3(0.0, 0.0, _distance)


## Puts everything into view, looking down at an angle of `tilt`.
func _frame_all(tilt: float) -> void:
	_look.y = tilt
	_pivot = _core.get_center()
	if ceiling < INF:
		_pivot.y = _floor + (ceiling - _floor) * 0.4
	var view := get_viewport().get_visible_rect().size
	var narrow := minf(1.0, view.x / maxf(1.0, view.y))
	_distance = _core.size.length() * 0.5 / sin(atan(_opening() * narrow))
	_distance_to = _distance


# --- gliding


## `look` is null if the person can look around meanwhile.
func _glide_to(eye: Vector3, look: Variant, seconds: float, look_from: Variant = null) -> void:
	_velocity = Vector3.ZERO
	_push = Vector3.ZERO
	_glide = { "from": _eye, "to": eye, "look_from": look_from if look_from != null else _look, "look_to": look,
			"time": 0.0, "length": seconds }


func _go_on(delta: float) -> void:
	_glide.time += delta
	var k := smoothstep(0.0, 1.0, _glide.time / _glide.length)
	_eye = (_glide.from as Vector3).lerp(_glide.to, k)
	if _glide.look_to != null:
		var from: Vector2 = _glide.look_from
		var to: Vector2 = _glide.look_to
		_look = Vector2(lerp_angle(from.x, to.x, k), lerpf(from.y, to.y, k))
	if _glide.time >= _glide.length:
		_glide = {}


func _stop() -> void:
	_glide = {}
	_velocity = Vector3.ZERO
	_push = Vector3.ZERO


# --- what is below the mouse


func _forget_search() -> void:
	_wait()
	_asked = []
	_found = INF
	_spot = null
	target = null
	_marker.visible = false


## Searching takes longer than a frame, so it runs beside and the marker follows a little later.
func _search() -> void:
	var elsewhere := not captured and (mode == WALK or _outside or get_viewport().gui_get_hovered_control() != null)
	if not active or elsewhere or is_moving():
		_spot = null
		target = null
		_marker.visible = false
		if _task == -1:
			_asked = []
			return
	if _task != -1:
		if not WorkerThreadPool.is_task_completed(_task):
			return
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1
		if _asked.is_empty() or not active or elsewhere or is_moving():
			_asked = []
			return
		target = _asked[0] + _asked[1] * _found if picking and _found < INF else null
		_spot = null if picking else _place_for(_asked, _found)
		_marker.visible = _spot != null
		if _spot != null:
			_marker.global_position = _spot + Vector3.UP * 0.01
	var line := sight(get_viewport().get_visible_rect().size / 2.0 if captured else _mouse)
	if not _asked.is_empty() and (line[0] as Vector3).is_equal_approx(_asked[0]) and (line[1] as Vector3).is_equal_approx(_asked[1]):
		return
	_asked = line
	var above := hidden_above()
	var scan := file
	_task = WorkerThreadPool.add_task(func() -> void: _found = scan.distance_along(line[0], line[1], above))
