// The switch that turns the build updates off and on (luci-app-fwupdate). It is the only code
// that changes fwupdate.settings.disabled: '1' is off, absent or anything else is on.
// Off means: the init script starts neither the daemon nor the packages restore; fwupdate
// check, download, selftest and rpc and fwupdate-packages restore, retry, save and request
// refuse with "build updates are off"; the rpcd plugin answers every method but status and
// module with { error: 'off' }; the Overview page shows no notice; and /tmp/fwupdate is gone,
// so nothing of the last check, the download or the image is left.
// Core code: it reads and writes only its own files and /etc/config/fwupdate, restarts
// /etc/init.d/fwupdate and removes /tmp/fwupdate; the cache of the updater package in
// /usr/lib/fwupdate is deleted too, its bad marks stay.

'use strict';

import { stat, readfile, writefile, rename, access, unlink } from 'fs';
import { cursor } from 'uci';

const DIR = '/tmp/fwupdate';
const CHECKING = DIR + '/checking';
const DOWNLOAD = DIR + '/download.json';
const RESTORE = '/etc/fwupdate/restore.json';
const STALE = 900;

function q(s) {
	return "'" + replace(s, "'", "'\\''") + "'";
}

function log(msg) {
	if (access('/dev/log')) {
		system([ 'logger', '-t', 'fwupdate', msg ]);
		return;
	}
	system('(i=0; while [ ! -S /dev/log ] && [ $i -lt 30 ]; do sleep 1; i=$((i+1)); done; ' +
		'logger -t fwupdate ' + q(msg) + ') </dev/null >/dev/null 2>&1 &');
}

function read_json(file) {
	const s = readfile(file);
	if (s == null)
		return null;
	try {
		return json(s);
	}
	catch (e) {
		return null;
	}
}

function write_json(file, data) {
	const s = sprintf('%J', data);
	const tmp = file + '.tmp';
	// ucode's writefile() ignores the error of fclose(): compare what is in the file
	const n = writefile(tmp, s);
	if (n == null || readfile(tmp) != s) {
		log('could not write ' + file);
		unlink(tmp);
		return;
	}
	system('sync');
	if (!rename(tmp, file)) {
		log('could not replace ' + file);
		unlink(tmp);
		return;
	}
	system('sync');
}

function packages_feature() {
	const b = read_json('/usr/share/fwupdate/build.json');
	return !!(type(b) == 'object' && type(b.features) == 'object' && b.features.packages);
}

function running(file) {
	const s = stat(file);
	return s != null && time() - s.mtime < STALE;
}

export function is_off() {
	return cursor().get('fwupdate', 'settings', 'disabled') == '1';
};

// null when the module is off now, 'busy' while a check, a download or the restore of the
// packages runs (let it finish first)
export function turn_off() {
	if (running(CHECKING))
		return 'busy';
	const dl = read_json(DOWNLOAD);
	if (dl && dl.state == 'downloading' && time() - (dl.started || 0) < STALE)
		return 'busy';
	const rs = read_json(RESTORE);
	if (rs && rs.state == 'running')
		return 'busy';

	if (packages_feature() && rs && (rs.state in [ 'pending', 'waiting' ])) {
		rs.state = 'cancelled';
		write_json(RESTORE, rs);
	}

	const c = cursor();
	c.set('fwupdate', 'settings', 'disabled', '1');
	c.set('fwupdate', 'settings', 'enabled', '0');
	c.set('fwupdate', 'settings', 'notify', '0');
	c.commit('fwupdate');

	system('/etc/init.d/fwupdate restart >/dev/null 2>&1');
	system([ 'rm', '-rf', DIR ]);
	unlink('/usr/lib/fwupdate/updater.tar.gz');
	unlink('/usr/lib/fwupdate/updater.json');
	log('build updates turned off');
	return null;
};

export function turn_on() {
	const c = cursor();
	c.delete('fwupdate', 'settings', 'disabled');
	c.set('fwupdate', 'settings', 'enabled', '1');
	c.set('fwupdate', 'settings', 'notify', '1');
	c.commit('fwupdate');

	system('/etc/init.d/fwupdate restart >/dev/null 2>&1');
	log('build updates turned on');
};
