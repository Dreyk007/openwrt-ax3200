'use strict';
'require dom';
'require baseclass';
'require ui';
'require fwupdate.common as common';

/* The parts of *Keep my packages* on the update page: the counters, the "Keep my packages"
 * checkbox with its folded list, the confirm dialog's package lines and the section that shows
 * the restore after the update. The page loads this module only when build.json has
 * features.packages. */

/* a list of packages: on one line while it is short, folded with its count when it is long */
const SHORT_LIST = 6;

function packageList(label, list, extra) {
	const text = common.names(list) + (extra ? ' ' + extra : '');
	if (list.length <= SHORT_LIST)
		return E('p', label + ': ' + text);
	return E('details', { 'style': 'margin:.4em 0' }, [
		E('summary', { 'style': 'cursor:pointer' }, label + ' (' + list.length + ')'),
		E('p', { 'style': 'margin:.3em 0 0 1.2em' }, text)
	]);
}

/* packages with the reason why they did not work out, folded the same way */
function reasonList(label, list) {
	const items = E('ul', { 'style': common.LIST_STYLE + '; margin-bottom:.5em' }, list.map(function(f) {
		return E('li', f.name + ' — ' + packageReason(f));
	}));
	if (list.length <= SHORT_LIST)
		return E('div', {}, [ E('p', label + ':'), items ]);
	return E('details', { 'style': 'margin:.4em 0' }, [
		E('summary', { 'style': 'cursor:pointer' }, label + ' (' + list.length + ')'),
		items
	]);
}

function packageReason(f) {
	switch (f.reason) {
	case 'not_found': return _('not in the package repositories');
	case 'conflict': return _('conflicts with the firmware');
	case 'space': return _('not enough space');
	case 'untrusted': return _('the key of its repository is missing');
	case 'network': return _('no connection');
	case 'replacement': return _('kept, because its replacement was not installed');
	case 'shared': return _('kept, because its replacement could not be reinstalled');
	case 'invalid': return _('not a valid package name');
	case 'skipped': return _('kept, because not every package could be installed');
	default: return (f.action == 'remove') ? _('could not be removed') : _('could not be installed');
	}
}

/* after installing the packages the router restarts once, so that they start as after a boot */
function rebootNote() {
	return E('p', {}, E('strong', _('After installing your packages the router restarts once.')));
}

/* the number of the user's package changes, and those that come back without the user */
function count(v) {
	return v.pkgs.added.length + v.pkgs.removed.length;
}

function manual(v) {
	return v.pkgs.added.filter(function(p) { return p.source == 'file'; });
}

/* the "Keep my packages (N)" checkbox, part of the view's button row */
function keepInput(v, allowed) {
	return E('input', {
		'type': 'checkbox',
		'checked': (allowed && v.keepPackages) ? '' : null,
		'disabled': allowed ? null : '',
		'change': L.bind(function(ev) { v.keepPackages = ev.target.checked; v.renderRelease(); }, v)
	});
}

/* what "Keep my packages" brings back, folded */
function details(v) {
	const again = v.pkgs.added.filter(function(p) { return p.source != 'file'; });
	const hand = manual(v);

	return E('details', { 'style': 'margin:-.4em 0 1em' }, [
		E('summary', { 'style': 'cursor:pointer' }, _('What is kept')),
		E('div', { 'style': 'margin-top:.4em' }, [
			again.length ? packageList(_('Installed again after the update'), again) : '',
			v.pkgs.removed.length ? packageList(_('Firmware packages you removed will be removed again'), v.pkgs.removed) : '',
			hand.length ? packageList(_('Installed not from a repository (from a file or by a script), to be installed again by hand'), hand) : '',
			(again.length || v.pkgs.removed.length) ? rebootNote() : ''
		])
	]);
}

/* the packages of a restore that has not finished, as the restore section lists them */
function notBack(v) {
	const pk = v.data.packages || {};
	/* a pending or waiting restore: the added names of the saved list, as status passes them */
	if (pk.state == 'pending' || pk.state == 'waiting')
		return pk.saved || [];
	const res = pk.result;
	if (res) {
		const failed = (res.failed || []).filter(function(f) { return f.action == 'install'; });
		return failed.map(function(f) { return f.name; })
			.concat((res.manual || []).map(function(p) { return p.name; }));
	}
	return [];
}

