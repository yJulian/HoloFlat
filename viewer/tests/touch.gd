extends SceneTree
## godot --headless --path viewer --script tests/touch.gd
## Uses the controls of the phone with fingers that are made up, in a room that is only in memory.

const WIDE := Vector2i(1600, 720)
const HIGH := Vector2i(720, 1600)

var failed := false
var controls := TouchControls.new()
var camera := Camera3D.new()
var button := Button.new()
var pressed := [0]
var manifest := {}
var at := {} # where the fingers are


func _initialize() -> void:
	_run.call_deferred()


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func _run() -> void:
	root.size = WIDE
	controls.camera = camera
	controls.settings = Settings.new()
	controls.teleport = Teleport.new()
	root.add_child(camera)
	root.add_child(controls)
	button.position = Vector2(20, 20)
	button.size = Vector2(150, 80)
	button.pressed.connect(func() -> void: pressed[0] += 1)
	root.add_child(button)
	var file := room()
	manifest = file.manifest
	controls.teleport.setup(manifest)
	check(not controls.is_moving(), "without a scan nothing moves")
	controls.begin(file)
	controls.active = true
	await frames(3)
	check(Vector2i(root.get_visible_rect().size) == WIDE and not controls.is_moving(), "a phone that lies on its side")
	for size: Vector2i in [WIDE, HIGH]:
		root.size = size
		await frames(2)
		print("     %s" % size)
		await looking()
		await tapping()
		await walking()
		await changing_fingers()
		await overview()
	await stairs()
	await buttons()
	await forgetting()
	await picking()
	await turning_the_phone()
	check(Input.mouse_mode == Input.MOUSE_MODE_VISIBLE, "the mouse was never captured")
	controls.queue_free()
	await frames(2)
	quit(int(failed))


## 6 by 6 m, with a floor, a wall at the far end and a ceiling. Somebody walked everywhere but close to the walls.
func room() -> HoloFile:
	var f := HoloFile.new()
	var add := func(p: Vector3, size: Vector3) -> void:
		f.positions.push_back(p)
		f.position_data.append_array([p.x, p.y, p.z, 0.9])
		f.rotation_data.append_array([0.0, 0.0, 0.0, 1.0])
		f.scale_data.append_array([size.x, size.y, size.z, 0.0])
	for x in range(-30, 31):
		for z in range(-30, 31):
			add.call(Vector3(x, 0, z) * 0.1, Vector3(0.06, 0.001, 0.06))
			add.call(Vector3(x * 0.1, 2.6, z * 0.1), Vector3(0.06, 0.001, 0.06))
		for y in range(0, 26):
			add.call(Vector3(x * 0.1, y * 0.1, -3.0), Vector3(0.06, 0.06, 0.001))
	f.chunks = [[0, f.positions.size(), AABB(Vector3(-3, 0, -3), Vector3(6, 2.6, 6))]]
	var cells := []
	for x in range(-10, 10):
		for z in range(-10, 10):
			cells.push_back([(x + 0.5) * 0.25, 0.0, (z + 0.5) * 0.25])
	f.manifest = { "kind": "room", "min": [-3, 0, -3], "max": [3, 2.6, 3], "walk_cell": 0.25, "walkable": cells,
			"spawn": { "position": [0.1, 0.0, 1.1], "yaw": 0.0 } }
	return f


func looking() -> void:
	controls.start_again()
	await frames(2)
	var mid := middle()
	var eye := controls._eye
	for way: Vector2 in [Vector2(200, 90), Vector2(-250, 200), Vector2(100, -250)]:
		var thing := thing_at(mid)
		await down(0, mid)
		await move(0, mid + way)
		var off := camera.unproject_position(thing).distance_to(mid + way)
		check(off < 1.0, "one finger pulls the view along: %.2f pixels off" % off)
		check(controls.is_moving(), "a finger on the scan counts as moving")
		await up(0)
		check(not controls.is_moving() and controls._eye == eye, "without it nothing moves, and it went nowhere")
	controls.start_again()
	controls.look(Vector2(0, -80))
	await frames(2)
	var turn := controls._look.x
	await down(0, mid)
	await move(0, mid + Vector2(150, 0))
	await up(0)
	check(absf(angle_difference(turn, controls._look.x)) < 0.6, "looking down, the picture does not spin")


