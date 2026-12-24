'use strict';
'require view';
'require rpc';
'require ui';
'require poll';
'require dom';

const callProfiles = rpc.declare({ object: 'luci.tuning', method: 'profiles' });
const callStatus = rpc.declare({ object: 'luci.tuning', method: 'status' });
const callApply = rpc.declare({
	object: 'luci.tuning',
	method: 'apply',
	params: [ 'profile', 'settings', 'sqm_download', 'sqm_upload', 'state' ]
});
const callReboot = rpc.declare({ object: 'system', method: 'reboot', expect: { result: 0 } });

const SETTINGS = [ 'offload', 'wed', 'bridger', 'steering', 'governor', 'sqm' ];

/* Bootstrap shows lists in sections without bullets */
const LIST_STYLE = 'margin:.3em 0 .3em 1.4em; list-style:disc';

/* Every mode change is applied with a reboot: one simple rule instead of settings that apply at once
   and WED, which needs a reboot anyway */
function REBOOT_NOTE() {
	return _('Applying reboots the router.');
}

/* Texts of the modes, measured on this router (RESEARCH.md sections 9, 11-13) */
function modeTexts() {
	return {
		balanced: {
			title: _('Balanced'),
			badge: _('recommended'),
			who: _('A typical home: phones, a TV, laptops, gaming, an internet plan up to 1 Gbit/s.'),
			pros: [
				_('Internet traffic runs at full speed with almost no CPU load: routing and NAT are done by the hardware, downloads to 5 GHz Wi-Fi devices too (WED).'),
				_('On an ordinary evening (a TV streaming 4K, phones) the Wi-Fi latency stays as low as on a quiet network, with peaks around 14 ms.'),
				_('Saves energy when the network is idle (schedutil governor).')
			],
			cons: [
				_('While one Wi-Fi device downloads at full speed, the other Wi-Fi devices get slightly higher latency peaks than in the Low latency mode: about 30 ms instead of 27 ms.')
			],
			warnings: []
		},
		throughput: {
			title: _('Maximum throughput'),
			who: _('Large copies from a wired NAS or PC to one Wi-Fi device.'),
			pros: [
				_('Data from wired devices to 5 GHz Wi-Fi devices is forwarded by the hardware (bridger) instead of the CPU: the same speed of about 1.3 Gbit/s at ~8% CPU load instead of ~70%.')
			],
			cons: [
				_('5 GHz Wi-Fi devices that receive data from wired devices get higher latency: about 3.5 ms instead of 1.7 ms, even when no other device is busy. Wired devices and internet traffic are not affected.'),
				_('When several 5 GHz Wi-Fi devices receive data from wired devices at the same time, they share the airtime less fairly: one of them can be left with very little speed.'),
				_('Wi-Fi priorities (WMM, used e.g. for voice and video calls) do not apply to data from wired devices to 5 GHz Wi-Fi devices.'),
				_('The CPU stays at its maximum clock (performance governor): the router runs about 2 °C warmer.')
			],
			warnings: [
				_('Not for VR streaming or gaming over Wi-Fi: they need low latency more than a low CPU load.')
			]
		},
		lowlatency: {
			title: _('Low latency'),
			who: _('VR streaming from a wired PC to a headset, online gaming over Wi-Fi.'),
			pros: [
				_('All traffic to Wi-Fi devices goes through the Wi-Fi airtime scheduler, which shares the airtime fairly and keeps the queues short: slightly lower latency peaks while other devices download (about 27 ms instead of 30 ms in the Balanced mode).'),
				_('Slightly lower latency when the network is quiet: the CPU stays at its maximum clock (performance governor).')
			],
			cons: [
				_('Internet downloads to 5 GHz Wi-Fi devices are handled by the CPU instead of the hardware (WED off): 600 Mbit/s take ~70% of one CPU core instead of ~55%. On a 1 Gbit/s plan Wi-Fi devices may not reach the full speed.'),
				_('The router runs about 2 °C warmer (performance governor).')
			],
			warnings: [
				_('A wired gaming PC gains nothing from this mode.'),
				_('Even in this mode a large download to another Wi-Fi device raises the latency of the others.')
			]
		},
		sqm: {
			title: _('SQM (slow link)'),
			who: _('Internet connections slower than ~300 Mbit/s whose latency grows a lot when the connection is busy (grade C–F in a bufferbloat test).'),
			pros: [
				_('Low and stable latency even when the internet connection is fully loaded (CAKE).')
			],
			cons: [
				_('All internet traffic is handled by the CPU (hardware NAT and WED are off): the speed is limited to about 400 Mbit/s for wired and 230–250 Mbit/s for Wi-Fi devices.')
			],
			warnings: [
				_('On a fast connection without bufferbloat this mode only costs speed.')
			]
		},
		custom: {
			title: _('Custom'),
			who: _('Your own combination of the settings under Advanced. This mode is also shown when the settings were changed on other pages or from the command line.'),
			pros: [],
			cons: [],
			warnings: []
		}
	};
}

