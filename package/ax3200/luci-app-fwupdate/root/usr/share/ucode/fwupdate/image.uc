// Downloads the sysupgrade image of the release the last check found: free-space test,
// download with the same deadline, size and SHA256 checks, then the same acceptance checks as
// LuCI's Backup / Flash Firmware page. Reads /tmp/fwupdate/status.json; writes download.json
// and firmware.bin, and removes both on a failure. An image already downloaded and verified
// for the release that release.json still names is reused without another download.
// The page starts the download with download_start() and can stop it with download_cancel().

'use strict';

import { writefile, unlink, rename, stat, mkdir, access } from 'fs';
import { q, log, run, parse_json, read_json, write_json, start_job, stop_job, DIR, STATUS, DOWNLOAD, IMAGE, PART, STALE } from 'fwupdate.common';
import { check } from 'fwupdate.release';
import { fetch, detail } from 'fwupdate.fetch';
import { is_off } from 'fwupdate.onoff';

// free space needed in /tmp besides the image: sysupgrade also keeps the settings backup there
const SPARE_KB = 16384;
// The rpcd plugin (fwupdate.uc) takes a download for a stopped one once its dl.started is STALE
// (900 s) old. Leave 60 s for sha256sum, validate_firmware_image and sysupgrade -T.
const DOWNLOAD_TIME = 840;
// the pid of a download the page started, and the mark of a cancel that came before the pid
const PIDFILE = DIR + '/download.pid';
const CANCEL = DIR + '/download.cancel';

function free_kb(dir) {
	const r = run('df -k ' + q(dir));
	const m = match(r[1], /\n[^ ]+ +[0-9]+ +[0-9]+ +([0-9]+)/);
	return m ? +m[1] : 0;
}