/* the package lines of the confirm dialog */
function confirmExtras(v, packages) {
	if (!packages)
		return [];
	const hand = manual(v);
	return [
		E('p', _('Once the router is online after the update, it installs your packages again.')),
		hand.length ? packageList(_('Packages installed not from a repository (from a file or by a script) are not installed again'), hand) : '',
		(v.pkgs.added.length > hand.length || v.pkgs.removed.length) ? rebootNote() : ''
	];
}

/* the package points of the rollback confirm dialog's list */
function rollbackExtras(v, packages) {
	if (!packages)
		return [];
	const hand = manual(v);
	const points = [];
	if (v.pkgs.added.length > hand.length || v.pkgs.removed.length)
		points.push(_('Once the router is online, it installs your packages again and then restarts once more.'));
	if (hand.length)
		points.push(packageList(_('Packages installed not from a repository (from a file or by a script) are not installed again'), hand));
	return points;
}

/* a row of buttons */
function buttonRow(buttons) {
	return E('div', { 'style': 'display:flex; flex-wrap:wrap; gap:.6em 1em; margin:1em 0 .4em' }, buttons);
}

/* the output of apk, folded */
function detailsText(text) {
	return E('details', { 'style': 'margin:.4em 0' }, [
		E('summary', { 'style': 'cursor:pointer' }, _('Details')),
		E('pre', { 'style': 'white-space:pre-wrap; overflow-wrap:anywhere' }, text)
	]);
}

/* what the restore did: one line per kind */
function doneLines(res) {
	const lines = [];
	if (res.installed && res.installed.length)
		lines.push(packageList(_('Installed again'), res.installed, res.deps ? _('(and %d packages they need)').format(res.deps) : ''));
	if (res.replaced && res.replaced.length)
		lines.push(packageList(_('Replaced'), res.replaced.map(function(r) { return r.name + ' → ' + r.by; })));
	if (res.removed && res.removed.length)
		lines.push(packageList(_('Firmware packages you removed are removed again'), res.removed));
	if (res.disabled && res.disabled.length)
		lines.push(packageList(_('Services switched off again'), res.disabled));
	if (res.changed && res.changed.length)
		lines.push(E('p', _('The packages changed these settings files: %s. Their earlier versions are in %s.')
			.format(res.changed.join(', '), '/etc/fwupdate/config-before')));
	return lines;
}

function doneFolded(res) {
	const lines = doneLines(res);
	return lines.length ? E('details', { 'style': 'margin:.4em 0' }, [
		E('summary', { 'style': 'cursor:pointer' }, _('What was installed and changed')),
		E('div', { 'style': 'margin:.3em 0 .6em 1.2em' }, lines)
	]) : '';
}

/* what the restore left for the user: not installed, not removed, to be installed by hand */
function leftLines(res) {
	const failed = res.failed || [], hand = res.manual || [];
	const installs = failed.filter(function(f) { return f.action == 'install'; });
	const removals = failed.filter(function(f) { return f.action == 'remove'; });
	const conflicts = failed.filter(function(f) { return f.action == 'conflict'; });
	return [
		installs.length ? reasonList(_('Not installed'), installs) : '',
		removals.length ? reasonList(_('Could not be removed again'), removals) : '',
		conflicts.length ? packageList(_('Still installed, although your package list excludes them'), conflicts.map(function(f) { return f.name; })) : '',
		hand.length ? packageList(_('Installed not from a repository (from a file or by a script), install them again by hand'), hand) : ''
	];
}

/*
 * The result of a restore that has ended. When something is left for the user, that comes first,
 * in a yellow box with the buttons, and what went well is folded below it.
 */
function renderResult(v, pk, button) {
	const res = pk.result || {};
	const failed = res.failed || [], hand = res.manual || [];
	const installs = failed.filter(function(f) { return f.action == 'install'; });
	const messages = failed.filter(function(f) { return f.message; });
	const again = (pk.state == 'failed' || failed.length || !pk.result);
	const problem = (again || hand.length);
	const items = [];

	const title = E('p', {}, E('strong', (pk.state == 'failed')
		? (installs.length || !failed.length ? _('Your packages could not be installed.') : _('Some firmware packages you removed are still installed.'))
		: installs.length ? _('Some of your packages could not be installed.')
		: failed.length ? _('Some firmware packages you removed are still installed.')
		: hand.length ? _('Your packages are installed again, except those installed not from a repository.')
		: _('Your packages are installed again.')));
	/* trying again only helps with what apk refused, not with packages from a file */
	const buttons = buttonRow([
		again ? button(_('Try again'), common.callPackagesRetry, true) : '',
		button(_('Hide'), common.callPackagesDismiss)
	]);

	if (problem)
		items.push(E('div', { 'class': 'alert-message warning' }, [
			title,
			...leftLines(res),
			installs.length
				? E('p', _('"Try again" installs the missing packages once more, e.g. after they appear in the repositories or space is freed.')) : '',
			buttons
		]), doneFolded(res));
	else
		items.push(title, ...doneLines(res));

	if (messages.length)
		items.push(detailsText(messages.map(function(f) { return f.name + ':\n' + f.message; }).join('\n\n')));
	if (common.rebootPending(v.data))
		items.push(E('p', { 'class': 'spinning' }, E('strong', common.restartText(v.data))));
	else if (pk.reboot && (pk.state == 'done' || pk.state == 'partial'))
		items.push(E('p', _('The router restarted after installing the packages.')));
	if (!problem)
		items.push(buttons);
	return items;
}

