@tool
extends EditorPlugin
## Puts the library for the device into an Android app, see the folder android.

var _export: AarExport


func _enter_tree() -> void:
	_export = AarExport.new()
	add_export_plugin(_export)


func _exit_tree() -> void:
	remove_export_plugin(_export)


class AarExport:
	extends EditorExportPlugin

	func _get_name() -> String:
		return "HoloFlat"

	func _supports_platform(platform: EditorExportPlatform) -> bool:
		return platform is EditorExportPlatformAndroid

	func _is_for_phone() -> bool:
		return get_option("xr_features/xr_mode") == 0

	func _get_android_libraries(_platform: EditorExportPlatform, _debug: bool) -> PackedStringArray:
		return PackedStringArray(["holoflat/holoflat-phone.aar" if _is_for_phone() else "holoflat/holoflat-quest.aar"])

	## The same version as in android/phone/build.gradle.
	func _get_android_dependencies(_platform: EditorExportPlatform, _debug: bool) -> PackedStringArray:
		return PackedStringArray(["com.google.ar:core:1.58.0"] if _is_for_phone() else [])
