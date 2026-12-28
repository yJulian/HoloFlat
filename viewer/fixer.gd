class_name Fixer
extends Node
## NVIDIA Fixer: a neural network that repairs streaks, blur and holes in pictures of splats. It runs in a program of its
## own (fixer/server.py), because it needs Python and CUDA. This node finds out whether the PC can do that, loads what is
## needed when the user wants it, and hands over pictures. Nothing here ever waits in the main thread.

signal changed # `state`, `text` or `share`
signal _answered(answer: Array)

enum { CHECKING, IMPOSSIBLE, MISSING, LOADING, OFF, STARTING, READY, BROKEN }
enum Answer { READY, PICTURE, PROBLEM, PROGRESS, GONE } # the first four as in server.py

const LEAST_MEMORY := 5800 # MiB. Cards with 6 GB report a little less
const DONE := "complete-1" # an empty file that is written last. Another number loads everything again
const UV := "https://github.com/astral-sh/uv/releases/download/0.14.0/uv-x86_64-pc-windows-msvc.zip"
const UV_SHA256 := "4599e5fcab7f4eb1c1524c2ead0a95f825971b5d32015cdc22477193b4b7e27f"
const PYTHON := "3.12.16"
const MAGIC := 0x58494648 # "HFIX"

var state := CHECKING
var text := "" # why it is impossible or broken, what is being loaded, or the name of the graphics card
var share := -1.0 # of the loading, less than 0 if unknown
var last_ms := 0 # how long the last picture took
var folder := ""

var _thread: Thread
var _pid := -1
var _stop := false
var _work := Semaphore.new()
var _request := PackedByteArray()
var _busy := false


func _init() -> void:
	folder = OS.get_environment("HOLOFLAT_FIXER")
	if folder == "":
		folder = _home().path_join("fixer")


## The folder of HoloFlat with "data" in it, so that everything stays together. The viewer alone uses its own folder.
static func _home() -> String:
	if OS.has_feature("editor"):
		return ProjectSettings.globalize_path("res://").trim_suffix("/").get_base_dir()
	var here := OS.get_executable_path().get_base_dir()
	return here.get_base_dir() if FileAccess.file_exists(here.get_base_dir().path_join("holoflat.exe")) else here


func _exit_tree() -> void:
	_end()


## Finds out whether this PC can use Fixer. `state` changes a moment later.
func check() -> void:
	_begin(_look, CHECKING)


## Loads about 8 GB. What was loaded before is kept if it is interrupted.
func install() -> void:
	if state in [MISSING, BROKEN]:
		_begin(_install, LOADING)


func start() -> void:
	if state in [OFF, BROKEN]:
		_begin(_serve, STARTING)


## Frees the memory of the graphics card, or ends the loading.
func stop() -> void:
	if state in [LOADING, STARTING, READY]:
		_end()
		_become(OFF if installed() else MISSING)


func installed() -> bool:
	return FileAccess.file_exists(folder.path_join(DONE))


func is_free() -> bool:
	return state == READY and not _busy


## Returns null if it did not work. Both sides of the picture must be multiples of 16.
func fix(picture: Image) -> Image:
	if state != READY or _busy:
		return null
	_busy = true
	var began := Time.get_ticks_msec()
	picture.convert(Image.FORMAT_RGB8)
	var head := PackedByteArray()
	head.resize(12)
	head.encode_u32(0, MAGIC)
	head.encode_u32(4, picture.get_width())
	head.encode_u32(8, picture.get_height())
	_request = head + picture.get_data()
	_work.post()
	var a: Array = await _answered
	_busy = false
	if a[0] != Answer.PICTURE:
		return null
	last_ms = Time.get_ticks_msec() - began
	return Image.create_from_data(a[1], a[2], false, Image.FORMAT_RGB8, a[3])


# --- threads


func _begin(what: Callable, now: int) -> void:
	_end()
	_stop = false
	_become(now)
	_thread = Thread.new()
	_thread.start(what)


