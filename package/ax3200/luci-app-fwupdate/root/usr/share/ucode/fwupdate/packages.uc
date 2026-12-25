// Everything of "Keep my packages" — list, save, request, boot, restore, retry, cancel,
// dismiss, status — without the command line switch, which the /usr/libexec/fwupdate-packages
// entry script keeps. Reads and writes the files under /etc/fwupdate (packages.json,
// restore.json, keys, repos, config-before, world.before), /etc/apk/world, the image's world
// under /rom, the apk database and package lists, and the release file through
// fwupdate.build.

'use strict';

import { readfile, writefile, unlink, mkdir, stat, lstat, lsdir } from 'fs';
import { q, run, read_json, write_json, log as common_log, ETC, LIST, RESTORE, KEYS, REPOS, SNAPSHOT, WORLD_BEFORE } from 'fwupdate.common';
import { installed, tag_key, protected_packages } from 'fwupdate.build';
import { is_off, turn_on } from 'fwupdate.onoff';

const WORLD = '/etc/apk/world';
const ROM = '/rom';
const DB = '/lib/apk/db/installed';
const PKG_LISTS = '/lib/apk/packages/';
const REPOS_DIR = '/etc/apk/repositories.d';
// never removed again, even when the user had removed them: the update page itself and what it needs
const PROTECTED = [ 'luci-app-fwupdate', 'base-files', 'kernel', 'apk', 'apk-mbedtls', 'apk-openssl' ];
for (let p in protected_packages)
	push(PROTECTED, p);
// the uptime up to which a boot may take to bring the connection up (the page knows it too)
const BOOT_WAIT = 90;
// how long the connection has to work without a break before an attempt: the DNS services restart
// up to 15 s after the WAN has come up
const SETTLE = 12;
// seconds between attempts without a connection, then LATER for good; an attempt starts earlier
// once the connection is back
const DELAYS = [ 60, 120, 300, 600 ];
const LATER = 1800;
const ACTIVE = [ 'pending', 'waiting', 'running' ];
const APK = 'apk --wait 120 --force-missing-repositories';

function log(msg) {
	system([ 'logger', '-t', 'fwupdate', 'packages: ' + msg ]);
}

function release() {
	return installed().release;
}

// one world constraint: [!]name[@tag][<>=~version] or name><hash for a package added from a file
function parse_entry(line) {
	const m = match(line, /^(!?)([^@<>=~!]+)(@[^<>=~]+)?(.*)$/);
	return m ? { entry: line, conflict: m[1] == '!', name: m[2], tag: m[3] || '', rest: m[4] || '' } : null;
}

function world(file) {
	return filter(map(split(readfile(file) || '', /\s+/), parse_entry), (e) => e != null);
}

function names(entries) {
	const n = {};
	for (let e in entries)
		if (!e.conflict)
			n[e.name] = true;
	return n;
}

// installed packages and their versions
function installed_db() {
	const db = {};
	let name;
	for (let l in split(readfile(DB) || '', '\n')) {
		if (substr(l, 0, 2) == 'P:')
			name = substr(l, 2);
		else if (substr(l, 0, 2) == 'V:' && name)
			db[name] = substr(l, 2);
	}
	return db;
}

// the names each installed package provides besides its own (dnsmasq-full: dnsmasq)
function provides_db() {
	const prov = {};
	let name;
	for (let l in split(readfile(DB) || '', '\n')) {
		if (substr(l, 0, 2) == 'P:')
			name = substr(l, 2);
		else if (substr(l, 0, 2) == 'p:' && name)
			prov[name] = map(split(trim(substr(l, 2)), /\s+/), (x) => split(x, /[<>=~]/)[0]);
	}
	return prov;
}

function package_files(name) {
	return filter(split(readfile(PKG_LISTS + name + '.list') || '', '\n'), length);
}

function is_protected(name) {
	return name in PROTECTED;
}