func tapping() -> void:
	controls.start_again()
	controls.look(Vector2(0, -30))
	await frames(2)
	var spot := Vector3(0.6, 0.0, -0.9)
	await tap(camera.unproject_position(spot))
	await until(func() -> bool: return not controls._glide.is_empty())
	await frames(1)
	check(controls.is_moving() and controls._marker.visible and controls._marker.global_position.distance_to(spot) < 0.3, "a tap goes, and a ring shows where")
	await rest()
	check(beside(spot) < 0.25 and absf(controls._eye.y - 1.6) < 0.01, "a tap on the floor goes there: %.2f m off" % beside(spot))
	check(not controls._marker.visible and not controls.is_moving(), "then the ring is gone")
	controls.start_again()
	await frames(2)
	spot = Vector3(-0.5, 1.7, -3.0)
	await tap(camera.unproject_position(spot))
	await until(func() -> bool: return not controls._glide.is_empty())
	await rest()
	check(beside(spot) < 1.0 and absf(controls._eye.y - 1.6) < 0.01, "a tap on the wall goes next to it: %.2f m" % beside(spot))
	controls.start_again()
	controls.look(Vector2(0, -30))
	await frames(2)
	await down(0, middle())
	await create_timer(TouchControls.TAP + 0.1).timeout
	await up(0)
	await stays("a long touch goes nowhere")
	await down(0, middle())
	await move(0, middle() + Vector2(100, 0))
	await move(0, middle())
	await up(0)
	await stays("nor does a finger that went away and came back")
	await tap(middle())
	await until(func() -> bool: return not controls._glide.is_empty())
	await two(Vector2(0, 40), 1.0)
	check(controls._glide.is_empty(), "two fingers stop the way to a place")
	await stays("and it stays there")


func walking() -> void:
	controls.start_again()
	controls.look(Vector2(-90, -20)) # along x
	await frames(2)
	var ahead := flat(-camera.global_basis.z)
	var right := flat(camera.global_basis.x)
	var look := controls._look
	for t: Array in [[Vector2(0, 120), 1.0, ahead, "two fingers down walk ahead"], [Vector2(0, -120), 1.0, -ahead, "up: back"],
			[Vector2(-120, 0), 1.0, right, "to the left: to the right"], [Vector2(120, 0), 1.0, -right, "to the right: to the left"],
			[Vector2.ZERO, 1.6, ahead, "apart: ahead"], [Vector2.ZERO, 0.6, -ahead, "together: back"]]:
		var before := controls._eye
		await two(t[0], t[1])
		var way := controls._eye - before
		check(way.length() > 0.1 and way.length() < 2.0 and way.normalized().dot(t[2]) > 0.99, "%s: %.2f m" % [t[3], way.length()])
	check(controls._look.is_equal_approx(look) and absf(controls._eye.y - 1.6) < 0.01, "at the same height, and the view does not turn")
	await stays("two fingers are no tap")
	for i in 20:
		await two(Vector2(0, 200), 1.0)
	check(controls._eye.x > -3.6 and controls._eye.x < 3.6, "nobody gets lost outside")


func changing_fingers() -> void:
	controls.start_again()
	await frames(2)
	var mid := middle()
	await down(0, mid)
	await down(1, mid + Vector2(200, 0))
	await move(0, mid + Vector2(0, 30))
	await move(1, mid + Vector2(200, 30))
	var before := camera.global_transform
	await up(0)
	await frames(2)
	check(camera.global_transform.is_equal_approx(before), "from two fingers to one: no jump")
	var thing := thing_at(at[1])
	await move(1, at[1] + Vector2(-80, 20))
	check(camera.unproject_position(thing).distance_to(at[1]) < 1.0, "and the other one goes on pulling")
	before = camera.global_transform
	await down(2, mid)
	check(camera.global_transform.is_equal_approx(before), "a second one again: no jump")
	await down(3, mid + Vector2(-100, 100))
	await move(3, mid + Vector2(100, 200))
	check(camera.global_transform.is_equal_approx(before), "a third finger is ignored")
	await up(1)
	await up(2)
	await move(3, mid)
	check(camera.global_transform.is_equal_approx(before) and not controls.is_moving(), "also after the others are gone")
	await up(3)
	await stays("and none of them was a tap")
	await down(0, mid)
	await down(1, mid + Vector2(200, 0))
	await up(1)
	await up(0)
	await stays("a second finger makes the first one no tap")


