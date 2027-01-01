'use strict';
'require rpc';
'require dom';
'require baseclass';
'require ui';

/* What the update page and the Overview notice share: the rpc calls, the constants, the date
 * and size formatters, the error texts and the restore state of the user's packages. */

const rpcStatus = rpc.declare({ object: 'luci.fwupdate', method: 'status' });
const callModule = rpc.declare({ object: 'luci.fwupdate', method: 'module', params: [ 'on' ] });
const callCheck = rpc.declare({ object: 'luci.fwupdate', method: 'check', params: [ 'max_age' ] });
const callUpgrade = rpc.declare({ object: 'luci.fwupdate', method: 'upgrade', params: [ 'keep', 'packages' ] });
const callSkip = rpc.declare({ object: 'luci.fwupdate', method: 'skip', params: [ 'tag' ] });
const callAsuOff = rpc.declare({ object: 'luci.fwupdate', method: 'asu_off' });
/* BEGIN PACKAGES */
const callPackages = rpc.declare({ object: 'luci.fwupdate', method: 'packages' });
const callPackagesSave = rpc.declare({ object: 'luci.fwupdate', method: 'packages_save' });
const callPackagesRetry = rpc.declare({ object: 'luci.fwupdate', method: 'packages_retry' });
const callPackagesCancel = rpc.declare({ object: 'luci.fwupdate', method: 'packages_cancel' });
const callPackagesDismiss = rpc.declare({ object: 'luci.fwupdate', method: 'packages_dismiss' });
/* END PACKAGES */
const callFwRpc = rpc.declare({ object: 'luci.fwupdate', method: 'call', params: [ 'method', 'args' ] });

/* the router's uptime in the last status and when that came */
let uptime = null, uptimeAt = 0;

/* The status without the uptime: the pages compare two of them to see a change. */
function callStatus() {
	return rpcStatus().then(function(d) {
		if (d && d.uptime != null) {
			uptime = d.uptime;
			uptimeAt = Date.now();
			delete d.uptime;
		}
		return d;
	});
}

/* the rpc methods of the updater code, through the core's call {method, args} */
function callDownloadStart() {
	return callFwRpc('download_start', {});
}
function callDownloadCancel() {
	return callFwRpc('download_cancel', {});
}
function callRollbackStart(tag) {
	return callFwRpc('rollback_start', { tag: tag });
}
function callRollbackCancel() {
	return callFwRpc('rollback_cancel', {});
}
function callRollbackInstall(tag, packages) {
	return callFwRpc('rollback_install', { tag: tag, packages: !!packages });
}
/* BEGIN PACKAGES */
function callPackagesClose() {
	return callFwRpc('packages_close', {});
}
/* END PACKAGES */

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

/* BEGIN PACKAGES */
function names(list) {
	return list.map(function(p) { return (typeof p == 'string') ? p : p.name; }).join(', ');
}
/* END PACKAGES */

/* the buttons at the end of a dialog: a gap between them, also when they wrap on a phone */
function dialogButtons(buttons) {
	return E('div', { 'class': 'right', 'style': 'display:flex; flex-wrap:wrap; justify-content:flex-end; gap:.6em' }, buttons);
}