// rc.common's enabled() without running the init script: banIP's asks rpcd over ubus for the
// package list while it loads, and rpcd waits for this script when the update page asks for the
// list, so LuCI hung until ubus gave up after 30 s
function service_enabled(svc) {
	const s = readfile('/etc/init.d/' + svc) || '';
	const start = match(s, /(^|\n)START=([0-9]+)/), stop = match(s, /(^|\n)STOP=([0-9]+)/);
	return (!start || lstat('/etc/rc.d/S' + start[2] + svc) != null) &&
		(!stop || lstat('/etc/rc.d/K' + stop[2] + svc) != null);
}

// what the user changed against the image: packages added (with how they came) and removed,
// and the services of added packages that the user switched off
function compute() {
	const rom = world(ROM + WORLD), cur = world(WORLD), db = installed_db();
	const in_rom = names(rom), in_cur = names(cur);
	const rom_entries = map(rom, (e) => e.entry);
	const added = [], removed = [], disabled = [];

	for (let e in cur) {
		if (e.conflict ? (e.entry in rom_entries) : in_rom[e.name])
			continue;
		push(added, {
			name: e.name, entry: e.entry, conflict: e.conflict, tag: e.tag, version: db[e.name],
			source: (index(e.rest, '><') == 0) ? 'file' : (e.tag ? 'tag' : 'repo')
		});
		for (let f in package_files(e.name)) {
			const m = match(f, /^\/etc\/init\.d\/([^\/]+)$/);
			if (m && !service_enabled(m[1]))
				push(disabled, m[1]);
		}
	}
	for (let e in rom)
		if (!e.conflict && !in_cur[e.name] && !is_protected(e.name))
			push(removed, e.name);

	return { added, removed, disabled };
}

// the files of dir that the image does not have or has with other content, copied to keep
function save_extra(dir, keep, skip) {
	const saved = [];
	mkdir(keep);
	for (let f in lsdir(keep) || [])
		unlink(keep + '/' + f);
	for (let f in lsdir(dir) || []) {
		const s = readfile(dir + '/' + f);
		if (s == null || (f in skip) || s == readfile(ROM + dir + '/' + f))
			continue;
		writefile(keep + '/' + f, s);
		push(saved, f);
	}
	return saved;
}

// back unless the file is there with content of its own (sysupgrade keeps some of them)
function restore_extra(keep, dir, files) {
	for (let f in files || []) {
		const s = readfile(keep + '/' + f), cur = readfile(dir + '/' + f);
		if (s != null && (cur == null || cur == readfile(ROM + dir + '/' + f)))
			writefile(dir + '/' + f, s);
	}
}

export function save() {
	const l = compute();
	mkdir(ETC);
	l.keys = save_extra('/etc/apk/keys', KEYS, []);
	// the official repositories come with the new image and its version
	l.repos = save_extra(REPOS_DIR, REPOS, [ 'distfeeds.list' ]);
	l.saved = time();
	l.release = release();
	write_json(LIST, l);
	return l;
};

function state() {
	return read_json(RESTORE);
}

function set_state(st) {
	mkdir(ETC);
	write_json(RESTORE, st);
}

export function boot() {
	const st = state();
	if (!st)
		return 0;
	if (st.state == 'requested' && st.target && st.target == release() && read_json(LIST)) {
		if (is_off()) {
			turn_on();
			common_log('build updates turned on again: the update was installed with Keep my packages');
		}
		set_state({ state: 'pending', target: st.target, since: time(), attempts: 0 });
		log('the packages kept for ' + st.target + ' are installed once the router is online');
		return 0;
	}
	// any other flash: an update to another release (e.g. after the requested one failed), or
	// one made another way, which leaves the packages alone; an earlier result is out of date
	unlink(RESTORE);
	unlink(WORLD_BEFORE);
	system('rm -rf ' + SNAPSHOT);
	return 0;
};

