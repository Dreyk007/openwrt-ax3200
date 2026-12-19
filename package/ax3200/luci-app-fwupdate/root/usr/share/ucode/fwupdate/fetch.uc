// Fetches a URL with uclient-fetch: fetch() holds a total wall-clock deadline with a watchdog
// subshell and maps the exit codes; detail() is the message of the last failure, for the log.
// Writes the file it downloads and its timeout marker, removes them on a failure.

'use strict';

import { unlink, stat } from 'fs';
import { q, run } from 'fwupdate.common';

let last_detail = '';

export function detail() {
	return last_detail;
};

function extract_detail(out, rc) {
	const lines = [];
	for (let raw in split(out, '\n')) {
		const l = trim(replace(raw, /^.*\r/, ''));
		if (!length(l))
			continue;
		if (index(l, "Downloading '") == 0 || index(l, 'Connecting to ') == 0 ||
		    index(l, 'Redirected to ') == 0 || index(l, "Writing to '") == 0 ||
		    match(l, /[0-9]+% \|/))
			continue;
		push(lines, l);
	}
	return length(lines) ? join('; ', lines) : 'uclient-fetch exit ' + rc;
}

// null on success, otherwise 'network', 'tls', 'response', 'stalled' (deadline reached)
// or 'http <code>'.
// Note: uclient-fetch follows HTTP Location headers without restricting scheme downgrades
// (https -> http); kept as is.
export function fetch(url, file, timeout, deadline) {
	const tmo = file + '.timeout';
	unlink(tmo);
	// BusyBox here has no timeout applet and uclient-fetch -T is only a connect/inactivity
	// timeout, so enforce the total wall-clock deadline with a watchdog subshell.
	const cmd = sprintf(
		"uclient-fetch -T %d -O %s %s </dev/null 2>&1 & " +
		"pid=$!; " +
		"( trap 'kill $spid 2>/dev/null; exit 0' TERM; " +
		"sleep %d </dev/null >/dev/null 2>&1 & spid=$!; wait $spid; " +
		": > %s; kill -TERM $pid 2>/dev/null; " +
		"sleep 2 </dev/null >/dev/null 2>&1 & spid=$!; wait $spid; " +
		"kill -KILL $pid 2>/dev/null ) </dev/null >/dev/null 2>&1 & " +
		"kpid=$!; wait $pid; rc=$?; kill $kpid 2>/dev/null; wait $kpid 2>/dev/null; exit $rc",
		timeout, q(file), q(url), deadline, q(tmo));
	const r = run(cmd);
	const timed_out = (stat(tmo) != null);
	unlink(tmo);
	if (timed_out) {
		unlink(file);
		last_detail = sprintf('timed out after %d s', deadline);
		return 'stalled';
	}
	if (r[0] == 0)
		return null;
	unlink(file);
	last_detail = extract_detail(r[1], r[0]);
	if (r[0] == 5)
		return 'tls';
	if (r[0] == 7)
		return 'response';
	if (r[0] == 8) {
		const m = match(r[1], /HTTP error ([0-9]+)/);
		return m ? 'http ' + m[1] : 'http';
	}
	return 'network';
};