function downloadError(dl) {
	switch (dl.error) {
	case 'space': return (dl.mem && dl.mem.available != null && dl.mem.needed != null)
		? _('There is not enough free memory for the update: %s MB available, %s MB needed. Restart the router and try again; if that does not help, install the update by hand in System → Backup / Flash Firmware.')
			.format((dl.mem.available / 1024).toFixed(1), (dl.mem.needed / 1024).toFixed(1))
		: _('There is not enough free memory for the update.');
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
	case 'changed': return _('The release information changed after the last check. The page shows it now: look through it and click "Install the update…" again.');
	case 'release': return _('The download failed: the release information could not be read.');
	case 'release_missing': return _('This release cannot be installed from the page: it has no release information.');
	case 'cancelled': return _('The download was cancelled.');
	case 'not_allowed': return _('This release cannot be rolled back to from the current firmware.');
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

/* BEGIN PACKAGES */
/* the text while the router restarts: with failed the packages are not all there */
function restartText(d) {
	const pk = d && d.packages;
	return (pk && pk.state == 'failed')
		? _('The router restarts now.')
		: _('Your packages are installed. The router restarts now.');
}

/* a restore that has just ended and restarts the router in a moment */
function rebootPending(d) {
	const pk = d && d.packages;
	if (!(pk && pk.reboot))
		return false;
	/* the boot id is independent of the clock, which is wrong until NTP after a boot;
	 * an older core has no boot_id in the status, then the time of the last boot is all
	 * there is */
	if (pk.boot_id && d.boot_id)
		return pk.boot_id == d.boot_id;
	return !!(d.booted && pk.finished >= d.booted);
}
/* END PACKAGES */

/* is a feature of this build on (build.json features, as the status carries them) */
function feature(d, name) {
	const f = (d && d.build && d.build.features) || {};
	return !!f[name];
}

/* ---- waiting for the router to restart after an install or a restore ---- */

/* how long sysupgrade may take until its services stop answering, and the router until it is
 * back after the restart (seconds) */
const DOWN_TIMEOUT = 180;
const UP_TIMEOUT = 300;

/* one ping of a host at a protocol; resolves its origin ("http://host/") */
function probe(proto, host) {
	return ui.pingDevice(proto, host).then(function(ev) {
		return ev.target.src.replace(/^(https?:\/\/[^\/]+).*$/, '$1/');
	});
}

/* the probes of the hosts: plain http, and https for this page's own host when it is https */
function hostProbes(hosts) {
	const probes = [];
	hosts.forEach(function(h) {
		probes.push([ 'http', h ]);
		if (h == window.location.host && window.location.protocol == 'https:')
			probes.push([ 'https', h ]);
	});
	return probes;
}

/* the origin of the first host that answers, or null */
function pingAny(probes) {
	return Promise.all(probes.map(function(p) {
		return probe(p[0], p[1]).catch(function() { return null; });
	})).then(function(res) {
		return res.find(function(x) { return !!x; }) || null;
	});
}

/*
 * Waits until the router stops answering (three probes in a row without an answer), then until
 * it answers again; onStopped() is called once when it stopped. Resolves the origin it answers
 * on; rejects 'down' when it never stopped (sysupgrade returned: it failed) or 'up' when it did
 * not come back in time.
 */
function waitForRestart(hosts, onStopped, cancelled) {
	const probes = hostProbes(hosts);
	return new Promise(function(resolve, reject) {
		let stopped = false, miss = 0, started = Date.now(), stoppedAt = 0;
		function step() {
			if (cancelled && cancelled())
				return;
			pingAny(probes).then(function(origin) {
				if (cancelled && cancelled())
					return;
				const now = Date.now();
				if (!stopped) {
					if (origin) {
						miss = 0;
						if (now - started >= DOWN_TIMEOUT * 1000)
							return reject('down');
					}
					else if (++miss >= 3) {
						stopped = true;
						stoppedAt = now;
						if (onStopped)
							onStopped();
					}
				}
				else if (origin)
					return resolve(origin);
				else if (now - stoppedAt >= UP_TIMEOUT * 1000)
					return reject('up');
				window.setTimeout(step, stopped ? 2000 : 1000);
			});
		}
		step();
	});
}

/* the update page on the answered origin, to open after the restart */
function updatePageUrl(origin) {
	return origin + L.url('admin/system/fwupdate').replace(/^\/+/, '');
}

/* why the wait for the router ended early; shown instead of waiting forever.
 * restart: the router was restarting after a restore, else it was installing an update. */
function showWaitError(why, restart) {
	ui.showModal(restart ? _('Restarting the router') : _('Update'), [
		E('p', (why == 'down')
			? (restart
				? _('The router did not restart. It is still running; check it and reload this page.')
				: _('The router did not start installing the update. It is still running the same firmware; you can try again.'))
			: _('The router did not answer again. Check it and reload this page.')),
		E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Close')))
	]);
}

/* ---- the warning while a restore waits for the internet ---- */

/* BEGIN PACKAGES */
/* the attempts line of a waiting restore, as the update page has always shown it */
function attemptsText(pk) {
	return _('Attempts: %d, the last at %s.').format(pk.attempts || 0, fmtTime(pk.tried)) +
		((pk.next && pk.phase != 'connecting') ? ' ' + _('The next one at about %s.').format(fmtClock(pk.next)) : '');
}
/* END PACKAGES */

/*
 * The look of a notification of this package. Footstrap draws every button in a notification
 * plain: give the action button the look of the theme's action buttons, taken from one drawn
 * outside of it. Bootstrap sets the action button's background as a gradient image, so copy the
 * background image too. On a phone LuCI keeps a column free for its Dismiss button: move that
 * below the text, which then has the whole width.
 */
function notificationStyle(id) {
	if (document.getElementById(id + '-style'))
		return;
	const probe = E('button', { 'class': 'btn cbi-button cbi-button-action', 'style': 'position:absolute; visibility:hidden' });
	(document.querySelector('#maincontent') || document.body).appendChild(probe);
	const c = getComputedStyle(probe);
	const css = '#%s .cbi-button-action { background:%s; background-image:%s; color:%s; border-color:%s; text-decoration:none }'
		.format(id, c.backgroundColor, c.backgroundImage, c.color, c.borderColor) +
		' #%s .cbi-button-action:hover { filter:brightness(1.12) }'.format(id) +
		' @media (max-width:700px) { #%s { flex-wrap:wrap } #%s > div:first-child { flex:1 1 100%% !important; min-width:0 } }'.format(id, id);
	probe.parentNode.removeChild(probe);
	document.head.appendChild(E('style', { 'id': id + '-style' }, css));
}

/* BEGIN PACKAGES */
/* the buttons of the warning: they call the rpc and then onChange (to refresh the status) */
function waitingButtons(onChange) {
	const run = function(btn, fn) {
		btn.disabled = true;
		return Promise.resolve(fn()).then(function() {
			return onChange ? onChange() : null;
		}, function() {
			btn.disabled = false;
		});
	};
	return [
		E('button', {
			'class': 'btn cbi-button cbi-button-action',
			'click': function(ev) { return run(ev.currentTarget, callPackagesRetry); }
		}, _('Try again now')),
		E('button', {
			'class': 'btn cbi-button',
			'click': function(ev) { return run(ev.currentTarget, installLater); }
		}, _('Install later'))
	];
}

/* takes the restore back; the packages are installed from the update page when the user wants */
function installLater() {
	return callPackagesCancel().then(function(res) {
		if (!document.getElementById('fwupdate-packages'))
			ui.addTimeLimitedNotification(null, E('p', _('You can install your packages later on the update page.')), 8000, 'info');
		return res;
	});
}

/* the warning text: one string on every page */
function waitingText() {
	return _('No internet: your packages are not installed yet. Once it is back, the router installs them itself and restarts once; LuCI is locked meanwhile.');
}

/* the content of the warning box: the text, the connection check while an attempt runs, the
 * attempts line and the buttons; null when the restore is not waiting for the internet */
function waitingParts(pk, onChange) {
	if (!pk || pk.state != 'waiting')
		return null;
	const items = [ E('p', {}, waitingText()) ];
	if (pk.phase == 'connecting')
		items.push(E('p', { 'class': 'spinning' }, _('Checking the connection to the package repositories…')));
	if (pk.tried)
		items.push(E('p', {}, E('strong', attemptsText(pk))));
	items.push(E('div', { 'style': 'display:flex; flex-wrap:wrap; gap:.6em 1em; margin:.8em 0 0' },
		waitingButtons(onChange)));
	return items;
}

/* the same as an alert box for the update page */
function waitingBox(pk, onChange) {
	const items = waitingParts(pk, onChange);
	return items ? E('div', { 'class': 'alert-message warning' }, items) : null;
}
/* END PACKAGES */

/* ---- the restore of the user's packages after an update ---- */

/* BEGIN PACKAGES */

/* after a boot the first attempt starts once the internet works, at this uptime at the latest
 * (packages.uc) */
const BOOT_WAIT = 90;

/* The seconds until the next attempt, on the router's uptime: its clock is wrong after a boot
 * until NTP has set it. An older image only names the time on that clock. */
function secondsLeft(pk) {
	const left = (pk.next_up != null && uptime != null)
		? pk.next_up - uptime - (Date.now() - uptimeAt) / 1000
		: pk.next - Date.now() / 1000;
	return Math.max(0, Math.min(BOOT_WAIT, Math.ceil(left)));
}

/*
 * The step of the restore that blocks the page with a modal, or null when nothing is going on.
 * Waiting for the connection is not blocked: the WAN may need fixing on the page meanwhile.
 * wait: the router waits for the internet after the boot, for a limited time.
 * cancel: the restore can still be cancelled (only while pending).
 * restarting: the packages are installed and the router restarts now.
 */
function restoreStep(d) {
	const pk = d && d.packages;
	if (!d || d.off || !pk)
		return null;
	if (rebootPending(d))
		return { key: 'restart', text: restartText(d), cancel: false, restarting: true };
	if (pk.state == 'pending') {
		if (pk.phase == 'connecting')
			return { key: 'connecting', text: _('Checking the connection to the package repositories…'), cancel: true };
		if (pk.next)
			return { key: 'next:' + pk.next, wait: pk, cancel: true };
		return { key: 'soon', text: _('Your packages are installed in a moment.'), cancel: true };
	}
	if (pk.state == 'running')
		return { key: 'running', text: _('Installing your packages…'), cancel: false };
	return null;
}

/*
 * The modal that blocks the update page and the Overview while the packages come back: updated
 * with the status on every poll, its nodes rebuilt only when the step changes, closed when no
 * step is left. It says first that the user has nothing to do, then what the router does now;
 * the wait for the internet after the boot counts down with a bar. Cancel calls the rpc and then
 * onChange. At the restart it waits for the router to go and come back and opens the update page
 * on it.
 */
function createRestoreModal(onChange) {
	let open = false, key = null, lead = null, text = null, bar = null, note = null, cancel = null;
	let restarting = false, restartSeq = 0, timer = null;

	function stopCountdown() {
		window.clearInterval(timer);
		timer = null;
	}

	function countdown(pk) {
		const left = secondsLeft(pk);
		dom.content(text, left
			? _('Waiting for the internet and DNS to work after the boot, up to %d s more.').format(left)
			: _('Your packages are installed in a moment.'));
		bar.firstElementChild.style.width = Math.round(100 - left * 100 / BOOT_WAIT) + '%';
	}

	function close() {
		restartSeq++;
		stopCountdown();
		if (open) {
			ui.hideModal();
			open = false; key = null; lead = null; text = null; bar = null; note = null; cancel = null;
		}
	}

	function update(d) {
		if (restarting) {
			/* rpcd can answer with a bare number while it restarts; that is no status */
			if (typeof d != 'object' || !d || !('off' in d))
				return;
			if (!rebootPending(d)) {
				restarting = false;
				close();
			}
			return;
		}
		const step = restoreStep(d);
		if (!step) {
			close();
			return;
		}
		if (open && step.key == key)
			return;
		if (!open) {
			lead = E('p', {}, E('strong', _('The router installs your packages itself, there is nothing for you to do.')));
			text = E('p', { 'class': 'spinning' });
			bar = E('div', { 'class': 'cbi-progressbar' }, E('div', { 'style': 'width:0' }));
			note = E('p', {}, _('After installing your packages the router restarts once.'));
			cancel = E('button', {
				'class': 'btn cbi-button',
				'click': function() {
					cancel.disabled = true;
					return installLater().then(function() {
						if (onChange)
							return onChange();
					}, function() {
						cancel.disabled = false;
					});
				}
			}, _('Install later'));
			ui.showModal(_('Your packages'), [
				lead,
				text,
				bar,
				note,
				E('div', { 'class': 'right' }, cancel)
			]);
			open = true;
		}
		stopCountdown();
		if (step.wait) {
			countdown(step.wait);
			timer = window.setInterval(countdown, 1000, step.wait);
		}
		else {
			dom.content(text, step.restarting ? E('strong', step.text) : step.text);
		}
		key = step.key;
		cancel.style.display = step.cancel ? '' : 'none';
		bar.style.display = step.wait ? '' : 'none';
		lead.style.display = note.style.display = step.restarting ? 'none' : '';
		if (step.restarting) {
			restarting = true;
			const seq = ++restartSeq;
			waitForRestart([ window.location.host ], null, function() { return seq != restartSeq; }).then(function(origin) {
				if (seq != restartSeq)
					return;
				window.location.href = updatePageUrl(origin);
			}, function(why) {
				if (seq != restartSeq)
					return;
				/* restarting stays set: the next poll must not replace the error with
				 * another wait for the same restart */
				close();
				showWaitError(why, true);
			});
		}
	}

	return { update: update, close: function() { restarting = false; close(); } };
}
/* END PACKAGES */

/* LuCI takes a module's factory for a class and hands out an instance with these
 * members; they all work on the closures declared above. */
return baseclass.extend({
	callStatus, callModule, callCheck, callDownloadStart, callDownloadCancel, callUpgrade,
	callSkip, callAsuOff,
/* BEGIN PACKAGES */
	callPackages, callPackagesSave, callPackagesRetry, callPackagesCancel, callPackagesDismiss,
	callPackagesClose,
/* END PACKAGES */
	callRollbackStart, callRollbackCancel, callRollbackInstall, CHECK_AGE,
	LIST_STYLE, noteText, fmtDate, fmtTime,
	fmtClock, pad, mb, checkError,
	dialogButtons, downloadError, feature, supportLine,
	waitForRestart, updatePageUrl, showWaitError,
/* BEGIN PACKAGES */
	names, rebootPending, restartText, restoreStep, createRestoreModal,
	attemptsText, waitingText, waitingButtons, waitingParts, waitingBox,
/* END PACKAGES */
	notificationStyle
});