// The repositories that failed and why, each once, one message per line, cut on whole lines:
// apk prints a WARNING per repository ("updating and opening <url>: <reason>"), and the wget
// it runs prints its name without a line break before its message ("wgetFailed to send
// request: ..."), so the same reason repeats for every repository. Other apk errors (a package
// that cannot be installed) keep their lines from the ERROR line on.
export function apk_error(out) {
	const repos = [], messages = [];
	const add = function(list, s) {
		s = trim(s || '');
		if (length(s) && !(s in list))
			push(list, s);
	};
	for (let line in split(out || '', '\n')) {
		let m = match(line, /^WARNING: updating and opening ([^ ]+): (.*)$/);
		if (m) {
			add(repos, m[1]);
			add(messages, m[2]);
			continue;
		}
		m = match(line, /^wget:? ?(.+)$/);
		if (m) {
			add(messages, m[1]);
			continue;
		}
		m = match(line, /^ERROR: (.*)$/);
		if (m && m[1] != '' && !match(m[1], /^wget: exited with error/))
			add(messages, m[1]);
	}

	const lines = [];
	if (length(repos)) {
		push(lines, 'Repositories:');
		for (let r in repos)
			push(lines, '  ' + r);
		if (length(messages)) {
			push(lines, 'Messages:');
			for (let m in messages)
				push(lines, '  ' + m);
		}
	}
	else {
		// other apk errors: the ERROR line and what follows, each line once
		const all = filter(split(trim(out || ''), '\n'), length);
		let from = -1;
		for (let i = 0; i < length(all); i++)
			if (match(all[i], /ERROR/)) {
				from = i;
				break;
			}
		if (from < 0)
			from = (length(all) > 6) ? length(all) - 6 : 0;
		for (let i = from; i < length(all); i++) {
			const l = replace(all[i], /[[:space:]]+$/, '');
			if (length(l) && !(l in lines))
				push(lines, l);
		}
	}

	// whole lines, at most 600 characters
	const res = [];
	let n = 0;
	for (let l in lines) {
		if (n + length(l) + 1 > 600) {
			if (!length(res))
				push(res, substr(l, 0, 600));
			push(res, '...');
			break;
		}
		push(res, l);
		n += length(l) + 1;
	}
	return join('\n', res);
};

function apk_reason(out) {
	if (match(out, /no such package/))
		return 'not_found';
	if (match(out, /conflicts:|breaks:/))
		return 'conflict';
	if (match(out, /No space left|ENOSPC/))
		return 'space';
	if (match(out, /UNTRUSTED|signature/))
		return 'untrusted';
	// uclient-fetch exits 4 when it cannot connect or the connection breaks
	if (match(out, /network|DNS|timed out|Connection refused|unreachable|exited with error 4|unexpected end of file/i))
		return 'network';
	return 'error';
}

function wanted(a) {
	return a.conflict ? a.entry : a.name + a.tag;
}

// the world of the new image without the removals and with the additions
function target_world(cur, removes, adds) {
	const lines = [];
	for (let e in cur)
		if (e.conflict || !(e.name in removes))
			push(lines, e.entry);
	for (let a in adds)
		if (!(wanted(a) in lines))
			push(lines, wanted(a));
	return join('\n', lines) + '\n';
}

// The world this run last wrote. apk run by the user at the same time (in a shell or LuCI's
// package manager) may change the world between the steps of a restore: then the restore
// leaves that world alone, stops, and tries again later from what is installed by then.
const WORLD_CHANGED = 'the list of installed packages was changed meanwhile';
let world_expected = null;

function same_world(a, b) {
	const lines = (s) => join('\n', sort(filter(split(s || '', /\s+/), length)));
	return lines(a) == lines(b);
}

function put_world(content) {
	if (world_expected != null && !same_world(readfile(WORLD), world_expected))
		die(WORLD_CHANGED);
	writefile(WORLD, content);
	world_expected = content;
}

function simulate(cur, removes, adds) {
	put_world(target_world(cur, removes, adds));
	return run(APK + ' add --simulate');
}

// back to the world of the image and to its packages, after a failed transaction, unless
// someone else changed the world meanwhile
function revert(before) {
	if (world_expected != null && !same_world(readfile(WORLD), world_expected))
		return;
	writefile(WORLD, before);
	world_expected = before;
	run(APK + ' add');
}

function snapshot() {
	system('rm -rf ' + SNAPSHOT + ' && mkdir -p ' + SNAPSHOT + ' && cp -a /etc/config/. ' + SNAPSHOT + '/');
}

