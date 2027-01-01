class_name Hands
extends Node3D
## What the person holds in the room: the controllers as the headset draws them, or the bare hands with their
## fingers. Belongs below the XROrigin3D. The menus show the real room and with it the real hands, so this is only
## needed in a scan.
##
## Bare hands arrive at the same nodes as the controllers, with a pinch as "trigger_click". Only the palms are extra:
## turned to the face, they belong to the headset, and a pinch of the left one asks for the menu.

signal menu_wanted

const BARE := "/interaction_profiles/ext/hand_interaction_ext"
const LAYER := 1 << 10 # of their own, because nothing else in the room may be lit
const SKIN := Color(0.8, 0.82, 0.88)

var _controllers: Array[XRController3D] = [] # left, right
var _palms: Array[XRController3D] = []


## `with_models`: false where no headset could draw them.
func _init(with_models: bool) -> void:
	name = "Hands"
	for i in 2:
		var side: String = ["left", "right"][i]
		var palm := XRController3D.new()
		palm.tracker = "/user/fbhandaim/" + side
		palm.pose = &"default"
		add_child(palm)
		_palms.push_back(palm)
		var controller := XRController3D.new()
		controller.tracker = side + "_hand"
		controller.pose = &"grip"
		controller.show_when_tracked = true
		add_child(controller)
		_controllers.push_back(controller)
		if with_models:
			_add_models(i, side)
	_palms[0].button_pressed.connect(func(button: String) -> void:
		if button == "menu_pressed":
			menu_wanted.emit())
	for turn: Vector2 in [Vector2(-55, 25), Vector2(35, -150)]: # from above, and a weaker one from below
		var light := DirectionalLight3D.new()
		light.rotation_degrees = Vector3(turn.x, turn.y, 0)
		light.light_energy = 1.0 if turn.x < 0.0 else 0.5
		light.light_cull_mask = LAYER
		add_child(light)


## The names come from the OpenXR addon. The viewer for the PC is built without it.
func _add_models(i: int, side: String) -> void:
	if ClassDB.class_exists("OpenXRFbRenderModel"):
		var model: Node3D = ClassDB.instantiate("OpenXRFbRenderModel")
		model.set("render_model_type", i)
		model.connect("openxr_fb_render_model_loaded", func() -> void: _light(model))
		_controllers[i].add_child(model)
	if ClassDB.class_exists("OpenXRFbHandTrackingMesh"):
		var place := XRNode3D.new()
		place.tracker = "/user/hand_tracker/" + side
		place.show_when_tracked = true
		add_child(place)
		var hand: Node3D = ClassDB.instantiate("OpenXRFbHandTrackingMesh")
		hand.set("hand", i)
		var skin := StandardMaterial3D.new()
		skin.albedo_color = SKIN
		skin.roughness = 0.75
		hand.set("material", skin)
		hand.connect("openxr_fb_hand_tracking_mesh_ready", func() -> void: _light(hand))
		place.add_child(hand)
		var fingers := XRHandModifier3D.new()
		fingers.hand_tracker = place.tracker
		hand.add_child(fingers)


static func _light(model: Node) -> void:
	for mesh: MeshInstance3D in model.find_children("*", "MeshInstance3D", true, false):
		mesh.layers = LAYER


## Whether this is a hand without a controller.
static func is_bare(hand: XRNode3D) -> bool:
	var tracker := XRServer.get_tracker(hand.tracker) as XRPositionalTracker
	return tracker != null and tracker.profile == BARE


## Whether the palm is turned to the face. Then a pinch is meant for the headset.
func is_calling(hand: XRNode3D) -> bool:
	return is_bare(hand) and (_palms[0].is_button_pressed("menu_gesture") if hand.tracker == &"left_hand"
			else _palms[1].is_button_pressed("system_gesture"))


func _process(_delta: float) -> void:
	for c in _controllers:
		for model in c.get_children():
			(model as Node3D).visible = not is_bare(c)
