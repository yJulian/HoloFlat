class_name PcPages
extends Node
## Finding and pairing the PC or a server, and the scans that are there.

var main: Main
var _link_check := 0.0
var _checking := false


func _init(main_: Main) -> void:
	main = main_


## Fetches the newest scan from the PC program.
func open_from_server(server: String, code: String) -> void:
	main.show_message("Connecting to the PC …")
	main.link.url = server
	if code != "" and not await main.link.pair(code):
		main.fail("The pairing code is wrong." if main.link.status == 401 else main.link.error)
		return
	var scans: Variant = await main.link.list_scans()
	if not scans is Array:
		main.fail(main.link.error)
	elif scans.is_empty():
		main.fail("There is no finished scan on the PC yet.")
	else:
		open_remote(scans[0].id, scans[0].title)


func open_remote(id: String, title: String) -> void:
	main.show_message("Loading \"%s\" …" % title)
	var path := await main.link.fetch(id)
	if path == "":
		main.fail(main.link.error)
	else:
		main.open(path)


func pc_scans_page() -> void:
	with_pc(func() -> void:
		var page := main.ui.show_progress("Scans", "Loading the list")
		var scans: Variant = await main.link.list_scans()
		if page != main.ui.page:
			return
		if not scans is Array:
			main.notice(main.link.error)
			return
		var items := []
		for s: Dictionary in scans:
			var action := remote_page.bind(s) if main.link.is_server() else open_remote.bind(s.id, s.title)
			items.push_back(main.scan_card({ "title": s.title, "created": s.created_unix, "splats": s.splat_count }, action))
		main.ui.show_grid("scans", items, ["There is no finished scan on the PC yet."], main.scan_tabs(true)))


## On a server for several people there is only so much space for each, and no window in which to make some.
func remote_page(s: Dictionary) -> void:
	var title := Library.nice_title(s.title)
	main.ui.show_message(title, "%s splats" % QuestUi.with_commas(int(s.splat_count)), [["Open the scan", open_remote.bind(s.id, s.title)],
		["Delete on the server", func() -> void:
			main.ui.show_message("Delete on the server?", "%s and its recording will be deleted there. What is on this %s stays." % [title, main.ui.device], [
				["Keep", pc_scans_page],
				["Delete", func() -> void:
					await main.link.remove_scan(s.id)
					var problem := main.link.error
					await main.link.drop(s.id)
					if problem != "":
						main.notice(problem)
					else:
						pc_scans_page()]], pc_scans_page, "trash")]], pc_scans_page, "cube")
	main.ui.select("scans")


func _show_link(connected: bool) -> void:
	var way := "Server" if main.link.is_server() else "PC over USB" if main.link.on_usb() else "PC on Wi-Fi"
	var problem := "Pair with PC" if main.link.status == 401 else "No server" if main.link.is_server() else "No PC"
	main.ui.set_pc(way if connected else problem, QuestUi.GOOD if connected else QuestUi.WARN)


## Quietly at the start, so the first page already shows whether the PC is there.
func look_for_pc() -> void:
	var found := await main.link.find()
	_show_link(found and main.link.status != 401)


## Notices when the cable is plugged in or pulled while a page is open.
func watch_cable(delta: float) -> void:
	_link_check -= delta
	if _link_check > 0.0 or _checking or not main.link.usb:
		return
	_link_check = 3.0
	_checking = true
	var before := main.link.on_usb()
	if await main.link.try_usb():
		if not before:
			_show_link(main.link.status != 401)
	elif before:
		await look_for_pc()
	_checking = false


## Runs `then` once the PC is found and paired, asking the person for whatever is missing.
## `without` is what can be done instead without a PC, if anything. A guest of a meeting is not `paired`.
func with_pc(then: Callable, without := Callable(), paired := true) -> void:
	var page := main.ui.show_progress("Connect to PC", "Looking for the PC")
	var found := await main.link.find()
	if page != main.ui.page:
		return
	if not found:
		_show_link(false)
		no_pc_page(then, without, paired)
		return
	var ok := await main.link.answers()
	if page != main.ui.page:
		return
	if ok and main.link.status == 401 and paired:
		_show_link(false)
		code_page(then, without)
	elif ok:
		_show_link(main.link.status != 401)
		then.call()
	else:
		no_pc_page(then, without, paired)