// dropped: the files in /etc/config of the packages the restore removed
function changed_configs(dropped) {
	const changed = [];
	for (let f in lsdir(SNAPSHOT) || []) {
		const was = readfile(SNAPSHOT + '/' + f), now = readfile('/etc/config/' + f);
		if (was == now)
			continue;
		// the image's own copy of such a file went with its package: the user's settings never had
		// it, the removal on the old image deleted it there too
		if (now == null && dropped[f] && was == readfile(ROM + '/etc/config/' + f))
			continue;
		push(changed, f);
	}
	return changed;
}

// the removals and additions that apk accepts; what does not fit goes to res.failed
function fit(cur, removes, adds, res) {
	if (simulate(cur, removes, adds)[0] == 0)
		return [ removes, adds ];

	// first the packages that install on their own, then those that need one of the user's
	// removals: a replacement such as another wpad variant
	const ok_adds = [], ok_removes = [], need = [];
	for (let a in adds) {
		const t = simulate(cur, [], [ ...ok_adds, a ]);
		if (t[0] == 0)
			push(ok_adds, a);
		else
			push(need, [ a, t[1] ]);
	}
	for (let x in need) {
		let found = null;
		for (let n in removes) {
			if (simulate(cur, [ ...ok_removes, n ], [ ...ok_adds, x[0] ])[0] == 0) {
				found = n;
				break;
			}
		}
		if (found == null) {
			push(res.failed, { name: x[0].name, action: x[0].conflict ? 'conflict' : 'install', reason: apk_reason(x[1]), message: apk_error(x[1]) });
			continue;
		}
		push(ok_adds, x[0]);
		if (!(found in ok_removes))
			push(ok_removes, found);
	}
	// the other removals are the user's own choice, but one of them may belong to a replacement
	// that failed: then the package of the image stays
	for (let n in removes) {
		if (n in ok_removes)
			continue;
		const t = length(res.failed) ? null : simulate(cur, [ ...ok_removes, n ], ok_adds);
		if (t && t[0] == 0)
			push(ok_removes, n);
		else
			push(res.failed, { name: n, action: 'remove', reason: t ? apk_reason(t[1]) : 'skipped', message: t ? apk_error(t[1]) : '' });
	}
	return [ ok_removes, ok_adds ];
}