func _end() -> void:
	_stop = true
	if _thread == null:
		return
	_request = PackedByteArray()
	_work.post()
	while _thread.is_alive():
		if _pid > 0: # it may have been started only now
			OS.kill(_pid)
		OS.delay_msec(5)
	_thread.wait_to_finish()
	_thread = null
	_pid = -1
	_work = Semaphore.new()
	if _busy:
		_answered.emit([Answer.GONE])


func _become(now: int, text_ := "", share_ := -1.0) -> void:
	state = now
	text = text_
	share = share_
	changed.emit()


## For the threads. After _end() nothing they say counts any more.
func _tell(now: int, text_ := "", share_ := -1.0) -> void:
	var thread := _thread
	(func() -> void:
		if thread == _thread and not _stop:
			_become(now, text_, share_)).call_deferred()


func _look() -> void:
	var problem := "" if _on_processor() else judge(_ask_card())
	if problem != "":
		_tell(IMPOSSIBLE, problem)
	else:
		_tell(OFF if installed() else MISSING)


## For tests on a PC without NVIDIA. A picture takes half a minute then.
static func _on_processor() -> bool:
	return OS.get_environment("HOLOFLAT_FIXER_CPU") == "1"


## Replaced by tests, like the other functions that start programs.
func _ask_card() -> String:
	var said := []
	var program := OS.get_environment("SystemRoot").path_join("System32/nvidia-smi.exe") # comes with every driver of NVIDIA
	if not FileAccess.file_exists(program):
		return ""
	var code := OS.execute(program, ["--query-gpu=name,memory.total", "--format=csv,noheader,nounits"], said)
	return said[0] if code == 0 and not said.is_empty() else ""


## Why Fixer cannot run with these graphics cards, or an empty text. One line each, "NVIDIA GeForce RTX 5070 Ti, 16303".
static func judge(cards: String) -> String:
	if not OS.has_feature("windows") or not OS.has_feature("x86_64"):
		return "Only for Windows"
	var best := -1
	for line in cards.split("\n", false):
		var memory := line.get_slice(",", line.get_slice_count(",") - 1).strip_edges()
		if line.contains(",") and memory.is_valid_int():
			best = maxi(best, memory.to_int())
	if best < 0:
		return "Needs an NVIDIA graphics card"
	if best < LEAST_MEMORY:
		return "Needs a graphics card with 6 GB, this one has %.0f GB" % (best / 1024.0)
	return ""


func _install() -> void:
	var problem := _load_all()
	if problem == "":
		FileAccess.open(folder.path_join(DONE), FileAccess.WRITE)
		problem = "" if installed() else "Cannot write to %s" % folder
	if problem != "":
		_tell(BROKEN, problem)
	else:
		_tell(OFF)


func _load_all() -> String:
	if DirAccess.make_dir_recursive_absolute(folder) != OK or not _write_program():
		return "Cannot write to %s" % folder
	_tell(LOADING, "Loading Python")
	var uv := folder.path_join("uv.exe") # loads Python and its packages
	if not FileAccess.file_exists(uv):
		var system := OS.get_environment("SystemRoot").path_join("System32")
		var zip := folder.path_join("uv.zip")
		var problem := _run(system.path_join("curl.exe"), ["-sSfL", "--retry", "3", "-o", zip, UV])
		if problem != "":
			return problem
		if FileAccess.get_sha256(zip) != UV_SHA256:
			return "A file arrived damaged. Please try again"
		problem = _run(system.path_join("tar.exe"), ["-xf", zip, "-C", folder, "uv.exe"])
		DirAccess.remove_absolute(zip)
		if problem != "":
			return problem
	# Python stays in the folder as well, and nothing that is installed on the PC is used or changed.
	OS.set_environment("UV_PYTHON_INSTALL_DIR", folder.path_join("python"))
	var common := ["--quiet", "--no-config", "--no-cache"]
	var packages := folder.path_join("env/complete-" + FileAccess.get_sha256(folder.path_join("requirements.txt")).left(16))
	if not FileAccess.file_exists(packages):
		var problem := _run(uv, ["venv", "--clear", "--python", PYTHON, "--managed-python", folder.path_join("env")] + common)
		if problem != "":
			return problem
		_tell(LOADING, "Loading PyTorch, 3.5 GB")
		problem = _run(uv, ["pip", "install", "--python", folder.path_join("env/Scripts/python.exe"), "--require-hashes", "--torch-backend", "cu128",
				"-r", folder.path_join("requirements.txt")] + common)
		if problem != "":
			return problem
		FileAccess.open(packages, FileAccess.WRITE)
	_tell(LOADING, "Loading the model", 0.0)
	var pipe := _open("install")
	while not _stop:
		var a := _hear(pipe)
		match a[0]:
			Answer.PROGRESS: _tell(LOADING, a[3].get_string_from_utf8(), a[2] / 1000.0)
			Answer.READY: return ""
			Answer.PROBLEM: return a[3].get_string_from_utf8()
			_: return "The program ended unexpectedly, see %s" % folder.path_join("log.txt")
	return "Stopped"


