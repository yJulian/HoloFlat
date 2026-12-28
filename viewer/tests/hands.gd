extends Node
## Uses the headset app like a person without controllers, with trackers that are made up:
## godot --path viewer res://tests/hands.tscn -- --headset-ui <scan.holo> [--out <folder>]

const MAIN := preload("res://main.tscn")
const TOUCH := "/interaction_profiles/oculus/touch_controller"

var main: Node
var aims: Array[XRControllerTracker] = []
var palms: Array[XRControllerTracker] = []
var failed := false


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	failed = failed or not ok


func _tracker(name_: String) -> XRControllerTracker:
	var t := XRControllerTracker.new()
	t.name = name_
	t.type = XRServer.TRACKER_CONTROLLER
	XRServer.add_tracker(t)
	return t


func _ready() -> void:
	for side: String in ["left", "right"]:
		aims.push_back(_tracker(side + "_hand"))
		palms.push_back(_tracker("/user/fbhandaim/" + side))
	main = MAIN.instantiate()
	add_child(main)
	while main.cloud == null or main.ui.is_open():
		await get_tree().process_frame
	hold(TOUCH)
	await wait(0.3) # the sorting begins
	var hands: Hands = main.hands

	# In place of what only the headset can give.
	var models: Array[MeshInstance3D] = []
	for c in hands._controllers:
		var m := MeshInstance3D.new()
		m.mesh = CapsuleMesh.new()
		(m.mesh as CapsuleMesh).radius = 0.035
		(m.mesh as CapsuleMesh).height = 0.16
		var skin := StandardMaterial3D.new()
		skin.albedo_color = Hands.SKIN
		m.material_override = skin
		m.rotation.x = -1.2
		c.add_child(m)
		models.push_back(m)
	Hands._light(hands)
	var head: Transform3D = main.camera.global_transform
	for i in 2:
		aims[i].set_pose("grip", _from_head(Vector3(-0.15 + 0.3 * i, -0.12, -0.5)), Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH)
	await wait(0.2)
	check(hands.is_visible_in_tree() and models[0].is_visible_in_tree() and models[1].is_visible_in_tree(), "both controllers can be seen in the scan")
	await shot("controllers")
	aims[0].profile = Hands.BARE
	await wait(0.1)
	check(not models[0].is_visible_in_tree() and models[1].is_visible_in_tree(), "a bare hand holds none")
	check(Hands.is_bare(main.left_hand) and not Hands.is_bare(main.right_hand), "each hand counts for itself")
	hold(Hands.BARE)

	# Jumping. The floor lies somewhere in front of the feet.
	var from := head.origin
	await point(1, from, _somewhere_to_go(from))
	var t: Dictionary = main.teleport.aim(main.right_hand.global_position, -main.right_hand.global_basis.z)
	check(t.valid, "the hand points to a place to stand")
	await pinch(1, 0.05)
	check(main.camera.global_position.is_equal_approx(from), "a short touch of the fingers does nothing")
	aims[1].set_input("trigger_click", true)
	await wait(0.4)
	check(main.pinching == main.right_hand and (main.arc.mesh as ImmediateMesh).get_surface_count() > 0, "the arc shows where it goes")
	await shot("pinch")
	aims[1].set_input("trigger_click", false)
	await wait(0.05)
	var now: Vector3 = main.camera.global_position
	check(Vector2(now.x - t.hit.x, now.z - t.hit.z).length() < 0.02, "letting go jumps there")
	check(main.pinching == null and (main.arc.mesh as ImmediateMesh).get_surface_count() == 0, "and the arc is gone")
	aims[1].set_input("trigger_click", true)
	await wait(0.4)
	lose(1)
	aims[1].set_input("trigger_click", false)
	await wait(0.05)
	check(main.camera.global_position.is_equal_approx(now) and main.pinching == null, "a hand that gets out of sight does not jump")

	# The menu, with the palm to the face.
	await point(0, from, _somewhere_to_go(from))
	palms[0].set_input("menu_gesture", true)
	aims[0].set_input("trigger_click", true)
	await wait(0.4)
	check(main.pinching == null, "the gesture for the menu does not aim")
	palms[0].set_input("menu_pressed", true)
	await wait(0.05)
	palms[0].set_input("menu_pressed", false)
	aims[0].set_input("trigger_click", false)
	check(main.ui.is_open() and main.passthrough, "it opens the menu")
	check(not hands.is_visible_in_tree(), "where the real hands can be seen")
	palms[0].set_input("menu_gesture", false)
	await wait(0.3)

	# Clicking and pulling.
	var clicked := [0]
	var cards := []
	for i in 24:
		cards.push_back(["Scan %d" % i, "259k splats", func() -> void: clicked[0] += 1, "", "cube"])
	main.ui.show_grid("scans", cards, [""], [])
	await wait(0.4)
	var ui: QuestUi = main.ui
	var list: ScrollContainer = ui._frame.find_children("*", "ScrollContainer", true, false)[0]
	var middle := list.get_global_rect().get_center()
	await point_at(ui, middle)
	aims[1].set_input("trigger_click", true)
	await wait(0.1)
	check(clicked[0] == 0, "nothing happens before the hand lets go")
	await point_at(ui, middle + Vector2(0, 15)) # the hand shakes
	aims[1].set_input("trigger_click", false)
	await wait(0.1)
	check(clicked[0] == 1, "then it clicks once: %d" % clicked[0])
	await point_at(ui, middle + Vector2(0, 100))
	aims[1].set_input("trigger_click", true)
	for i in 10:
		await point_at(ui, middle + Vector2(0, 100 - i * 20))
	aims[1].set_input("trigger_click", false)
	await wait(0.1)
	check(clicked[0] == 1 and list.scroll_vertical > 100, "pulling moves the page and does not click: %d pixels" % list.scroll_vertical)
	await shot("menu")
	hold(TOUCH)
	await point_at(ui, middle)
	aims[1].set_input("trigger_click", true)
	aims[1].set_input("trigger_click", false)
	await wait(0.1)
	check(clicked[0] == 2, "a controller clicks as before")
	get_tree().quit(int(failed))


