// Everything of "Keep my packages" — list, save, request, boot, restore, retry, cancel,
// dismiss, status — without the command line switch, which the /usr/libexec/fwupdate-packages
// entry script keeps. Reads and writes the files under /etc/fwupdate (packages.json,
// restore.json, keys, repos, config-before, world.before), /etc/apk/world, the image's world
// under /rom, the apk database and package lists, and the release file through
// fwupdate.build.

'use strict';

import { readfile, unlink, mkdir, stat, lstat, lsdir, dirname } from 'fs';
import { q, run, run_out, read_json, write_json, write_text, parse_json, log as common_log, DIR, ETC, LIST, RESTORE, KEYS, REPOS, SNAPSHOT, WORLD_BEFORE, own_pid } from 'fwupdate.common';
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
// The variants of the packages without which the router has no DNS, DHCP or Wi-Fi
const SERVICES = [ /^dnsmasq/, /^odhcpd/, /^(wpad|hostapd)/ ];
const SERVICE_HELPER = [ 'hostapd-common', 'hostapd-utils' ];
const RESTORE_PID = DIR + '/restore.pid';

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

function parse_world(text) {
	return filter(map(split(text || '', /\s+/), parse_entry), (e) => e != null);
}

function world(file) {
	return parse_world(readfile(file));
}

function names(entries) {
	const n = {};
	for (let e in entries)
		if (!e.conflict)
			n[e.name] = true;
	return n;
}

// installed packages and their versions
function installed_db(file) {
	const db = {};
	let name;
	for (let l in split(readfile(file || DB) || '', '\n')) {
		if (substr(l, 0, 2) == 'P:')
			name = substr(l, 2);
		else if (substr(l, 0, 2) == 'V:' && name)
			db[name] = substr(l, 2);
	}
	return db;
}

// A list that lacks most of the image's packages is no router's world: it came back empty or
// cut from the flash. A user who removed a few packages of the image keeps a usable list.
function usable(text) {
	const rom = names(world(ROM + WORLD)), cur = names(parse_world(text));
	let have = 0;
	for (let n in rom)
		if (cur[n])
			have++;
	const total = length(keys(rom));
	return total == 0 || have * 2 > total;
}

