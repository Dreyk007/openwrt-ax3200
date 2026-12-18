// Core self-update of the updater (luci-app-fwupdate): it takes the signed updater package of
// a new release, checks it, runs its selftest, activates it, and keeps the bad package marks.
// It is a plain-script module (require('fwupdate.selfupdate')) so the launchers can load it
// only when the build has the feature; it never comes from a package. Taking, verifying and
// activating never runs package code before step 8 (the selftest), and the archive is never
// unpacked outside a fresh directory.

'use strict';

import { readfile, writefile, unlink, rename, mkdir, lsdir, stat, lstat, access } from 'fs';
import { cursor } from 'uci';
import { q, log, run, read_json, write_json, DIR, RELEASE_JSON } from 'fwupdate.common';
import { features, installed, api as core_api, tag_key, later, github } from 'fwupdate.build';
import { fetch, detail } from 'fwupdate.fetch';
import { is_off } from 'fwupdate.onoff';

const ACTIVE = DIR + '/updater';
const STAGE = DIR + '/updater.new';
const OLD = DIR + '/updater.old';
const LOCK = DIR + '/updater.lock';
const ARCHIVE = DIR + '/updater.tar.gz';
const STATE = DIR + '/updater.json';
const BAD_TMP = DIR + '/bad.json';
const CACHE_DIR = '/usr/lib/fwupdate';
const CACHE_ARCHIVE = CACHE_DIR + '/updater.tar.gz';
const CACHE_META = CACHE_DIR + '/updater.json';
const BAD_FLASH = CACHE_DIR + '/bad.json';
const KEYS_DIR = '/usr/share/fwupdate/keys';
const MAX_SIZE = 512 * 1024;
const LOCK_STALE = 300;
const FOREIGN_FILES = [
	'ucode/fwupdate/onoff.uc', 'ucode/fwupdate/selfupdate.uc',
	'htdocs/fwupdate/loader.js', 'htdocs/view/system/fwupdate.js',
	'htdocs/view/status/include/05_fwupdate.js'
];

let lock_token = null;

function self_pid() {
	const m = match(readfile('/proc/self/stat') || '', /^([0-9]+)/);
	return m ? m[1] : '0';
}

// one mkdir lock serializes take, boot, drop and crash; a holder that died leaves it stale
function lock_take(wait) {
	mkdir(DIR);
	const token = sprintf('%d-%s', time(), self_pid());
	const deadline = time() + (wait || 0);
	for (;;) {
		if (mkdir(LOCK)) {
			writefile(LOCK + '/owner', token);
			lock_token = token;
			return true;
		}
		const s = lstat(LOCK);
		if (!s) {
			if (time() >= deadline)
				return false;
			sleep(50);
			continue;
		}
		if (time() - s.mtime > LOCK_STALE) {
			if (s.type == 'directory')
				system('rm -rf ' + q(LOCK));
			else
				unlink(LOCK);
			continue;
		}
		if (time() >= deadline)
			return false;
		sleep(100);
	}
}

function lock_release() {
	if (!lock_token)
		return;
	if (readfile(LOCK + '/owner') == lock_token) {
		unlink(LOCK + '/owner');
		system('rmdir ' + q(LOCK) + ' 2>/dev/null');
	}
	lock_token = null;
}

function locked(wait, fn) {
	if (!lock_take(wait))
		return false;
	try {
		fn();
	}
	catch (e) {
		lock_release();
		die((e && e.message) || e);
	}
	lock_release();
	return true;
}

// activation without a gap: rename the old directory aside, rename the new one in, delete the old
function activate(stage) {
	system('rm -rf ' + q(OLD));
	const had = access(ACTIVE);
	if (had && !rename(ACTIVE, OLD))
		return false;
	if (!rename(stage, ACTIVE)) {
		if (had)
			rename(OLD, ACTIVE);
		return false;
	}
	system('rm -rf ' + q(OLD));
	return true;
}

function cache_enabled() {
	return !!(features.self_update && features.cache);
}

function bad_file() {
	return cache_enabled() ? BAD_FLASH : BAD_TMP;
}

function read_state() {
	const s = read_json(STATE);
	return (type(s) == 'object') ? s : {};
}

