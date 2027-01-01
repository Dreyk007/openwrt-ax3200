'use strict';
'require baseclass';
'require ui';
'require dom';
'require fwupdate.common as common';

/* The notice on the Overview page about a new release of this build, and about a running or
 * just finished restore of the user's packages, as a module: the loader include calls its
 * load() and render(). Everything it shares with the update page is in fwupdate/common.js. */

/* the status when the Overview page should tell about a new release, otherwise null */
function pending(d) {
	const st = d && d.status;
	if (!d || d.off || !st || !st.update || !st.latest || !d.settings.notify || d.settings.skip == st.latest.tag)
		return null;
	return st;
}

/* BEGIN PACKAGES */
/*
 * The restore of the user's packages after an update while it runs, waits or restarts the
 * router, and when it did not install everything, until the user closes that; null otherwise.
 */
function packagesNotice(d) {
	const pk = d && d.packages;
	if (!d || d.off || !pk || !(pk.state in { pending: 1, running: 1, waiting: 1, failed: 1, partial: 1 } || common.rebootPending(d)))
		return null;
	if (pk.closed && !common.rebootPending(d))
		return null;
	return Object.assign({ restarting: common.rebootPending(d) }, pk);
}

/* the restore has ended and packages are missing: the user has to do something about it */
function incomplete(pk) {
	return !!(pk && !pk.restarting && (pk.state == 'failed' || pk.state == 'partial'));
}

/* a label with the names of the packages, at most NAMES of them */
const NAMES = 8;

function namesLine(label, list) {
	return E('p', {}, [
		label + ': ',
		E('strong', {}, [ common.names(list.slice(0, NAMES)) ]),
		(list.length > NAMES) ? ' ' + _('and %d more').format(list.length - NAMES) : ''
	]);
}

/* which packages did not come back; why, and what to do, is on the update page */
function incompleteContent(pk) {
	const res = pk.result || {}, failed = res.failed || [], hand = res.manual || [];
	const installs = failed.filter(function(f) { return f.action == 'install'; });
	const removals = failed.filter(function(f) { return f.action == 'remove'; });
	const conflicts = failed.filter(function(f) { return f.action == 'conflict'; });

	return [
		E('p', {}, E('strong', _('Your packages'))),
		installs.length ? namesLine(_('Not installed'), installs) : '',
		removals.length ? namesLine(_('Could not be removed again'), removals) : '',
		conflicts.length ? namesLine(_('Still installed, although your package list excludes them'), conflicts) : '',
		hand.length ? namesLine(_('Installed not from a repository (from a file or by a script), install them again by hand'), hand) : '',
		(!failed.length && !hand.length) ? E('p', _('Your packages could not be installed.')) : '',
		(failed.length || !hand.length) ? E('p', _('The reasons and the "Try again" button are on the update page.')) : ''
	];
}

function packagesContent(pk) {
	const active = (pk.state == 'pending' || pk.state == 'running');
	let text;

	if (pk.restarting)
		text = common.restartText({ packages: pk });
	else if (active && pk.phase == 'connecting')
		text = _('Checking the connection to the package repositories…');
	else if (pk.state == 'pending' && pk.next)
		text = _('The router installs your packages itself, once the internet and DNS work after the boot.');
	else if (pk.state == 'pending')
		text = _('Your packages are installed in a moment.');
	else
		text = _('Installing your packages…');

	return [
		E('p', {}, E('strong', _('Your packages'))),
		E('p', { 'class': 'spinning' }, pk.restarting ? E('strong', text) : text),
		active ? E('p', {}, E('strong', _('After installing your packages the router restarts once.'))) : ''
	];
}
/* END PACKAGES */

/*
 * The notice is a LuCI notification at the top of the Overview page. The Footstrap theme
 * switches pages without reloading and sweeps notifications away, and the Overview page
 * runs its includes before it is shown, so the notice is put back whenever it is missing
 * while the Overview page is open, until the user closes it for what it shows.
 */
let notice = null, noticeKey = null, closedKeys = {}, last = null, lastPackages = null, lastBuild = '';
let noticeWarning = false, restoreModal = null, waitingPath = null;

function onOverview() {
	const path = location.pathname.replace(/\/+$/, '');
	return path == L.url('admin/status/overview') || path == L.url().replace(/\/+$/, '');
}

/* the changes of every release since the installed one, folded */
function changes(st) {
	let total = 0;
	st.releases.forEach(function(r) { total += r.changes.length; });
	if (!total)
		return '';

	return E('details', { 'style': 'margin:.3em 0 .6em' }, [
		E('summary', { 'style': 'cursor:pointer' }, _('List of changes (%d)').format(total)),
		E('div', { 'style': 'margin-top:.4em' }, st.releases.map(function(r) {
			return E('div', {}, [
				(st.releases.length > 1) ? E('p', { 'style': 'margin:.4em 0 .1em' }, E('strong', r.tag)) : '',
				E('ul', { 'style': common.LIST_STYLE }, r.changes.map(function(c) {
					return E('li', c.subject);
				}))
			]);
		}))
	]);
}

