extends Fixer
## Fixer without its program and without a graphics card. An answer is the picture with its brightness turned over.

var cards := "NVIDIA GeForce RTX 5070 Ti, 16303\n"
var there := true
var works := true
var _first := true


func installed() -> bool:
	return there


func _write_program() -> bool:
	return true


func _ask_card() -> String:
	return cards


func _open(_what: String) -> FileAccess:
	_first = true
	return null


func _hear(_pipe: FileAccess) -> Array:
	if _first:
		_first = false
		return [Answer.READY, 4, 0, "Fake".to_utf8_buffer()] if works else [Answer.PROBLEM, 9, 0, "No memory".to_utf8_buffer()]
	if not works:
		return [Answer.GONE]
	var data := _request.slice(12)
	for i in data.size():
		data[i] = 255 - data[i]
	return [Answer.PICTURE, _request.decode_u32(4), _request.decode_u32(8), data]


func _say(_pipe: FileAccess, _what: PackedByteArray) -> void:
	pass
