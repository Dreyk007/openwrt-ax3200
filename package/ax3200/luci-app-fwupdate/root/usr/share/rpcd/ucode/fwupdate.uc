#!/usr/bin/env ucode
// Firmware update check of this build: the LuCI update page (*Build updates*) and the notice
// on the Overview page. The check and the download run in the background
// (/usr/libexec/fwupdate); the page polls status. With "Keep my packages" the user's packages
// are kept across an update by /usr/libexec/fwupdate-packages.

'use strict';

import { readfile, stat, access, unlink, popen } from 'fs';
import { cursor } from 'uci';
import { read_json, write_json, q, DIR, STATUS, DOWNLOAD, IMAGE, PART, RESTORE, LIST, CHECKING, STALE } from 'fwupdate.common';
import { name as build_name, features, installed, support as build_support } from 'fwupdate.build';
import { is_off, turn_off, turn_on } from 'fwupdate.onoff';

const PACKAGES = '/usr/libexec/fwupdate-packages';
const APK_DB = '/lib/apk/db/installed';

function packages_enabled() {
	return !!features.packages;
}

// the JSON a command prints, or null
function command_json(cmd) {
	const p = popen(cmd + ' 2>/dev/null');
	if (!p)
		return null;
	const out = p.read('all');
	p.close();
	try {
		return json(out);
	}
	catch (e) {
		return null;
	}
}

// the shell returns at once and leaves cmd running on its own
function background(cmd) {
	system('(' + cmd + ') </dev/null >/dev/null 2>&1 &');
}

function running(file) {
	const s = stat(file);
	return s != null && time() - s.mtime < STALE;
}

function downloading() {
	const dl = read_json(DOWNLOAD);
	return dl && dl.state == 'downloading' && time() - dl.started < STALE;
}

function asu_installed() {
	return access('/usr/share/luci/menu.d/luci-app-attendedsysupgrade.json') || access('/usr/bin/owut');
}

// A restore that ended without some packages, when the user has installed them since: they leave
// the result for good, and with nothing left the restore is done. Removing one of them later
// does not bring it back.
function drop_installed(rs) {
	const res = rs.result;
	const failed = res.failed || [], hand = res.manual || [];
	const db = '\n' + (readfile(APK_DB) || '');
	const missing = (p) => index(db, '\nP:' + p.name + '\n') < 0;
	// an install that failed stays while its package is missing; a removal (or a !name
	// entry) that failed stays while its package is still installed
	const failed_left = filter(failed, (f) => (f.action == 'install') ? missing(f) : !missing(f));
	const hand_left = filter(hand, missing);

	if (length(failed_left) == length(failed) && length(hand_left) == length(hand))
		return;
	res.failed = failed_left;
	res.manual = hand_left;
	if (!length(failed_left) && !length(hand_left)) {
		rs.state = 'done';
		rs.error = null;
	}
	write_json(RESTORE, rs, true);
}

// The saved packages of a restore that has not run: saved are the names of the added ones (the
// turn-off dialog lists them), saved_hand those of them that did not come from a repository and
// saved_removed the packages of the image that go again
function restore_status() {
	const rs = read_json(RESTORE);
	if (rs && packages_enabled() && (rs.state in [ 'pending', 'waiting', 'cancelled' ])) {
		const list = read_json(LIST);
		const names = [], hand = [];
		if (list && type(list.added) == 'array')
			for (let p in list.added)
				if (type(p) == 'object' && type(p.name) == 'string') {
					push(names, p.name);
					if (p.source == 'file')
						push(hand, p.name);
				}
		rs.saved = names;
		rs.saved_hand = hand;
		rs.saved_removed = (list && type(list.removed) == 'array') ? list.removed : [];
	}
	else if (rs && packages_enabled() && (rs.state in [ 'partial', 'failed' ]) && type(rs.result) == 'object') {
		drop_installed(rs);
	}
	return rs;
}

// the support link: status.json's when the key is there, else the build's, else none
function support() {
	const st = read_json(STATUS);
	if (st && type(st) == 'object' && ('support' in st))
		return st.support;
	return build_support || '';
}