func no_pc_page(then: Callable, without := Callable(), paired := true) -> void:
	var buttons := [["Search again", with_pc.bind(then, without, paired)], ["Enter IP address", address_page.bind(then, without, paired)],
			["Use a server", server_address_page.bind(then, without, paired)]]
	if without.is_valid():
		buttons.push_back(["Record without PC", without])
	var what := "Start HoloFlat on the PC and plug the headset in over USB.\nWithout a cable, both must be in the same Wi-Fi."
	if main.phone:
		what = "Start HoloFlat on the PC. The phone must be in the same Wi-Fi."
	if main.link.is_server():
		what = "%s does not answer." % main.link.address()
	main.ui.show_message("No server" if main.link.is_server() else "No PC connected", what, buttons, main.main_menu, "pc")


func address_page(then: Callable, without := Callable(), paired := true) -> void:
	var start := main.link.address() if main.link.address() != "" and not main.link.is_server() else PcLink.address_start()
	main.ui.show_keypad("IP address of the PC", "It is shown in the HoloFlat window on the PC.", start, 15, true, "Connect",
			func(t: String) -> bool: return t.count(".") == 3 and t.is_valid_ip_address(),
			_connect_to.bind(address_page.bind(then, without, paired), then, without, paired), main.main_menu)


## HoloFlat on a computer that is somewhere else, see serve --users.
func server_address_page(then: Callable, without := Callable(), paired := true) -> void:
	main.ui.show_letters("Use a server", "Its address, for example scans.example.org. Whoever runs it gives you a code as well.",
			main.link.address() if main.link.is_server() else "", 60, "Connect",
			_connect_to.bind(server_address_page.bind(then, without, paired), then, without, paired), main.main_menu, true)


func _connect_to(t: String, again: Callable, then: Callable, without: Callable, paired: bool) -> void:
	var page := main.ui.show_progress("Connect", "Connecting to %s" % t)
	var ok := await main.link.use_address(t)
	if page != main.ui.page:
		return
	if ok:
		with_pc(then, without, paired)
		return
	_show_link(false)
	main.ui.show_message("No answer", "HoloFlat does not answer at %s. Is it running there?\nIf so, the Windows firewall is probably blocking the connection." % t, [
		["Change address", again], ["Main menu", main.main_menu]], main.main_menu)


func code_page(then: Callable, without := Callable()) -> void:
	var hint := "Enter the pairing code. The HoloFlat window on the PC shows it, or you got one for a server."
	if main.link.is_server():
		hint = "Enter the code with 12 digits that you got for %s. It works once." % main.link.address()
	main.ui.show_keypad("Pair with PC", hint, "", 12, false, "Pair",
			func(t: String) -> bool: return t.length() == 6 or t.length() == 12,
			func(t: String) -> void:
				var page := main.ui.show_progress("Pair with PC", "Pairing")
				var ok := await main.link.pair(t)
				if page != main.ui.page:
					return
				if ok:
					_show_link(true)
					then.call()
				else:
					var wrong := main.link.status == 401
					main.ui.show_message("Pairing failed", "The code is wrong." if wrong else main.link.error, [
						["Enter again", code_page.bind(then, without)], ["Main menu", main.main_menu]], main.main_menu),
			no_pc_page.bind(then, without) if without.is_valid() else main.main_menu)


func pc_page() -> void:
	with_pc(func() -> void:
		var what := "The headset is connected by USB cable." if main.link.on_usb() else "Address: %s" % main.link.address()
		if main.link.user != "":
			what += "\nYou are %s there." % main.link.user
		main.ui.show_message("Server connected" if main.link.is_server() else "PC connected", what, [
			["Scans on the PC", pc_scans_page], ["Other IP address", address_page.bind(pc_page)],
			["Other server" if main.link.is_server() else "Use a server", server_address_page.bind(pc_page)]], main.main_menu, "pc")
		main.ui.select("pc"))
