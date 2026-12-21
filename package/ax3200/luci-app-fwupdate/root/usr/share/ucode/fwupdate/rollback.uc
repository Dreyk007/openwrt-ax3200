// Rollback to an earlier release from the update page (luci-app-fwupdate): the releases the
// page may offer, the fresh release.json and image of a chosen older tag, its download with the
// same checks as an update, and the install that keeps the settings and the user's packages.
// The code is package code: on R17 routers it runs on the core's `call {method, args}` rpc and
// its own launcher, and the target image's restore installs the packages after the flash.

'use strict';

import { readfile, writefile, unlink, rename, stat, mkdir, access } from 'fs';
import { q, log, run, parse_json, read_json, write_json, DIR, STATUS, DOWNLOAD, IMAGE, PART, RELEASE_JSON, RESTORE as RESTORE_FILE, STALE } from 'fwupdate.common';
import { installed, github, tag_key, later, features } from 'fwupdate.build';
import { fetch, detail } from 'fwupdate.fetch';
import { is_off } from 'fwupdate.onoff';

const PIDFILE = DIR + '/rollback.pid';
const TARGET_RELEASE = DIR + '/rollback.release.json';
const CANCEL = DIR + '/rollback.cancel';
const PACKAGES = '/usr/libexec/fwupdate-packages';
const SPARE_KB = 16384;
const DOWNLOAD_TIME = 840;
// the lowest target when release.json has no rollback_min (R17 and older)
const DEFAULT_MIN = 'v25.12.6-ax3200-r15';

function method_of(r) {
	if (r.upgrade == null)
		return 'auto';
	return (r.upgrade in { auto: 1, reset: 1, manual: 1 }) ? r.upgrade : 'manual';
}

// the lowest tag key rollback may offer: release.json's rollback_min (a full tag) or, when the
// file has no valid one, DEFAULT_MIN
function min_key(rel) {
	return tag_key(rel.rollback_min) || tag_key(DEFAULT_MIN);
}

// settings may be kept across the releases strictly newer than the target up to the installed
// one when each has upgrade auto (unknown upgrade counts as manual, like method() of the check)
function keep_settings(target, current, entries) {
	for (let e in entries) {
		const k = tag_key(e.tag);
		if (k && later(k, target) && !later(k, current) && method_of(e) != 'auto')
			return false;
	}
	return true;
}

// the older releases the page may offer, newest first: [{tag, date, url, upgrade}]
export function rollback_info(rel, inst) {
	const ikey = tag_key((inst || {}).release);
	if (!ikey || type(rel) != 'object' || type(rel.releases) != 'array')
		return { releases: [] };
	const low = min_key(rel);
	const entries = filter(rel.releases, (r) => type(r) == 'object' && tag_key(r.tag));
	const out = [];
	for (let r in entries) {
		const k = tag_key(r.tag);
		if (!later(ikey, k) || later(low, k))
			continue;
		if (!keep_settings(k, ikey, entries))
			continue;
		push(out, { tag: r.tag, date: r.date || '', url: r.url || '', upgrade: method_of(r) });
	}
	for (let i = 1; i < length(out); i++) {
		let j = i, t = out[i];
		while (j > 0 && later(tag_key(t.tag), tag_key(out[j - 1].tag))) {
			out[j] = out[j - 1];
			j--;
		}
		out[j] = t;
	}
	return { releases: out };
};

function find_target(tag) {
	if (!tag_key(tag))
		return null;
	const rel = read_json(RELEASE_JSON);
	const st = read_json(STATUS) || {};
	const info = rel ? rollback_info(rel, st.installed || installed()) :
		(type(st.rollback) == 'object' ? st.rollback : null);
	if (!info || type(info.releases) != 'array')
		return null;
	for (let r in info.releases)
		if (r.tag == tag)
			return r;
	return null;
}

// the base URL of the release files: .../releases/download/ of the latest release.json, or of
// the GitHub repository of the installed release when the saved release.json is gone
function release_prefix() {
	const rel = read_json(RELEASE_JSON);
	const st = read_json(STATUS) || {};
	const img = (rel && type(rel.sysupgrade) == 'object' && rel.sysupgrade.url) ||
		(st.latest && type(st.latest.sysupgrade) == 'object' && st.latest.sysupgrade.url) || '';
	const m = match(img, /^(.*\/releases\/download\/)/);
	if (m)
		return m[1];
	const repo = github(st.installed || installed());
	return repo ? repo + '/releases/download/' : null;
}

