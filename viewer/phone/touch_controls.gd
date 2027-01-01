class_name TouchControls
extends DesktopControls
## Moves the camera on a phone. One finger pulls the view along or turns the overview, two fingers walk or shift it, and a
## short tap goes there, like a click on the PC.

const TAP := 0.4 # seconds; whoever holds the finger longer does not want to go anywhere
const SLOP := 0.025 # share of the shorter side a finger may move during a tap; fingers are less steady than a mouse
const LEAST := 0.1 # the same for two fingers: closer together, a little movement would be a large step
const GRIP := 2.5 # metres; things this far away stay below two fingers while walking
const STEEP := 0.35 # closer to straight up or down than this, a picture would spin to stay below the finger
const PORTRAIT := 0.7 # share of the view from the setting that is left from side to side on an upright phone
const WIDEST := 1.43 # 110 degrees, more looks bent

var _fingers := {} # number -> where it is; two at most, and only those that began on the scan
var _tapping := false # the finger may still become a tap
var _began := Vector2.ZERO
var _began_at := 0
var _searched := [] # the line the running search is for


func _ready() -> void:
	super()
	get_viewport().size_changed.connect(_turned)


## The phone was turned. Where the fingers are means something else now.
func _turned() -> void:
	_forget_fingers()
	if camera != null and settings != null:
		apply_fov()


## There is no mouse to capture on a phone.
func capture(_on: bool) -> void:
	pass


func is_moving() -> bool:
	return super() or not _fingers.is_empty() \
			or file != null and mode == WALK and absf(_eye.y - _eye_level()) > 0.001 # still on the way up or down a step


func set_mode(to: int) -> void:
	_asked = [] # a tap just before does not count any more
	super(to)


## The setting is for a phone that lies on its side. Upright it would be like looking through a slit.
func _opening() -> float:
	var usual := super()
	var view := get_viewport().get_visible_rect().size
	return maxf(usual, minf(usual * PORTRAIT * view.y / maxf(1.0, view.x), WIDEST))


func _angle_per_pixel() -> float:
	return 2.0 * tan(deg_to_rad(camera.fov) / 2.0) / get_viewport().get_visible_rect().size.y


func _shorter_side() -> float:
	var view := get_viewport().get_visible_rect().size
	return maxf(1.0, minf(view.x, view.y))


# --- fingers


## Only fingers that no button wanted come here. The mouse that Godot makes of them is for the buttons.
func _unhandled_input(event: InputEvent) -> void:
	var touch := event as InputEventScreenTouch
	if touch == null or not touch.pressed or not active or file == null or _fingers.size() == 2:
		return
	_asked = [] # whoever touches the scan again wants something else
	_fingers[touch.index] = touch.position
	_tapping = _fingers.size() == 1
	_began = touch.position
	_began_at = Time.get_ticks_msec()


## A finger that began on the scan belongs to it until it is lifted, also above a button.
func _input(event: InputEvent) -> void:
	if not (event is InputEventScreenTouch or event is InputEventScreenDrag) or not _fingers.has(event.index):
		return
	get_viewport().set_input_as_handled()
	if event is InputEventScreenDrag:
		_finger_to(event.index, event.position)
		return
	var touch := event as InputEventScreenTouch
	if touch.canceled: # the system took the fingers for itself, such as for its own gestures
		_forget_fingers()
	elif not touch.pressed:
		var tap := _tapping and touch.position.distance_to(_began) <= SLOP * _shorter_side() \
				and Time.get_ticks_msec() - _began_at <= TAP * 1000.0
		_fingers.erase(touch.index)
		_tapping = false
		if tap:
			_click(touch.position)


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT or what == NOTIFICATION_APPLICATION_PAUSED:
		_forget_fingers()


func _rest() -> void:
	_forget_fingers()
	_asked = []


func _forget_fingers() -> void:
	_fingers.clear()
	_tapping = false


func _finger_to(number: int, at: Vector2) -> void:
	var before: Array = _fingers.values()
	_fingers[number] = at
	var now: Array = _fingers.values()
	if at.distance_to(_began) > SLOP * _shorter_side():
		_tapping = false
	if not _glide.is_empty() and _glide.look_to != null:
		return
	if now.size() == 1:
		if mode == OVERVIEW: # half a turn from side to side
			var by: Vector2 = (now[0] - before[0]) * PI / _shorter_side()
			_look = Vector2(wrapf(_look.x - by.x, -PI, PI), clampf(_look.y - by.y, -1.55, 0.4))
		else:
			_pull(before[0], now[0])
		return
	_glide = {} # whoever steers decides
	var least := LEAST * _shorter_side()
	var wider := maxf(now[0].distance_to(now[1]), least) / maxf(before[0].distance_to(before[1]), least)
	var by: Vector2 = (now[0] + now[1] - before[0] - before[1]) / 2.0 * _angle_per_pixel()
	if mode == OVERVIEW:
		_step(Basis.from_euler(Vector3(_look.y, _look.x, 0.0)) * Vector3(-by.x, by.y, 0.0) * _distance)
		_distance = clampf(_distance / wider, 0.5, _core.size.length() * 4.0 + 2.0)
		_distance_to = _distance
	else:
		_step(Basis(Vector3.UP, _look.x) * Vector3(-by.x, 0.0, -by.y - log(wider)) * GRIP)


## Turns the head so that what was below the finger at `from` is below it at `to`. Exactly, because on an upright phone the
## picture is so high that an angle for each pixel would be far off at its ends.
func _pull(from: Vector2, to: Vector2) -> void:
	var a := camera.project_local_ray_normal(from)
	var b := camera.project_local_ray_normal(to)
	for ray: Vector3 in [a, b]:
		if -ray.z * cos(_look.y) - ray.y * sin(_look.y) < STEEP:
			_turn((from - to) * _angle_per_pixel(), false)
			return
	var thing := Basis.from_euler(Vector3(_look.y, _look.x, 0.0)) * a
	_look.y = clampf(asin(clampf(thing.y / Vector2(b.y, b.z).length(), -1.0, 1.0)) - atan2(b.y, -b.z), -1.5, 1.5)
	var now := Basis.from_euler(Vector3(_look.y, _look.x, 0.0)) * b
	_look.x = wrapf(_look.x + atan2(thing.x, thing.z) - atan2(now.x, now.z), -PI, PI)


# --- going somewhere


## Shows on the way where it goes, because the finger covered the place.
func go_to(spot: Vector3) -> void:
	super(spot)
	_glide.spot = spot
	_marker.global_position = spot + Vector3.UP * 0.01


## Searching a large scan would stop the picture for a moment on a phone, so it runs beside. _search() goes on from there.
func _click(at: Vector2) -> void:
	_apply()
	_asked = sight(at)


## There is nothing below a finger that is not there, so only taps are searched for.
func _search() -> void:
	if _task != -1 and WorkerThreadPool.is_task_completed(_task):
		_wait()
		if _asked == _searched and not _asked.is_empty():
			var line := _asked
			_asked = []
			if picking:
				if _found < INF:
					picked.emit(line[0] + line[1] * _found)
			else:
				var spot: Variant = _place_for(line, _found)
				if spot != null:
					go_to(spot)
	if _task == -1 and not _asked.is_empty():
		_searched = _asked
		var line := _asked
		var above := hidden_above()
		var scan := file
		_task = WorkerThreadPool.add_task(func() -> void: _found = scan.distance_along(line[0], line[1], above))
	_marker.visible = _glide.has("spot")
