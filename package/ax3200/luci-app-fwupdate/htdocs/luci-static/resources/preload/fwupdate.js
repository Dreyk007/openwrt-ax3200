'use strict';
'require baseclass';
'require ui';
'require fwupdate.common as common';

/*
 * The warning while the restore of the packages waits for the internet, and the blocking modal
 * once it runs, on every LuCI page: LuCI auto-loads each /luci-static/resources/preload/*.js
 * class on every page (the same mechanism as luci-mod-battstatus). The update page and the
 * Overview show the warning and block themselves; everywhere else this shows the same box and
 * drives the same modal.
 */

let status = null, notice = null, noticeKey = null, closedKey = null, lastPath = null;
let timer = null, restoreModal = null, lastFetchedPath = null;

/* the login page loads preloads too, but has no session yet: no rpc, no session-expired modal */
function loginPage() {
	return !!document.querySelector('input[name=luci_username]');
}

function pagePath() {
	return (L.env.dispatchpath || []).join('/');
}

/* the update page and the Overview draw the warning and the modal themselves */
function ownPage() {
	const path = pagePath();
	return path == 'admin/ax3200/fwupdate' || path == 'admin/system/fwupdate' ||
		path == 'admin/status/overview' || path == 'admin/status';
}

function waitingPackage() {
	const pk = status && !status.off && status.packages;
	return (pk && pk.state == 'waiting') ? pk : null;
}

/* a restore that needs the page blocked or watched: pending, running, waiting or restarting */
function activeRestore(d) {
	const pk = d && !d.off && d.packages;
	if (!pk)
		return false;
	return pk.state == 'pending' || pk.state == 'waiting' || pk.state == 'running' ||
		common.rebootPending(d);
}

function keyOf(pk) {
	return [ pagePath(), pk.attempts || 0, pk.tried || 0, pk.next || 0, pk.phase || '', pk.state || '' ].join(':');
}

function removeNotice() {
	if (notice && notice.parentNode)
		notice.parentNode.removeChild(notice);
	notice = null;
	noticeKey = null;
}

function stopPolling() {
	if (timer) {
		window.clearTimeout(timer);
		timer = null;
	}
}

function schedulePoll() {
	stopPolling();
	timer = window.setTimeout(refresh, 5000);
}

/* status now, then every 5 s only while a restore is going on (and not on our own pages) */
function refresh() {
	stopPolling();
	if (loginPage())
		return Promise.resolve();
	lastFetchedPath = pagePath();
	return common.callStatus().then(apply, function() {
		if (activeRestore(status) && !ownPage())
			schedulePoll();
	});
}

function apply(d) {
	status = d;
	const own = ownPage();
	if (own) {
		if (restoreModal)
			restoreModal.update(null);
	}
	else {
		if (!restoreModal)
			restoreModal = common.createRestoreModal(refresh);
		restoreModal.update(d);
	}
	sync();
	if (activeRestore(d) && !own)
		schedulePoll();
	else
		stopPolling();
}

function sync() {
	const pk = waitingPackage();
	const path = pagePath();
	if (path != lastPath) {
		lastPath = path;
		closedKey = null;
		noticeKey = null;
	}
	if (!pk || ownPage()) {
		removeNotice();
		return;
	}
	const key = keyOf(pk);
	if (closedKey == key) {
		removeNotice();
		return;
	}
	if (notice && !document.body.contains(notice))
		notice = null;
	if (notice && key == noticeKey)
		return;
	removeNotice();
	const parts = common.waitingParts(pk, refresh);
	if (!parts)
		return;
	actionStyle();
	notice = ui.addNotification(null, [
		E('p', {}, E('strong', _('Your packages after the update'))),
		...parts
	], 'warning');
	notice.id = 'fwupdate-global-warning';
	noticeKey = key;
	const dismiss = notice.lastElementChild.querySelector('button');
	if (dismiss)
		dismiss.addEventListener('click', function() { closedKey = noticeKey; });
}

function syncLater() {
	window.setTimeout(sync, 50);
}

/* a new page: read the status once (Footstrap swaps pages without a reload) */
function pageChanged() {
	if (pagePath() != lastFetchedPath)
		refresh();
	else
		syncLater();
}

/* Footstrap swaps pages without a reload and sweeps notifications away: give the button of the
 * warning the look of its action buttons, and put the warning back when the page changes. */
function actionStyle() {
	if (document.getElementById('fwupdate-global-style'))
		return;
	const probe = E('button', { 'class': 'btn cbi-button cbi-button-action', 'style': 'position:absolute; visibility:hidden' });
	(document.querySelector('#maincontent') || document.body).appendChild(probe);
	const c = getComputedStyle(probe);
	const css = '#fwupdate-global-warning .cbi-button-action { background:%s; background-image:%s; color:%s; border-color:%s; text-decoration:none }'
		.format(c.backgroundColor, c.backgroundImage, c.color, c.borderColor) +
		' #fwupdate-global-warning .cbi-button-action:hover { filter:brightness(1.12) }';
	probe.parentNode.removeChild(probe);
	document.head.appendChild(E('style', { 'id': 'fwupdate-global-style' }, css));
}

return baseclass.extend({
	__init__() {
		if (loginPage())
			return;
		const main = document.getElementById('maincontent');
		if (main)
			new MutationObserver(pageChanged).observe(main, { childList: true });
		if (document.body)
			new MutationObserver(pageChanged).observe(document.body, { attributes: true, attributeFilter: [ 'data-page' ] });
		document.addEventListener('luci-loaded', pageChanged);
		refresh();
	}
});