function valid_target(rel, tag, prefix) {
	if (type(rel) != 'object' || rel.tag != tag || !tag_key(rel.tag) || type(rel.releases) != 'array')
		return false;
	const img = rel.sysupgrade;
	return type(img) == 'object' &&
		type(img.url) == 'string' && index(img.url, prefix) == 0 &&
		type(img.sha256) == 'string' && match(img.sha256, /^[0-9a-f]{64}$/) &&
		type(img.size) == 'int' && img.size > 0;
}

function free_kb(dir) {
	const r = run('df -k ' + q(dir));
	const m = match(r[1], /\n[^ ]+ +[0-9]+ +[0-9]+ +([0-9]+)/);
	return m ? +m[1] : 0;
}

function reading() {
	const dl = read_json(DOWNLOAD);
	return !!(dl && dl.state == 'downloading' && time() - (dl.started || 0) < STALE);
}

// The background half of a rollback: fresh release.json of the chosen tag, then the image with
// the same save-size-SHA256 and acceptance checks as an update. State goes to download.json with
// rollback: true, so the core's busy checks (rpcd download/discard, onoff turn_off) hold and the
// page reads the progress through its normal status poll.
export function rollback_download(tag) {
	const dl = { state: 'error', started: time(), rollback: true, tag: tag };
	const fail = (error, d) => {
		dl.error = error;
		if (d)
			dl.detail = d;
		unlink(PART);
		unlink(TARGET_RELEASE);
		if (error == 'cancelled') {
			unlink(IMAGE);
			unlink(CANCEL);
		}
		write_json(DOWNLOAD, dl);
		unlink(PIDFILE);
		log('rollback download failed: ' + error + (d ? ' (' + d + ')' : ''));
		return (error == 'network') ? 2 : 1;
	};

	mkdir(DIR);
	if (access(CANCEL)) {
		unlink(CANCEL);
		return fail('cancelled');
	}
	if (is_off())
		return fail('off');
	if (!tag_key(tag))
		return fail('not_allowed');
	if (!find_target(tag))
		return fail('not_allowed');
	const prefix = release_prefix();
	if (!prefix)
		return fail('release');

	dl.state = 'downloading';
	dl.checking = true;
	write_json(DOWNLOAD, dl);
	dl.state = 'error';
	delete dl.checking;

	unlink(TARGET_RELEASE);
	if (access(CANCEL)) {
		unlink(CANCEL);
		return fail('cancelled');
	}
	const e = fetch(prefix + tag + '/release.json', TARGET_RELEASE, '--connect-timeout 30 --max-time 60');
	if (e) {
		unlink(TARGET_RELEASE);
		const code = (e == 'http 404') ? 'release_missing' :
			(e == 'network' || e == 'tls' || e == 'response' || e == 'stalled') ? ((e == 'stalled') ? 'network' : e) : 'http';
		return fail(code, (e == 'http 404') ? '' : e + ': ' + detail());
	}
	const rel = read_json(TARGET_RELEASE);
	if (!rel || !valid_target(rel, tag, prefix)) {
		unlink(TARGET_RELEASE);
		return fail('release', 'release.json of ' + tag);
	}
	const img = rel.sysupgrade;
	dl.size = img.size;
	if (access(CANCEL)) {
		unlink(CANCEL);
		return fail('cancelled');
	}

	unlink(IMAGE);
	unlink(PART);
	if (free_kb(DIR) < img.size / 1024 + SPARE_KB)
		return fail('space');
	dl.state = 'downloading';
	write_json(DOWNLOAD, dl);
	dl.state = 'error';

	const left = DOWNLOAD_TIME - (time() - dl.started);
	if (left <= 0)
		return fail('stalled', 'deadline exceeded');
	const e2 = fetch(img.url, PART, sprintf(
		'--connect-timeout 30 --speed-limit 1024 --speed-time 60 --max-time %d', left));
	if (e2)
		return fail((e2 in { network: 1, stalled: 1, tls: 1, response: 1, space: 1 }) ? e2 : 'http',
			(e2 == 'stalled') ? detail() : e2 + ': ' + detail());
	const s = stat(PART);
	if (!s || s.size != img.size)
		return fail('size');
	const sum = match(run('sha256sum ' + q(PART))[1], /^[0-9a-f]{64}/);
	if (!sum || sum[0] != img.sha256)
		return fail('checksum');
	if (access(CANCEL)) {
		unlink(CANCEL);
		return fail('cancelled');
	}

	dl.state = 'downloading';
	dl.verifying = true;
	dl.done = img.size;
	write_json(DOWNLOAD, dl);
	delete dl.verifying;
	dl.state = 'error';
	rename(PART, IMAGE);

	const v = parse_json(run('ubus call system validate_firmware_image ' + q(sprintf('%J', { path: IMAGE })))[1]) || {};
	const t = run('sysupgrade -T ' + q(IMAGE));
	dl.valid = (v.valid != false) && t[0] == 0;
	dl.allow_backup = (v.allow_backup != false);
	dl.sha256 = img.sha256;
	if (!dl.valid) {
		unlink(IMAGE);
		return fail('invalid', trim(t[1]));
	}
	if (access(CANCEL)) {
		unlink(CANCEL);
		return fail('cancelled');
	}

	dl.state = 'ready';
	write_json(DOWNLOAD, dl);
	unlink(PIDFILE);
	unlink(TARGET_RELEASE);
	log('rollback image ready: ' + tag);
	return 0;
};