function write_state(s) {
	mkdir(DIR);
	write_json(STATE, s);
}

function read_bad() {
	const b = read_json(bad_file());
	return (type(b) == 'object') ? b : {};
}

function write_bad(b) {
	if (cache_enabled())
		mkdir(CACHE_DIR);
	else
		mkdir(DIR);
	write_json(bad_file(), b);
}

function mark_bad(tag, code) {
	const b = read_bad();
	b[tag] = { code: code, time: time() };
	write_bad(b);
}

function clear_bad_older(tag) {
	const b = read_bad();
	const k = tag_key(tag);
	if (!k)
		return;
	let changed = false;
	for (let t in keys(b)) {
		const tk = tag_key(t);
		if (!tk || later(k, tk)) {
			delete b[t];
			changed = true;
		}
	}
	if (changed)
		write_bad(b);
}

function sha256_file(file) {
	const r = run('sha256sum ' + q(file));
	const m = match(trim(r[1]), /^([0-9a-f]{64})/);
	return m ? m[1] : null;
}

function keys_present() {
	if (!access(KEYS_DIR))
		return false;
	for (let f in lsdir(KEYS_DIR) || []) {
		const s = stat(KEYS_DIR + '/' + f);
		if (s && s.type == 'file')
			return true;
	}
	return false;
}

