class_name Egg
extends MeshInstance3D
## Another person in a meeting: an egg in the colour they chose, with their name above it. It leans with their head,
## and their voice comes out of it and bends it.

const HALF := 0.18 # of the height, in metres
const FOLLOW := 14.0 # per second; the poses come 20 times per second
const JUMP := 1.0 # metres; nobody walks that far between two poses
const START := 3 # pieces of speech that are kept back, so that gaps in the Wi-Fi are not heard
const LATE := 12
const READABLE := 2.5 # metres; further away the name grows, so that it always looks the same size

var color := Color.WHITE:
	set(c):
		color = c
		_material.set_shader_parameter("color", c)
var title := "":
	set(t):
		title = t
		_name.text = t
## What bends the egg, 0 to 1.
var voice := 0.0

var _material := ShaderMaterial.new()
var _phase := randf() * TAU
var _target := Transform3D.IDENTITY
var _seen := false
var _name := Label3D.new()
var _player := AudioStreamPlayer3D.new()
var _sound: AudioStreamGeneratorPlayback
var _room := 0 # samples that fit when nothing plays
var _speech: Array[PackedVector2Array] = []
var _speaking := false
var _held := 0.0
var _loud := 0.0


func _init() -> void:
	var ball := SphereMesh.new()
	ball.radius = 1.0
	ball.height = 2.0
	ball.radial_segments = 40
	ball.rings = 24
	mesh = ball
	custom_aabb = AABB(-Vector3.ONE * HALF * 1.6, Vector3.ONE * HALF * 3.2)
	_material.shader = preload("res://meet/egg.gdshader")
	_material.set_shader_parameter("size", HALF)
	material_override = _material
	visible = false
	_name.font = UiParts.font(600)
	_name.font_size = 56
	_name.outline_size = 14
	_name.outline_modulate = Color(0.05, 0.06, 0.08, 0.8)
	_name.pixel_size = 0.001
	_name.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_name.no_depth_test = true # after the splats, which would cover it
	_name.render_priority = 11
	_name.outline_render_priority = 10
	_name.top_level = true # stays above the egg when that leans
	add_child(_name)
	var stream := AudioStreamGenerator.new()
	stream.mix_rate = Voice.RATE
	stream.buffer_length = 0.5
	_player.stream = stream
	_player.unit_size = 3.0
	add_child(_player)


func _ready() -> void:
	_player.play()
	_sound = _player.get_stream_playback()
	_room = _sound.get_frames_available()


func move_to(head: Transform3D) -> void:
	_target = head
	if not _seen or global_position.distance_to(head.origin) > JUMP:
		_seen = true
		visible = true
		global_transform = head


func say(samples: PackedVector2Array) -> void:
	_speech.push_back(samples)
	if _speech.size() > LATE: # after a gap, so that the voice does not stay behind
		_speech = _speech.slice(-START)


func _process(delta: float) -> void:
	_play(delta)
	if _seen:
		global_transform = global_transform.interpolate_with(_target, 1.0 - exp(-FOLLOW * delta))
	var eye := get_viewport().get_camera_3d()
	if eye:
		var grow := maxf(1.0, global_position.distance_to(eye.global_position) / READABLE)
		_name.global_transform = Transform3D(Basis.from_scale(Vector3.ONE * grow), global_position + Vector3.UP * (HALF * 1.35 + 0.03 * grow))
	voice = lerpf(voice, _loud, 1.0 - exp(-(24.0 if _loud > voice else 9.0) * delta))
	_phase = fmod(_phase + delta * (1.2 + 5.0 * voice), TAU * 10.0) # all speeds in the shader are tenths
	_material.set_shader_parameter("voice", voice)
	_material.set_shader_parameter("phase", _phase)


func _play(delta: float) -> void:
	var ahead := _room - _sound.get_frames_available()
	if not _speaking:
		_held = 0.0 if _speech.is_empty() else _held + delta
		_speaking = _speech.size() >= START or _held > 0.2
	if not _speaking:
		_loud = 0.0
		return
	while not _speech.is_empty() and ahead < Voice.PACKET * START:
		var samples: PackedVector2Array = _speech.pop_front()
		_loud = clampf(sqrt(Voice.loudness(samples)) * 2.2 - 0.1, 0.0, 1.0)
		_sound.push_buffer(samples)
		ahead += samples.size()
	if ahead <= 0:
		_speaking = false
