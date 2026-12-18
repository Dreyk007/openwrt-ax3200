// Fetches a URL with curl and maps its exit codes: an https URL may only redirect to https, the
// connect timeout, the deadline and the speed limit are curl's own options and a TLS failure, a
// network failure and an HTTP error stay apart. detail() is the message of the last failure,
// for the log. Writes the file it downloads and removes it on a failure.

'use strict';

import { unlink } from 'fs';
import { q, run } from 'fwupdate.common';

let last_detail = '';

export function detail() {
	return last_detail;
};

// null on success, otherwise 'network', 'tls', 'response', 'stalled' (deadline or speed limit
// reached), 'space' (the file cannot be written) or 'http <code>' ('http' when curl saw no
// code). limits are the curl arguments of the call: the check passes
// '--connect-timeout 30 --max-time 60'; the image download passes
// '--connect-timeout 30 --speed-limit 1024 --speed-time 60 --max-time <seconds left>', so a
// transfer that moves less than 1 KiB/s for 60 s or is not done at the deadline is 'stalled'.
export function fetch(url, file, limits) {
	// every GitHub URL is https: it may only redirect to https. The test server of the hidden
	// option fwupdate.settings.url is plain http and may redirect to https.
	const proto = (index(url, 'https://') == 0) ? '=https' : '=http,https';
	const r = run(sprintf(
		"curl -sS -f -L --max-redirs 5 --proto %s --proto-redir %s %s -w 'fwupdate-http=%%{http_code}\\n' -o %s %s",
		proto, proto, limits, q(file), q(url)));
	if (r[0] == 0)
		return null;
	unlink(file);
	// curl prints its -w marker once, after the whole transfer, with the code of the last
	// answer; the last marker line therefore is the answer that failed. Every other line is
	// curl's own message, which becomes the detail.
	const lines = [];
	const marks = [];
	for (let raw in split(r[1], '\n')) {
		const l = trim(replace(raw, /^.*\r/, ''));
		if (!length(l))
			continue;
		if (index(l, 'fwupdate-http=') == 0) {
			push(marks, l);
			continue;
		}
		push(lines, l);
	}
	last_detail = length(lines) ? join('; ', lines) : 'curl exit ' + r[0];
	if (r[0] == 22) {
		const m = length(marks) ? match(marks[length(marks) - 1], /([0-9]+)/) : null;
		return (m && m[1] != '000') ? 'http ' + m[1] : 'http';
	}
	if (r[0] in [ 35, 58, 59, 60, 77, 83, 90, 91 ])
		return 'tls';
	if (r[0] in [ 5, 6, 7, 16, 18, 52, 55, 56, 92 ])
		return 'network';
	if (r[0] == 28)
		return 'stalled';
	if (r[0] == 23)
		return 'space';
	return 'response';
};