// One attempt; 2 means no connection, so that the caller tries again later. early: soon after a
// boot that does not mean that there is no internet, the state stays pending
function restore_once(early) {
	const st = state() || {};
	const l = read_json(LIST);
	const no_connection = (error) => {
		st.phase = null;
		st.state = early ? 'pending' : 'waiting';
		if (early)
			st.attempts--;
		else
			st.error = error;
		set_state(st);
		return 2;
	};

	// the state stays pending or waiting while the connection is checked: until the packages
	// are being installed, stopping is harmless
	st.attempts = (st.attempts || 0) + 1;
	st.tried = time();
	st.phase = 'connecting';
	st.next = null;
	delete st.next_up;
	set_state(st);

	if (!l) {
		st.state = 'failed';
		st.phase = null;
		st.error = 'no list of packages';
		set_state(st);
		return 1;
	}

	// a run cut short by a power loss left its world behind
	const prev = readfile(WORLD_BEFORE);
	world_expected = null;
	if (prev != null)
		revert(prev);

	restore_extra(KEYS, '/etc/apk/keys', l.keys);
	restore_extra(REPOS, REPOS_DIR, l.repos);

	const u = run('apk --wait 120 update --timeout 20');
	st.phase = null;
	if (!match(u[1], /OK: [1-9][0-9]* distinct packages available/)) {
		log('no connection to the package repositories, trying again later');
		return no_connection(apk_error(u[1]));
	}
	st.state = 'running';
	set_state(st);

	const db = installed_db(), before = readfile(WORLD), cur = world(WORLD), in_cur = names(cur);
	const res = { installed: [], deps: 0, removed: [], replaced: [], disabled: [], failed: [], manual: [], changed: [], wanted: [] };
	const removes = filter(l.removed, (n) => in_cur[n] && db[n] && !is_protected(n));
	const adds = [], dropped = {};

	for (let a in l.added) {
		if (a.source == 'file') {
			if (!db[a.name])
				push(res.manual, { name: a.name, version: a.version });
		}
		else if (a.conflict || !db[a.name] || !in_cur[a.name])
			push(adds, a);
	}

	writefile(WORLD_BEFORE, before);
	world_expected = before;
	try {
		const plan = fit(cur, removes, adds, res);
		if (length(plan[0]) || length(plan[1])) {
			put_world(target_world(cur, plan[0], plan[1]));
			snapshot();
			// apk deletes the file lists of the packages it removes
			for (let n in plan[0])
				for (let f in package_files(n)) {
					const m = match(f, /^\/etc\/config\/([^\/]+)$/);
					if (m)
						dropped[m[1]] = true;
				}
			const t = run(APK + ' add');
			if (t[0] != 0) {
				revert(before);
				unlink(WORLD_BEFORE);
				const error = apk_error(t[1]);
				log('installing the packages failed: ' + replace(error, '\n', ' '));
				if (apk_reason(t[1]) == 'network')
					return no_connection(error);
				st.state = 'failed';
				st.error = error;
				set_state(st);
				return 1;
			}
			// an apk of the user that ran just before this one may have replaced the world
			if (!same_world(readfile(WORLD), world_expected))
				die(WORLD_CHANGED);
		}
		else {
			put_world(before);
		}
		for (let a in plan[1])
			push(res.wanted, a.name);
	}
	catch (e) {
		const msg = e.message || ('' + e);
		unlink(WORLD_BEFORE);
		if (msg == WORLD_CHANGED) {
			// what the user installed or removed stays; the next attempt starts from it
			st.state = 'waiting';
			st.error = msg;
			set_state(st);
			log(msg + ', trying again later');
			return 2;
		}
		revert(before);
		st.state = 'failed';
		st.error = msg;
		set_state(st);
		log('installing the packages failed: ' + st.error);
		return 1;
	}
	unlink(WORLD_BEFORE);

	const now = installed_db();
	for (let n in keys(now)) {
		if (db[n])
			continue;
		if (n in res.wanted)
			push(res.installed, { name: n, version: now[n] });
		else
			res.deps++;
	}
	// a package of the image that went because a new one provides it was replaced, not removed
	const prov = provides_db();
	for (let n in keys(db)) {
		if (now[n])
			continue;
		let by = null;
		if (!(n in l.removed))
			for (let i in res.installed)
				if (n in (prov[i.name] || []))
					by = i.name;
		if (by)
			push(res.replaced, { name: n, by: by });
		else
			push(res.removed, n);
	}
	delete res.wanted;

	// installing a package enables and starts its service: switch off again what the user had off
	for (let svc in l.disabled || []) {
		if (stat('/etc/init.d/' + svc)) {
			system([ '/etc/init.d/' + svc, 'stop' ]);
			system([ '/etc/init.d/' + svc, 'disable' ]);
			push(res.disabled, svc);
		}
	}
	res.changed = changed_configs(dropped);
	// the earlier versions are only worth keeping when a package changed one
	if (!length(res.changed))
		system('rm -rf ' + SNAPSHOT);
	system('rm -f /tmp/luci-indexcache*; rm -rf /tmp/luci-modulecache');

	if (!length(res.failed) && !length(res.manual))
		st.state = 'done';
	else if (length(res.failed) && !length(res.installed) && !length(res.removed))
		st.state = 'failed';
	else
		st.state = 'partial';
	st.error = null;
	st.result = res;
	st.finished = time();
	// the router restarts after any change of packages: their services, network protocols
	// (netifd only reads those when it starts) and firewall rules then start as after a boot
	const reboot = length(res.installed) || res.deps || length(res.removed) || length(res.replaced);
	st.reboot = !!reboot;
	set_state(st);
	log(sprintf('installed %d, removed %d, not installed %d, to install by hand %d',
		length(res.installed), length(res.removed), length(res.failed), length(res.manual)));

	if (reboot) {
		log('restarting the router to start the installed packages');
		system('(sleep 10; reboot) </dev/null >/dev/null 2>&1 &');
	}
	return 0;
}

function uptime() {
	return +split(readfile('/proc/uptime') || '0', ' ')[0];
}