// the updater package state for status; null without the feature or while off
function updater_status() {
	if (!features.self_update || is_off())
		return null;
	const st = read_json(DIR + '/updater.json');
	const state = (type(st) == 'object') ? st : {};
	const bad = read_json(features.cache ? '/usr/lib/fwupdate/bad.json' : DIR + '/bad.json');
	const marks = (type(bad) == 'object') ? bad : {};
	const m = read_json(DIR + '/updater/manifest.json');
	let active = null;
	if (type(m) == 'object' && type(m.tag) == 'string' && state.active == m.tag &&
	    !(m.tag in marks))
		active = m.tag;
	const badlist = [];
	for (let t in keys(marks))
		push(badlist, t);
	return {
		active: active,
		image: installed().release || '',
		error: (type(state.error) == 'string') ? state.error : null,
		bad: sort(badlist)
	};
}

// the source of a file of the active updater package under htdocs/ or i18n/
function package_source(path) {
	if (type(path) != 'string' || !path ||
	    (index(path, 'htdocs/') != 0 && index(path, 'i18n/') != 0) ||
	    match(path, /[[:space:][:cntrl:]]/) || match(path, /\.\./))
		return { error: 'builtin' };
	const m = read_json(DIR + '/updater/manifest.json');
	if (type(m) != 'object' || type(m.tag) != 'string' || type(m.files) != 'object' ||
	    !(path in m.files))
		return { error: 'builtin' };
	const s = readfile(DIR + '/updater/' + path);
	if (s == null)
		return { error: 'builtin' };
	return { tag: m.tag, source: s };
}

// runs the rpc command through the launcher; the launcher's deadline bounds the package code
function call_rpc(method, args) {
	const cmd = '/usr/libexec/fwupdate rpc ' + q((type(method) == 'string') ? method : '') + ' ' +
		q(sprintf('%J', (type(args) == 'object') ? args : {}));
	const p = popen(cmd + ' 2>/dev/null');
	if (!p)
		return { error: 'call' };
	const out = p.read('all') || '';
	const rc = p.close();
	if (rc != 0)
		return { error: 'call' };
	try {
		const a = json(out);
		return (a != null) ? a : { error: 'call' };
	}
	catch (e) {
		return { error: 'call' };
	}
}

function status() {
	if (is_off())
		return { off: true, installed: installed(), build: { name: build_name, features: features },
			support: support() };
	const c = cursor();
	const asu = asu_installed() ? true : false;
	// the size first: the finished file is renamed right after download.json says that it is checked
	const part = stat(PART);
	const dl = read_json(DOWNLOAD);
	if (dl && dl.state == 'downloading') {
		dl.done = part ? part.size : 0;
		if (time() - dl.started >= STALE)
			dl.state = 'error', dl.error = 'stalled';
	}
	const res = {
		off: false,
		installed: installed(),
		build: { name: build_name, features: features },
		support: support(),
		status: read_json(STATUS),
		download: dl,
		checking: running(CHECKING),
		settings: {
			enabled: c.get('fwupdate', 'settings', 'enabled') != '0',
			notify: c.get('fwupdate', 'settings', 'notify') != '0',
			skip: c.get('fwupdate', 'settings', 'skip') || ''
		},
		asu: asu,
		asu_alerts: asu && c.get('attendedsysupgrade', 'client', 'login_check_for_upgrades') != '0',
		packages: restore_status(),
		// the pages count the seconds to the next attempt on it (packages.next_up)
		uptime: +split(readfile('/proc/uptime') || '0', ' ')[0],
		// the time of the last boot: whether the restart after a restore has happened yet
		booted: +(match(readfile('/proc/stat') || '', /\nbtime ([0-9]+)/) || [ 0, 0 ])[1],
		// the current boot: a restart after a restore is pending while this equals
		// packages.boot_id, independent of the router's clock before NTP
		boot_id: trim(readfile('/proc/sys/kernel/random/boot_id') || '')
	};
	const us = updater_status();
	if (us != null)
		res.updater = us;
	return res;
}

// max_age: no new check while the last one succeeded at most this many seconds ago; the age is
// taken on the router's clock, which status.checked comes from
function check(max_age) {
	if (running(CHECKING))
		return { result: 'busy' };
	if (max_age > 0) {
		const st = read_json(STATUS);
		const age = st ? time() - st.checked : -1;
		if (st && !st.error && age >= 0 && age <= max_age)
			return { result: 'fresh' };
	}
	system('mkdir -p ' + DIR + ' && touch ' + CHECKING);
	background('/usr/libexec/fwupdate check; rm -f ' + CHECKING);
	return { result: 'started' };
}

function download() {
	if (downloading())
		return { result: 'busy' };
	const st = read_json(STATUS);
	if (!st || !st.latest)
		return { error: 'no_release' };
	if (st.method == 'manual')
		return { error: 'manual' };
	background('/usr/libexec/fwupdate download');
	return { result: 'started' };
}

