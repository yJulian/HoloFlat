class_name Voice
extends Node
## The own voice for the others in a meeting. Nothing is sent while the person is silent. 16,000 samples per second in
## 8 bits each (mu-law, as on the telephone) need no library and are little for a Wi-Fi.

signal said(packet: PackedByteArray)

const RATE := 16000
const PACKET := 640 # samples in 40 ms
const SECONDS := 0.04
const QUIETEST := 0.006 # everything below is never speech
const ABOVE_NOISE := 3.0
const GO_ON := 10 # packets after the last loud one, for the ends of words

var muted := false:
	set(on):
		muted = on
		_before.clear()
		_left = 0
		if _microphone:
			_microphone.playing = not on # lets go of the microphone
			_capture.clear_buffer()

var _microphone: AudioStreamPlayer
var _bus := &""
var _capture: AudioEffectCapture
var _before := PackedVector2Array() # the piece before the first loud one holds the start of the word
var _noise := QUIETEST
var _left := 0

static var _table := PackedFloat32Array()


## Whether the microphone could be used at all.
func can_hear() -> bool:
	return _microphone != null


## The microphone arrives on a bus of its own that nobody hears.
func listen() -> void:
	if _microphone:
		return
	var bus := AudioServer.bus_count
	AudioServer.add_bus(bus)
	AudioServer.set_bus_name(bus, "Microphone")
	AudioServer.set_bus_mute(bus, true)
	_capture = AudioEffectCapture.new()
	_capture.buffer_length = 0.5
	AudioServer.add_bus_effect(bus, _capture)
	_microphone = AudioStreamPlayer.new()
	_microphone.stream = AudioStreamMicrophone.new()
	_bus = AudioServer.get_bus_name(bus) # another one may still have the name
	_microphone.bus = _bus
	add_child(_microphone)
	_microphone.playing = not muted


func _exit_tree() -> void:
	if _microphone:
		_microphone.stop()
		AudioServer.remove_bus(AudioServer.get_bus_index(_bus))


func _process(_delta: float) -> void:
	if _capture == null:
		return
	var count := int(AudioServer.get_mix_rate() * SECONDS)
	while _capture.can_get_buffer(count):
		hear(_capture.get_buffer(count))


## Takes 40 ms of sound.
func hear(piece: PackedVector2Array) -> void:
	if muted:
		return
	var loud := loudness(piece)
	_noise = clampf(minf(loud, _noise * 1.005), QUIETEST / ABOVE_NOISE, 0.1)
	if loud > maxf(QUIETEST, _noise * ABOVE_NOISE):
		if _left == 0 and not _before.is_empty():
			said.emit(pack(_before))
		_left = GO_ON
	else:
		_left = maxi(0, _left - 1)
	if _left > 0:
		said.emit(pack(piece))
		_before = PackedVector2Array()
	else:
		_before = piece


## Every eighth sample is enough to tell.
static func loudness(samples: PackedVector2Array) -> float:
	var sum := 0.0
	for i in range(0, samples.size(), 8):
		sum += samples[i].x * samples[i].x
	return sqrt(sum * 8.0 / maxi(1, samples.size()))


## Any number of samples becomes PACKET bytes.
static func pack(samples: PackedVector2Array) -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(PACKET)
	var step := samples.size() / float(PACKET)
	var wide := maxi(1, int(step))
	for i in PACKET:
		var at := int(i * step)
		var s := 0.0
		for k in wide:
			s += samples[at + k].x
		s = clampf(s / wide, -1.0, 1.0)
		bytes[i] = int(log(1.0 + 255.0 * absf(s)) / log(256.0) * 127.0 + 0.5) | (128 if s < 0.0 else 0)
	return bytes


static func unpack(bytes: PackedByteArray) -> PackedVector2Array:
	if _table.is_empty():
		for b in 256:
			var s := (pow(256.0, (b & 127) / 127.0) - 1.0) / 255.0
			_table.push_back(-s if b > 127 else s)
	var samples := PackedVector2Array()
	samples.resize(bytes.size())
	for i in bytes.size():
		var s := _table[bytes[i]]
		samples[i] = Vector2(s, s)
	return samples
