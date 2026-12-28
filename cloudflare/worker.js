// Where headsets find each other. Nothing but names, colours and the addresses for a direct connection passes through
// here: scans, heads and voices go from headset to headset. The messages are described in docs/FORMAT.md, and
// crates/holo-meet does the same for a server of one's own. Both have to pass crates/holo-meet/tests/meet.rs.

import { DurableObject } from "cloudflare:workers";

const MOST_PEOPLE = 8;
const MOST_ROOMS = 200;
const MOST_KNOCKING = 5;
const MAX_MESSAGE = 32 << 10; // descriptions of a connection have a few kilobytes
const MAX_MESSAGES = 60; // per second
const CODE_LENGTH = 9;
const NAME_LENGTH = 24;
const TRIES = 10; // from one address in a minute: wrong codes, wrong passwords and meetings that were opened
const SECOND = 1000;
const FIRST_WORD = 15 * SECOND;
const CLOCK = 5 * SECOND;
const QUIET = 25 * SECOND; // whoever says nothing for this long is not there any more, for example a headset that sleeps
const GRACE = 30 * SECOND; // the way from the window of the app to the room and short gaps in the Wi-Fi
const KNOCK = 120 * SECOND;
const EMPTY = 30 * 60 * SECOND; // nobody was there for this long: the meeting is over
const TURN_TIME = 12 * 3600; // seconds
const STUN = [{ urls: ["stun:stun.cloudflare.com:3478"] }];

export default {
	fetch(request, env) {
		const { pathname } = new URL(request.url);
		if (pathname !== "/meet") {
			return new Response("HoloFlat meeting point\n", { status: pathname === "/" ? 200 : 404 });
		}
		if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
			return new Response("Only for the app\n", { status: 426 });
		}
		// One object holds all meetings. So it can count wrong codes, and one that never stops stays within the free plan.
		return env.MEETINGS.getByName("all").fetch(request);
	},
};

/** Why somebody is not let in. `why` is for the app. */
class Refusal extends Error {
	constructor(text, why) {
		super(text);
		this.why = why;
	}
}

const now = () => Date.now();
const isThere = (p) => p.line !== null || now() - p.gone < GRACE;
const list = (room) => room.people.filter(isThere).map(({ id, name, color, session }) => ({ id, name, color, session }));

function say(line, what) {
	try {
		line?.socket.send(JSON.stringify(what));
	} catch {
		// It is closed. The event for that comes as well.
	}
}

function tellAll(room, what) {
	for (const p of room.people) {
		say(p.line, what);
	}
}