function upgrade(keep, packages) {
	const st = read_json(STATUS);
	const dl = read_json(DOWNLOAD);

	if (!st || !st.latest || !dl || dl.state != 'ready' || dl.tag != st.latest.tag ||
	    dl.sha256 != st.latest.sysupgrade.sha256 || !access(IMAGE))
		return { error: 'not_ready' };
	if (st.method == 'manual')
		return { error: 'manual' };

	keep = keep && st.method != 'reset' && dl.allow_backup;
	// without the settings the list of packages is not kept either; a build without the
	// feature ignores the request
	if (keep && packages && packages_enabled()) {
		if (system([ PACKAGES, 'request', st.latest.tag ]) != 0)
			return { error: 'packages' };
	}
	else if (packages_enabled()) {
		system([ PACKAGES, 'forget' ]);
	}
	// sysupgrade does not return: start it after the reply has been sent
	background('sleep 1; exec /sbin/sysupgrade ' + (keep ? '' : '-n ') + IMAGE);
	return { result: 'ok', keep: keep };
}

function skip(tag) {
	const c = cursor();
	c.set('fwupdate', 'settings', 'skip', (type(tag) == 'string') ? tag : '');
	c.commit('fwupdate');
	return { result: 'ok' };
}

// Attended Sysupgrade shows its own notices about official OpenWrt releases
function asu_off() {
	const c = cursor();
	if (!c.get('attendedsysupgrade', 'client'))
		return { error: 'not_installed' };
	c.set('attendedsysupgrade', 'client', 'login_check_for_upgrades', '0');
	c.commit('attendedsysupgrade');
	return { result: 'ok' };
}

function discard() {
	if (downloading())
		return { result: 'busy' };
	unlink(IMAGE);
	unlink(PART);
	unlink(DOWNLOAD);
	return { result: 'ok' };
}

function packages_command(cmd) {
	if (!packages_enabled())
		return { error: 'disabled' };
	return { result: (system([ PACKAGES, cmd ]) == 0) ? 'ok' : 'error' };
}

// the switch of the whole module: off, or on and a check at once
function set_module(on) {
	if (!on) {
		const res = turn_off();
		return res ? { error: res } : { result: 'ok' };
	}
	// on already: change nothing, in particular keep the user's enabled and notify settings
	if (!is_off())
		return { result: 'ok' };
	turn_on();
	check(0);
	return { result: 'ok' };
}

// while the module is off every method but status and module refuses before it does anything
function only_on(fn) {
	return (req) => is_off() ? { error: 'off' } : fn(req);
}

// source: disabled without the self-update feature, off while the module is off
function feature_on(fn) {
	return (req) => !features.self_update ? { error: 'disabled' } : (is_off() ? { error: 'off' } : fn(req));
}

const methods = {
	status: { call: () => status() },
	module: {
		args: { on: false },
		call: (req) => set_module(req.args.on ? true : false)
	},
	check: {
		args: { max_age: 0 },
		call: only_on((req) => check(req.args.max_age))
	},
	download: { call: only_on(() => download()) },
	discard: { call: only_on(() => discard()) },
	upgrade: {
		args: { keep: false, packages: false },
		call: only_on((req) => upgrade(req.args.keep ? true : false, req.args.packages ? true : false))
	},
	// the packages the user added to or removed from the image
	packages: {
		call: only_on(() => packages_enabled()
			? (command_json(PACKAGES + ' list') || { error: 'list' })
			: { error: 'disabled' })
	},
	// before a settings backup, so that the archive holds the current list
	packages_save: { call: only_on(() => packages_command('save')) },
	packages_retry: { call: only_on(() => packages_command('retry')) },
	packages_cancel: { call: only_on(() => packages_command('cancel')) },
	packages_dismiss: { call: only_on(() => packages_command('dismiss')) },
	skip: {
		args: { tag: '' },
		call: only_on((req) => skip(req.args.tag))
	},
	asu_off: { call: only_on(() => asu_off()) },
	// the source of a page or notice file of the active updater package
	source: {
		args: { path: '' },
		call: feature_on((req) => package_source(req.args.path))
	},
	// a method of the updater's command code: the active package's, else the built-in one
	call: {
		args: { method: '', args: {} },
		call: only_on((req) => call_rpc(req.args.method, req.args.args))
	}
};

return { 'luci.fwupdate': methods };