function spawn_rollback(tag) {
	const s = (type(SCRIPT_NAME) == 'string') ? SCRIPT_NAME : '';
	const m = match(s, /^(.*)\/cmd\/fwupdate\.uc$/);
	const root = m ? m[1] : '/usr/share/fwupdate';
	const modroot = access(root + '/ucode/fwupdate') ? root + '/ucode' : '/usr/share/ucode';
	const cmd = access(root + '/cmd/fwupdate.uc') ? root + '/cmd/fwupdate.uc' : '/usr/share/fwupdate/cmd/fwupdate.uc';
	const script = 'echo $$ > ' + q(PIDFILE) + '; exec ucode -L ' + q(modroot) + ' ' + q(cmd) +
		' rollback ' + q(tag);
	system('(setsid sh -c ' + q(script) + ' </dev/null >/dev/null 2>&1 &)');
}

function restore_active() {
	const rs = read_json(RESTORE_FILE);
	return !!(rs && (rs.state in { pending: 1, waiting: 1, running: 1 }));
}

// rpc rollback_start {tag}: start the background download of an offered target
export function rollback_start(tag) {
	if (is_off())
		return { error: 'off' };
	if (!tag_key(tag))
		return { error: 'not_allowed' };
	if (reading() || restore_active())
		return { result: 'busy' };
	if (!find_target(tag))
		return { error: 'not_allowed' };
	mkdir(DIR);
	unlink(PIDFILE);
	unlink(CANCEL);
	write_json(DOWNLOAD, { state: 'downloading', checking: true, rollback: true, tag: tag, started: time() });
	spawn_rollback(tag);
	log('rollback to ' + tag + ' started');
	return { result: 'started' };
};

// rpc rollback_cancel: stop a running background download, remove its part and image
export function rollback_cancel() {
	let m = match(readfile(PIDFILE) || '', /^([0-9]+)/);
	for (let i = 0; !m && i < 20; i++) {
		sleep(50);
		m = match(readfile(PIDFILE) || '', /^([0-9]+)/);
	}
	if (!m)
		writefile(CANCEL, sprintf('%d', time()));
	if (m) {
		system('kill -TERM -' + m[1] + ' 2>/dev/null; sleep 1; kill -KILL -' + m[1] + ' 2>/dev/null');
		unlink(PIDFILE);
	}
	const dl = read_json(DOWNLOAD);
	if (dl && dl.rollback) {
		unlink(PART);
		unlink(IMAGE);
		unlink(TARGET_RELEASE);
		write_json(DOWNLOAD, { state: 'error', error: 'cancelled', rollback: true, tag: dl.tag || '', started: dl.started || time() });
		log('rollback download cancelled');
	}
	return { result: 'ok' };
};

// rpc rollback_install {tag, packages}: start sysupgrade of the verified earlier image with the
// settings kept and, when asked and the feature is on, the user's packages restored by the
// target image's own restore
export function rollback_install(args) {
	args = args || {};
	const tag = (type(args.tag) == 'string') ? args.tag : '';
	const packages = !!args.packages;
	if (is_off())
		return { error: 'off' };
	if (!tag_key(tag))
		return { error: 'not_allowed' };
	const dl = read_json(DOWNLOAD);
	if (!dl || dl.state != 'ready' || !dl.rollback || dl.tag != tag || !dl.valid ||
	    dl.allow_backup == false || !access(IMAGE))
		return { error: 'not_ready' };
	if (!find_target(tag))
		return { error: 'changed' };
	const sum = match(run('sha256sum ' + q(IMAGE))[1], /^[0-9a-f]{64}/);
	if (!sum || sum[0] != dl.sha256)
		return { error: 'not_ready' };
	if (packages && features.packages) {
		if (system([ PACKAGES, 'request', tag ]) != 0)
			return { error: 'packages' };
	}
	else if (features.packages) {
		system([ PACKAGES, 'forget' ]);
	}
	system('(sleep 1; exec /sbin/sysupgrade ' + q(IMAGE) + ') </dev/null >/dev/null 2>&1 &');
	log('rollback install started: ' + tag);
	return { result: 'ok', keep: true };
};
