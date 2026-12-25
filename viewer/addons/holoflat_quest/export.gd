@tool
extends EditorPlugin

var _export: AarExport


func _enter_tree() -> void:
	_export = AarExport.new()
	add_export_plugin(_export)


func _exit_tree() -> void:
	remove_export_plugin(_export)


class AarExport:
	extends EditorExportPlugin

	func _get_name() -> String:
		return "HoloQuest"

	func _supports_platform(platform: EditorExportPlatform) -> bool:
		return platform is EditorExportPlatformAndroid

	func _get_android_libraries(_platform: EditorExportPlatform, _debug: bool) -> PackedStringArray:
		return PackedStringArray(["holoflat_quest/holoflat-quest.aar"])