func _serve() -> void:
	_write_program() # may come from an older version
	var pipe := _open("serve")
	while not _stop:
		var a := _hear(pipe)
		match a[0]:
			Answer.READY: _tell(READY, a[3].get_string_from_utf8())
			Answer.PICTURE: _reply.call_deferred(a)
			_:
				_tell(BROKEN, a[3].get_string_from_utf8() if a[0] == Answer.PROBLEM else "The program ended unexpectedly")
				_reply.call_deferred([Answer.GONE])
				return
		_work.wait()
		if not _stop:
			_say(pipe, _request)


func _reply(a: Array) -> void:
	if _busy:
		_answered.emit(a)


# --- programs


## Not the one in env, which contains absolute paths: the folder may be moved. server.py finds the packages itself.
func _python() -> String:
	return folder.path_join("python/cpython-%s-windows-x86_64-none/python.exe" % PYTHON)


## The program is part of the viewer. Python needs it as a file.
func _write_program() -> bool:
	for name_: String in ["server.py", "requirements.txt"]:
		var f := FileAccess.open(folder.path_join(name_), FileAccess.WRITE)
		if f == null or not f.store_buffer(FileAccess.get_file_as_bytes("res://fixer/" + name_)):
			return false
	return true


## Returns what went wrong or an empty text.
func _run(program: String, args: Array) -> String:
	var p := OS.execute_with_pipe(program, args)
	if p.is_empty():
		return "Cannot start %s" % program.get_file()
	_pid = p.pid
	# These programs only write errors. The other way round, a long one would block both sides.
	var said: PackedByteArray = _all_of(p.stderr) + _all_of(p.stdio)
	while OS.is_process_running(_pid):
		OS.delay_msec(10)
	var code := OS.get_process_exit_code(_pid)
	_pid = -1
	var last := said.get_string_from_utf8().strip_edges()
	return "" if code == 0 else (last.right(300) if last != "" else "%s ended with %d" % [program.get_file(), code])


static func _all_of(pipe: FileAccess) -> PackedByteArray:
	var all := PackedByteArray()
	while true:
		var part := pipe.get_buffer(4096)
		if part.is_empty():
			return all
		all.append_array(part)
	return all


## Both directions to the program, or null.
func _open(what: String) -> FileAccess:
	var p := OS.execute_with_pipe(_python(), ["-I", "-B", folder.path_join("server.py"), what, folder])
	_pid = p.get("pid", -1)
	return p.get("stdio")


func _say(pipe: FileAccess, what: PackedByteArray) -> void:
	pipe.store_buffer(what)


## Waits for the next answer: [kind, a, b, data].
func _hear(pipe: FileAccess) -> Array:
	var head := _exactly(pipe, 16)
	if head.is_empty() or head.decode_u32(0) != MAGIC:
		return [Answer.GONE]
	var kind := head.decode_u32(4)
	var a := head.decode_u32(8)
	var b := head.decode_u32(12)
	var size := a * b * 3 if kind == Answer.PICTURE else a
	var data := _exactly(pipe, size)
	return [kind, a, b, data] if data.size() == size else [Answer.GONE]


## A pipe returns what is there already, which can be less.
static func _exactly(pipe: FileAccess, size: int) -> PackedByteArray:
	var all := PackedByteArray()
	while pipe and all.size() < size:
		var part := pipe.get_buffer(size - all.size())
		if part.is_empty():
			return PackedByteArray()
		all.append_array(part)
	return all
