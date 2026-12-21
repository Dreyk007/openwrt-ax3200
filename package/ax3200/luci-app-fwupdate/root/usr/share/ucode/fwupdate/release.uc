// The update check: fetches release.json (the hidden url option overrides the GitHub URL),
// validates it and writes /tmp/fwupdate/status.json — whether there is a newer release, what
// changed, how it may be installed (auto, reset, manual) and the release's support link, when
// it names a valid one. Reads /etc/config/fwupdate, the release file through fwupdate.build
// and /tmp/fwupdate/download.json; writes status.json and removes a download that no longer
// matches the latest release.

'use strict';

import { readfile, unlink, mkdir } from 'fs';
import { cursor } from 'uci';
import { log, read_json, write_json, own_pid, DIR, STATUS, DOWNLOAD, IMAGE, PART, RELEASE_JSON } from 'fwupdate.common';
import { installed, github, tag_key, later } from 'fwupdate.build';
import { fetch, detail } from 'fwupdate.fetch';
import { rollback_info } from 'fwupdate.rollback';

const METHODS = [ 'auto', 'reset', 'manual' ];

export function method(r) {
	if (r.upgrade == null)
		return 'auto';
	// an upgrade method this version does not know: never install it with the button
	return (r.upgrade in METHODS) ? r.upgrade : 'manual';
};

// the support link of release.json: "" to hide the line, an https URL up to 200 characters
// without whitespace, quotes or angle brackets, or null (no link of the release)
function valid_support(s) {
	if (type(s) != 'object' || type(s.url) != 'string')
		return null;
	const u = s.url;
	if (u == '')
		return '';
	if (length(u) > 200 || index(u, 'https://') != 0 || match(u, /[[:space:]"'<>]/))
		return null;
	return u;
}

function valid_release(rel, prefix) {
	if (type(rel) != 'object' || !tag_key(rel.tag) || type(rel.releases) != 'array')
		return false;
	const img = rel.sysupgrade;
	return type(img) == 'object' &&
		type(img.url) == 'string' && index(img.url, prefix) == 0 &&
		type(img.sha256) == 'string' && match(img.sha256, /^[0-9a-f]{64}$/) &&
		type(img.size) == 'int' && img.size > 0;
}

// tmp: the file release.json is fetched to, so that a check of download() or another
// parallel check does not share it with one that runs at the same time
export function check(tmp) {
	const custom = cursor().get('fwupdate', 'settings', 'url');
	const st = { checked: time(), installed: installed() };
	const repo = github(st.installed);
	// a test server set in the hidden option url may also serve the image
	const prefix = custom ? (match(custom, /^https?:\/\/[^\/]+\//) || [ '-' ])[0] :
		repo ? repo + '/releases/download/' : '-';
	const old = read_json(STATUS) || {};

	mkdir(DIR);
	const file = DIR + '/' + (tmp || ('release.new.' + own_pid()));
	const url = custom || (repo ? repo + '/releases/latest/download/release.json' : null);
	const err = url ? fetch(url, file, '--connect-timeout 30 --max-time 60') : 'norepo';
	const rel = err ? null : read_json(file);
	unlink(file);

	if (err || !valid_release(rel, prefix)) {
		// keep what the last successful check found
		for (let k in [ 'latest', 'local', 'update', 'method', 'releases', 'success', 'support', 'rollback' ])
			if (k in old)
				st[k] = old[k];
		const st_err = (err == 'stalled') ? 'network' : (err == 'space') ? 'response' : err;
		st.error = st_err || 'invalid';
		unlink(RELEASE_JSON);
		write_json(STATUS, st);
		log('check failed: ' + st.error + ((err && err != 'norepo') ? ' (' + detail() + ')' : ''));
		return (st_err == 'network' || st_err == 'tls') ? 2 : 1;
	}

	write_json(RELEASE_JSON, rel);

	const ikey = tag_key(st.installed.release);
	const lkey = tag_key(rel.tag);

	// the releases a router on this version has not got yet, newest first; a local build
	// does not know its place, so it only looks at the latest release
	const pending = filter(rel.releases, (r) => {
		const k = (type(r) == 'object') ? tag_key(r.tag) : null;
		return k && (ikey ? later(k, ikey) && !later(k, lkey) : r.tag == rel.tag);
	});

	let worst = 0;
	for (let r in pending)
		if (index(METHODS, method(r)) > worst)
			worst = index(METHODS, method(r));

	st.error = null;
	st.success = st.checked;
	st.local = !ikey;
	st.update = ikey ? later(lkey, ikey) : false;
	st.method = METHODS[worst];
	st.latest = {
		tag: rel.tag, version: rel.version, number: rel.number, date: rel.date, url: rel.url,
		sysupgrade: rel.sysupgrade
	};
	st.rollback = rollback_info(rel, st.installed);
	st.releases = map(pending, (r) => ({
		tag: r.tag, date: r.date, url: r.url, upgrade: method(r), note: r.note, note_url: r.note_url,
		changes: filter(r.changes || [], (c) => type(c) == 'object' && type(c.subject) == 'string')
	}));
	const sup = valid_support(rel.support);
	if (sup != null)
		st.support = sup;

	// an image downloaded for another release, or another image of it, is of no use any more
	const dl = read_json(DOWNLOAD);
	if (dl && !dl.rollback && (dl.tag != rel.tag || (dl.sha256 && dl.sha256 != rel.sysupgrade.sha256))) {
		unlink(IMAGE);
		unlink(PART);
		unlink(DOWNLOAD);
	}

	write_json(STATUS, st);
	log(st.update ? 'new release: ' + rel.tag : 'latest release: ' + rel.tag);
	return 0;
};
