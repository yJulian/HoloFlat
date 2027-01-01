class_name CameraPicture
extends MeshInstance3D
## What the camera of the phone sees, behind everything else. Also gives the 3D camera the same view, so that the dots of the
## recording lie on the real things.

var _material := ShaderMaterial.new()
var _textures := {} # "y", "u", "v"


func _init() -> void:
	mesh = QuadMesh.new()
	(mesh as QuadMesh).size = Vector2(2, 2) # the shader puts it over the whole screen
	custom_aabb = AABB(Vector3.ONE * -1000, Vector3.ONE * 2000)
	_material.shader = preload("res://phone/camera_picture.gdshader")
	_material.render_priority = -128
	material_override = _material
	visible = false


## `frame` as in ArCamera.show().
func show_frame(frame: Dictionary, camera: Camera3D) -> void:
	var size := Vector2i(frame.w, frame.h)
	for key: String in ["y", "u", "v"]:
		var s := size if key == "y" else size / 2
		var image := Image.create_from_data(s.x, s.y, false, Image.FORMAT_R8, frame[key])
		var t: ImageTexture = _textures.get(key)
		if t and t.get_size() == Vector2(s):
			t.update(image)
		else:
			_textures[key] = ImageTexture.create_from_image(image)
			_material.set_shader_parameter(key + "_part", _textures[key])
	var lens: Array = frame.lens
	var turn := to_picture(frame.pose, frame.view)
	var screen := camera.get_viewport().get_visible_rect().size
	var up := half_view(lens, turn, screen.x / screen.y)
	_material.set_shader_parameter("turn", turn)
	_material.set_shader_parameter("lens", Vector4(lens[2] / lens[0], lens[3] / lens[1], lens[4] / lens[0], lens[5] / lens[1]))
	_material.set_shader_parameter("half_view", Vector2(up * screen.x / screen.y, up))
	camera.fov = rad_to_deg(2.0 * atan(up))
	visible = true


## From directions as the screen is held to those of the picture as the camera delivers it.
static func to_picture(pose: Array, view: Array) -> Basis:
	return Basis(Quaternion(pose[3], pose[4], pose[5], pose[6]).normalized().inverse() * Quaternion(view[3], view[4], view[5], view[6]).normalized())


## The tangent of half the angle from the bottom to the top of the screen, as large as the picture allows without an empty edge.
static func half_view(lens: Array, turn: Basis, aspect: float) -> float:
	var across: float = minf(lens[4], lens[0] - lens[4]) / lens[2]
	var along: float = minf(lens[5], lens[1] - lens[5]) / lens[3]
	if absf(turn.x.x) < 0.5: # the phone is upright, but the camera lies on its side
		var t := across
		across = along
		along = t
	return minf(along, across / aspect)