func overview() -> void:
	controls.start_again()
	controls.set_mode(DesktopControls.OVERVIEW)
	await rest()
	var mid := middle()
	var seen := true
	for x: float in [-3.0, 3.0]:
		for z: float in [-3.0, 3.0]:
			seen = seen and root.get_visible_rect().has_point(camera.unproject_position(Vector3(x, 0, z)))
	check(seen, "the overview shows everything")
	var pivot := controls._pivot
	var look := controls._look
	var far := controls._distance
	await down(0, mid)
	await move(0, mid + Vector2(100, -40))
	await up(0)
	check(controls._look.x < look.x and controls._look.y > look.y and controls._pivot == pivot, "one finger turns around the scan")
	check(camera.unproject_position(pivot).distance_to(mid) < 1.0 and absf(camera.global_position.distance_to(pivot) - far) < 0.01, "which stays in the middle")
	await two(Vector2(70, 50), 1.0)
	var off := camera.unproject_position(pivot).distance_to(mid + Vector2(70, 50))
	check(off < 25.0 and absf(controls._distance - far) < 0.01, "two fingers shift it: %.1f pixels off" % off)
	await two(Vector2.ZERO, 1.5)
	check(absf(controls._distance - far / 1.5) < 0.05, "apart: closer")
	await two(Vector2.ZERO, 1.0 / 1.5)
	check(absf(controls._distance - far) < 0.05, "together: farther away")
	check(not controls.is_moving() and controls.mode == DesktopControls.OVERVIEW, "and it rests")
	var spot := Vector3(0.9, 0.0, 0.4)
	await tap(camera.unproject_position(spot))
	await until(func() -> bool: return controls.mode == DesktopControls.WALK)
	await rest()
	check(controls.mode == DesktopControls.WALK and beside(spot) < 0.25 and absf(controls._eye.y - 1.6) < 0.01, "a tap goes inside there: %.2f m off" % beside(spot))


## A floor plan with a stair, as if the scan had one.
func stairs() -> void:
	var plan := manifest.duplicate()
	plan.walkable = []
	for x in range(-10, 10):
		for z in range(-10, 10):
			plan.walkable.push_back([(x + 0.5) * 0.25, clampf(-z * 0.15, 0.0, 1.2), (z + 0.5) * 0.25])
	controls.teleport.setup(plan)
	controls.start_again()
	await frames(2)
	for i in 4:
		await two(Vector2(0, 250), 1.0)
	check(controls.ground() > 0.5, "two fingers walk up a stair: %.2f m" % controls.ground())
	await rest()
	check(absf(controls._eye.y - controls.ground() - 1.6) < 0.01, "and it moves until the eyes are as high above it as before")
	for i in 5:
		await two(Vector2(0, -250), 1.0)
	await rest()
	check(absf(controls.ground()) < 0.01 and absf(controls._eye.y - 1.6) < 0.01, "and down again")
	controls.teleport.setup(manifest)


func buttons() -> void:
	controls.start_again()
	controls.look(Vector2(0, -30))
	await frames(2)
	var before := camera.global_transform
	var on := button.get_global_rect().get_center()
	await down(0, on)
	await move(0, middle())
	check(camera.global_transform.is_equal_approx(before) and not controls.is_moving(), "a finger that began on a button does not move the view")
	await move(0, on)
	await up(0)
	await stays("nor does it go anywhere")
	check(pressed[0] == 1, "but it presses the button")
	await down(0, middle())
	await move(0, on)
	check(not camera.global_transform.is_equal_approx(before), "a finger from the scan moves the view also above a button")
	await up(0)
	check(not controls.is_moving() and pressed[0] == 1, "and is lifted there without pressing it")
	before = camera.global_transform
	var click := InputEventMouseButton.new()
	click.button_index = MOUSE_BUTTON_LEFT
	click.position = middle()
	click.pressed = true
	await send(click)
	var motion := InputEventMouseMotion.new()
	motion.position = middle() + Vector2(90, 0)
	motion.relative = Vector2(90, 0)
	motion.screen_relative = motion.relative
	await send(motion)
	click = click.duplicate()
	click.pressed = false
	await send(click)
	await stays("the mouse does nothing")
	check(camera.global_transform.is_equal_approx(before) and not controls._marker.visible, "and has no ring below it")


func forgetting() -> void:
	for how: String in ["focus", "pause", "page", "cancel"]:
		controls.start_again()
		controls.look(Vector2(0, -30))
		await frames(2)
		var before := camera.global_transform
		await down(0, middle())
		match how:
			"focus": controls.notification(Node.NOTIFICATION_APPLICATION_FOCUS_OUT)
			"pause": controls.notification(Node.NOTIFICATION_APPLICATION_PAUSED)
			"page": controls.active = false
			"cancel": await touch(0, middle(), false, true)
		check(not controls.is_moving(), how + " forgets the fingers")
		controls.active = true
		await move(0, middle() + Vector2(5, 0))
		await up(0)
		await stays(how + " is no tap")
		check(camera.global_transform.is_equal_approx(before), "and the rest of the movement does not count")
	controls.active = false
	await tap(middle())
	controls.active = true
	await stays("a touch below a page does nothing")
	await down(0, middle()) # a tap whose search is not done yet
	touch(0, middle(), false)
	controls.active = false
	controls.active = true
	await stays("a page that opens right after a tap stops it")


