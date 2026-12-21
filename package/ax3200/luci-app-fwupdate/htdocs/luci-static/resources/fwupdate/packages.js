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
	const items = E('ul', { 'style': common.LIST_STYLE }, list.map(function(f) {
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
		const failed = (res.failed || []).filter(function(f) { return f.action != 'remove'; });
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

/* the package lines of the rollback confirm dialog */
function rollbackExtras(v, packages) {
	if (!packages)
		return [];
	const hand = manual(v);
	return [
		E('p', _('Once the router is online after the rollback, it installs your packages again.')),
		hand.length ? packageList(_('Packages installed not from a repository (from a file or by a script) are not installed again'), hand) : '',
		(v.pkgs.added.length > hand.length || v.pkgs.removed.length) ? rebootNote() : ''
	];
}

/* the section under the page: what happened to the user's packages after the update */
function render(v) {
	const d = v.data, pk = d.packages;
	const res = pk.result;
	const items = [ E('h3', _('Your packages after the update')) ];
	const button = L.bind(function(title, fn, action) {
		return E('button', {
			'class': 'btn cbi-button' + (action ? ' cbi-button-action' : ''),
			'click': ui.createHandlerFn(v, function() { return fn().then(L.bind(v.pollStatus, v)); })
		}, title);
	}, v);
	let buttons = [];

	switch (pk.state) {
	case 'pending':
		if (pk.phase == 'connecting')
			items.push(E('p', { 'class': 'spinning' }, _('Checking the connection to the package repositories…')));
		else if (pk.next)
			items.push(E('p', _('The router starts installing your packages at about %s, once the internet and DNS work after the boot.').format(common.fmtClock(pk.next))));
		else
			items.push(E('p', { 'class': 'spinning' }, _('Your packages are installed in a moment.')));
		items.push(rebootNote());
		buttons = [ button(_('Cancel'), common.callPackagesCancel) ];
		break;
	case 'running':
		items.push(E('p', { 'class': 'spinning' }, _('Installing your packages…')), rebootNote());
		break;
	case 'waiting': {
		/* no modal while the internet is missing: the warning box with the attempts and the
		 * buttons; the modal blocks again as soon as the restore runs */
		const box = common.waitingBox(pk, L.bind(v.pollStatus, v));
		if (box)
			items.push(box);
		break;
	}
	case 'cancelled':
		items.push(E('p', _('You cancelled installing your packages.')));
		buttons = [ button(_('Try again'), common.callPackagesRetry, true), button(_('Hide'), common.callPackagesDismiss) ];
		break;
	default: {
		const failed = (res && res.failed) || [], hand = (res && res.manual) || [];
		items.push(E('p', {}, E('strong', (pk.state == 'failed') ? _('Your packages could not be installed.')
			: failed.length ? _('Some of your packages could not be installed.')
			: hand.length ? _('Your packages are installed again, except those installed not from a repository.')
			: _('Your packages are installed again.'))));
		/* trying again only helps with what apk refused, not with packages from a file */
		buttons = (failed.length || !res) ? [ button(_('Try again'), common.callPackagesRetry, true), button(_('Hide'), common.callPackagesDismiss) ]
			: [ button(_('Hide'), common.callPackagesDismiss) ];
	}
	}

	if (res && pk.state != 'running') {
		const failed = res.failed || [];
		const installs = failed.filter(function(f) { return f.action != 'remove'; });
		const removals = failed.filter(function(f) { return f.action == 'remove'; });

		if (res.installed && res.installed.length)
			items.push(packageList(_('Installed again'), res.installed, res.deps ? _('(and %d packages they need)').format(res.deps) : ''));
		if (res.replaced && res.replaced.length)
			items.push(packageList(_('Replaced'), res.replaced.map(function(r) { return r.name + ' → ' + r.by; })));
		if (res.removed && res.removed.length)
			items.push(packageList(_('Firmware packages you removed are removed again'), res.removed));
		if (res.disabled && res.disabled.length)
			items.push(packageList(_('Services switched off again'), res.disabled));
		if (installs.length)
			items.push(reasonList(_('Not installed'), installs));
		if (removals.length)
			items.push(reasonList(_('Could not be removed again'), removals));
		if (res.manual && res.manual.length)
			items.push(packageList(_('Installed not from a repository (from a file or by a script), install them again by hand'), res.manual));
		if (res.changed && res.changed.length)
			items.push(E('p', _('The packages changed these settings files: %s. Their earlier versions are in %s.')
				.format(res.changed.join(', '), '/etc/fwupdate/config-before')));
		if (installs.length)
			items.push(E('p', _('"Try again" installs the missing packages once more, e.g. after they appear in the repositories or space is freed.')));
		const messages = failed.filter(function(f) { return f.message; });
		if (messages.length)
			items.push(E('details', {}, [
				E('summary', { 'style': 'cursor:pointer' }, _('Details')),
				E('pre', { 'style': 'white-space:pre-wrap; overflow-wrap:anywhere' }, messages.map(function(f) { return f.name + ':\n' + f.message; }).join('\n\n'))
			]));
	}
	if (common.rebootPending(v.data))
		items.push(E('p', { 'class': 'spinning' }, E('strong', _('Your packages are installed. The router restarts now.'))));
	else if (pk.reboot && (pk.state == 'done' || pk.state == 'partial'))
		items.push(E('p', _('The router restarted after installing the packages.')));
	if (pk.error && pk.state != 'running')
		items.push(E('details', {}, [ E('summary', { 'style': 'cursor:pointer' }, _('Details')), E('pre', { 'style': 'white-space:pre-wrap; overflow-wrap:anywhere' }, pk.error) ]));

	if (buttons.length)
		items.push(E('div', { 'style': 'display:flex; flex-wrap:wrap; gap:.6em 1em; margin:1em 0' }, buttons));

	return items;
}

/* LuCI takes a module's factory for a class and hands out an instance with these
 * members; they all work on the closures declared above. */
return baseclass.extend({
	count, manual, keepInput, details, notBack,
	confirmExtras, rollbackExtras, render, packageList, reasonList,
	packageReason, rebootNote
});
