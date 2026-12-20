'use strict';
'require rpc';
'require dom';
'require baseclass';

/* What the update page and the Overview notice share: the rpc calls, the constants, the date
 * and size formatters, the error texts and the restore state of the user's packages. */

const callStatus = rpc.declare({ object: 'luci.fwupdate', method: 'status' });
const callModule = rpc.declare({ object: 'luci.fwupdate', method: 'module', params: [ 'on' ] });
const callCheck = rpc.declare({ object: 'luci.fwupdate', method: 'check', params: [ 'max_age' ] });
const callDownload = rpc.declare({ object: 'luci.fwupdate', method: 'download' });
const callUpgrade = rpc.declare({ object: 'luci.fwupdate', method: 'upgrade', params: [ 'keep', 'packages' ] });
const callSkip = rpc.declare({ object: 'luci.fwupdate', method: 'skip', params: [ 'tag' ] });
const callAsuOff = rpc.declare({ object: 'luci.fwupdate', method: 'asu_off' });
const callPackages = rpc.declare({ object: 'luci.fwupdate', method: 'packages' });
const callPackagesSave = rpc.declare({ object: 'luci.fwupdate', method: 'packages_save' });
const callPackagesRetry = rpc.declare({ object: 'luci.fwupdate', method: 'packages_retry' });
const callPackagesCancel = rpc.declare({ object: 'luci.fwupdate', method: 'packages_cancel' });
const callPackagesDismiss = rpc.declare({ object: 'luci.fwupdate', method: 'packages_dismiss' });

/* the page checks again when it opens and the last successful check is older than this (seconds) */
const CHECK_AGE = 3600;

/* Bootstrap shows lists in sections without bullets; long words and URLs wrap on a narrow page */
const LIST_STYLE = 'margin:0 0 0 1.4em; list-style:disc; overflow-wrap:anywhere';

/* Notes in release.json come in English and Russian; LuCI sets the page language on <html> */
function noteText(r) {
	if (!r.note)
		return '';
	return ((document.documentElement.lang || '').indexOf('ru') == 0 && r.note.ru) ? r.note.ru : r.note.en;
}

/* "25 Oct 2026", the month in the language of LuCI */
function fmtDate(date) {
	const d = (typeof date == 'number') ? new Date(date * 1000) : new Date(date);
	if (isNaN(d))
		return date || '';
	let month;
	try {
		month = new Intl.DateTimeFormat(document.documentElement.lang || undefined, { month: 'short' }).format(d).replace(/\.$/, '');
	}
	catch (e) {
		month = pad(d.getMonth() + 1);
	}
	return d.getDate() + ' ' + month + ' ' + d.getFullYear();
}

function pad(n) {
	return (n < 10 ? '0' : '') + n;
}

/* "25 Oct 2026, 15:27", a 24-hour clock */
function fmtTime(sec) {
	const d = new Date(sec * 1000);
	return fmtDate(sec) + ', ' + pad(d.getHours()) + ':' + pad(d.getMinutes());
}

/* "15:27", for a time later today */
function fmtClock(sec) {
	const d = new Date(sec * 1000);
	return pad(d.getHours()) + ':' + pad(d.getMinutes());
}

function mb(bytes) {
	return (bytes / 1048576).toFixed(1);
}

function checkError(e) {
	if (e == 'network')
		return _('no connection to GitHub');
	if (e == 'tls')
		return _("the secure connection to GitHub could not be verified: check the router's time");
	if (e == 'response')
		return _("GitHub's answer could not be read");
	if (e == 'invalid')
		return _('the release information could not be read');
	if (e == 'norepo')
		return _('the firmware does not name the GitHub repository of its releases');
	if (/^http [0-9]+$/.test(e))
		return _('GitHub returned an error (%s)').format(e.replace(/^http/, 'HTTP'));
	if (e == 'http')
		return _('GitHub returned an error');
	return e;
}

function names(list) {
	return list.map(function(p) { return (typeof p == 'string') ? p : p.name; }).join(', ');
}

function downloadError(dl) {
	switch (dl.error) {
	case 'space': return _('There is not enough free memory for the update.');
	case 'network': return _('The download failed: no connection to GitHub.');
	case 'tls': return _("The download failed: the secure connection to GitHub could not be verified. Check the router's time.");
	case 'response': return _("The download failed: GitHub's answer could not be read.");
	case 'http': return _('The download failed: GitHub returned an error.');
	case 'size':
	case 'checksum': return _('The downloaded file is damaged. Try again.');
	case 'invalid': return _('The router does not accept this firmware file.');
	case 'manual': return _('This release has to be installed manually.');
	case 'stalled': return _('The download stopped. Try again.');
	case 'no_release': return _('Check for updates first.');
	case 'changed': return _('The release information changed after the last check. The page shows it now: look through it and click "Update now" again.');
	case 'release': return _('The download failed: the release information could not be read.');
	default: return dl.error || _('Unknown error');
	}
}

/* the support line under a page description with the build's support button (the yellow of the
 * README badge, in the theme's font, no image); null when there is no link */
function supportLine(url) {
	if (!url)
		return null;

	if (!document.getElementById('fwupdate-support-style')) {
		document.head.appendChild(E('style', { 'id': 'fwupdate-support-style', 'type': 'text/css' },
			'.fwupdate-support{display:flex;flex-wrap:wrap;align-items:center;gap:.4em .8em}' +
			'.fwupdate-support-text{font-weight:600;font-size:1.08em}' +
			'a.fwupdate-support-btn,a.fwupdate-support-btn:link,a.fwupdate-support-btn:visited{' +
			'display:inline-block;padding:.2em .7em;border-radius:5px;background:#ffdd00;color:#000;' +
			'font-size:.85em;font-weight:700;letter-spacing:.03em;text-transform:uppercase;' +
			'text-decoration:none;line-height:1.6}' +
			'a.fwupdate-support-btn:hover,a.fwupdate-support-btn:focus{' +
			'background:#f0cd00;color:#000;text-decoration:none}'));
	}

	return E('div', { 'class': 'cbi-map-descr fwupdate-support' }, [
		E('span', { 'class': 'fwupdate-support-text' }, _('☕ Enjoying this build?')),
		E('a', { 'class': 'fwupdate-support-btn', 'href': url, 'target': '_blank', 'rel': 'noreferrer' }, _('Support the project'))
	]);
}

/* a restore that has just ended and restarts the router in a moment */
function rebootPending(d) {
	const pk = d && d.packages;
	return !!(pk && pk.reboot && (pk.state == 'done' || pk.state == 'partial') && d.booted && pk.finished >= d.booted);
}

/* is a feature of this build on (build.json features, as the status carries them) */
function feature(d, name) {
	const f = (d && d.build && d.build.features) || {};
	return !!f[name];
}

/* LuCI takes a module's factory for a class and hands out an instance with these
 * members; they all work on the closures declared above. */
return baseclass.extend({
	callStatus, callModule, callCheck, callDownload, callUpgrade,
	callSkip, callAsuOff, callPackages, callPackagesSave,
	callPackagesRetry, callPackagesCancel, callPackagesDismiss, CHECK_AGE,
	LIST_STYLE, noteText, fmtDate, fmtTime,
	fmtClock, pad, mb, checkError,
	names, downloadError, rebootPending, feature, supportLine
});
