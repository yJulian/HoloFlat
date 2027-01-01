class_name Phone
extends Node
## Everything that only the phone app has: the camera behind the dots while recording, fingers that move through a scan, and
## the buttons over both. Unlike on the headset it is all one process, and the pages cover the rest.

signal menu_wanted
signal finish_wanted

const CAMERA := "android.permission.CAMERA"
const RATE := 60.0 # frames per second are enough, also on screens that could show 120
const SHARPEST := 1000.0 # pixels across the shorter side; many screens have more than one can see, and splats cost per pixel
const PATIENCE := 10.0 # seconds for Google to tell whether ARCore runs here
const NOTE := "Recording runs on Google Play Services for AR (ARCore), which is provided by Google and governed by the Google Privacy Policy. The photos only go to the PC or server that you choose."

var touch := TouchControls.new()
var hud := PhoneHud.new()
var picture := CameraPicture.new()
var _ui: PhoneUi
var _recorder: PhoneRecorder
var _plugin: Object
var _turning := false # the screen may turn with the phone


func _init(ui: PhoneUi, recorder: Recorder, camera: Camera3D, teleport: Teleport, choices: Settings) -> void:
	_ui = ui
	_recorder = recorder as PhoneRecorder
	touch.camera = camera
	touch.teleport = teleport
	touch.settings = choices
	add_child(touch)
	add_child(hud)
	add_child(picture)
	hud.menu_wanted.connect(menu_wanted.emit)
	hud.finish_wanted.connect(finish_wanted.emit)
	hud.overview_wanted.connect(func() -> void:
		touch.set_mode(DesktopControls.WALK if touch.mode == DesktopControls.OVERVIEW else DesktopControls.OVERVIEW))
	touch.mode_changed.connect(func() -> void: hud.set_overview(touch.mode == DesktopControls.OVERVIEW))
	if _recorder:
		_recorder.shown.connect(func(frame: Dictionary) -> void: picture.show_frame(frame, camera))


func _ready() -> void:
	if Engine.has_singleton("HoloPhone"):
		_plugin = Engine.get_singleton("HoloPhone")
	Engine.max_fps = int(RATE)
	DisplayServer.screen_set_orientation(DisplayServer.SCREEN_PORTRAIT)
	get_window().size_changed.connect(_fit)
	_fit()


## The layout is as wide as in phone_ui.gd, however many pixels the screen has.
func _fit() -> void:
	var w := get_window()
	var size := Vector2(w.size)
	var unit := minf(size.x, size.y) / PhoneUi.WIDTH_UNITS
	if unit <= 0.0:
		return
	w.content_scale_mode = Window.CONTENT_SCALE_MODE_CANVAS_ITEMS
	w.content_scale_aspect = Window.CONTENT_SCALE_ASPECT_IGNORE
	w.content_scale_size = Vector2i((size / unit).round())
	get_viewport().scaling_3d_scale = minf(1.0, SHARPEST / minf(size.x, size.y))
	var edges := Vector4.ZERO
	if OS.has_feature("mobile"):
		var safe := Rect2(DisplayServer.get_display_safe_area())
		var at := Vector2(w.position)
		edges = Vector4(safe.position.x - at.x, safe.position.y - at.y, at.x + size.x - safe.end.x, at.y + size.y - safe.end.y) / unit
		edges = edges.max(Vector4.ZERO)
	_ui.keep_inside(edges)
	hud.keep_inside(edges)


## Every frame.
func update(cloud: SplatCloud) -> void:
	var recording := _recorder != null and _recorder.running
	var open := _ui.is_open()
	touch.set_process(not recording) # or both would move the camera
	touch.active = cloud != null and not open and not recording
	picture.visible = picture.visible and recording
	hud.show_for(recording and not open, touch.active)
	OS.low_processor_usage_mode = open # pages stand still
	if cloud: # seen from above, without what would hide the room
		(cloud.material_override as ShaderMaterial).set_shader_parameter("ceiling", minf(touch.hidden_above(), 1e9))
	if _turning == open: # pages are made for an upright phone
		_turning = not open
		DisplayServer.screen_set_orientation(DisplayServer.SCREEN_SENSOR if _turning else DisplayServer.SCREEN_PORTRAIT)


func pick_file() -> void:
	if _plugin:
		_plugin.pickFile()


## Asks for whatever recording needs. Returns why it is not possible, "" if it is.
func prepare_recording() -> String:
	if _plugin == null:
		return "Recording only works on an Android phone."
	if not OS.get_granted_permissions().has(CAMERA):
		OS.request_permission(CAMERA)
		var r: Array = await get_tree().on_request_permissions_result
		if not r[1]:
			return "The phone cannot record without access to the camera."
	var waited := 0.0
	while _plugin.canRecord() == "wait" and waited < PATIENCE:
		await get_tree().create_timer(0.2).timeout
		waited += 0.2
	match _plugin.canRecord():
		"ready":
			return ""
		"install":
			_plugin.install()
			return "Recording needs Google Play Services for AR. Install them and start again."
	return "Google's ARCore does not run on this phone, so it cannot tell where a photo was taken. Looking at scans works."