// The time of the next attempt, for the page. next_up is the same on the router's uptime: its
// clock is wrong after a boot until NTP has set it.
function announce(delay) {
	const st = state();
	if (st && (st.state in ACTIVE)) {
		st.next = time() + delay;
		st.next_up = int(uptime()) + delay;
		set_state(st);
	}
}

// Do the internet and DNS work? One short request to a repository, the official ones first; any
// answer will do. An apk update instead would hang on every repository while DNS is not up.
function online() {
	for (let f in [ 'distfeeds.list', ...filter(lsdir(REPOS_DIR) || [], (n) => n != 'distfeeds.list') ])
		for (let l in split(readfile(REPOS_DIR + '/' + f) || '', '\n')) {
			const m = match(l, /^(@[^ ]+ +)?(https?:\/\/[^ ]+)/);
			if (m)
				return run('curl -sI -o /dev/null --connect-timeout 3 -m 5 ' + q(m[2]))[0] == 0;
		}
	return false;
}

// Waits delay seconds, or until the connection has worked for SETTLE seconds: then true. While it
// does not work it is asked for every step seconds.
function wait_online(delay, step) {
	const end = uptime() + delay;
	let since = null;
	for (let now = uptime(); now < end; now = uptime()) {
		if (!online())
			since = null;
		else if (since == null)
			since = now;
		else if (now - since >= SETTLE)
			return true;
		sleep(int(min((since == null) ? step : 3, end - now) * 1000));
	}
	return false;
}

export function restore() {
	const active = () => ((state() || {}).state in ACTIVE);

	// After a boot the connection and the encrypted DNS need up to a minute: start as soon as they
	// work. Only without them at BOOT_WAIT there is no internet.
	for (let left = BOOT_WAIT - uptime(); left > 0; left = BOOT_WAIT - uptime()) {
		announce(int(left));
		if (wait_online(left, 3) && (!active() || restore_once(true) != 2))
			return 0;
	}

	for (let n = 0; active(); n++) {
		const connected = online();
		if (restore_once() != 2)
			return 0;
		const delay = n < length(DELAYS) ? DELAYS[n] : LATER;
		announce(delay);
		// with a connection it was the repositories that failed: leave them alone until then
		if (connected)
			sleep(delay * 1000);
		else
			wait_online(delay, 15);
	}
	return 0;
};

function restart_service() {
	system('/etc/init.d/fwupdate restart >/dev/null 2>&1');
}

export function retry() {
	if (!read_json(LIST))
		return 1;
	const st = state() || {};
	if (st.state == 'running')
		return 0;
	set_state({ state: 'pending', target: st.target || release(), since: time(), attempts: 0, result: st.result });
	restart_service();
	return 0;
};

export function cancel() {
	const st = state();
	if (!st || st.state == 'running')
		return 1;
	if (st.state in [ 'pending', 'waiting' ]) {
		st.state = 'cancelled';
		set_state(st);
		restart_service();
	}
	return 0;
};

export function dismiss() {
	const st = state();
	if (st && (st.state in ACTIVE))
		return 1;
	// put off and now given up: the list and the files kept for it go too
	if (st && st.state == 'cancelled') {
		unlink(LIST);
		system('rm -rf ' + KEYS + ' ' + REPOS);
		log('the kept packages are not installed: cancelled by the user');
	}
	unlink(RESTORE);
	unlink(WORLD_BEFORE);
	system('rm -rf ' + SNAPSHOT);
	return 0;
};

// the user closed the Overview notice about the packages that did not come back: it stays away,
// the update page still shows the result
export function close() {
	const st = state();
	if (!st || !(st.state in [ 'partial', 'failed' ]))
		return 1;
	st.closed = true;
	set_state(st);
	return 0;
};

export function list() {
	return compute();
};

export function request(tag) {
	if (!tag_key(tag || ''))
		return false;
	save();
	set_state({ state: 'requested', target: tag, requested: time() });
	return true;
};

export function forget() {
	if ((state() || {}).state == 'requested')
		unlink(RESTORE);
};

export function pending() {
	return ((state() || {}).state in ACTIVE) ? 0 : 1;
};

export function status() {
	return state();
};