function settingLabels() {
	const onoff = { 'true': _('on'), 'false': _('off') };
	return {
		offload: {
			title: _('Flow offloading'),
			values: { none: _('none'), software: _('software'), hardware: _('hardware (PPE)') }
		},
		wed: { title: _('WED (internet traffic to 5 GHz Wi-Fi in hardware)'), values: onoff },
		bridger: { title: _('bridger (wired to 5 GHz Wi-Fi traffic in hardware)'), values: onoff },
		steering: {
			title: _('Packet steering'),
			values: {
				'0': _('off'),
				'1': _('mode 1 (Ethernet and Wi-Fi on separate cores)'),
				'2': _('mode 2 (received packets spread over both cores)')
			},
			/* shorter, for the list of values: it has to fit on a phone */
			options: {
				'1': _('mode 1 (separate cores)'),
				'2': _('mode 2 (both cores)')
			}
		},
		governor: {
			title: _('CPU frequency governor'),
			values: {
				schedutil: _('schedutil (follows the load)'),
				performance: _('performance (always maximum)'),
				ondemand: _('ondemand (samples the load)'),
				conservative: _('conservative (small steps)'),
				powersave: _('powersave (always minimum)')
			}
		},
		sqm: { title: _('SQM (CAKE on the WAN)'), values: onoff }
	};
}

function warningText(code) {
	return {
		sqm_hw_offload: _('SQM does not work together with hardware flow offloading.'),
		bridger_without_wed: _('bridger needs WED to forward traffic in hardware.')
	}[code] || code;
}

function valueText(labels, key, value) {
	const v = labels[key].values[String(value)];
	return v != null ? v : String(value);
}

function sameSettings(a, b) {
	return SETTINGS.every(function(k) { return String(a[k]) == String(b[k]); });
}

/* whole kbit/s as Mbit/s, with up to three decimals */
function mbit(kbit) {
	return String(kbit / 1000);
}

/* The rates for the fields, in kbit/s: those of the SQM queue, which the SQM QoS page changes too,
 * and only without them the ones saved by this page. The rates of the example configuration that
 * sqm-scripts installs are nobody's: they do not get into the fields while SQM is off, so that
 * they are not applied unseen. */
function sqmRatesSet(status) {
	const s = status.sqm;
	const example = (s.download == 85000 && s.upload == 10000);
	return (status.settings.sqm || ((s.download || s.upload) && !example))
		? [ s.download, s.upload ] : [ s.saved_download, s.saved_upload ];
}

function cpuBusy(prev, cur) {
	if (!prev || !cur)
		return null;
	const a = prev.trim().split(/\s+/).slice(1, 9).map(Number);
	const b = cur.trim().split(/\s+/).slice(1, 9).map(Number);
	let total = 0, idle = 0;
	for (let i = 0; i < 8; i++)
		total += b[i] - a[i];
	idle = (b[3] - a[3]) + (b[4] - a[4]);
	return total > 0 ? Math.round(100 * (total - idle) / total) : null;
}