// The image's list without what is not installed, plus every installed package it lacks
function repaired() {
	const db = installed_db(), rom = world(ROM + WORLD), rn = names(rom);
	const lines = map(filter(rom, (e) => e.conflict || db[e.name]), (e) => e.entry);
	for (let n in keys(db))
		if (!(n in rn))
			push(lines, n);
	return join('\n', lines) + '\n';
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

// Does the package index lack this package? Not when apk could not be asked.
function gone_from_index(name) {
	const r = run_out('apk query --fields name --format json -- ' + q(name)), a = parse_json(r[1]);
	return r[0] == 0 && type(a) == 'array' && !length(a);
}

function package_files(name) {
	return filter(split(readfile(PKG_LISTS + name + '.list') || '', '\n'), length);
}

function norm_file(p) {
	return (substr(p, 0, 1) == '/') ? p : '/' + p;
}

function wanted(a) {
	return a.conflict ? (a.entry || ('!' + a.name + (a.tag || ''))) : a.name + (a.tag || '');
}

// The scripts of the first boot delete themselves when they have run: that they are missing is
// no loss, and a copy from /rom would set the router up again at the next boot.
function runs_once(f) {
	return index(f, '/etc/uci-defaults/') == 0;
}

// Is every file of the installed package there?
function whole(name) {
	for (let f in map(package_files(name), norm_file))
		if (!runs_once(f) && lstat(f) == null)
			return false;
	return true;
}

// apk's exit code is not 0 when only a script of a package failed: the planned result counts
function outcome(out, adds, removes) {
	let script = false;
	for (let line in split(out || '', '\n')) {
		if (!match(line, /^ERROR: /))
			continue;
		script = true;
		if (!match(line, /^ERROR: lib\/apk\/exec\//))
			return false;
	}
	if (!script)
		return false;
	const db = installed_db();
	for (let n in adds)
		if (!db[n] || !whole(n))
			return false;
	for (let n in removes)
		if (db[n])
			return false;
	return true;
}

// After a failed transaction or a power loss the files of an installed image package can be
// gone with the package that was removed over them: copy what /rom has back and start its
// service. Only the image's own version: a different installed version is left alone.
function restore_files() {
	const image = installed_db(ROM + DB), now = installed_db();
	for (let n in keys(image)) {
		if (now[n] != image[n])
			continue;
		let svc = null, copied = false;
		for (let f in split(readfile(ROM + PKG_LISTS + n + '.list') || '', '\n')) {
			const m = match(f, /^\/etc\/init\.d\/([^\/]+)$/);
			if (m)
				svc = m[1];
			// a file of the image's own /rom directory is not a file of the live root
			if (length(f) && index(f, ROM + '/') != 0 && !runs_once(f) && lstat(f) == null && lstat(ROM + f) != null) {
				system('mkdir -p ' + q(dirname(f)) + ' && cp -a ' + q(ROM + f) + ' ' + q(f));
				copied = true;
			}
		}
		if (svc && copied && stat('/etc/init.d/' + svc) != null) {
			system([ '/etc/init.d/' + svc, 'enable' ]);
			system([ '/etc/init.d/' + svc, 'start' ]);
		}
	}
}

function restore_mine() {
	const pid = trim(readfile(RESTORE_PID) || '');
	return !length(pid) || pid == own_pid();
}

function is_protected(name) {
	return name in PROTECTED;
}

// file -> the image package that owns it (installed and in the world, not protected)
function image_files(rom, installed, in_world) {
	const t = {};
	for (let e in rom) {
		const n = e.name;
		if (e.conflict || is_protected(n) || !installed[n] || !in_world[n])
			continue;
		for (let f in package_files(n))
			t[norm_file(f)] = n;
	}
	return t;
}

// the image packages whose files a owns, from the table
function shared_with(a, table) {
	const out = [];
	for (let f in package_files(a.name)) {
		const n = table[norm_file(f)];
		if (n && n != a.name && !(n in out))
			push(out, n);
	}
	return out;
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

// the init scripts of an installed package
function services(name) {
	return map(filter(map(package_files(name), (f) => match(f, /^\/etc\/init\.d\/([^\/]+)$/)), (m) => m), (m) => m[1]);
}

// what the user changed against the image: packages added (with how they came) and removed,
// and the services of added packages that the user switched off
function compute() {
	const rom = world(ROM + WORLD), cur = world(WORLD), db = installed_db();
	const in_rom = names(rom), in_cur = names(cur);
	const rom_entries = map(rom, (e) => e.entry);
	const added = [], removed = [], disabled = [];
	// a package the list saved before had removed, put back into the world by an old restore
	// and still not installed: it stays removed
	const prev = read_json(LIST);
	const was_removed = {};
	if (type(prev) == 'object' && type(prev.removed) == 'array')
		for (let n in prev.removed)
			was_removed[n] = true;

	for (let e in cur) {
		if (e.conflict ? (e.entry in rom_entries) : in_rom[e.name])
			continue;
		push(added, {
			name: e.name, entry: e.entry, conflict: e.conflict, tag: e.tag, version: db[e.name],
			source: (index(e.rest, '><') == 0) ? 'file' : (e.tag ? 'tag' : 'repo')
		});
		push(disabled, ...filter(services(e.name), (svc) => !service_enabled(svc)));
	}
	for (let e in rom)
		if (!e.conflict && !is_protected(e.name) && (!in_cur[e.name] || (!db[e.name] && was_removed[e.name])))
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
		if (!write_text(keep + '/' + f, s, false))
			return null;
		push(saved, f);
	}
	return saved;
}

// back unless the file is there with content of its own (sysupgrade keeps some of them)
function restore_extra(keep, dir, files) {
	for (let f in (type(files) == 'array') ? files : []) {
		const s = readfile(keep + '/' + f), cur = readfile(dir + '/' + f);
		// an empty file is what a power cut leaves, not the user's choice
		if (s != null && (cur == null || !length(cur) || cur == readfile(ROM + dir + '/' + f)))
			write_text(dir + '/' + f, s, true);
	}
}

export function save() {
	const l = compute();
	mkdir(ETC);
	l.keys = save_extra('/etc/apk/keys', KEYS, []);
	if (l.keys == null)
		return null;
	// the official repositories come with the new image and its version
	l.repos = save_extra(REPOS_DIR, REPOS, [ 'distfeeds.list' ]);
	if (l.repos == null)
		return null;
	l.saved = time();
	l.release = release();
	return write_json(LIST, l, true) ? l : null;
};

function state() {
	const st = read_json(RESTORE);
	return (type(st) == 'object') ? st : null;
}

function set_state(st) {
	mkdir(ETC);
	return write_json(RESTORE, st, true);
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
	if (st.state == 'pending' && !st.attempts && st.target && st.target == release() && read_json(LIST))
		return 0;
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
	if (!write_text(WORLD, content, false))
		die('could not write ' + WORLD);
	world_expected = content;
}

function clear_cache() {
	system('rm -f /var/cache/apk/*.apk');
}

// Download the packages before the transaction: apk 3.0.5 caches them and touches nothing
// until the last one is there. The cache is RAM; clear it after every attempt. An apk that
// does not know the cache options falls back to the old way, downloading during the add.
function apk_add() {
	const t = run(APK + ' --cache-packages --cache-predownload add');
	if (t[0] != 0 && match(t[1], /unrecognized option/)) {
		log('apk does not know --cache-packages/--cache-predownload, installing during the transaction');
		return run(APK + ' add');
	}
	if (t[0] != 0 && match(t[1], /No space left|ENOSPC/) && !match(t[1], /unexpected end of file|exited with error 1|exited with error 4/) && !match(t[1], /Installing|Purging|Executing|Reinstalling|Upgrading|Downgrading|Replacing/)) {
		clear_cache();
		log('not enough room for the package cache, installing during the transaction');
		return run(APK + ' add');
	}
	return t;
}

function simulate(cur, removes, adds) {
	put_world(target_world(cur, removes, adds));
	return run(APK + ' add --simulate');
}

// Back to the world of the image and to its packages, after a failed transaction, unless
// someone else changed the world meanwhile. A removed package that is gone is left out of
// the world only when the index cannot get it (the -ru names); everything else goes back
// into the world and is installed again. The index is there: call this after apk update.
// False when the world could not be written: only then world.before is still needed. A package
// that did not come back is in the world, the next apk add installs it.
function revert(before, removed) {
	if (world_expected != null && !same_world(readfile(WORLD), world_expected))
		return true;
	const db = installed_db(), gone = {};
	for (let n in removed || [])
		if (!db[n] && gone_from_index(n))
			gone[n] = true;
	const base = usable(before) ? before : repaired();
	const entries = filter(map(split(base || '', /\s+/), parse_entry),
		(e) => e != null && (e.conflict || !(e.name in gone)));
	if (!write_text(WORLD, join('\n', map(entries, (e) => e.entry)) + '\n', false))
		return false;
	world_expected = readfile(WORLD);
	run(APK + ' add');
	restore_files();
	return true;
}

// The copies of /etc/config from before the attempt; a file that an earlier attempt changed keeps
// its first copy. Made beside the old ones and renamed, so that a power cut or a full flash cannot
// leave empty files that pass for the user's settings.
function snapshot() {
	const tmp = SNAPSHOT + '.new';
	system('rm -rf ' + tmp + '; mkdir -p ' + tmp + ' ' + SNAPSHOT + ' && cp -a /etc/config/. ' + tmp + '/ && cp -a ' +
		SNAPSHOT + '/. ' + tmp + '/ && sync && rm -rf ' + SNAPSHOT + ' && mv ' + tmp + ' ' + SNAPSHOT + ' && sync; rm -rf ' + tmp);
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
	// only the copies of the changed files stay: what the user edits before the next attempt
	// is then not taken for a change of the packages
	for (let f in lsdir(SNAPSHOT) || [])
		if (!(f in changed))
			system([ 'rm', '-rf', SNAPSHOT + '/' + f ]);
	if (!length(changed))
		system('rm -rf ' + SNAPSHOT);
	return changed;
}

// The removals and additions that apk accepts; what does not fit goes to res.failed.
function fit(cur, removes, adds, res) {
	// a variant installed from a file does not come back by itself: until then the image's stays
	const kept = filter(removes, (n) => length(filter(SERVICES, (s) =>
		match(n, s) &&
		length(filter(res.manual, (m) => !(m.name in SERVICE_HELPER) && match(m.name, s))) &&
		!length(filter(adds, (a) => !a.conflict && !(a.name in SERVICE_HELPER) && match(a.name, s))))));
	for (let n in kept)
		push(res.failed, { name: n, action: 'remove', reason: 'replacement', message: '' });
	removes = filter(removes, (n) => !(n in kept));
	if (simulate(cur, removes, adds)[0] == 0)
		return [ removes, adds ];

	// The names in the world that nobody has any more go first: two of them (the -ru names a
	// router broken by R19 left) must not keep every addition from fitting.
	const idb = installed_db();
	const ok_adds = [], ok_removes = filter(removes, (n) => !idb[n] && gone_from_index(n)), need = [];
	let missing = false;

	// First the packages that install on their own, then those that need one of the user's
	// removals: a replacement such as another wpad variant. A !name entry is decided last and
	// never leads to a removal.
	for (let a in filter(adds, (a) => !a.conflict)) {
		const t = simulate(cur, ok_removes, [ ...ok_adds, a ]);
		if (t[0] == 0)
			push(ok_adds, a);
		else
			push(need, [ a, t[1] ]);
	}
	for (let x in need) {
		// the removal for the package before may have made room for this one too
		if (simulate(cur, ok_removes, [ ...ok_adds, x[0] ])[0] == 0) {
			push(ok_adds, x[0]);
			continue;
		}
		let found = null;
		for (let n in removes)
			if (!(n in ok_removes) && simulate(cur, [ ...ok_removes, n ], [ ...ok_adds, x[0] ])[0] == 0) {
				found = n;
				break;
			}
		if (found == null) {
			push(res.failed, { name: x[0].name, action: 'install', reason: apk_reason(x[1]), message: apk_error(x[1]) });
			missing = true;
			continue;
		}
		push(ok_adds, x[0]);
		push(ok_removes, found);
	}
	for (let n in removes) {
		if (n in ok_removes)
			continue;
		const t = missing ? null : simulate(cur, [ ...ok_removes, n ], ok_adds);
		if (t && t[0] == 0)
			push(ok_removes, n);
		else
			push(res.failed, { name: n, action: 'remove', reason: t ? apk_reason(t[1]) : 'skipped', message: t ? apk_error(t[1]) : '' });
	}
	for (let a in filter(adds, (a) => a.conflict)) {
		const t = simulate(cur, ok_removes, [ ...ok_adds, a ]);
		if (t[0] == 0)
			push(ok_adds, a);
		else
			push(res.failed, { name: a.name, action: 'conflict', reason: apk_reason(t[1]), message: apk_error(t[1]) });
	}
	return [ ok_removes, ok_adds ];
}

function db_changed(a, b) {
	for (let n in keys(b))
		if (!a[n])
			return true;
	for (let n in keys(a))
		if (!b[n])
			return true;
	return false;
}

// the files in /etc/config of a package that is removed
function drop_configs(n, dropped) {
	for (let f in package_files(n)) {
		const m = match(f, /^\/etc\/config\/([^\/]+)$/);
		if (m)
			dropped[m[1]] = true;
	}
}

// One attempt; 2 means no connection, so that the caller tries again later. early: soon after a
// boot that does not mean that there is no internet, the state stays pending
function restore_once(early) {
	const st = state() || {};
	if (st.state == null)
		st.state = 'pending';
	const l = read_json(LIST);
	const boot_id = trim(readfile('/proc/sys/kernel/random/boot_id') || '');
	// a transaction mark of an earlier attempt of this boot: the packages may have changed
	// without a result, so the router must restart even when this attempt changes nothing
	const tx_mark = (st.tx_boot_id && st.tx_boot_id == boot_id) ? st.tx_boot_id : null;
	const no_connection = (error) => {
		st.phase = null;
		st.state = early ? 'pending' : 'waiting';
		if (early)
			st.attempts--;
		else
			st.error = error;
		clear_cache();
		set_state(st);
		return 2;
	};
	const failed = (error) => {
		st.state = 'failed';
		st.phase = null;
		st.error = error;
		clear_cache();
		set_state(st);
		return 1;
	};

	// the state stays pending or waiting while the connection is checked: until the packages
	// are being installed, stopping is harmless
	st.attempts = (st.attempts || 0) + 1;
	st.tried = time();
	st.phase = 'connecting';
	st.next = null;
	delete st.next_up;
	if (!set_state(st)) {
		log('could not save the restore state, trying again later');
		return 2;
	}

	if (!l || type(l) != 'object')
		return failed('no list of packages');
	// one clean list: what the saved list really says, and what is left out
	const removed_names = [], added = [], bad = [];
	if (type(l.removed) == 'array')
		for (let n in l.removed)
			if (type(n) == 'string' && length(n) && substr(n, 0, 1) != '-' && !match(n, /[[:space:]]/))
				push(removed_names, n);
	if (type(l.added) == 'array')
		for (let a in l.added) {
			if (type(a) != 'object' || type(a.name) != 'string' || !length(a.name) ||
			    match(wanted(a), /^-|[[:space:]]/)) {
				push(bad, a);
				continue;
			}
			push(added, a);
		}
	// A cache left by an earlier attempt (or an older updater) must not decide this one.
	clear_cache();

	// a run cut short by a power loss left its world behind
	const prev = readfile(WORLD_BEFORE);
	world_expected = null;

	restore_extra(KEYS, '/etc/apk/keys', type(l.keys) == 'array' ? l.keys : []);
	restore_extra(REPOS, REPOS_DIR, type(l.repos) == 'array' ? l.repos : []);

	const u = run('apk --wait 120 update --timeout 20');
	st.phase = null;
	if (!restore_mine())
		return 0;
	// The user may have cancelled (or dismissed) while apk update ran: an image of R17 to R19
	// has no stop_service() to end this process, and the attempt must not overwrite that.
	if (!((state() || {}).state in ACTIVE)) {
		clear_cache();
		return 0;
	}
	if (!match(u[1], /OK: [1-9][0-9]* distinct packages available/)) {
		log('no connection to the package repositories, trying again later');
		return no_connection(apk_error(u[1]));
	}
	// Now the index is there: put the removed packages back into the world, except those
	// apk cannot get any more (the -ru names that exist only in the image).
	if (prev != null)
		revert(prev, removed_names);
	st.state = 'running';
	if (!set_state(st)) {
		log('could not save the restore state, trying again later');
		return 2;
	}

	const db = installed_db();
	// A world that came back empty or cut from the flash is never applied: start from the
	// image's list and every installed package the image does not have.
	let before = readfile(WORLD);
	if (!usable(before))
		before = repaired();
	const cur = parse_world(before), in_cur = names(cur);
	const res = { installed: [], deps: 0, removed: [], replaced: [], disabled: [], failed: [], manual: [], changed: [] };
	let removes = filter(removed_names, (n) => in_cur[n] && !is_protected(n));
	const adds = [], dropped = {};

	for (let a in added) {
		if (a.source == 'file') {
			if (!db[a.name])
				push(res.manual, { name: a.name, version: a.version });
		}
		else if (a.conflict || !db[a.name] || !in_cur[a.name])
			push(adds, a);
	}
	for (let a in bad)
		push(res.failed, {
			name: (type(a) == 'object' && type(a.name) == 'string' && length(a.name)) ? a.name : sprintf('%J', a),
			action: 'install', reason: 'invalid', message: ''
		});
	// An addition that owns the files of a package of the image replaces it, also when the
	// list (saved on a router broken by R19) does not name the removal. A package that is
	// already installed is compared before the first transaction: removing the image's
	// package there would delete the files they share before the reinstall.
	const rom = world(ROM + WORLD);
	const file_replaced = {}, reinstall = {};
	const table = image_files(rom, db, in_cur);
	for (let a in added) {
		if (a.conflict || a.source == 'file' || !db[a.name])
			continue;
		for (let n in shared_with(a, table)) {
			file_replaced[n] = a.name;
			reinstall[a.name] = true;
			removes = filter(removes, (x) => x != n);
		}
	}

	// Before the world is touched: the world before the attempt and the state are complete on
	// the flash, and a repaired world replaces the unusable one.
	if (!write_text(WORLD_BEFORE, before, true) || !set_state(st)) {
		log('could not save the restore state, trying again later');
		return 2;
	}
	if (readfile(WORLD) != before && !write_text(WORLD, before, true)) {
		log('could not write ' + WORLD);
		return failed('could not write ' + WORLD);
	}
	world_expected = before;
	snapshot();
	try {
		const plan = fit(cur, removes, adds, res);
		// a package in the world that an earlier failure took and that did not come back counts too
		if (length(plan[0]) || length(plan[1]) || length(filter(keys(in_cur), (n) => !db[n]))) {
			// the mark stays if this attempt is stopped after the transaction and before
			// its result: the next attempt then restarts the router
			st.tx_boot_id = boot_id;
			if (!set_state(st)) {
				log('could not save the restore state, trying again later');
				if (revert(before, removed_names))
					unlink(WORLD_BEFORE);
				changed_configs(dropped);
				return 2;
			}
			put_world(target_world(cur, plan[0], plan[1]));
			// apk deletes the file lists of the packages it removes
			for (let n in plan[0])
				drop_configs(n, dropped);
			const t = apk_add();
			const planned = map(filter(plan[1], (a) => !a.conflict), (a) => a.name);
			if (t[0] != 0 && !outcome(t[1], planned, plan[0])) {
				const back = revert(before, removed_names);
				if (!tx_mark && !db_changed(db, installed_db()))
					delete st.tx_boot_id;
				changed_configs(dropped);
				system('sync');
				if (back)
					unlink(WORLD_BEFORE);
				const error = apk_error(t[1]);
				log('installing the packages failed: ' + replace(error, '\n', ' '));
				return (apk_reason(t[1]) == 'network') ? no_connection(error) : failed(error);
			}
			if (t[0] != 0)
				log('apk reported an error, the packages are in place: ' + replace(apk_error(t[1]), '\n', ' '));
			// an apk of the user that ran just before this one may have replaced the world
			if (!same_world(readfile(WORLD), world_expected))
				die(WORLD_CHANGED);
		}
		else {
			put_world(before);
		}

		// After the first transaction the state to go back to is the new one: a failure or a
		// power loss in the second transaction must not undo what the first installed.
		const after = readfile(WORLD);
		world_expected = after;
		before = after;

		// A kept package that is installed and owns the files of an image package: the image's
		// package goes and the kept one is reinstalled, in a second transaction. apk downloads a
		// package that it only reinstalls when the image's package is gone already, and a broken
		// download would leave the router without both: it has to be in the cache before.
		const now0 = installed_db(), in_world = names(world(WORLD));
		const table2 = image_files(rom, now0, in_world);
		for (let a in added) {
			if (a.conflict || a.source == 'file' || !now0[a.name])
				continue;
			for (let n in shared_with(a, table2)) {
				if (!(n in file_replaced))
					file_replaced[n] = a.name;
				reinstall[a.name] = true;
			}
		}
		if (length(reinstall)) {
			const w = world(WORLD), wn = names(w), drop = [], entries = [];
			for (let n in keys(file_replaced))
				if (now0[n] && wn[n] && !(n in drop))
					push(drop, n);
			for (let a in added) {
				if (!reinstall[a.name])
					continue;
				// the entry as it stands in the world: odhcpd@two and odhcpd=<version> stay
				let e = null;
				for (let x in w)
					if (!x.conflict && x.name == a.name) {
						e = x.entry;
						break;
					}
				push(entries, e || wanted(a));
			}
			if (length(drop)) {
				if (st.tx_boot_id != boot_id) {
					st.tx_boot_id = boot_id;
					if (!set_state(st))
						die('could not save the restore state');
				}
				if (after != readfile(WORLD_BEFORE) && !write_text(WORLD_BEFORE, after, true))
					die('could not save the list of packages');
				const reinstalled = map(entries, (e) => { const pe = parse_entry(e); return pe ? pe.name : e; });
				let t = run(APK + ' --cache-packages cache download -- ' + join(' ', map(entries, q)));
				if (t[0] == 0) {
					put_world(target_world(w, drop, []));
					for (let n in drop)
						drop_configs(n, dropped);
					// the image's package switches the service off that both bring, and a
					// reinstall does not switch it on again
					const on = [];
					for (let n in reinstalled)
						push(on, ...filter(services(n), service_enabled));
					t = run(APK + ' --cache-packages add --force-reinstall -- ' + join(' ', map(entries, q)));
					for (let svc in on)
						system([ '/etc/init.d/' + svc, 'enable' ]);
				}
				// whatever fit() said about them is out of date
				res.failed = filter(res.failed, (f) => !(f.action == 'remove' && f.name in drop));
				if (t[0] != 0 && !outcome(t[1], reinstalled, drop)) {
					const error = apk_error(t[1]);
					log('reinstalling the kept packages failed: ' + replace(error, '\n', ' '));
					// leave both packages: the image's package and its replacement
					put_world(after);
					run(APK + ' add');
					restore_files();
					system('sync');
					for (let n in drop) {
						delete file_replaced[n];
						push(res.failed, { name: n, action: 'remove', reason: 'shared', message: error });
					}
					const left = installed_db();
					for (let n in reinstalled)
						if (!left[n])
							push(res.failed, { name: n, action: 'install', reason: apk_reason(t[1]), message: error });
				}
				else {
					if (t[0] != 0)
						log('apk reported an error, the packages are in place: ' + replace(apk_error(t[1]), '\n', ' '));
					if (!same_world(readfile(WORLD), world_expected))
						die(WORLD_CHANGED);
				}
			}
		}
	}
	catch (e) {
		const msg = e.message || ('' + e);
		if (msg == WORLD_CHANGED) {
			// what the user installed or removed stays; the next attempt starts from it
			if (!tx_mark && !db_changed(db, installed_db()))
				delete st.tx_boot_id;
			changed_configs(dropped);
			system('sync');
			unlink(WORLD_BEFORE);
			st.state = 'waiting';
			st.error = msg;
			log(msg + ', trying again later');
			clear_cache();
			set_state(st);
			return 2;
		}
		const back = revert(before, removed_names);
		if (!tx_mark && !db_changed(db, installed_db()))
			delete st.tx_boot_id;
		changed_configs(dropped);
		system('sync');
		if (back)
			unlink(WORLD_BEFORE);
		log('installing the packages failed: ' + msg);
		return failed(msg);
	}
	system('sync');
	unlink(WORLD_BEFORE);

	const now = installed_db();
	// apk may have replaced a package of the image although fit() had left its removal
	res.failed = filter(res.failed, (f) => f.action != 'remove' || now[f.name]);
	// Compare with the state before the restore, not with this attempt: after a failure or
	// a power loss the next attempt must still report what the first one installed and
	// removed. The image's own database under /rom is that state; without it, this attempt's.
	const image_db = installed_db(ROM + DB);
	const base = length(image_db) ? image_db : db;
	const added_names = {};
	for (let a in added)
		if (!a.conflict)
			added_names[a.name] = true;
	for (let n in keys(now)) {
		if (base[n])
			continue;
		if (n in added_names)
			push(res.installed, { name: n, version: now[n] });
		else
			res.deps++;
	}
	// a package of the image that went because a new one provides it or owns its files was
	// replaced, not removed
	const prov = provides_db();
	for (let n in keys(base)) {
		if (now[n])
			continue;
		let by = file_replaced[n] || null;
		if (!by && !(n in removed_names)) {
			for (let i in keys(now))
				if (n in (prov[i] || [])) {
					by = i;
					break;
				}
			if (!by) {
				const nf = filter(split(readfile(ROM + PKG_LISTS + n + '.list') || '', '\n'), length);
				if (length(nf))
					for (let a in added) {
						if (a.conflict || !now[a.name])
							continue;
						for (let f in package_files(a.name))
							if (index(nf, norm_file(f)) >= 0) {
								by = a.name;
								break;
							}
						if (by)
							break;
					}
			}
		}
		if (by)
			push(res.replaced, { name: n, by: by });
		else
			push(res.removed, n);
	}

	// installing a package enables and starts its service: switch off again what the user had off
	for (let svc in (type(l.disabled) == 'array') ? l.disabled : []) {
		if (stat('/etc/init.d/' + svc)) {
			system([ '/etc/init.d/' + svc, 'stop' ]);
			system([ '/etc/init.d/' + svc, 'disable' ]);
			push(res.disabled, svc);
		}
	}
	res.changed = changed_configs(dropped);
	system('rm -f /tmp/luci-indexcache*; rm -rf /tmp/luci-modulecache');
	clear_cache();

	if (!length(res.failed) && !length(res.manual))
		st.state = 'done';
	else if (length(res.failed) && !length(res.manual) && !length(res.installed) && !length(res.removed))
		st.state = 'failed';
	else
		st.state = 'partial';
	const changed = db_changed(db, now) || !!tx_mark;
	delete st.tx_boot_id;
	st.error = null;
	st.result = res;
	st.finished = time();
	st.boot_id = boot_id;
	// the router restarts after any change of packages since this boot: their services,
	// network protocols (netifd only reads those when it starts) and firewall rules then
	// start as after a boot
	st.reboot = !!changed;
	set_state(st);
	log(sprintf('installed %d, removed %d, not installed %d, to install by hand %d',
		length(res.installed), length(res.removed), length(res.failed), length(res.manual)));

	if (changed) {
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

function wait_restore(delay) {
	for (let end = uptime() + delay; uptime() < end && restore_mine(); )
		sleep(1000);
}

// Waits delay seconds, or until the connection has worked for SETTLE seconds: then true. While it
// does not work it is asked for every step seconds.
function wait_online(delay, step) {
	const end = uptime() + delay;
	let since = null;
	for (let now = uptime(); now < end; now = uptime()) {
		if (!restore_mine())
			return false;
		if (!online())
			since = null;
		else if (since == null)
			since = now;
		else if (now - since >= SETTLE)
			return true;
		wait_restore(min((since == null) ? step : 3, end - now));
	}
	return false;
}

// A restore that waits to run: the state says so, or a power loss left world.before and the
// saved list without restore.json
function pending_restore() {
	const st = state() || {};
	if (st.state in ACTIVE)
		return true;
	return st.state == null && readfile(WORLD_BEFORE) != null && read_json(LIST) != null;
}

export function restore() {
	const active = () => pending_restore();
	mkdir(DIR);
	if (!write_text(RESTORE_PID, own_pid(), false))
		unlink(RESTORE_PID);

	// After a boot the connection and the encrypted DNS need up to a minute: start as soon as they
	// work. Only without them at BOOT_WAIT there is no internet.
	for (let left = BOOT_WAIT - uptime(); left > 0; left = BOOT_WAIT - uptime()) {
		if (!restore_mine())
			return 0;
		announce(int(left));
		if (wait_online(left, 3)) {
			if (!active() || restore_once(true) != 2)
				return 0;
		}
	}

	for (let n = 0; active(); n++) {
		if (!restore_mine())
			return 0;
		const connected = online();
		if (restore_once() != 2)
			return 0;
		if (!restore_mine())
			return 0;
		const delay = n < length(DELAYS) ? DELAYS[n] : LATER;
		announce(delay);
		// with a connection it was the repositories that failed: leave them alone until then
		if (connected)
			wait_restore(delay);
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
	const next = { state: 'pending', target: st.target || release(), since: time(), attempts: 0, result: st.result };
	if (st.tx_boot_id)
		next.tx_boot_id = st.tx_boot_id;
	set_state(next);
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
	return !!save() && !!set_state({ state: 'requested', target: tag, requested: time() });
};

export function forget() {
	if ((state() || {}).state == 'requested')
		unlink(RESTORE);
};

export function pending() {
	return pending_restore() ? 0 : 1;
};

export function status() {
	return state();
};
