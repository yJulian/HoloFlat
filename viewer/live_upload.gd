class_name LiveUpload
extends Node
## Sends a recording to the PC while it is still being made. Everything also stays on the headset:
## if the connection breaks, PcLink.compute() later sends what is missing.

enum { OFF, SENDING, WAITING }

const RETRY := 2.0 # seconds between two attempts while the PC is away

var state := OFF
var sent := 0
var total := 0
var _link: PcLink
var _folder := ""
var _queue := PackedStringArray()
var _open := false # the recording is still running
var _busy := false # the loop is still working
var _run := 0


func setup(link: PcLink) -> void:
	_link = link


func start(folder: String) -> void:
	_run += 1 # a loop of an earlier recording ends by itself
	_folder = folder
	_queue.clear()
	sent = 0
	total = 0
	_open = true
	state = SENDING
	_loop(_run)


func add(file: String) -> void:
	if _open and state != OFF:
		_queue.push_back(file)
		total += 1


## The recording is complete. What is left is sent in the background.
func finish() -> void:
	if state != OFF and _open:
		_queue.push_back("frames.jsonl") # last: its presence marks the upload as complete
	_open = false


## The recording is thrown away. One made without a PC was never sent, and then the last upload
## belongs to an earlier recording, which must stay.
func discard(folder: String) -> void:
	if folder != _folder:
		return
	_run += 1
	_open = false
	state = OFF
	_busy = false
	var id := PcLink.remote_id(_folder)
	if id != "":
		_link.drop(id)


## Waits until nothing is on its way any more, so two uploads never work on the same recording.
func settle(folder: String) -> void:
	while _busy and _folder == folder:
		await get_tree().process_frame


func text() -> String:
	match state:
		SENDING: return "%d of %d files on the PC" % [sent, total]
		WAITING: return "cannot reach the PC, recording continues"
	return "after the recording"


func _loop(run: int) -> void:
	_busy = true
	while run == _run and (_open or not _queue.is_empty()):
		if _queue.is_empty():
			await get_tree().process_frame
			continue
		var file := _queue[0]
		var ok := await _link.create(_folder, "live=true") != "" and await _link.send(_folder, file)
		if run != _run:
			return
		if ok:
			_queue.remove_at(0)
			sent += 1
			state = SENDING
		elif not _open:
			break # the rest goes along when the scan is computed
		else:
			state = WAITING
			await get_tree().create_timer(RETRY).timeout
			while run == _run and _open and not await _link.find():
				await get_tree().create_timer(RETRY).timeout
	if run == _run:
		_busy = false
		state = OFF