/* the support line with the same button as the update page of luci-app-fwupdate (its own copy of
 * the style, as this page does not depend on that package) */
function supportLine(url) {
	if (!document.getElementById('tuning-support-style')) {
		document.head.appendChild(E('style', { 'id': 'tuning-support-style', 'type': 'text/css' },
			'.tuning-support{display:flex;flex-wrap:wrap;align-items:center;gap:.4em .8em}' +
			'.tuning-support-text{font-weight:600;font-size:1.08em}' +
			'a.tuning-support-btn,a.tuning-support-btn:link,a.tuning-support-btn:visited{' +
			'display:inline-block;padding:.2em .7em;border-radius:5px;background:#ffdd00;color:#000;' +
			'font-size:.85em;font-weight:700;letter-spacing:.03em;text-transform:uppercase;' +
			'text-decoration:none;line-height:1.6}' +
			'a.tuning-support-btn:hover,a.tuning-support-btn:focus{' +
			'background:#f0cd00;color:#000;text-decoration:none}'));
	}

	return E('div', { 'class': 'cbi-map-descr tuning-support' }, [
		E('span', { 'class': 'tuning-support-text' }, _('☕ Enjoying this build?')),
		E('a', { 'class': 'tuning-support-btn', 'href': url, 'target': '_blank', 'rel': 'noreferrer' }, _('Support the project'))
	]);
}