/* the packages of a restore that was put off; an older image does not name them */
function savedLines(pk) {
	const saved = pk.saved || [], hand = pk.saved_hand || [], removed = pk.saved_removed || [];
	const again = saved.filter(function(n) { return hand.indexOf(n) < 0; });
	return [
		again.length ? packageList(_('Waiting to be installed'), again) : '',
		removed.length ? packageList(_('Firmware packages you removed will be removed again'), removed) : '',
		hand.length ? packageList(_('Installed not from a repository (from a file or by a script), to be installed again by hand'), hand) : ''
	];
}

/* giving up a restore that was put off deletes the list of the packages: ask first */
function askGiveUp(v) {
	ui.showModal(_('Do not install your packages?'), [
		E('p', _('The router forgets the list of your packages. You can then only install them by hand: System -> Software.')),
		common.dialogButtons([
			E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Back')),
			E('button', {
				'class': 'btn cbi-button cbi-button-negative',
				'click': ui.createHandlerFn(v, function() {
					return common.callPackagesDismiss().then(L.bind(function() {
						ui.hideModal();
						return this.pollStatus();
					}, this));
				})
			}, _('Cancel the installation'))
		])
	]);
}

/* the section of the update page: what happens and happened to the user's packages */
function render(v) {
	const pk = v.data.packages;
	const items = [ E('h3', _('Your packages')) ];
	const button = function(title, fn, action) {
		return E('button', {
			'class': 'btn cbi-button' + (action ? ' cbi-button-action' : ''),
			'click': ui.createHandlerFn(v, function() { return fn().then(L.bind(v.pollStatus, v)); })
		}, title);
	};

	switch (pk.state) {
	case 'pending':
		if (pk.phase == 'connecting')
			items.push(E('p', { 'class': 'spinning' }, _('Checking the connection to the package repositories…')));
		else if (pk.next)
			items.push(E('p', { 'class': 'spinning' }, _('The router installs your packages itself, once the internet and DNS work after the boot.')));
		else
			items.push(E('p', { 'class': 'spinning' }, _('Your packages are installed in a moment.')));
		items.push(rebootNote(), buttonRow([ button(_('Install later'), common.callPackagesCancel) ]));
		break;
	case 'running':
		items.push(E('p', { 'class': 'spinning' }, _('Installing your packages…')), rebootNote());
		return items;
	case 'waiting':
		/* no modal while the internet is missing: the warning box with the attempts and the
		 * buttons; the modal blocks again as soon as the restore runs */
		items.push(common.waitingBox(pk, L.bind(v.pollStatus, v)));
		break;
	case 'cancelled':
		items.push(E('p', _('You have put off installing your packages.')), ...savedLines(pk), buttonRow([
			button(_('Install now'), common.callPackagesRetry, true),
			E('button', { 'class': 'btn cbi-button', 'click': L.bind(askGiveUp, null, v) }, _('Cancel the installation'))
		]));
		break;
	default:
		items.push(...renderResult(v, pk, button));
	}

	/* a further try that has not run yet: what the one before it left */
	if (pk.result && (pk.state in { pending: 1, waiting: 1, cancelled: 1 }))
		items.push(...leftLines(pk.result), doneFolded(pk.result));
	if (pk.error)
		items.push(detailsText(pk.error));

	return items;
}

/* LuCI takes a module's factory for a class and hands out an instance with these
 * members; they all work on the closures declared above. */
return baseclass.extend({
	count, manual, keepInput, details, notBack,
	confirmExtras, rollbackExtras, render, packageList, reasonList,
	packageReason, rebootNote
});