function token() {
	return [...crypto.getRandomValues(new Uint8Array(16))].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function same(a, b) {
	const [x, y] = await Promise.all([a, b].map((s) => crypto.subtle.digest("SHA-256", new TextEncoder().encode(s))));
	return crypto.subtle.timingSafeEqual(x, y);
}

function cleanName(name, id) {
	const good = [...String(name ?? "").replace(/\p{Cc}/gu, "")].slice(0, NAME_LENGTH).join("").trim();
	return good || `Guest ${id}`;
}

function cleanColor(color) {
	return /^[0-9a-f]{6}$/i.test(color) ? color.toLowerCase() : "cccccc";
}

export class Meetings extends DurableObject {
	/** code -> { people: [{ id, name, color, session, token, line, gone }], knocking: [{ id, name, color, line, since }], next, used } */
	rooms = new Map();
	lines = new Set();
	tries = new Map(); // address -> { since, count }
	clock = null;
	turn = null;

	constructor(ctx, env) {
		super(ctx, env);
		// Cloudflare may start this anew at any time. The headsets then connect again and find their meeting.
		for (const [code, room] of ctx.storage.kv.list()) {
			for (const p of room.people) {
				p.line = null;
				p.gone = now();
			}
			this.rooms.set(code, { ...room, knocking: [] });
		}
		if (this.rooms.size > 0) {
			ctx.storage.setAlarm(now() + EMPTY);
		}
	}

	keep(code) {
		const { people, next, used } = this.rooms.get(code);
		this.ctx.storage.kv.put(code, { people: people.map((p) => ({ ...p, line: null })), next, used });
	}

	forgetOld() {
		for (const [code, room] of this.rooms) {
			if (!room.people.some(isThere) && now() - room.used >= EMPTY) {
				this.rooms.delete(code);
				this.ctx.storage.kv.delete(code);
			}
		}
	}

	alarm() {
		this.forgetOld();
		if (this.rooms.size > 0) {
			this.ctx.storage.setAlarm(now() + EMPTY);
		}
	}

	fetch(request) {
		const [client, socket] = Object.values(new WebSocketPair());
		socket.accept();
		const address = request.headers.get("CF-Connecting-IP") ?? "";
		const line = {
			socket,
			from: address.includes(":") ? address.split(":").slice(0, 4).join(":") : address, // a whole network has one owner
			since: now(),
			heard: now(),
			second: 0,
			count: 0,
			code: null,
			id: 0,
			done: false,
			work: Promise.resolve(),
		};
		this.lines.add(line);
		socket.addEventListener("message", ({ data }) => {
			line.heard = now();
			// One after the other, because some of it has to wait for something.
			line.work = line.work.then(() => this.hear(line, data)).catch((e) => {
				if (!(e instanceof Refusal)) {
					console.error(e);
				}
				this.refuse(line, e instanceof Refusal ? e : new Refusal("The meeting server has a problem.", "later"));
			});
		});
		socket.addEventListener("close", () => this.hangUp(line));
		socket.addEventListener("error", () => this.hangUp(line));
		this.clock ??= setInterval(() => this.tick(), CLOCK);
		return new Response(null, { status: 101, webSocket: client });
	}

	/** The other side hangs up once it has read this. */
	refuse(line, { message, why }) {
		say(line, { error: message, why });
		line.done = true;
		line.since = now();
	}

	async hear(line, data) {
		if (line.done || typeof data !== "string" || data.length > MAX_MESSAGE) {
			return;
		}
		const second = Math.floor(now() / SECOND);
		line.count = line.second === second ? line.count + 1 : 1;
		line.second = second;
		if (line.count > MAX_MESSAGES) {
			return;
		}
		let word = null;
		try {
			word = JSON.parse(data);
		} catch {
			// The same as something unknown.
		}
		if (line.code === null) {
			await this.enter(line, word);
		} else if (word) {
			await this.listen(line, word);
		}
	}

	countTry(from) {
		const t = this.tries.get(from) ?? { since: now(), count: 0 };
		t.count += 1;
		this.tries.set(from, t);
	}

	/** Servers for the direct connection. Without a key for TURN there is only the one that tells the own address. */
	async ice() {
		const { TURN_KEY_ID, TURN_KEY_API_TOKEN } = this.env;
		if (!TURN_KEY_ID || !TURN_KEY_API_TOKEN) {
			return STUN;
		}
		if (this.turn && this.turn.until > now()) {
			return this.turn.servers;
		}
		try {
			const r = await fetch(`https://rtc.live.cloudflare.com/v1/turn/keys/${TURN_KEY_ID}/credentials/generate-ice-servers`, {
				method: "POST",
				headers: { Authorization: `Bearer ${TURN_KEY_API_TOKEN}`, "Content-Type": "application/json" },
				body: JSON.stringify({ ttl: TURN_TIME }),
				signal: AbortSignal.timeout(5 * SECOND),
			});
			if (!r.ok) {
				throw new Error(`Cloudflare answers ${r.status}`);
			}
			// The app only knows TURN over UDP.
			const usable = (url) => /^(stun:[^?]*:3478|turn:[^?]*:3478\?transport=udp)$/.test(url);
			const servers = (await r.json()).iceServers
				.map((s) => ({ ...s, urls: [s.urls].flat().filter(usable).map((u) => u.split("?")[0]) }))
				.filter((s) => s.urls.length > 0);
			this.turn = { servers, until: now() + 3600 * SECOND };
			return servers;
		} catch (e) {
			console.error("No access to TURN:", e.message);
			return STUN;
		}
	}

	/** Lets the first word decide. */
	async enter(line, hello) {
		for (const [from, t] of this.tries) {
			if (now() - t.since >= 60 * SECOND) {
				this.tries.delete(from);
			}
		}
		if ((this.tries.get(line.from)?.count ?? 0) >= TRIES) {
			throw new Refusal("Too many attempts. Try again in a minute.", "later");
		}
		this.forgetOld();
		switch (hello?.do) {
			case "open":
				return this.open(line, hello);
			case "join":
				return this.join(line, hello);
			case "back":
				return this.back(line, hello);
			default:
				throw new Refusal("This server speaks another version of HoloFlat.", "version");
		}
	}

	async open(line, { password, name, color }) {
		this.countTry(line.from);
		if (!this.env.MEET_PASSWORD) {
			throw new Refusal("The meeting server has no password yet.", "password");
		}
		if (!(await same(String(password ?? ""), this.env.MEET_PASSWORD))) {
			throw new Refusal("The password of the meeting server is wrong.", "password");
		}
		if (this.rooms.size >= MOST_ROOMS) {
			throw new Refusal("There are too many meetings on this server.", "later");
		}
		const ice = await this.ice();
		let code;
		do {
			const [n] = crypto.getRandomValues(new BigUint64Array(1));
			code = String(n % 10n ** BigInt(CODE_LENGTH)).padStart(CODE_LENGTH, "0");
		} while (this.rooms.has(code));
		this.rooms.set(code, { people: [], knocking: [], next: 2, used: now() });
		this.add(code, { id: 1, name: cleanName(name, 1), color: cleanColor(color), line }, ice);
	}

	join(line, { code, name, color }) {
		const room = this.rooms.get(code);
		if (!room) {
			this.countTry(line.from);
			throw new Refusal("There is no meeting with this code.", "code");
		}
		if (!room.people.some((p) => p.line)) {
			throw new Refusal("Nobody is there who could let you in.", "later");
		}
		if (room.people.filter(isThere).length >= MOST_PEOPLE || room.knocking.length >= MOST_KNOCKING) {
			throw new Refusal("This meeting is full.", "later");
		}
		const id = room.next++;
		const guest = { id, name: cleanName(name, id), color: cleanColor(color) };
		tellAll(room, { knock: guest });
		room.knocking.push({ ...guest, line, since: now() });
		line.code = code;
		line.id = id;
		say(line, { waiting: true });
	}

	/** `fresh`: the app started again, so the others have to connect to it anew. */
	async back(line, { code, token, fresh }) {
		const ice = await this.ice();
		const room = this.rooms.get(code);
		const p = room?.people.find((p) => p.token === token);
		if (!p) {
			this.countTry(line.from);
			throw new Refusal("This meeting is over.", "over");
		}
		if (room.people.filter((o) => o !== p && isThere(o)).length >= MOST_PEOPLE) {
			throw new Refusal("This meeting is full.", "later");
		}
		if (fresh || !isThere(p)) {
			p.session += 1;
		}
		const before = p.line;
		p.line = line;
		room.used = now();
		line.code = code;
		line.id = p.id;
		this.keep(code);
		if (before) {
			this.hangUp(before);
		}
		this.welcome(code, p, ice);
		for (const { id, name, color } of room.knocking) {
			say(line, { knock: { id, name, color } });
		}
		tellAll(room, { people: list(room) });
	}

	add(code, person, ice) {
		const room = this.rooms.get(code);
		const p = { ...person, session: 1, token: token(), gone: 0 };
		room.people.push(p);
		room.used = now();
		p.line.code = code;
		p.line.id = p.id;
		this.keep(code);
		this.welcome(code, p, ice);
		tellAll(room, { people: list(room) });
	}

	welcome(code, p, ice) {
		say(p.line, { you: p.id, code, token: p.token, ice, people: list(this.rooms.get(code)) });
	}

	/** Of somebody who has a place, or who waits for one and has nothing to say yet. */
	async listen(line, word) {
		const { code, id } = line;
		const ice = word.do === "answer" && word.welcome === true ? await this.ice() : null;
		const room = this.rooms.get(code);
		const me = room?.people.find((p) => p.id === id && p.line === line);
		if (!me) {
			if (word.do === "leave") {
				this.hangUp(line);
			}
			return;
		}
		if (word.do === "signal") {
			say(room.people.find((p) => p.id === word.to)?.line, { from: id, signal: word.data });
		} else if (word.do === "answer") {
			const guest = room.knocking.find((g) => g.id === word.to);
			if (!guest) {
				return;
			}
			this.answered(room, guest);
			if (!ice) {
				this.refuse(guest.line, new Refusal("Nobody let you in.", "no"));
			} else if (room.people.filter(isThere).length >= MOST_PEOPLE) {
				this.refuse(guest.line, new Refusal("This meeting is full.", "later"));
			} else {
				this.add(code, { id: guest.id, name: guest.name, color: guest.color, line: guest.line }, ice);
			}
		} else if (word.do === "leave") {
			room.people.splice(room.people.indexOf(me), 1);
			room.used = now();
			this.keep(code);
			tellAll(room, { people: list(room) });
			this.hangUp(line);
		}
	}

	answered(room, guest) {
		room.knocking.splice(room.knocking.indexOf(guest), 1);
		tellAll(room, { answered: guest.id });
	}

	/** A connection ended. The person may come back with the token. */
	hangUp(line) {
		if (!this.lines.delete(line)) {
			return;
		}
		line.done = true;
		try {
			line.socket.close(1000);
		} catch {
			// The other side was faster.
		}
		const room = this.rooms.get(line.code);
		const guest = room?.knocking.find((g) => g.line === line);
		if (guest) {
			this.answered(room, guest);
		}
		const p = room?.people.find((p) => p.line === line);
		if (p) {
			p.line = null;
			p.gone = room.used = now();
			this.keep(line.code);
		}
		if (room) {
			this.ctx.storage.setAlarm(now() + EMPTY);
		}
	}

	tick() {
		for (const line of this.lines) {
			const waits = line.done || line.code === null;
			if (now() - line.heard > QUIET || (waits && now() - line.since > FIRST_WORD)) {
				this.hangUp(line);
			}
		}
		for (const room of this.rooms.values()) {
			// The others learn it once the time to come back is over.
			if (room.people.some((p) => !p.line && now() - p.gone >= GRACE && now() - p.gone < GRACE + 3 * CLOCK)) {
				tellAll(room, { people: list(room) });
			}
			for (const guest of room.knocking.filter((g) => now() - g.since > KNOCK)) {
				this.answered(room, guest);
				this.refuse(guest.line, new Refusal("Nobody answered.", "no"));
			}
		}
		if (this.lines.size === 0) {
			clearInterval(this.clock);
			this.clock = null;
		}
	}
}