return view.extend({
	load: function() {
		return Promise.all([ callProfiles(), callStatus() ]);
	},

	render: function(data) {
		this.order = data[0].order;
		this.profiles = data[0].profiles;
		this.status = data[1];
		this.texts = modeTexts();
		this.labels = settingLabels();
		this.selected = this.status.profile;
		this.custom = Object.assign({}, this.status.settings);
		/* the rates in the fields, in whole kbit/s */
		[ this.dl, this.ul ] = sqmRatesSet(this.status);
		this.unfolded = {};
		this.cpu = null;
		this.prevStat = this.status.cpu_stat;

		this.root = E('div', { 'class': 'cbi-map' }, [
			E('h2', _('Operating mode')),
			E('div', { 'class': 'cbi-map-descr' },
				_('Sets flow offloading, WED, bridger, packet steering, the CPU frequency governor and SQM together, as modes tested on this router.')),
			this.status.support ? supportLine(this.status.support) : '',
			E('div', { 'id': 'tuning-reboot' }),
			E('div', { 'class': 'cbi-section' }, [ E('h3', _('Current state')), E('div', { 'id': 'tuning-state' }) ]),
			E('div', { 'class': 'cbi-section' }, [ E('h3', _('Modes')), E('div', { 'id': 'tuning-cards' }) ]),
			this.status.sqm.available ? '' : E('div', { 'class': 'cbi-section' }, [
				E('h3', _('SQM rates')),
				E('p', { 'class': 'cbi-section-descr' }, _('SQM needs the sqm-scripts package.'))
			]),
			E('details', { 'class': 'cbi-section', 'id': 'tuning-individual' }, [
				E('summary', { 'style': 'cursor:pointer' }, _('Advanced: individual settings')),
				E('p', { 'class': 'cbi-section-descr' }, _('Changing a setting here switches to the Custom mode.')),
				E('div', { 'id': 'tuning-advanced' })
			]),
			E('div', { 'class': 'cbi-section' }, [ E('h3', _('Changes')), E('div', { 'id': 'tuning-changes' }) ]),
			E('div', { 'class': 'cbi-page-actions' }, [
				E('button', {
					'class': 'btn cbi-button cbi-button-apply',
					'click': ui.createHandlerFn(this, 'handleApplyClick')
				}, _('Apply'))
			])
		]);

		this.refresh();
		poll.add(L.bind(this.pollStatus, this), 5);

		return this.root;
	},

	node: function(id) {
		return this.root.querySelector('#' + id);
	},

	target: function() {
		return this.selected == 'custom' ? this.custom : this.profiles[this.selected];
	},

	/* A rate of the fields as text, empty while one is missing. 0 counts as a rate only where SQM is
	 * on with it already: that direction is not shaped. */
	rateText: function(value, active) {
		return (value > 0 || (value == 0 && active == 0 && this.status.settings.sqm)) ? mbit(value) : '';
	},

	modeTitle: function(id) {
		return (this.texts[id] || this.texts.custom).title;
	},

	summary: function(s) {
		const L1 = this.labels;
		return [
			_('NAT: %s').format(valueText(L1, 'offload', s.offload)),
			'WED ' + valueText(L1, 'wed', s.wed),
			'bridger ' + valueText(L1, 'bridger', s.bridger),
			_('steering %s').format(String(s.steering)),
			String(s.governor),
			'SQM ' + valueText(L1, 'sqm', s.sqm)
		].join(' · ');
	},

	refresh: function() {
		this.renderReboot();
		this.renderState();
		this.renderCards();
		this.renderAdvanced();
		this.renderChanges();
	},

	renderReboot: function() {
		const node = this.node('tuning-reboot');
		if (!this.status.reboot_required) {
			dom.content(node, null);
			return;
		}
		dom.content(node, E('div', { 'class': 'alert-message warning' }, [
			E('p', _('A reboot is needed to apply the WED setting.')),
			E('button', { 'class': 'btn cbi-button cbi-button-action', 'click': ui.createHandlerFn(this, 'handleReboot') }, _('Reboot now'))
		]));
	},

	renderState: function() {
		const s = this.status, cur = s.settings, L1 = this.labels;
		const row = function(title, value) {
			return E('tr', { 'class': 'tr' }, [ E('td', { 'class': 'td left', 'width': '40%' }, title), E('td', { 'class': 'td left' }, value) ]);
		};
		const wed = valueText(L1, 'wed', cur.wed) +
			((s.wed_running != cur.wed) ? ' (' + _('running: %s').format(valueText(L1, 'wed', s.wed_running)) + ')' : '');
		const bridger = valueText(L1, 'bridger', cur.bridger) +
			((s.bridger_running != cur.bridger) ? ' (' + _('running: %s').format(valueText(L1, 'bridger', s.bridger_running)) + ')' : '');
		const gov = valueText(L1, 'governor', cur.governor) +
			((s.governor_running && s.governor_running != cur.governor) ? ' (' + _('running: %s').format(s.governor_running) + ')' : '');
		const sqm = valueText(L1, 'sqm', cur.sqm) +
			(cur.sqm ? ', ' + _('%s / %s Mbit/s').format(mbit(s.sqm.download), mbit(s.sqm.upload)) : '');

		const table = E('table', { 'class': 'table' }, [
			row(_('Active mode'), E('strong', this.modeTitle(s.profile))),
			row(L1.offload.title, valueText(L1, 'offload', cur.offload)),
			row(L1.wed.title, wed),
			row(L1.bridger.title, bridger),
			row(L1.steering.title, valueText(L1, 'steering', cur.steering)),
			row(L1.governor.title, gov),
			row(L1.sqm.title, sqm),
			s.sqm.other_interfaces.length ? row(_('SQM on other interfaces'), s.sqm.other_interfaces.join(', ')) : '',
			row(_('CPU load'), this.cpu != null ? this.cpu + '%' : '…'),
			row(_('CPU frequency'), s.freq_khz ? _('%d MHz').format(Math.round(s.freq_khz / 1000)) : '?'),
			row(_('PPE entries in use'), String(s.ppe_bound)),
			row(_('bridger rules in hardware'), String(s.bridger_hw_flows))
		]);

		const warn = (s.warnings || []).map(function(w) {
			return E('div', { 'class': 'alert-message warning' }, warningText(w));
		});

		dom.content(this.node('tuning-state'), [ table ].concat(warn));
	},

	/* Draws the page again after another mode was chosen. The cards above get shorter or longer:
	 * the page is scrolled so that the card or row that was used (a selector) stays under the
	 * pointer, and the radio button of a card gets the focus back. */
	refreshKeeping: function(selector) {
		const before = this.root.querySelector(selector);
		const top = before.getBoundingClientRect().top;
		const focused = before.contains(document.activeElement);

		this.refresh();

		const after = this.root.querySelector(selector);
		if (focused && after != before)
			after.querySelector('input[type="radio"]').focus({ preventScroll: true });
		window.scrollBy({ top: after.getBoundingClientRect().top - top, behavior: 'instant' });
	},

	selectMode: function(id) {
		if (id == 'custom') {
			if (sameSettings(this.custom, this.profiles[this.status.profile] || {}))
				this.custom = Object.assign({}, this.status.settings);
			this.node('tuning-individual').open = true;
		}
		if (id == this.selected)
			return;
		this.selected = id;
		this.refreshKeeping('[data-mode="' + id + '"]');
	},

	/* The selected mode shows everything and its Apply button, the others fold their pros and cons */
	renderCards: function() {
		const self = this;
		const ids = this.order.concat([ 'custom' ]);

		dom.content(this.node('tuning-cards'), ids.map(function(id) {
			const t = self.texts[id];
			const selected = (id == self.selected);
			const active = (id == self.status.profile);
			const list = function(items, sign) {
				/* the sign is the marker: Footstrap would draw a bullet in front of it */
				return items.length ? E('ul', { 'style': 'margin:.3em 0 .3em .2em; padding:0; list-style:none' }, items.map(function(i) {
					return E('li', { 'style': 'padding-left:.85em; text-indent:-.85em' }, sign + ' ' + i);
				})) : '';
			};
			const facts = [
				t.pros.length ? E('div', [ E('strong', _('Pros')), list(t.pros, '+') ]) : '',
				t.cons.length ? E('div', [ E('strong', _('Cons')), list(t.cons, '−') ]) : '',
				E('div', {}, t.warnings.map(function(w) {
					return E('div', { 'class': 'alert-message warning', 'style': 'margin:.3em 0; padding:.3em .6em' }, w);
				}))
			];
			const folded = !selected && (t.pros.length || t.cons.length || t.warnings.length);

			return E('div', {
				'class': 'cbi-section-node',
				'data-mode': id,
				'style': 'border:2px solid ' + (selected ? 'var(--primary-color-high, #0069d6)' : 'var(--border-color-medium, #ccc)') +
					'; border-radius:6px; padding:.7em 1em; margin:.6em 0' + (selected ? '' : '; cursor:pointer'),
				'click': function(ev) {
					/* the fields, the link and the button in the selected card are not the card */
					if (!ev.target.closest('a, button, label, input:not([type="radio"])'))
						self.selectMode(id);
				}
			}, [
				E('div', { 'style': 'display:flex; flex-wrap:wrap; align-items:center; gap:.3em .4em' }, [
					E('input', { 'type': 'radio', 'name': 'tuning-mode', 'aria-label': t.title, 'checked': selected ? '' : null }),
					E('strong', { 'style': 'font-size:110%' }, t.title),
					/* one group: on a phone the badges move below the title together */
					(t.badge || active) ? E('span', { 'style': 'display:flex; flex-wrap:wrap; gap:.3em .4em' }, [
						t.badge ? E('span', { 'class': 'label notice' }, t.badge) : '',
						active ? E('span', { 'class': 'label success' }, _('active')) : ''
					]) : ''
				]),
				E('p', { 'style': 'margin:.4em 0' }, (id == 'custom') ? t.who : [ E('em', _('Recommended for:')), ' ', t.who ]),
				(id != 'custom') ? E('p', { 'style': 'margin:.2em 0; opacity:.8' }, self.summary(self.profiles[id])) : '',
				...(folded ? [ E('details', {
					'style': 'margin:.4em 0 0',
					'open': self.unfolded[id] ? '' : null,
					'toggle': function(ev) { self.unfolded[id] = ev.target.open; }
				}, [
					/* unfolding is not choosing: the click does not reach the card */
					E('summary', { 'style': 'cursor:pointer', 'click': function(ev) { ev.stopPropagation(); } }, _('Pros and cons')),
					E('div', { 'style': 'margin-top:.4em' }, facts)
				]) ] : facts),
				(selected && self.target().sqm && self.status.sqm.available) ? self.sqmRates() : '',
				selected ? E('div', { 'id': 'tuning-card-apply' }) : ''
			]);
		}));
	},

	/* the rates of SQM, inside the selected card while its settings have SQM on */
	sqmRates: function() {
		const self = this;
		const row = function(id, title, value, cb) {
			return E('div', { 'style': 'flex:0 1 210px' }, [
				E('label', { 'for': id, 'style': 'display:block; width:auto; float:none; padding:0; margin:0 0 .2em; text-align:left' }, title),
				E('input', {
					'type': 'number', 'min': '0', 'step': 'any', 'id': id, 'class': 'cbi-input-text', 'value': value,
					'style': 'width:100%; min-width:0; box-sizing:border-box',
					'input': function(ev) { cb(Math.round(ev.target.value * 1000) || 0); self.renderChanges(); }
				})
			]);
		};

		return E('div', { 'style': 'margin:.8em 0 .2em' }, [
			E('strong', _('SQM rates')),
			E('p', { 'style': 'margin:.3em 0 .6em' }, [
				_('Set 85–95% of the speeds measured without SQM, e.g. with a bufferbloat test:'), ' ',
				E('a', { 'href': 'https://www.waveform.com/tools/bufferbloat', 'target': '_blank', 'rel': 'noreferrer' }, 'waveform.com/tools/bufferbloat'), '.'
			]),
			E('div', { 'style': 'display:flex; flex-wrap:wrap; gap:.6em 1em' }, [
				row('tuning-sqm-download', _('Download, Mbit/s'), this.rateText(this.dl, this.status.sqm.download), function(v) { self.dl = v; }),
				row('tuning-sqm-upload', _('Upload, Mbit/s'), this.rateText(this.ul, this.status.sqm.upload), function(v) { self.ul = v; })
			])
		]);
	},

	/* The lists are built once and only change their values: Footstrap draws lists of its own in
	 * place of them, which follow the values. */
	renderAdvanced: function() {
		const node = this.node('tuning-advanced');
		const t = this.target();

		if (!node.firstChild)
			dom.content(node, this.settingLists());
		SETTINGS.forEach(L.bind(function(key) {
			this.node('tuning-set-' + key).value = String(t[key]);
		}, this));
	},

	settingLists: function() {
		const self = this;
		const L1 = this.labels;
		const governors = this.status.governors && this.status.governors.length ? this.status.governors : [ 'schedutil', 'performance' ];

		const select = function(key, options) {
			const id = 'tuning-set-' + key;
			return E('div', { 'class': 'cbi-value', 'data-setting': key }, [
				E('label', { 'class': 'cbi-value-title', 'for': id }, L1[key].title),
				E('div', { 'class': 'cbi-value-field' }, E('select', {
					'class': 'cbi-input-select',
					'id': id,
					/* as wide as the longest value: Bootstrap cuts it at 210px */
					'style': 'width:auto; max-width:100%',
					'change': function(ev) {
						const v = ev.target.value;
						self.custom = Object.assign({}, self.target());
						self.custom[key] = (v == 'true') ? true : (v == 'false') ? false : v;
						self.selected = 'custom';
						for (let i = 0; i < self.order.length; i++)
							if (sameSettings(self.custom, self.profiles[self.order[i]]))
								self.selected = self.order[i];
						self.refreshKeeping('[data-setting="' + key + '"]');
					}
				}, options.map(function(o) {
					return E('option', { 'value': String(o) },
						(L1[key].options && L1[key].options[String(o)]) || valueText(L1, key, o));
				})))
			]);
		};

		return [
			select('offload', [ 'hardware', 'software', 'none' ]),
			select('wed', [ true, false ]),
			select('bridger', [ false, true ]),
			select('steering', [ '2', '1', '0' ]),
			select('governor', governors),
			select('sqm', [ false, true ])
		];
	},

	changes: function() {
		const cur = this.status.settings, sqm = this.status.sqm, t = this.target(), L1 = this.labels;
		const out = [];
		SETTINGS.forEach(function(k) {
			if (String(cur[k]) != String(t[k]))
				out.push('%s: %s → %s'.format(L1[k].title, valueText(L1, k, cur[k]), valueText(L1, k, t[k])));
		});
		if (t.sqm && (!cur.sqm || this.dl != sqm.download || this.ul != sqm.upload))
			out.push(_('SQM rates: %s / %s Mbit/s').format(this.rateText(this.dl, sqm.download) || '?', this.rateText(this.ul, sqm.upload) || '?'));
		/* what applying does to the queues besides, no reason to apply on its own */
		if (out.length && t.sqm) {
			if (sqm.interface && sqm.interface != sqm.wan_device)
				out.push(_('SQM interface: %s → %s').format(sqm.interface, sqm.wan_device));
			if (sqm.wan_queues > 1)
				out.push(_('SQM queues on the WAN: %d → 1').format(sqm.wan_queues));
		}
		return out;
	},

	/* settings of the chosen mode that do not work together, as warning boxes */
	conflicts: function() {
		const t = this.target();
		const codes = [];
		if ((t.sqm || this.status.sqm.other_interfaces.length) && t.offload == 'hardware')
			codes.push('sqm_hw_offload');
		if (t.bridger && !t.wed)
			codes.push('bridger_without_wed');
		return codes.map(function(code) {
			return E('div', { 'class': 'alert-message warning' }, warningText(code));
		});
	},

	renderChanges: function() {
		const ch = this.changes();
		const items = [];

		if (!ch.length)
			items.push(E('p', _('No changes.')));
		else
			items.push(E('ul', { 'style': LIST_STYLE }, ch.map(function(c) { return E('li', c); })));
		if (ch.length)
			items.push(E('div', { 'class': 'alert-message warning' }, REBOOT_NOTE()));

		dom.content(this.node('tuning-changes'), items.concat(this.conflicts()));
		this.renderCardApply(ch.length);
	},

	/* the same button as at the end of the page, right where the mode was chosen */
	renderCardApply: function(count) {
		const node = this.node('tuning-card-apply');
		if (!node || node.getAttribute('data-count') == count)
			return;
		node.setAttribute('data-count', count);
		dom.content(node, count ? E('div', {
			'style': 'margin:.8em 0 .2em; padding-top:.7em; border-top:1px solid var(--border-color-medium, #ccc); ' +
				'display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:.6em 1em'
		}, [
			E('span', { 'style': 'flex:1 1 14em' }, [ _('Settings to change: %d.').format(count), ' ', REBOOT_NOTE() ]),
			E('button', {
				'class': 'btn cbi-button cbi-button-action important',
				'click': ui.createHandlerFn(this, 'handleApplyClick')
			}, _('Apply'))
		]) : null);
	},

	pollStatus: function() {
		return callStatus().then(L.bind(function(s) {
			this.cpu = cpuBusy(this.prevStat, s.cpu_stat);
			this.prevStat = s.cpu_stat;
			this.takeStatus(s);
		}, this));
	},

	/* The status read again: what was not edited here follows the changes made on other pages */
	takeStatus: function(s) {
		const old = this.status;
		const before = sqmRatesSet(old), rates = sqmRatesSet(s);
		const edited = (this.selected != old.profile || !sameSettings(this.target(), old.settings));

		if (this.dl == before[0])
			this.dl = rates[0];
		if (this.ul == before[1])
			this.ul = rates[1];
		SETTINGS.forEach(L.bind(function(k) {
			if (String(this.custom[k]) == String(old.settings[k]))
				this.custom[k] = s.settings[k];
		}, this));
		if (!edited)
			this.selected = s.profile;

		this.status = s;
		if (s.state != old.state || s.reboot_required != old.reboot_required) {
			this.refresh();
		}
		else {
			this.renderReboot();
			this.renderState();
		}
	},

	handleApplyClick: function(ev, note) {
		const t = this.target();
		const dl = this.rateText(this.dl, this.status.sqm.download), ul = this.rateText(this.ul, this.status.sqm.upload);

		if (t.sqm && (!dl || !ul)) {
			const empty = this.node(dl ? 'tuning-sqm-upload' : 'tuning-sqm-download');
			if (empty) {
				empty.scrollIntoView({ block: 'center' });
				empty.focus({ preventScroll: true });
			}
			ui.addTimeLimitedNotification(null, E('p', _('Enter the download and upload rates for SQM.')), 5000, 'warning');
			return;
		}
		if (!this.changes().length && (this.selected == this.status.profile || sameSettings(t, this.status.settings))) {
			ui.addTimeLimitedNotification(null, E('p', _('Nothing to change.')), 5000, 'info');
			return;
		}

		const ch = this.changes();
		/* of the settings in this list: the page behind the dialog goes on following the router */
		const state = this.status.state;
		ui.showModal(_('Apply the mode'), [
			note ? E('div', { 'class': 'alert-message warning' }, note) : '',
			ch.length ? E('ul', { 'style': LIST_STYLE }, ch.map(function(c) { return E('li', c); })) : '',
			...this.conflicts(),
			E('p', REBOOT_NOTE()),
			E('div', { 'class': 'right', 'style': 'display:flex; flex-wrap:wrap; justify-content:flex-end; gap:.6em' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel')),
				E('button', { 'class': 'btn cbi-button cbi-button-action important', 'click': ui.createHandlerFn(this, function() {
					/* the buttons are at the end of a long page: what happens stays in the dialog */
					ui.showModal(_('Apply the mode'), [ E('p', { 'class': 'spinning' }, _('Saving the settings…')) ]);
					return this.doApply(state).then(L.bind(function(applied) {
						if (applied)
							return this.handleReboot();
						ui.hideModal();
						this.handleApplyClick(null, _('The settings were changed on another page. Check the list again.'));
					}, this)).catch(function(err) {
						ui.showModal(_('Apply the mode'), [
							E('p', { 'class': 'alert-message warning' }, _('The settings were not applied: %s').format(err.message || err)),
							E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Close')))
						]);
					});
				}) }, _('Apply and reboot'))
			])
		]);
	},

	/* Resolves to false when the settings are no longer those of the given state: nothing was
	 * applied then. Rejects with the reason when the router refuses the settings. */
	doApply: function(state) {
		const settings = (this.selected == 'custom') ? this.custom : {};

		return callApply(this.selected, settings, this.dl, this.ul, state).then(L.bind(function(res) {
			if (res && res.changed)
				return callStatus().then(L.bind(function(s) {
					this.takeStatus(s);
					return false;
				}, this));
			if (!res || res.error)
				throw new Error(res ? res.error : '?');
			return callStatus().then(L.bind(function(s) {
				this.status = s;
				this.selected = s.profile;
				this.custom = Object.assign({}, s.settings);
				this.refresh();
				return true;
			}, this));
		}, this));
	},

	handleReboot: function() {
		return callReboot().then(function() {
			ui.showModal(_('Rebooting…'), [
				E('p', { 'class': 'spinning' }, _('The router is rebooting.'))
			]);
			ui.awaitReconnect();
		});
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