func picking() -> void:
	controls.start_again()
	await frames(2)
	var points := []
	controls.picked.connect(func(p: Vector3) -> void: points.push_back(p))
	controls.picking = true
	var spot := Vector3(0.5, 1.4, -3.0)
	await tap(camera.unproject_position(spot))
	await until(func() -> bool: return not points.is_empty())
	check(points.size() == 1 and points[0].distance_to(spot) < 0.05 and not controls.is_moving(), "while picking, a tap chooses a point")
	controls.picking = false


func turning_the_phone() -> void:
	var across := func() -> float: return rad_to_deg(2.0 * atan(tan(deg_to_rad(camera.fov) / 2.0) * root.size.x / root.size.y))
	root.size = WIDE
	await frames(2)
	check(absf(camera.fov - controls.settings.of("fov")) < 0.01, "on its side: the field of view as in the settings")
	await down(0, middle())
	root.size = HIGH
	await frames(2)
	check(across.call() > 45.0 and camera.fov < 110.1, "upright: %.0f degrees from side to side and %.0f from top to bottom" % [across.call(), camera.fov])
	check(not controls.is_moving(), "turning the phone forgets the fingers")
	await up(0)
	controls.settings.put("fov", 100.0)
	controls.apply_fov()
	check(camera.fov < 110.1, "never more than 110 degrees")
	controls.settings.put("fov", 65.0)
	root.size = Vector2i(1000, 1000)
	await frames(2)
	check(absf(camera.fov - 65.0) < 0.01, "a square window is like one on its side")


# --- a person at the phone


func middle() -> Vector2:
	return (root.get_visible_rect().size / 2.0).round()


## Something 2 m away that is seen there.
func thing_at(where: Vector2) -> Vector3:
	return camera.project_ray_origin(where) + camera.project_ray_normal(where) * 2.0


func flat(v: Vector3) -> Vector3:
	return Vector3(v.x, 0.0, v.z).normalized()


func beside(spot: Vector3) -> float:
	return Vector2(controls._eye.x - spot.x, controls._eye.z - spot.z).length()


func frames(n: int) -> void:
	for i in n:
		await process_frame


func until(done: Callable) -> void:
	var end := Time.get_ticks_msec() + 5000
	while not done.call() and Time.get_ticks_msec() < end:
		await process_frame
	if not done.call():
		check(false, "took too long")


func rest() -> void:
	await until(func() -> bool: return not controls.is_moving())


## Waits long enough for the search after a tap.
func stays(what: String) -> void:
	var eye := controls._eye
	var mode := controls.mode
	await create_timer(0.3).timeout
	check(controls._eye.is_equal_approx(eye) and controls.mode == mode and not controls.is_moving(), what)


func send(e: InputEvent) -> void:
	Input.parse_input_event(e)
	Input.flush_buffered_events()
	await frames(2)


func touch(finger: int, where: Vector2, on: bool, canceled := false) -> void:
	var e := InputEventScreenTouch.new()
	e.index = finger
	e.position = where
	e.pressed = on
	e.canceled = canceled
	at[finger] = where
	await send(e)


func down(finger: int, where: Vector2) -> void:
	await touch(finger, where, true)


func up(finger: int) -> void:
	await touch(finger, at[finger], false)


## In several steps, as a finger does.
func move(finger: int, to: Vector2) -> void:
	var from: Vector2 = at[finger]
	for i in range(1, 6):
		var e := InputEventScreenDrag.new()
		e.index = finger
		e.position = from.lerp(to, i / 5.0)
		e.relative = (to - from) / 5.0
		e.screen_relative = e.relative
		at[finger] = e.position
		await send(e)


func tap(where: Vector2) -> void:
	await down(0, where)
	await up(0)


## Two fingers 200 pixels apart around the middle, which move by `by` and then are `wider` times as far apart.
func two(by: Vector2, wider: float) -> void:
	var mid := middle()
	var half := Vector2(100, 0)
	await down(0, mid - half)
	await down(1, mid + half)
	for i in range(1, 6):
		for finger in 2:
			var e := InputEventScreenDrag.new()
			e.index = finger
			e.position = mid + by * i / 5.0 + half * (finger * 2 - 1) * lerpf(1.0, wider, i / 5.0)
			at[finger] = e.position
			await send(e)
	await up(0)
	await up(1)
