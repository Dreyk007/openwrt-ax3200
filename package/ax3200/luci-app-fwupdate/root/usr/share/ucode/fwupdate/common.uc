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

export function write_json(file, data) {
	const tmp = file + '.tmp.' + own_pid();
	writefile(tmp, sprintf('%J', data));
	rename(tmp, file);
};
