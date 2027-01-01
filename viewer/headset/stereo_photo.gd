class_name StereoPhoto
extends MeshInstance3D
## A photo of a recording in 3D, on the panel in the room (in the window, StereoWindow.kt shows it): the left eye sees the photo of the left camera
## and the right eye that of the right one. The cameras do not look exactly the same way, so both photos
## are turned into one common view first. Without that the eyes would have to squint.

const ON_THE_PANEL := 1.0 # metres; things this far from the cameras lie on the panel, the rest behind it
const WIDEST := 0.7 # tangent of half the angle that is shown, the cameras see 0.74
const PIXELS := 1024 # more than the headset can show at this size


func _init() -> void:
	mesh = QuadMesh.new()
	var mat := ShaderMaterial.new()
	mat.shader = preload("res://headset/stereo_photo.gdshader")
	mat.render_priority = 21 # on top of the panel, below the pointer
	material_override = mat
	visible = false


## Name of the photo that the other camera took at the same time, "" for recordings with one camera.
static func other(file: String) -> String:
	return file.replace("_left.", "_right.") if file.contains("_left.") else ""


## The common view of a photo and the one of the other camera, see arrange(). {} if there is no usable
## pair. `file` is the left photo.
static func find(file: String, aspect: float) -> Dictionary:
	var names: Array[String] = [file, other(file)]
	if names[1] == "" or not FileAccess.file_exists(names[1]):
		return {}
	var frames := [{}, {}]
	var index := FileAccess.open(file.get_base_dir().get_base_dir() + "/frames.jsonl", FileAccess.READ)
	while index and not index.eof_reached():
		var line := index.get_line()
		for i in 2:
			if line.contains("images/" + names[i].get_file()):
				var f: Variant = JSON.parse_string(line)
				frames[i] = f if f is Dictionary else {}
	if frames[0].is_empty() or frames[1].is_empty():
		return {}
	return arrange(frames[0], frames[1], aspect)


## The same with both photos. Takes a while, so it is meant for another thread.
static func read(file: String, aspect: float) -> Dictionary:
	var view := find(file, aspect)
	if view.is_empty():
		return {}
	view.photos = []
	for n: String in [file, other(file)]:
		var image := Image.load_from_file(n)
		if image == null or image.is_empty():
			return {}
		image.resize(PIXELS, PIXELS * image.get_height() / image.get_width(), Image.INTERPOLATE_BILINEAR)
		image.generate_mipmaps()
		view.photos.push_back(image)
	return view


## The common view of two photos, from their lines in frames.jsonl. Sideways is the line between the
## cameras, because the eyes lie side by side as well.
static func arrange(left: Dictionary, right: Dictionary, aspect: float) -> Dictionary:
	var poses: Array[Transform3D] = []
	var lenses: Array[Vector4] = []
	for f: Dictionary in [left, right]:
		poses.push_back(Transform3D(Basis(Quaternion(f.rot[0], f.rot[1], f.rot[2], f.rot[3]).normalized()),
				Vector3(f.pos[0], f.pos[1], f.pos[2])))
		lenses.push_back(Vector4(f.fx / f.w, f.fy / f.h, f.cx / f.w, f.cy / f.h))
	var across := poses[1].origin - poses[0].origin
	if across.length() < 0.03 or across.length() > 0.12: # moved too fast between the two
		return {}
	var x := across.normalized()
	var z := poses[0].basis.z + poses[1].basis.z
	z = (z - x * z.dot(x)).normalized()
	var common := Basis(x, z.cross(x), z)
	var view := { "turns": [poses[0].basis.inverse() * common, poses[1].basis.inverse() * common], "lenses": lenses,
			"shift": across.length() / 2.0 / ON_THE_PANEL }
	var half := Vector2(WIDEST, WIDEST / aspect)
	while half.x > 0.3 and not _is_covered(view, half):
		half *= 0.98
	view.half = half
	return view


## Where something in direction `ray` of the common view is in photo `i`, from 0 to 1 and top down.
static func place(view: Dictionary, i: int, ray: Vector3) -> Vector2:
	var c: Vector3 = view.turns[i] * ray
	var lens: Vector4 = view.lenses[i]
	return Vector2(lens.z - lens.x * c.x / c.z, lens.w + lens.y * c.y / c.z)


## What lies in the corners of the picture for each eye, clockwise from the top left: first the four places
## in the left photo, then those in the right one.
static func corners(view: Dictionary, half: Vector2) -> PackedVector2Array:
	var all := PackedVector2Array()
	for i in 2:
		for corner: Vector2 in [Vector2(-1, 1), Vector2(1, 1), Vector2(1, -1), Vector2(-1, -1)]:
			var p := corner * half
			all.push_back(place(view, i, Vector3(p.x + (view.shift if i == 0 else -view.shift), p.y, -1.0)))
	return all


static func _is_covered(view: Dictionary, half: Vector2) -> bool:
	for at in corners(view, half):
		if not Rect2(0, 0, 1, 1).has_point(at):
			return false
	return true


## `area` is the place of the photo on a page of `page` pixels that is `width` metres wide.
func present(view: Dictionary, area: Rect2, page: Vector2, width: float) -> void:
	var scale_ := width / page.x
	var middle := area.get_center() - page / 2.0
	position = Vector3(middle.x, -middle.y, 0.0) * scale_
	(mesh as QuadMesh).size = area.size * scale_
	var mat := material_override as ShaderMaterial
	for i in 2:
		var eye := "left" if i == 0 else "right"
		mat.set_shader_parameter(eye + "_photo", ImageTexture.create_from_image(view.photos[i]))
		mat.set_shader_parameter(eye + "_turn", view.turns[i])
		mat.set_shader_parameter(eye + "_lens", view.lenses[i])
	mat.set_shader_parameter("shift", view.shift)
	mat.set_shader_parameter("half_view", view.half)
	mat.set_shader_parameter("size", area.size)
	visible = true