function release_prefix() {
	const custom = cursor().get('fwupdate', 'settings', 'url');
	if (custom)
		return (match(custom, /^https?:\/\/[^\/]+\//) || [ '-' ])[0];
	const repo = github(installed());
	return repo ? repo + '/releases/download/' : null;
}

function valid_updater(rel, prefix) {
	const up = rel && rel.updater;
	if (type(up) != 'object')
		return false;
	if (type(up.url) != 'string' || index(up.url, prefix) != 0 ||
	    match(up.url, /[[:space:]"'<>]/))
		return false;
	if (type(up.size) != 'int' || up.size <= 0 || up.size > MAX_SIZE)
		return false;
	if (type(up.sha256) != 'string' || !match(up.sha256, /^[0-9a-f]{64}$/))
		return false;
	if (!tag_key(up.tag))
		return false;
	return true;
}

function valid_archive_name(name) {
	if (!name || substr(name, 0, 1) == '/' || match(name, /[[:space:][:cntrl:]]/))
		return false;
	let s = name;
	while (length(s) && substr(s, length(s) - 1) == '/')
		s = substr(s, 0, length(s) - 1);
	if (!s)
		return false;
	const parts = split(s, '/');
	for (let p in parts)
		if (!p || p == '.' || p == '..')
			return false;
	if (parts[0] == 'manifest.json' || parts[0] == 'manifest.sig')
		return length(parts) == 1;
	return (parts[0] in { ucode: 1, cmd: 1, htdocs: 1, i18n: 1 });
}

function valid_manifest_path(p) {
	if (type(p) != 'string' || substr(p, 0, 1) == '/' || match(p, /[[:space:][:cntrl:]]/))
		return false;
	const parts = split(p, '/');
	for (let x in parts)
		if (!x || x == '.' || x == '..')
			return false;
	return (parts[0] in { ucode: 1, cmd: 1, htdocs: 1, i18n: 1 });
}

function list_files(dir) {
	const files = [];
	let bad = false;
	function walk(rel) {
		for (let n in lsdir(rel ? dir + '/' + rel : dir) || []) {
			const p = rel ? rel + '/' + n : n;
			const s = lstat(dir + '/' + p);
			if (!s) {
				bad = true;
				continue;
			}
			if (s.type == 'directory')
				walk(p);
			else if (s.type == 'file')
				push(files, p);
			else
				bad = true;
		}
	}
	walk('');
	return bad ? null : sort(files);
}

function run_selftest(dir) {
	const line = join(' ', map([ 'ucode', '-L', dir + '/ucode', dir + '/cmd/fwupdate.uc', 'selftest' ], q));
	const sh = 'setsid ' + line + ' >/dev/null 2>&1 & p=$!; i=0; ' +
		'while kill -0 $p 2>/dev/null && [ $i -lt 30 ]; do sleep 1; i=$((i+1)); done; ' +
		'if kill -0 $p 2>/dev/null; then kill -TERM -$p 2>/dev/null; sleep 1; kill -KILL -$p 2>/dev/null; fi; ' +
		'wait $p; exit $?';
	return system(sh) == 0;
}

function cleanup_download() {
	unlink(ARCHIVE);
	system('rm -rf ' + q(STAGE) + ' ' + q(OLD));
}

function delete_cache() {
	unlink(CACHE_ARCHIVE);
	unlink(CACHE_META);
}

// the verified archive is kept in the overlay once per tag, beside the bad marks
function save_cache(tag, archive, sha, size) {
	if (!cache_enabled())
		return;
	mkdir(CACHE_DIR);
	const tmp = CACHE_ARCHIVE + '.tmp';
	system('rm -f ' + q(tmp));
	if (run('cp ' + q(archive) + ' ' + q(tmp))[0] != 0) {
		unlink(tmp);
		return;
	}
	rename(tmp, CACHE_ARCHIVE);
	write_json(CACHE_META, { tag: tag, sha256: sha, size: size });
}

// Steps 2-8 on an archive: returns null or the refusal code; STAGE holds the verified package
function check_package(tag, archive, sha, size, ikey) {
	// step 2: size and SHA256
	const s = stat(archive);
	if (!s || s.type != 'file' || (size != null && s.size != size) || sha256_file(archive) != sha)
		return 'hash';

	// step 3: list the archive: regular files and directories only, no link target, no
	// absolute path, no .., nothing outside the four directories and the two manifest files
	const nr = run('tar -tzf ' + q(archive));
	if (nr[0] != 0)
		return 'archive';
	const names = filter(split(trim(nr[1]), '\n'), length);
	if (!length(names))
		return 'archive';
	const vr = run('tar -tvzf ' + q(archive));
	if (vr[0] != 0)
		return 'archive';
	const vlines = filter(split(trim(vr[1]), '\n'), length);
	if (length(vlines) != length(names))
		return 'archive';
	const entries = [];
	const seen = {};
	for (let i = 0; i < length(names); i++) {
		const raw = names[i];
		const l = vlines[i];
		const c = substr(l, 0, 1);
		if ((c != '-' && c != 'd') || index(l, ' -> ') >= 0)
			return 'archive';
		if (!valid_archive_name(raw))
			return 'archive';
		const isdir = (c == 'd');
		if (!isdir && substr(raw, length(raw) - 1) == '/')
			return 'archive';
		const name = isdir ? replace(raw, /\/+$/, '') : raw;
		if (!name || !valid_archive_name(name) || (name in seen))
			return 'archive';
		seen[name] = isdir ? 'd' : '-';
		push(entries, { name: name, dir: isdir });
	}
	if (seen['manifest.json'] != '-' || seen['manifest.sig'] != '-')
		return 'archive';

	// step 4: unpack only the signed manifest pair into a fresh directory
	system('rm -rf ' + q(OLD));
	mkdir(STAGE);
	const ur = run('tar -xzf ' + q(archive) + ' -C ' + q(STAGE) + ' manifest.json manifest.sig');
	if (ur[0] != 0)
		return 'archive';
	const mj = lstat(STAGE + '/manifest.json');
	const sg = lstat(STAGE + '/manifest.sig');
	if (!mj || mj.type != 'file' || !sg || sg.type != 'file')
		return 'archive';

	// step 5: usign signature of manifest.json
	const sr = run('usign -V -m ' + q(STAGE + '/manifest.json') + ' -x ' +
		q(STAGE + '/manifest.sig') + ' -P ' + q(KEYS_DIR));
	if (sr[0] != 0)
		return 'signature';

	// step 6: the listing is exactly the signed manifest's files, their directories and the
	// two manifest files; unpack the rest, then each file has its SHA256 and no core file
	const m = read_json(STAGE + '/manifest.json');
	if (type(m) != 'object' || type(m.files) != 'object')
		return 'files';
	const listed = keys(m.files);
	const expected = { 'manifest.json': '-', 'manifest.sig': '-' };
	for (let p in listed) {
		if (index(FOREIGN_FILES, p) >= 0 || !valid_manifest_path(p))
			return 'files';
		const h = m.files[p];
		if (type(h) != 'string' || !match(h, /^[0-9a-f]{64}$/))
			return 'files';
		expected[p] = '-';
		const parts = split(p, '/');
		let d = '';
		for (let j = 0; j < length(parts) - 1; j++) {
			d = d ? d + '/' + parts[j] : parts[j];
			expected[d] = 'd';
		}
	}
	for (let n in keys(seen))
		if (!(n in expected) || expected[n] != seen[n])
			return 'files';
	for (let n in expected)
		if (!(n in seen))
			return 'files';
	const rest = [];
	for (let e in entries)
		if (e.name != 'manifest.json' && e.name != 'manifest.sig')
			push(rest, e.name);
	if (length(rest)) {
		const xr = run('tar -xzf ' + q(archive) + ' -C ' + q(STAGE) + ' ' +
			join(' ', map(rest, q)));
		if (xr[0] != 0)
			return 'archive';
	}
	const actual_all = list_files(STAGE);
	if (actual_all == null)
		return 'files';
	const actual = filter(actual_all, (p) => (p != 'manifest.json' && p != 'manifest.sig'));
	if (length(actual) != length(listed))
		return 'files';
	for (let p in listed) {
		const h = m.files[p];
		const fs = lstat(STAGE + '/' + p);
		if (!fs || fs.type != 'file')
			return 'files';
		const sum = sha256_file(STAGE + '/' + p);
		if (!sum || sum != h)
			return 'files';
	}
	for (let p in actual)
		if (!(p in m.files))
			return 'files';

	// step 7: tag, API level and min_release
	if (m.tag != tag)
		return 'tag';
	if (type(m.api) != 'array' || index(m.api, core_api) < 0)
		return 'api';
	if (type(m.min_release) != 'string')
		return 'min_release';
	if (m.min_release != '') {
		const mk = tag_key(m.min_release);
		if (!mk || !ikey || later(mk, ikey))
			return 'min_release';
	}

	// step 8: selftest of the package
	if (!run_selftest(STAGE))
		return 'selftest';
	return null;
}

function refuse(tag, code) {
	log('updater ' + tag + ' refused: ' + code);
	const st = read_state();
	st.error = code;
	write_state(st);
	cleanup_download();
}

function active_tag() {
	const m = read_json(ACTIVE + '/manifest.json');
	if (type(m) != 'object' || type(m.tag) != 'string' || !tag_key(m.tag))
		return null;
	if (m.tag in read_bad())
		return null;
	return m.tag;
}

function active_dir() {
	return active_tag() ? ACTIVE : null;
}

function status() {
	const tag = active_tag();
	const st = read_state();
	const b = read_bad();
	return {
		active: tag,
		image: installed().release || '',
		error: (type(st.error) == 'string') ? st.error : null,
		bad: sort(keys(b)),
		source: (tag && st.active == tag) ? (st.source || null) : null,
		time: (tag && st.active == tag) ? (st.time || null) : null
	};
}

function take_locked() {
	if (is_off() || !features.self_update)
		return;
	const inst = installed();
	const ikey = tag_key(inst.release);
	if (!ikey)
		return;
	const rel = read_json(RELEASE_JSON);
	const prefix = release_prefix();
	if (!prefix || !valid_updater(rel, prefix))
		return;
	const up = rel.updater;
	const ukey = tag_key(up.tag);
	if (later(ikey, ukey))
		return;
	const current = active_tag();
	if (current) {
		const akey = tag_key(current);
		if (akey && !later(ukey, akey))
			return;
	}
	if (up.tag in read_bad())
		return;
	if (!keys_present())
		return;

	mkdir(DIR);
	unlink(ARCHIVE);
	cleanup_download();
	const err = fetch(up.url, ARCHIVE, '--connect-timeout 30 --max-time 120');
	if (err) {
		refuse(up.tag, err);
		return;
	}
	const code = check_package(up.tag, ARCHIVE, up.sha256, up.size, ikey);
	if (code) {
		if (code == 'selftest')
			mark_bad(up.tag, code);
		refuse(up.tag, code);
		return;
	}

	// step 9: activate
	if (!activate(STAGE)) {
		cleanup_download();
		return;
	}
	log('updater ' + up.tag + ' active');
	const st = read_state();
	st.active = up.tag;
	st.source = 'download';
	st.time = time();
	st.error = null;
	write_state(st);
	clear_bad_older(up.tag);
	save_cache(up.tag, ARCHIVE, up.sha256, up.size);
	unlink(ARCHIVE);
}

function take() {
	if (is_off() || !features.self_update)
		return;
	locked(0, take_locked);
}

// the cache: steps 2-9 on the archive in /usr/lib/fwupdate against its recorded SHA256
function boot_locked() {
	mkdir(DIR);
	const meta = read_json(CACHE_META);
	if (type(meta) != 'object' || type(meta.tag) != 'string' || !tag_key(meta.tag) ||
	    type(meta.sha256) != 'string' || !match(meta.sha256, /^[0-9a-f]{64}$/) ||
	    type(meta.size) != 'int' || meta.size <= 0) {
		if (access(CACHE_ARCHIVE) || access(CACHE_META)) {
			delete_cache();
			cleanup_download();
			mkdir(DIR);
			const st = read_state();
			st.error = 'hash';
			write_state(st);
			log('updater cache refused: hash');
		}
		return;
	}
	const tag = meta.tag;
	if (active_tag() == tag)
		return;
	const fail = (code) => {
		delete_cache();
		cleanup_download();
		const st = read_state();
		st.active = null;
		st.source = null;
		st.time = null;
		st.error = code;
		write_state(st);
		log('updater ' + tag + ' cache refused: ' + code);
	};
	const ikey = tag_key(installed().release);
	if (!ikey) {
		fail('tag');
		return;
	}
	if (!access(CACHE_ARCHIVE)) {
		fail('hash');
		return;
	}
	const code = check_package(tag, CACHE_ARCHIVE, meta.sha256, meta.size, ikey);
	if (code) {
		if (code == 'selftest')
			mark_bad(tag, code);
		fail(code);
		return;
	}
	if (!activate(STAGE)) {
		cleanup_download();
		return;
	}
	log('updater ' + tag + ' active');
	const st = read_state();
	st.active = tag;
	st.source = 'cache';
	st.time = time();
	st.error = null;
	write_state(st);
	clear_bad_older(tag);
}

function boot() {
	if (is_off() || !cache_enabled())
		return;
	locked(5, boot_locked);
}

function drop_locked() {
	const tag = active_tag();
	system('rm -rf ' + q(ACTIVE));
	cleanup_download();
	delete_cache();
	const st = read_state();
	st.active = null;
	st.source = null;
	st.time = null;
	st.error = null;
	write_state(st);
	if (tag)
		log('updater ' + tag + ' dropped');
}

function drop() {
	locked(5, drop_locked);
}

function crash_locked(tag, cmd, code) {
	// a package that was replaced while its command ran is not marked bad; the new one stays
	if (active_tag() != tag)
		return;
	mark_bad(tag, 'crash');
	system('rm -rf ' + q(ACTIVE));
	cleanup_download();
	delete_cache();
	const st = read_state();
	st.active = null;
	st.source = null;
	st.time = null;
	write_state(st);
}

function crash(tag, cmd, code) {
	locked(5, () => crash_locked(tag, cmd, code));
}

// the active package's command entry; the lookup runs under the lock, and a missing command
// file during a replacement is re-checked for a short while before it counts
function resolve(name) {
	const pkgcmd = ACTIVE + '/cmd/' + name + '.uc';
	if (!access(ACTIVE) && !access(LOCK))
		return null;
	for (let i = 0; i < 6; i++) {
		if (lock_take(0)) {
			const tag = active_tag();
			const present = tag ? access(pkgcmd) : false;
			lock_release();
			if (!tag)
				return null;
			if (present)
				return { tag: tag, dir: ACTIVE, cmd: true };
			if (i == 5)
				return { tag: tag, dir: ACTIVE, cmd: false };
		}
		else {
			const tag = active_tag();
			if (!tag)
				return null;
			if (access(pkgcmd))
				return { tag: tag, dir: ACTIVE, cmd: true };
		}
		sleep(200);
	}
	return null;
}

return {
	active_tag: active_tag,
	active_dir: active_dir,
	status: status,
	take: take,
	boot: boot,
	drop: drop,
	crash: crash,
	resolve: resolve
};