func hold(what: String) -> void:
	for t in aims:
		t.profile = what


func lose(i: int) -> void:
	aims[i].set_pose("aim", Transform3D.IDENTITY, Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_NONE)


## Relative to the head, in the space of the trackers.
func _from_head(at: Vector3) -> Transform3D:
	return main.origin.global_transform.affine_inverse() * main.camera.global_transform * Transform3D(Basis.IDENTITY, at)


func point(i: int, from: Vector3, to: Vector3) -> void:
	var t := Transform3D(Basis.looking_at(to - from), from)
	aims[i].set_pose("aim", main.origin.global_transform.affine_inverse() * t, Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH)
	await wait(0.05)


func point_at(ui: QuestUi, pixel: Vector2) -> void:
	var size := (ui._quad.mesh as QuadMesh).size
	var at := (pixel / Vector2(QuestUi.PIXELS) - Vector2(0.5, 0.5)) * size * Vector2(1, -1)
	await point(1, ui.to_global(Vector3(0.1, -0.3, 0.7)), ui.to_global(Vector3(at.x, at.y, 0)))


func pinch(i: int, seconds: float) -> void:
	aims[i].set_input("trigger_click", true)
	await wait(seconds)
	aims[i].set_input("trigger_click", false)
	await wait(0.05)


## A direction in which the arc lands on the floor.
func _somewhere_to_go(from: Vector3) -> Vector3:
	for down: float in [-0.6, -0.9, -1.3, -2.0, -0.3, 0.0]:
		for a in 24:
			var d := Vector3(sin(a * TAU / 24.0), down, cos(a * TAU / 24.0)).normalized()
			var t: Dictionary = main.teleport.aim(from, d)
			if t.valid and Vector2(t.hit.x - from.x, t.hit.z - from.z).length() > 0.4:
				return from + d
	return from + Vector3.FORWARD


func wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func shot(name_: String) -> void:
	var args := OS.get_cmdline_user_args()
	if not args.has("--out"):
		return
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(args[args.find("--out") + 1].path_join(name_ + ".png"))
