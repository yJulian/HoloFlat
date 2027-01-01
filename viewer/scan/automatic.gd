class_name Automatic
extends RefCounted
## Finds out how many splats a headset draws smoothly, from nothing but the frame rate it reaches. Goes down as soon as it
## judders. A number that was too much is tried again after a while, because something else may have been the reason, but each
## time later, so it comes to rest. Knows nothing of the headset or the files.

const START := 300_000
const SLOW := 0.9 # of the frame rate that is wanted
const PATIENCE := 3.0 # seconds below that until there are fewer splats
const CALM := 20.0 # seconds above it until more are tried
const SETTLE := 3.0 # seconds after opening, loading or a menu that do not count
const ALIKE := 0.9 # this share of a number that was too much is too much as well
const AGAIN := 180.0 # calm seconds until a number that was too much is tried again, and each time LATER times as many
const LATER := 4.0
const FORGET := 600.0 # calm seconds after which it does not matter any more how often that went wrong
const HANG := 2.0 # seconds; a measurement that took longer is no slow drawing, something else was going on
const LEAP := 3.0 # times as many are not tried: nothing tells that there is so much room, and it would judder for sure. A Quest 3
		# has 71 of 72 fps with 200,000 splats and 20 to 35 with a million
const COUNTS: Array[int] = [80_000, 100_000, 125_000, 160_000, 200_000, 250_000, 320_000, 400_000, 500_000, 640_000, 800_000,
		1_000_000, 1_250_000, 1_600_000, 2_000_000, 2_500_000] # for by_distance()
const FIRST := 200_000 # what by_distance() starts with
const CALM_COUNTS := 6.0 # like CALM. Nothing has to be loaded, and a step is small
const THINNED: Array[int] = [100_000, 150_000, 200_000, 300_000, 500_000, 1_000_000, 2_000_000] # below the smallest version

var budget := START
var enough := false # more would look the same
var least := false # fewer than this cannot be drawn here
var _patient := CALM
var _steps: Array[int] = [] # from few to many
var _start := START # the most that ran well so far
var _too_much := 0 # the least that did not, 0: nothing yet
var _tries := 0 # how often that was found out
var _rose := false # the last change was to more
var _quiet := 0.0 # calm seconds since the last change, also those of other scans
var _settle := SETTLE
var _slow := 0.0
var _calm := 0.0


## `offers`: the numbers of splats the scan has, see HoloFile.offers(). `known`: what known() gave the last time.
func _init(offers: Array[int], known_ := {}) -> void:
	for n in THINNED:
		if offers.is_empty() or n < offers[0]:
			_steps.push_back(n)
	_steps.append_array(offers)
	_learn(known_)


func _learn(known_: Dictionary) -> void:
	if known_.get("start") is int and known_.get("too_much") is int:
		_start = maxi(_steps[0], known_.start)
		_too_much = maxi(0, known_.too_much)
		_tries = clampi(known_.tries, 1, 9) if known_.get("tries") is int else 1
		_quiet = known_.calm * 60.0 if known_.get("calm") is int else 0.0
	budget = _steps[0]
	for n in _steps:
		if n <= _start and _is_possible(n):
			budget = n


## For scans whose levels are chosen by distance. These can show any number of splats.
static func by_distance(known_ := {}) -> Automatic:
	var a := Automatic.new([FIRST] as Array[int])
	a._steps = COUNTS.duplicate()
	a._patient = CALM_COUNTS
	a._start = FIRST
	a._learn(known_)
	return a


## For the next scan of this kind. Only whole minutes, so that it does not have to be written all the time.
func known() -> Dictionary:
	return { "start": _start, "too_much": _too_much, "tries": _tries, "calm": int(_quiet / 60.0) }


func _is_possible(n: int) -> bool:
	return _too_much == 0 or n < _too_much * ALIKE or _quiet >= AGAIN * pow(LATER, _tries - 1)


## Something else goes on, so the frame rate tells nothing for a moment.
func wait() -> void:
	_settle = SETTLE
	_slow = 0.0
	_calm = 0.0


## The scan was drawn with `fps` for some seconds. True if `budget` is another one now.
func feed(seconds: float, fps: float, wanted: float) -> bool:
	if seconds > HANG:
		wait()
		return false
	if _settle > 0.0:
		_settle -= seconds
		return false
	var at := _steps.find(budget)
	if fps < wanted * SLOW:
		_calm = 0.0
		_slow += seconds
		if _slow < PATIENCE or at == 0 or least:
			return false
		if _rose:
			_tries += 1
		elif _tries == 0 or budget < _too_much * ALIKE:
			_tries = 1 # the others were about a larger number
		_too_much = budget
		budget = _steps[at - 1]
		_start = mini(_start, budget)
		_rose = false
	else:
		_slow = maxf(0.0, _slow - seconds / 2.0) # not to 0, or juddering every other second would go on for ever
		_calm += seconds
		_quiet += seconds
		if _calm < _patient:
			return false
		_calm = 0.0
		_start = maxi(_start, budget)
		if budget >= _too_much * ALIKE: # it is not too much after all
			_too_much = 0
		if _rose and _quiet >= FORGET:
			_tries = 0
		if enough or at + 1 == _steps.size() or not _is_possible(_steps[at + 1]) or _steps[at + 1] > budget * LEAP:
			return false
		budget = _steps[at + 1]
		_rose = true
	_quiet = 0.0
	wait()
	return true
