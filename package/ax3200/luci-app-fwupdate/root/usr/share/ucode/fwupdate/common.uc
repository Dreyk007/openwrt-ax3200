// Helpers shared by the updater's modules: quoting and running commands, background jobs, JSON
// files, the log,
// and the paths under /tmp/fwupdate and /etc/fwupdate. Reads no file of its own, writes none.

'use strict';

import { readfile, writefile, rename, unlink, popen, access } from 'fs';

// The run's short-lived files: the check's answer, the download's state and image
export const DIR = '/tmp/fwupdate';
export const STATUS = DIR + '/status.json';
export const DOWNLOAD = DIR + '/download.json';
export const IMAGE = DIR + '/firmware.bin';
export const PART = DIR + '/firmware.part';
// the validated release.json of the last successful check, read by the core self-update step
export const RELEASE_JSON = DIR + '/release.json';
// the marker of a running check, and how long a check or a download may stay without progress
// before it is taken for dead
export const CHECKING = DIR + '/checking';
export const STALE = 900;
// free room for the image in /tmp: df's free space plus DF_SPARE_KB (sysupgrade also keeps the
// settings backup there); with the build's "memcheck" feature, MemAvailable for the image plus
// MEM_SPARE_KB, waiting up to DROP_WAIT s for what the dropped page cache frees (room_for)
const DF_SPARE_KB = 16384;
const MEM_SPARE_KB = 6144;
const DROP_WAIT = 60;

// Kept by sysupgrade (/lib/upgrade/keep.d/luci-app-fwupdate) and part of every settings backup
export const ETC = '/etc/fwupdate';
export const LIST = ETC + '/packages.json';
export const RESTORE = ETC + '/restore.json';
export const KEYS = ETC + '/keys';
export const REPOS = ETC + '/repos';
export const SNAPSHOT = ETC + '/config-before';
export const WORLD_BEFORE = ETC + '/world.before';

export function q(s) {
	return "'" + replace(s, "'", "'\\''") + "'";
};

export function log(msg) {
	// the first-boot scripts run before the log service: wait briefly for its socket
	if (access('/dev/log')) {
		system([ 'logger', '-t', 'fwupdate', msg ]);
		return;
	}
	system('(i=0; while [ ! -S /dev/log ] && [ $i -lt 30 ]; do sleep 1; i=$((i+1)); done; ' +
		'logger -t fwupdate ' + q(msg) + ') </dev/null >/dev/null 2>&1 &');
};

// [ exit code, output ]
export function run(cmd) {
	const p = popen(cmd + ' 2>&1');
	if (!p)
		return [ 127, '' ];
	const out = p.read('all') || '';
	return [ p.close(), out ];
};

// [ exit code, output ] without stderr, for a command whose warnings are not its answer
export function run_out(cmd) {
	const p = popen(cmd + ' 2>/dev/null');
	if (!p)
		return [ 127, '' ];
	const out = p.read('all') || '';
	return [ p.close(), out ];
};

export function parse_json(s) {
	try {
		return json(s);
	}
	catch (e) {
		return null;
	}
};

export function read_json(file) {
	const s = readfile(file);
	return (s == null) ? null : parse_json(s);
};

// the process id, for temporary files of two processes writing at the same time
export function own_pid() {
	const m = match(readfile('/proc/self/stat') || '', /^([0-9]+)/);
	return m ? m[1] : '0';
};

// Runs a command line in the background in a session of its own, its pid in pidfile, so that
// stop_job() ends it with everything it started
export function start_job(pidfile, line) {
	system('(setsid sh -c ' + q('echo $$ > ' + q(pidfile) + '; exec ' + line) + ' </dev/null >/dev/null 2>&1 &)');
};