function content(st, pk, name) {
	let waiting = false;
	let packages = '';
/* BEGIN PACKAGES */
	waiting = !!(pk && pk.state == 'waiting');
	packages = waiting
		? E('div', {}, [
			E('p', {}, E('strong', _('Your packages'))),
			...common.waitingParts(pk, refresh)
		])
		: (pk ? E('div', {}, incomplete(pk) ? incompleteContent(pk) : packagesContent(pk)) : '');
/* END PACKAGES */
	return [
/* BEGIN PACKAGES */
		packages,
/* END PACKAGES */
		st ? E('p', {}, E('strong', name
			? _('A new release of the %s build is available: %s.').format(name, st.latest.tag)
			: _('A new release of this build is available: %s.').format(st.latest.tag))) : '',
		(st && st.method == 'manual') ? E('p', _('It has to be installed manually: see the update page.')) : '',
		st ? changes(st) : '',
		/* the warning has its own buttons, and the update page would show the same */
		waiting ? '' : E('p', {}, E('a', { 'class': 'btn cbi-button cbi-button-action', 'href': L.url('admin/system/fwupdate') }, _('Open the update page')))
	];
}

function refresh() {
	return common.callStatus().then(function(d) {
		show(d);
	}, function() {});
}

function keyOf(st, pk) {
	const res = (pk && pk.result) || {};
	return JSON.stringify([ st ? [ st.latest.tag, st.method, st.releases ] : null,
		pk ? [ pk.state, pk.phase, pk.next, pk.attempts || 0, pk.tried || 0, pk.finished || 0, pk.restarting,
			(res.failed || []).length, (res.manual || []).length ] : null ]);
}

function update() {
	let st = last, pk = lastPackages;
	let warning = false;
/* BEGIN PACKAGES */
	/* packages that are missing or wait for the internet come first and alone; a new release is
	 * told about once that is closed */
	warning = !!(pk && (pk.state == 'waiting' || incomplete(pk)));
	if (warning && closedKeys[keyOf(null, pk)]) {
		pk = null;
		warning = false;
	}
	else if (warning) {
		st = null;
	}
/* END PACKAGES */

	const key = keyOf(st, pk);

	if ((!st && !pk) || !onOverview() || closedKeys[key]) {
		if (notice && notice.parentNode)
			notice.parentNode.removeChild(notice);
		notice = null;
		noticeKey = null;
		return;
	}

	if (notice && document.body.contains(notice) && warning == noticeWarning) {
		if (key != noticeKey)
			dom.content(notice.firstElementChild, content(st, pk, lastBuild));
	}
	else {
		if (notice && notice.parentNode)
			notice.parentNode.removeChild(notice);
		common.notificationStyle('fwupdate-notice');
		notice = ui.addNotification(null, content(st, pk, lastBuild), warning ? 'warning' : 'notice');
		notice.id = 'fwupdate-notice';
		noticeWarning = warning;
		const close = notice.lastElementChild.querySelector('button');
		if (close)
			close.addEventListener('click', function() {
				closedKeys[noticeKey] = true;
				/* for good, on every page load and in every browser */
/* BEGIN PACKAGES */
				if (incomplete(lastPackages))
					L.resolveDefault(common.callPackagesClose(), null);
/* END PACKAGES */
			});
	}
	noticeKey = key;
}

/* blocks the page while the packages come back after an update, as on the update page; a
 * failed status leaves the modal as it was */
function show(d) {
/* BEGIN PACKAGES */
	if (d) {
		if (!restoreModal)
			restoreModal = common.createRestoreModal(refresh);
		restoreModal.update(d);
	}
/* END PACKAGES */
	last = pending(d);
/* BEGIN PACKAGES */
	lastPackages = packagesNotice(d);
/* END PACKAGES */
	lastBuild = (d && d.build && d.build.name) || '';
	const path = onOverview() ? 'overview' : '';
	if (path != waitingPath) {
		waitingPath = path;
		closedKeys = {};
	}
	update();
	/* again once the page is shown and the theme has swept the old notifications */
	window.setTimeout(update, 300);
	window.setTimeout(update, 1500);
}

return baseclass.extend({
	title: _('Build updates'),

	load: function() {
		return L.resolveDefault(common.callStatus(), null);
	},

	/* called on every refresh of the Overview page; the include itself shows no section */
	render: function(d) {
		show(d);
		return null;
	}
});