export function download() {
	const st = read_json(STATUS);
	const old = read_json(DOWNLOAD);
	const dl = { state: 'error', started: time() };
	const fail = (error, d) => {
		dl.error = error;
		if (d)
			dl.detail = d;
		unlink(PART);
		unlink(CANCEL);
		write_json(DOWNLOAD, dl);
		unlink(PIDFILE);
		log('download failed: ' + error + (d ? ' (' + d + ')' : ''));
		return (error == 'network') ? 2 : 1;
	};

	mkdir(DIR);
	if (!st || !st.latest)
		return fail('no_release');
	if (st.method == 'manual')
		return fail('manual');

	dl.tag = st.latest.tag;
	dl.size = st.latest.sysupgrade.size;
	// the page shows that release.json is read again before the download starts
	dl.state = 'downloading';
	dl.checking = true;
	write_json(DOWNLOAD, dl);
	dl.state = 'error';
	delete dl.checking;
	if (access(CANCEL))
		return fail('cancelled');

	// Install what the page showed: when another release is the latest now, or the same release
	// with another upgrade method, the new status shows it and the download waits for another
	// click (ax3200-update.sh only installs keeping the settings, so it must not go on when a
	// release turned "reset"). The same release may come with another image, so its new status
	// counts.
	if (check('release.dl') != 0) {
		unlink(IMAGE);
		const e = (read_json(STATUS) || {}).error || 'invalid';
		return fail((e == 'network') ? 'network' : (e == 'invalid' || e == 'norepo') ? 'release' :
			(e == 'tls' || e == 'response') ? e : 'http',
			'release.json: ' + e + ((e == 'invalid' || e == 'norepo') ? '' : ': ' + detail()));
	}
	const cur = read_json(STATUS);
	if (!cur || !cur.latest) {
		unlink(IMAGE);
		return fail('release');
	}
	if (cur.latest.tag != dl.tag) {
		unlink(IMAGE);
		return fail('changed', dl.tag + ' -> ' + cur.latest.tag);
	}
	if (cur.method == 'manual') {
		unlink(IMAGE);
		return fail('manual');
	}
	if (cur.method != st.method) {
		unlink(IMAGE);
		return fail('changed', 'upgrade ' + st.method + ' -> ' + cur.method);
	}

	const img = cur.latest.sysupgrade;
	dl.size = img.size;

	// the image downloaded for this release is still the one release.json names
	if (old && (old.state == 'ready' || old.reuse) && !old.rollback && access(IMAGE) && old.tag == cur.latest.tag &&
	    old.sha256 == img.sha256) {
		old.state = 'ready';
		delete old.checking;
		delete old.reuse;
		write_json(DOWNLOAD, old);
		unlink(PIDFILE);
		log('reusing the verified image of ' + old.tag);
		return 0;
	}
	unlink(IMAGE);
	if (access(CANCEL))
		return fail('cancelled');

	if (free_kb(DIR) < img.size / 1024 + SPARE_KB)
		return fail('space');

	dl.state = 'downloading';
	write_json(DOWNLOAD, dl);
	dl.state = 'error';

	const left = DOWNLOAD_TIME - (time() - dl.started);
	if (left <= 0)
		return fail('stalled', 'deadline exceeded');
	const err = fetch(img.url, PART, sprintf(
		'--connect-timeout 30 --speed-limit 1024 --speed-time 60 --max-time %d', left));
	if (err)
		return fail((err in { network: 1, stalled: 1, tls: 1, response: 1, space: 1 }) ? err : 'http',
			(err == 'stalled') ? detail() : err + ': ' + detail());
	if (access(CANCEL))
		return fail('cancelled');

	const s = stat(PART);
	if (!s || s.size != img.size)
		return fail('size');
	const sum = match(run('sha256sum ' + q(PART))[1], /^[0-9a-f]{64}/);
	if (!sum || sum[0] != img.sha256)
		return fail('checksum');
	// the image is complete: its checks take a moment, the page shows that step at 100 %.
	// state stays downloading (verifying flags the step) so the core keeps the update busy
	dl.state = 'downloading';
	dl.verifying = true;
	dl.done = img.size;
	write_json(DOWNLOAD, dl);
	delete dl.verifying;
	dl.state = 'error';
	rename(PART, IMAGE);

	// the same checks as LuCI's System -> Backup / Flash Firmware
	const v = parse_json(run('ubus call system validate_firmware_image ' + q(sprintf('%J', { path: IMAGE })))[1]) || {};
	const t = run('sysupgrade -T ' + q(IMAGE));
	dl.valid = (v.valid !== false) && t[0] == 0;
	dl.allow_backup = (v.allow_backup !== false);
	dl.sha256 = img.sha256;
	if (!dl.valid) {
		unlink(IMAGE);
		return fail('invalid', trim(t[1]));
	}

	dl.state = 'ready';
	write_json(DOWNLOAD, dl);
	unlink(PIDFILE);
	log('downloaded and verified ' + dl.tag);
	return 0;
};

// rpc download_start: the download above in the background, through the launcher
export function download_start() {
	if (is_off())
		return { error: 'off' };
	const st = read_json(STATUS), old = read_json(DOWNLOAD);
	if (!st || !st.latest)
		return { error: 'no_release' };
	if (st.method == 'manual')
		return { error: 'manual' };
	if (old && old.state == 'downloading' && time() - (old.started || 0) < STALE)
		return { result: 'busy', rollback: !!old.rollback };

	mkdir(DIR);
	unlink(PIDFILE);
	unlink(CANCEL);
	// the page asks for the state before the download has written its own: never the last one's
	const dl = { state: 'downloading', checking: true, tag: st.latest.tag, size: st.latest.sysupgrade.size, started: time() };
	write_json(DOWNLOAD, (old && old.state == 'ready' && !old.rollback) ? { ...old, ...dl, reuse: true } : dl);
	start_job(PIDFILE, '/usr/libexec/fwupdate download');
	return { result: 'started' };
};

// rpc download_cancel: stop a running download and remove what it has; a finished one stays
export function download_cancel() {
	const dl = read_json(DOWNLOAD);
	if (!dl || dl.rollback || dl.state != 'downloading')
		return { result: 'ok' };
	if (!stop_job(PIDFILE))
		writefile(CANCEL, sprintf('%d', time()));
	unlink(PART);
	unlink(IMAGE);
	write_json(DOWNLOAD, { state: 'error', error: 'cancelled', tag: dl.tag || '', started: dl.started || time() });
	log('download cancelled');
	return { result: 'ok' };
};