// Ends the job of pidfile; false when it has not written its pid (yet). The leader goes first:
// the launcher would take the end of the command it runs for a crash of the updater package.
export function stop_job(pidfile) {
	let m = match(readfile(pidfile) || '', /^([0-9]+)/);
	for (let i = 0; !m && i < 20; i++) {
		sleep(50);
		m = match(readfile(pidfile) || '', /^([0-9]+)/);
	}
	if (!m)
		return false;
	system(sprintf('kill -TERM %s 2>/dev/null; kill -TERM -%s 2>/dev/null; sleep 1; kill -KILL -%s 2>/dev/null',
		m[1], m[1], m[1]));
	unlink(pidfile);
	return true;
};

// Writes a file through a temporary file: a full flash never replaces a good file by an empty
// or cut one. With durable the file is synced to the flash before it replaces the old one and
// after, for the state a power loss must not take with it. False when the write failed.
function write_file(file, s, durable) {
	const tmp = file + '.tmp.' + own_pid();
	// ucode's writefile() returns what fwrite() took and ignores the error of fclose(): compare
	// what is in the file
	const n = writefile(tmp, s);
	if (n == null || readfile(tmp) != s) {
		log('could not write ' + file);
		unlink(tmp);
		return false;
	}
	if (durable)
		system('sync');
	if (!rename(tmp, file)) {
		log('could not replace ' + file);
		unlink(tmp);
		return false;
	}
	if (durable)
		system('sync');
	return true;
};

export function write_json(file, data, durable) {
	return write_file(file, sprintf('%J', data), durable);
};

export function write_text(file, s, durable) {
	return write_file(file, s, durable);
};

// a value of /proc/meminfo in KiB
function meminfo_kb(key) {
	const m = match(readfile('/proc/meminfo') || '', regexp('(^|\n)' + key + ':[ \t]*([0-9]+) kB'));
	return m ? +m[2] : 0;
};

function file_cache_kb() {
	return meminfo_kb('Active\\(file\\)') + meminfo_kb('Inactive\\(file\\)');
};

function free_kb(dir) {
	const r = run('df -k ' + q(dir));
	const m = match(r[1], /\n[^ ]+ +[0-9]+ +[0-9]+ +([0-9]+)/);
	return m ? +m[1] : 0;
};

// MemAvailable leaves out up to half of the file cache (up to the low watermark, about 10 MB
// with min_free_kbytes 8192), although clean cache is freed as soon as the download needs the
// memory: with much cached, the test would refuse an image that fits. So the clean page cache
// is dropped first, as sysupgrade does before it writes the flash. 1 drops the page cache only:
// the reclaimable slab (dentries, inodes) is small here, and every path lookup would read it in
// again. The freed pages go to the kernel's per-CPU lists first, which MemAvailable does not
// count, and reach it over about a minute (on the router, half of 6 MB in 20 s); allocations take
// them at once, so only the count lags.
//
// The build's "memcheck" feature turns this test on for routers with little RAM: /tmp is a
// tmpfs there and df shows room when the memory is already short. It
// fills dl.mem (needed, available, before_drop, waited) and keeps the download shown as
// downloading while it waits, inside DOWNLOAD_TIME (counted from dl.started). Without the
// feature the free space of df counts, as before. One implementation for updates and rollbacks.
export function room_for(dl, size, memcheck) {
	if (!memcheck)
		return free_kb(DIR) >= size / 1024 + DF_SPARE_KB;
	dl.mem = { needed: int(size / 1024) + MEM_SPARE_KB, before_drop: meminfo_kb('MemAvailable') };
	const state = dl.state || 'error';
	dl.state = 'downloading';
	write_json(DOWNLOAD, dl);
	const cache = file_cache_kb();
	system('sync');
	if (writefile('/proc/sys/vm/drop_caches', '1') != null) {
		const freed = cache - file_cache_kb();
		dl.mem.waited = 0;
		while (meminfo_kb('MemAvailable') < dl.mem.needed && dl.mem.before_drop + freed >= dl.mem.needed &&
		       dl.mem.waited < DROP_WAIT) {
			sleep(2000);
			dl.mem.waited += 2;
		}
	}
	else
		delete dl.mem.before_drop;
	dl.mem.available = meminfo_kb('MemAvailable');
	write_json(DOWNLOAD, dl);
	dl.state = state;
	return dl.mem.available >= dl.mem.needed;
};
