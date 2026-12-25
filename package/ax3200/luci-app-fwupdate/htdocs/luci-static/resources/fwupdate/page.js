'use strict';
'require baseclass';
'require rpc';
'require ui';
'require poll';
'require form';
'require dom';
'require fwupdate.common as common';

/* The update page of this build as a module: the loader view calls its load() and render().
 * What it shares with the Overview notice is in fwupdate/common.js; the parts of *Keep my
 * packages* are in fwupdate/packages.js, loaded only when build.json has features.packages. */

const MODULE_CHECKBOX_ID = 'widget.cbid.fwupdate.settings._module';
const MODULE_SWITCH_ID = 'fwupdate-module-switch';
/* sessionStorage: the updater package this browser tab has already opened the page again for */
const RELOADED_KEY = 'fwupdate-page-reloaded';

/* what turning the module off means; while it is off, what is the case now */
function switchDescription(off) {
	return off
		? _('Off: the router does not look for releases of this build, downloads nothing and runs none of the update code. The firmware can then be updated only by hand.')
		: _('If you turn it off, the router does not look for releases of this build, downloads nothing and runs none of the update code. The firmware can then be updated only by hand.');
}

return baseclass.extend({
	/* a check first, unless the last one is fresh: the status then already says that it runs */
	load: function() {
		return L.resolveDefault(common.callCheck(common.CHECK_AGE), null)
			.then(L.bind(function() {
				return common.callStatus();
			}, this))
			.then(L.bind(function(status) {
				this.data = status || {};
/* BEGIN PACKAGES */
				if (common.feature(status, 'packages'))
					return this.fw_require('packages').then(L.bind(function(p) {
						this.packages = p;
						return L.resolveDefault(common.callPackages(), null);
					}, this)).then(L.bind(function(list) {
						this.pkgs = (list && list.added) ? list : { added: [], removed: [] };
					}, this));
/* END PACKAGES */
				return null;
			}, this));
	},

	render: function() {
		const name = (this.data.build && this.data.build.name) || '';
		this.keep = true;
		this.keepPackages = true;

		if (this.data.off)
			return this.renderOff(name);

		const m = new form.Map('fwupdate');
		const s = m.section(form.NamedSection, 'settings', 'settings', _('Settings'));
		let o;

		o = s.option(form.Flag, 'enabled', _('Check for updates automatically'),
			_('After every start of the router and then at the interval below. Nothing is installed without you.'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.ListValue, 'interval', _('Interval'));
		o.value('24', _('once a day'));
		o.value('168', _('once a week'));
		o.value('720', _('once a month'));
		o.default = '24';
		o.depends('enabled', '1');

		o = s.option(form.Flag, 'notify', _('Notice on the Overview page'),
			_('Shows a notice on the Overview page when a new release is out.'));
		o.default = '1';
		o.rmempty = false;

		return m.render().then(L.bind(function(mapNode) {
			this.root = E('div', { 'class': 'cbi-map' }, [
				E('h2', name ? _('%s build updates').format(name) : _('Build updates')),
				E('div', { 'class': 'cbi-map-descr' },
					_('New releases of this build are published on GitHub. The router looks for them and can install them from this page.')),
				E('div', { 'id': 'fwupdate-support' }),
				E('div', { 'id': 'fwupdate-asu' }),
				E('div', { 'class': 'cbi-section' }, [ E('h3', _('Installed firmware')), E('div', { 'id': 'fwupdate-installed' }) ]),
/* BEGIN PACKAGES */
				E('div', { 'class': 'cbi-section', 'id': 'fwupdate-packages' }),
/* END PACKAGES */
				E('div', { 'class': 'cbi-section', 'id': 'fwupdate-release' }),
				/* apart from the settings: it acts at once, they wait for "Save & Apply" */
				E('div', { 'class': 'cbi-section' }, this.switchRow()),
				mapNode
			]);
			/* settings that were changed here and not saved yet: see openNewerPage() */
			[ 'widget-change', 'change', 'input' ].forEach(L.bind(function(name) {
				mapNode.addEventListener(name, L.bind(function() { this.edited = true; }, this));
			}, this));
/* BEGIN PACKAGES */
			this.restoreModal = common.createRestoreModal(L.bind(this.pollStatus, this));
/* END PACKAGES */
			this.refresh();
			poll.add(L.bind(this.pollStatus, this), 5);
			return this.root;
		}, this));
	},

	node: function(id) {
		return this.root.querySelector('#' + id);
	},

	refresh: function() {
/* BEGIN PACKAGES */
		/* blocks while the packages come back, and waits for the restart after them */
		if (this.restoreModal)
			this.restoreModal.update(this.data);
/* END PACKAGES */
		this.renderSupport();
		this.renderAsu();
		this.renderInstalled();
/* BEGIN PACKAGES */
		this.renderPackages();
/* END PACKAGES */
		this.renderRelease();
		this.resumeRollback();
	},

	/* A page opened again, reloaded or kept in a second browser finds a rollback download or a
	 * ready rollback image that is still on the router: show its progress or confirm dialog. */
	resumeRollback: function() {
		const d = this.data, dl = d && d.download;
		if (!dl || !dl.rollback || d.off) {
			this.rbModalKey = null;
			return;
		}
		const downloading = (dl.state == 'downloading' || dl.state == 'verifying');
		if (!downloading && dl.state != 'ready') {
			this.rbModalKey = null;
			return;
		}
		if (this.rbModalKey)
			return;
		this.rbModalKey = 'open';
		if (dl.state == 'ready')
			this.showRollbackConfirm(d, dl.tag, true);
		else
			this.showDownload({ rollbackTag: dl.tag });
	},

	/* drawn again only for a new link, so that the button is not replaced under the pointer */
	renderSupport: function() {
		const node = this.node('fwupdate-support');
		const url = this.data.support || '';
		if (!node || node.getAttribute('data-url') === url)
			return;
		node.setAttribute('data-url', url);
		dom.content(node, common.supportLine(url) || null);
	},

	/* the page while the module is off: no form, only the switch row and how to update by hand */
	renderOff: function(name) {
		this.root = E('div', { 'class': 'cbi-map' }, [
			E('h2', name ? _('%s build updates').format(name) : _('Build updates')),
			E('div', { 'class': 'cbi-map-descr' },
				_('New releases of this build are published on GitHub. The router looks for them and can install them from this page.')),
			E('div', { 'id': 'fwupdate-support' }),
			E('div', { 'class': 'cbi-section' }, this.switchRow()),
			E('div', { 'class': 'alert-message' }, E('p', {}, [
				_('Build updates are off. You can update the firmware by hand:'), ' ',
				E('a', { 'href': L.url('admin/system/flash') }, _('System -> Backup / Flash Firmware')),
				'.'
			]))
		]);
		this.renderSupport();
		poll.add(L.bind(this.pollStatus, this), 5);
		return this.root;
	},

	switchRow: function() {
		return E('div', { 'class': 'cbi-value' }, [
			E('label', { 'class': 'cbi-value-title', 'for': MODULE_CHECKBOX_ID }, _('Build updates')),
			E('div', { 'class': 'cbi-value-field' }, [
				this.moduleCheckbox(),
				E('div', { 'class': 'cbi-value-description' }, switchDescription(this.data.off))
			])
		]);
	},

	moduleCheckbox: function() {
		const box = new ui.Checkbox(this.data.off ? '0' : '1', { id: MODULE_SWITCH_ID });
		const node = box.render();
		const input = node.querySelector('input[type="checkbox"]');
		const label = node.querySelector('label[for]');
		input.id = MODULE_CHECKBOX_ID;
		if (label)
			label.setAttribute('for', MODULE_CHECKBOX_ID);
		input.addEventListener('change', ui.createHandlerFn(this, 'handleSwitch'));
		this.switchBox = input;
		return node;
	},

	handleSwitch: function(ev) {
		const box = ev.target;
		if (box.checked)
			return this.switchOn(box);
		return this.askTurnOff();
	},

	switchOn: function(box) {
		return common.callModule(true).then(L.bind(function(res) {
			if (res && res.result == 'ok')
				return window.location.reload();
			box.checked = false;
			return this.showError(_('The switch could not be changed. Try again.'));
		}, this));
	},

	setSwitchChecked: function(on) {
		if (this.switchBox)
			this.switchBox.checked = on;
	},

	askTurnOff: function() {
/* BEGIN PACKAGES */
		const pk = this.data.packages;
		const notFinished = !!(pk && (pk.state == 'pending' || pk.state == 'waiting' || pk.state == 'failed' || pk.state == 'partial'));
		const missing = (notFinished && this.packages) ? this.packages.notBack(this) : [];
/* END PACKAGES */
		ui.showModal(_('Turn off build updates?'), [
			E('p', _('The build updates module is turned off completely: the router does not look for new releases.')),
/* BEGIN PACKAGES */
			(notFinished && missing.length) ? E('div', { 'class': 'alert-message warning' },
				E('p', _('Not all of your packages have been installed again: %s. Turning off stops this; install them by hand afterwards.').format(missing.join(', ')))) : '',
/* END PACKAGES */
			common.dialogButtons([
				E('button', { 'class': 'btn', 'click': ui.createHandlerFn(this, 'switchOffCancel') }, _('Cancel')),
				E('button', { 'class': 'btn cbi-button cbi-button-negative', 'click': ui.createHandlerFn(this, 'doTurnOff') }, _('Turn off'))
			])
		]);
	},

	switchOffCancel: function() {
		ui.hideModal();
		this.setSwitchChecked(true);
	},

	doTurnOff: function() {
		return common.callModule(false).then(L.bind(function(res) {
			if (res && res.result == 'ok')
				return window.location.reload();
			ui.hideModal();
			this.setSwitchChecked(true);
			if (res && res.error == 'busy')
				return this.showBusy();
			return this.showError(_('The switch could not be changed. Try again.'));
		}, this));
	},

	showBusy: function() {
		ui.showModal(_('Build updates'), [
			E('p', common.feature(this.data, 'packages')
				? _('A check, a download or the installation of your packages is running. Try again when it has finished.')
				: _('A check or a download is running. Try again when it has finished.')),
			E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Close')))
		]);
	},

	/* An updater package that came in while the page was open brings its own page code: open the
	 * page again to run it. Only while nothing would be lost: no dialog, check, download or
	 * restore, nothing changed on the page and not saved. Once per package, as the built-in page also
	 * runs when the package's own one fails to load. */
	openNewerPage: function(data) {
		const active = data.updater && data.updater.active;
		const dl = data.download, pk = data.packages;
		if (!active || active == this.__fwtag || data.off || data.checking || this.edited ||
		    !this.keep || !this.keepPackages ||
		    (dl && dl.state == 'downloading') ||
		    (pk && (pk.state == 'pending' || pk.state == 'waiting' || pk.state == 'running')) ||
		    document.body.classList.contains('modal-overlay-active'))
			return false;
		try {
			if (window.sessionStorage.getItem(RELOADED_KEY) == active)
				return false;
			window.sessionStorage.setItem(RELOADED_KEY, active);
		}
		catch (e) {
			return false;
		}
		window.location.reload();
		return true;
	},

	/* redraw only on a change, so that a button is not replaced under the pointer */
	pollStatus: function() {
		return common.callStatus().then(L.bind(function(data) {
			if (this.openNewerPage(data))
				return;
			if (JSON.stringify(data) == JSON.stringify(this.data))
				return;
			if (!!data.off != !!this.data.off) {
				window.location.reload();
				return;
			}
			if (data.off)
				return;
			this.data = data;
			this.refresh();
		}, this)).catch(function() {});
	},

	renderAsu: function() {
		const d = this.data;
		dom.content(this.node('fwupdate-asu'), d.asu ? E('div', { 'class': 'alert-message warning' }, [
			E('p', _('Attended Sysupgrade is installed. It offers official OpenWrt firmware, which does not include the changes of this build. Update this build on this page.')),
			d.asu_alerts ? E('button', {
				'class': 'btn cbi-button',
				'click': ui.createHandlerFn(this, function() {
					return common.callAsuOff().then(L.bind(this.pollStatus, this));
				})
			}, _('Turn off its update notices')) : ''
		]) : null);
	},

	renderInstalled: function() {
		const d = this.data, st = d.status, inst = d.installed;
		const row = function(title, value) {
			return E('tr', { 'class': 'tr' }, [ E('td', { 'class': 'td left', 'width': '33%' }, title), E('td', { 'class': 'td left' }, value) ]);
		};
		let last = _('not yet');

		if (d.checking)
			last = _('checking…');
		else if (st && st.checked)
			last = common.fmtTime(st.checked) + (st.error ? ' · ' + _('failed: %s').format(common.checkError(st.error)) : '');

		const releases = this.rollbackReleases();
		const canRollback = releases.length && common.feature(d, 'self_update');
		dom.content(this.node('fwupdate-installed'), [
			E('table', { 'class': 'table' }, [
				row(_('Release'), inst.release || _('local build')),
				row(_('Last check'), last),
				(st && st.error && st.success) ? row(_('Last successful check'), common.fmtTime(st.success)) : ''
			]),
			E('div', { 'style': 'display:flex; flex-wrap:wrap; align-items:center; gap:.6em 1em; margin:1em 0' }, [
				E('button', {
					'class': 'btn cbi-button',
					'disabled': d.checking ? '' : null,
					'click': ui.createHandlerFn(this, 'handleCheck')
				}, _('Check now')),
				canRollback ? E('button', {
					'class': 'btn cbi-button',
					'disabled': d.checking ? '' : null,
					'click': ui.createHandlerFn(this, 'handleRollbackList')
				}, _('Roll back to an earlier version…')) : ''
			])
		]);
	},

	rollbackReleases: function() {
		const rb = this.data.status && this.data.status.rollback;
		return (rb && rb.releases) || [];
	},

	handleRollbackList: function() {
		const releases = this.rollbackReleases();
		if (!releases.length)
			return;
		let packages = false;
/* BEGIN PACKAGES */
		packages = !!(this.packages && this.packages.count(this) > 0);
/* END PACKAGES */
		ui.showModal(_('Roll back to an earlier version'), [
			E('p', packages ? _('The settings are kept, and the router installs your packages again.') : _('The settings are kept.')),
			E('div', { 'style': 'max-height:60vh; overflow:auto; margin-bottom:1em' }, releases.map(L.bind(function(r, i) {
				return E('div', { 'style': 'display:flex; align-items:center; justify-content:space-between; gap:1em; padding:.55em 0' +
					(i ? '; border-top:1px solid var(--border-color-medium, #ddd)' : '') }, [
					E('div', {}, [
						E('strong', r.tag), E('br'),
						E('small', {}, [
							common.fmtDate(r.date), ' · ',
							E('a', { 'href': r.url, 'target': '_blank', 'rel': 'noreferrer' }, _('release page on GitHub'))
						])
					]),
					E('button', {
						'class': 'btn cbi-button',
						'style': 'flex:none',
						'title': _('Roll back to %s').format(r.tag),
						'click': L.bind(function() { this.showRollbackConfirm(this.data, r.tag); }, this)
					}, _('Roll back'))
				]);
			}, this))),
			common.dialogButtons([ E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')) ])
		]);
	},

	/* everything is asked before the download: once it has finished, the install starts by itself */
	startRollback: function(tag, packages) {
		return common.callRollbackStart(tag).then(L.bind(function(res) {
			if (res && res.error == 'not_allowed')
				return this.showError(common.downloadError({ error: 'not_allowed' }));
			if (res && res.result == 'busy')
				return this.showBusy();
			if (!res || res.result != 'started' || res.error)
				return this.showError(_('The rollback could not be started. Try again.'));
			this.showDownload({ rollbackTag: tag, install: L.bind(this.doRollbackInstall, this, tag, packages) });
		}, this));
	},

	renderRelease: function() {
		const d = this.data, st = d.status;
		const node = this.node('fwupdate-release');

		/* what the last check found may be outdated: no button until the check has ended */
		if (d.checking) {
			node.style.display = '';
			dom.content(node, [ E('h3', _('Updates')), E('p', { 'class': 'spinning' }, _('Checking for updates…')) ]);
			return;
		}

		/* no release found (e.g. the first check without a connection): no empty section */
		if (!st || !st.latest) {
			dom.content(node, null);
			node.style.display = 'none';
			return;
		}
		node.style.display = '';

		const latest = st.latest;
		const skipped = (d.settings.skip == latest.tag);
		const items = [ E('h3', _('Updates')) ];

		if (!st.update && !st.local) {
			/* a build that is not published yet, or a release that was withdrawn */
			const newer = d.installed.release && d.installed.release != latest.tag;
			items.push(E('p', (newer
				? _('No updates: the installed version is newer than the latest published release, %s.')
				: _('This is the latest release: %s.')).format(latest.tag)));
			dom.content(node, items);
			return;
		}

		items.push(E('p', [
			E('strong', (st.local ? _('Latest release: %s') : _('New release: %s')).format(latest.tag)),
			' · ', common.fmtDate(latest.date), ' · ',
			E('a', { 'href': latest.url, 'target': '_blank', 'rel': 'noreferrer' }, _('release page on GitHub'))
		]));

		if (st.local)
			items.push(E('p', _('This firmware was built locally, so the router cannot tell whether this release is newer.')));

		if (st.method != 'auto') {
			items.push(E('div', { 'class': 'alert-message warning' }, [
				E('p', {}, E('strong', (st.method == 'manual')
					? _('This update has to be installed by hand.')
					: _('This update can only be installed without keeping the settings.'))),
				E('div', {}, st.releases.filter(function(r) { return r.upgrade != 'auto'; }).map(function(r) {
					return E('p', [
						E('strong', r.tag + ': '), common.noteText(r), ' ',
						(r.note_url && st.method != 'manual') ? E('a', { 'href': r.note_url, 'target': '_blank', 'rel': 'noreferrer' }, _('Instructions')) : ''
					]);
				}))
			]));
		}

		/* a heading per release only when the update spans several */
		st.releases.forEach(function(r) {
			if (st.releases.length > 1)
				items.push(E('p', { 'style': 'margin:.8em 0 .2em' }, E('strong', r.tag + ' · ' + common.fmtDate(r.date))));
			items.push(r.changes.length ? E('ul', { 'style': common.LIST_STYLE }, r.changes.map(function(c) {
				return E('li', c.subject);
			})) : E('p', _('No list of changes.')));
		});

		const dl = d.download;
		if (dl && dl.tag == latest.tag) {
			if (dl.checking)
				items.push(E('p', { 'class': 'spinning' }, _('Checking the release…')));
			else if (this.verifying(dl))
				items.push(...this.downloadLine(dl, _('Verifying the image…')));
			else if (dl.state == 'downloading')
				items.push(...this.downloadLine(dl, _('Downloading: %s of %s MB').format(common.mb(dl.done || 0), common.mb(dl.size))));
		}

		if (skipped)
			items.push(E('p', _('You chose to skip this release: the Overview page does not show it.')));

		/* a release marked reset cannot keep the settings */
		const keepAllowed = (st.method != 'reset');
		const keep = E('input', {
			'type': 'checkbox',
			'checked': (keepAllowed && this.keep) ? '' : null,
			'disabled': keepAllowed ? null : '',
			'change': L.bind(function(ev) { this.keep = ev.target.checked; this.renderRelease(); }, this)
		});

		/* without the settings the list of packages is not kept either */
/* BEGIN PACKAGES */
		const count = this.packages ? this.packages.count(this) : 0;
		const pkgAllowed = keepAllowed && this.keep;
		const keepPkgs = this.packages ? this.packages.keepInput(this, pkgAllowed && count > 0) : '';
/* END PACKAGES */

		const guides = st.releases.filter(function(r) { return r.upgrade != 'auto' && r.note_url; });
		const instructions = guides.map(function(r, i) {
			return E('a', {
				'class': 'btn cbi-button cbi-button-action' + (i ? '' : ' important'),
				'href': r.note_url, 'target': '_blank', 'rel': 'noreferrer'
			}, (guides.length > 1) ? _('Instructions for %s').format(r.tag) : _('Instructions'));
		});

		/* a row of its own: the themes align .cbi-page-actions differently */
		items.push(E('div', { 'style': 'display:flex; flex-wrap:wrap; align-items:center; gap:.6em 1em; margin:1em 0' }, [
			(st.method != 'manual') ? E('label', {}, [ keep, ' ', _('Keep settings') ]) : '',
/* BEGIN PACKAGES */
			(st.method != 'manual' && this.packages) ? E('label', {
				'title': count
					? (pkgAllowed ? null : _('Without the settings the list of packages is not kept either.'))
					: _('Nothing to keep yet: you have not installed or removed any packages. Packages you install later are installed again after an update.')
			}, [ keepPkgs, ' ', _('Keep my packages (%d)').format(count) ]) : '',
/* END PACKAGES */
			/* the only filled button of the page; a release to be installed by hand has its
			 * instructions there instead */
			...((st.method == 'manual') ? instructions : [ E('button', {
				'class': 'btn cbi-button cbi-button-action important',
				'click': L.bind(this.handleUpdate, this)
			}, _('Install the update…')) ]),
			st.update ? E('button', {
				'class': 'btn cbi-button',
				'click': ui.createHandlerFn(this, 'handleSkip', skipped ? '' : latest.tag)
			}, skipped ? _('Show this release again') : _('Skip this release')) : ''
		]));

/* BEGIN PACKAGES */
		/* only while the packages are kept */
		if (st.method != 'manual' && count && pkgAllowed && this.keepPackages)
			items.push(this.packages.details(this));
/* END PACKAGES */

		dom.content(node, items);
	},

/* BEGIN PACKAGES */
	renderPackages: function() {
		const pk = this.data.packages;
		const node = this.node('fwupdate-packages');

		if (!this.packages || !pk || pk.state == 'requested') {
			dom.content(node, null);
			node.style.display = 'none';
			return;
		}
		node.style.display = '';
		dom.content(node, this.packages.render(this));
	},
/* END PACKAGES */

	handleCheck: function() {
		return common.callCheck().then(L.bind(function() {
			this.data.checking = true;
			this.refresh();
		}, this));
	},

	handleSkip: function(tag) {
		return common.callSkip(tag).then(L.bind(this.pollStatus, this));
	},

	handleUpdate: function() {
		this.showConfirm(this.data);
	},

	showError: function(text) {
		ui.showModal(_('Update'), [
			E('p', text),
			E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Close')))
		]);
	},

	/* the text line and the progress bar of a running download */
	downloadLine: function(dl, text) {
		const pct = this.downloadPercent(dl);
		return [
			E('p', { 'class': 'spinning' }, text),
			E('div', { 'class': 'cbi-progressbar', 'title': '%d %%'.format(pct) },
				E('div', { 'style': 'width:%d%%'.format(pct) }))
		];
	},

	/* the image checks after the transfer: the package marks the step with verifying inside
	 * downloading (state verifying is the older form the built-in code of older images wrote) */
	verifying: function(dl) {
		return !!(dl && (dl.verifying || dl.state == 'verifying'));
	},

	/* the percent of the download: 100 while the image is verified, never less than shown
	 * before in the same download (a new download starts at 0) */
	downloadPercent: function(dl) {
		const size = dl.size || 0;
		const key = [ dl.tag || '', dl.started || 0, size ].join(':');
		if (!this.dlPct || this.dlPct.key != key)
			this.dlPct = { key: key, pct: 0 };
		let pct = this.verifying(dl) ? 100
			: (size > 0 ? Math.floor((dl.done || 0) * 100 / size) : 0);
		pct = Math.max(0, Math.min(100, pct));
		if (pct > this.dlPct.pct)
			this.dlPct.pct = pct;
		return this.dlPct.pct;
	},

	/*
	 * The progress of a download with a Cancel button.
	 * tag or rollbackTag: the release of the update or of the rollback.
	 * install: installs the image, called once it is ready, as the user has agreed to it before
	 * the download. Without it (a rollback download found by an opened page) the dialog asks.
	 * keep: the user keeps the settings; an image that cannot asks again.
	 */
	showDownload: function(opts) {
		const rollbackTag = opts.rollbackTag || null;
		if (rollbackTag)
			this.rbModalKey = 'open';
		let stopped = false;
		const progress = E('p', { 'class': 'spinning' }, _('Checking the release…'));
		const bar = E('div', { 'class': 'cbi-progressbar', 'style': 'display:none' }, E('div', {}));
		const cancel = E('button', {
			'class': 'btn cbi-button',
			'click': L.bind(function() {
				const done = L.bind(function() {
					ui.hideModal();
					return this.pollStatus();
				}, this);
				/* whatever the router answers, the image is not installed any more */
				stopped = true;
				cancel.disabled = true;
				return (rollbackTag ? common.callRollbackCancel() : common.callDownloadCancel()).then(done, done);
			}, this)
		}, _('Cancel'));
		ui.showModal(rollbackTag ? _('Downloading version %s').format(rollbackTag) : _('Downloading the update'), [
			progress,
			bar,
			opts.install ? E('p', _('The installation starts by itself after the download. Do not close this page until then.')) : '',
			E('div', { 'class': 'right' }, cancel)
		]);

		/* the nodes are updated in place: a bar rebuilt each tick would not move smoothly */
		const show = L.bind(function(text, pct) {
			dom.content(progress, text);
			if (pct == null) {
				bar.style.display = 'none';
				return;
			}
			bar.style.display = '';
			bar.setAttribute('title', '%d %%'.format(pct));
			bar.firstElementChild.style.width = pct + '%';
		}, this);

		/* the download has ended: with an image to install, or with an error */
		const finish = L.bind(function(data, dl) {
			stopped = true;
			if (dl && dl.error == 'cancelled') {
				ui.hideModal();
				return;
			}
			if (!dl || dl.state != 'ready' || !!dl.rollback != !!rollbackTag || dl.tag != (rollbackTag || opts.tag)) {
				/* no download.json: the release changed and the new check removed it */
				this.showError(common.downloadError((dl && dl.state != 'ready') ? dl : { error: rollbackTag ? 'cancelled' : 'changed' }));
				return;
			}
			if (rollbackTag && (!opts.install || dl.allow_backup === false))
				this.showRollbackConfirm(data, rollbackTag, true);
			else if (!rollbackTag && opts.keep && dl.allow_backup === false)
				this.showConfirm(data, true);
			else
				return Promise.resolve(opts.install()).catch(L.bind(function() {
					this.showError(rollbackTag ? _('The rollback could not be started. Try again.') : _('The update could not be started. Try again.'));
				}, this));
		}, this);

		const tick = L.bind(function() {
			if (stopped)
				return;
			return common.callStatus().then(L.bind(function(data) {
				if (stopped)
					return;
				const dl = data.download;
				let next = 1000;
				this.data = data;
				if (dl && dl.checking)
					show(_('Checking the release…'), null);
				else if (dl && this.verifying(dl))
					show(_('Verifying the image…'), this.downloadPercent(dl));
				else if (dl && dl.state == 'downloading')
					show(_('Downloading: %s of %s MB').format(common.mb(dl.done || 0), common.mb(dl.size)), this.downloadPercent(dl));
				else
					next = 0;
				this.refresh();
				if (!next)
					return finish(data, dl);
				window.setTimeout(tick, next);
			}, this)).catch(function() {
				/* a status request that failed while the router is busy: ask again */
				if (!stopped)
					window.setTimeout(tick, 2000);
			});
		}, this);

		window.setTimeout(tick, 1000);
	},

	/* ready: the image is on the router already, else it is downloaded after the user agrees */
	showRollbackConfirm: function(d, tag, ready) {
		const st = d.status;
		const latest = (st && st.latest && st.latest.tag) || '';
		if (ready)
			this.rbModalKey = 'open';
		if (ready && d.download.allow_backup === false) {
			ui.showModal(_('Roll back to %s').format(tag), [
				E('p', { 'class': 'alert-message warning' }, _('This firmware cannot keep the current settings.')),
				E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Close')))
			]);
			return;
		}
		const count = this.packages ? this.packages.count(this) : 0;
		const keepPackages = !!(this.packages && count > 0);
		const facts = (ready ? [] : [ _('The router downloads this version, verifies it and installs it at once.') ])
			.concat([ _('The settings are kept.') ])
			.concat(this.packages ? this.packages.rollbackExtras(this, keepPackages) : []);
		/* the target may be the latest release itself */
		if (latest && latest != tag)
			facts.push(_('The earlier version will offer the update to %s again; you can skip it.').format(latest));
		ui.showModal(_('Roll back to %s').format(tag), [
			E('ul', { 'style': common.LIST_STYLE + '; margin-bottom:.8em' }, facts.map(function(f) {
				return E('li', { 'style': 'color:inherit' }, [ f ]);
			})),
			E('p', {}, E('button', { 'class': 'btn cbi-button', 'click': ui.createHandlerFn(this, 'handleBackup') }, _('Download a backup of the settings'))),
			E('p', { 'class': 'alert-message warning' }, _('Do not unplug the router while it installs the firmware.')),
			common.dialogButtons([
				E('button', { 'class': 'btn', 'click': !ready ? ui.hideModal : ui.createHandlerFn(this, function() {
					return common.callRollbackCancel().then(L.bind(function() {
						ui.hideModal();
						return this.pollStatus();
					}, this), L.bind(function() {
						this.rbModalKey = null;
						ui.hideModal();
					}, this));
				}) }, _('Cancel')),
				E('button', {
					'class': 'btn cbi-button cbi-button-action important',
					'click': ui.createHandlerFn(this, ready ? 'doRollbackInstall' : 'startRollback', tag, keepPackages)
				}, _('Roll back'))
			])
		]);
	},

	doRollbackInstall: function(tag, packages) {
		return common.callRollbackInstall(tag, packages).then(L.bind(function(res) {
			if (res && res.error == 'packages')
				return this.showError(_('The list of packages could not be saved.'));
			if (!res || res.error)
				return this.showError(_('The rollback could not be started. Try again.'));
			const text = E('p', { 'class': 'spinning' }, E('strong', _('The router is installing the firmware. Do not unplug it.')));
			ui.showModal(_('Installing the firmware'), [ text ]);
			common.waitForRestart([ window.location.host ], function() {
				dom.content(text, E('strong', _('The router restarts. The page opens again when it is back.')));
			}).then(function(origin) {
				window.location.href = common.updatePageUrl(origin);
			}, function(why) {
				common.showWaitError(why, false);
			});
		}, this));
	},

	/*
	 * Asks before the download; the install then starts by itself. The settings are kept as chosen
	 * next to the button, unless the release rules it out. ready: the image is on the router and
	 * cannot keep them, which only its check tells: ask again.
	 */
	showConfirm: function(d, ready) {
		const st = d.status, latest = st.latest;
		const keep = this.keep && st.method != 'reset' && !ready;
		let why = '';

		if (st.method == 'reset')
			why = st.releases.filter(function(r) { return r.upgrade == 'reset'; }).map(common.noteText).join(' ');
		else if (ready)
			why = _('This firmware cannot keep the current settings.');

		const packages = !!(keep && this.keepPackages && this.packages && this.packages.count(this) > 0);

		ui.showModal(_('Update to %s').format(latest.tag), [
			ready ? '' : E('p', _('The router downloads the update (%s MB), verifies it and installs it at once.').format(common.mb(latest.sysupgrade.size))),
			keep ? E('p', _('The settings are kept.')) : E('div', {}, [
				why ? E('p', why) : '',
				E('p', { 'class': 'alert-message warning' },
					_('Without the settings the router starts as after a reset: address 192.168.1.1, no password, Wi-Fi password 12345678.'))
			]),
			...(this.packages ? this.packages.confirmExtras(this, packages) : []),
			E('p', {}, E('button', { 'class': 'btn cbi-button', 'click': ui.createHandlerFn(this, 'handleBackup') }, _('Download a backup of the settings'))),
			E('p', _('Do not unplug the router while it installs the update.')),
			common.dialogButtons([
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')),
				E('button', {
					'class': 'btn cbi-button cbi-button-action important',
					'click': ready ? ui.createHandlerFn(this, 'doUpgrade', keep, packages)
						: ui.createHandlerFn(this, 'startUpdate', latest.tag, keep, packages)
				}, _('Install'))
			])
		]);
	},

	startUpdate: function(tag, keep, packages) {
		return common.callDownloadStart().then(L.bind(function(res) {
			if (res && (res.error == 'no_release' || res.error == 'manual'))
				return this.showError(common.downloadError(res));
			if (res && res.result == 'busy' && res.rollback)
				return this.showBusy();
			if (!res || !res.result)
				return this.showError(_('The update could not be started. Try again.'));
			/* busy: this download runs already, e.g. of a page that was closed */
			this.showDownload({ tag: tag, keep: keep, install: L.bind(this.doUpgrade, this, keep, packages) });
		}, this));
	},

	/* the same as Backup / Flash Firmware -> Generate archive, with the current list of packages */
	handleBackup: function(ev) {
		const parent = ev.currentTarget.parentNode;
		let saved = null;
/* BEGIN PACKAGES */
		saved = common.callPackagesSave();
/* END PACKAGES */
		return L.resolveDefault(saved, null).then(function() {
			const form = E('form', {
				'method': 'post',
				'action': L.env.cgi_base + '/cgi-backup',
				'enctype': 'application/x-www-form-urlencoded'
			}, E('input', { 'type': 'hidden', 'name': 'sessionid', 'value': rpc.getSessionID() }));

			parent.appendChild(form);
			form.submit();
			form.parentNode.removeChild(form);
		});
	},

	doUpgrade: function(keep, packages) {
		return common.callUpgrade(keep, packages).then(L.bind(function(res) {
			if (res && res.error == 'packages')
				return this.showError(_('The list of packages could not be saved.'));
			if (!res || res.error)
				return this.showError(_('The update could not be started. Try again.'));

			const text = E('p', { 'class': 'spinning' }, E('strong', _('The router is installing the update. Do not unplug it.')));
			ui.showModal(_('Installing the update'), [ text ]);

			/* after a reset the router comes back on its default address */
			const hosts = [ window.location.host ];
			if (!res.keep)
				hosts.push('192.168.1.1', 'openwrt.lan');

			common.waitForRestart(hosts, function() {
				dom.content(text, E('strong', _('The router restarts. The page opens again when it is back.')));
			}).then(function(origin) {
				window.location.href = common.updatePageUrl(origin);
			}, function(why) {
				common.showWaitError(why, false);
			});
		}, this));
	}
});
