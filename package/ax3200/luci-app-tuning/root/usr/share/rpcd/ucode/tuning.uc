#!/usr/bin/env ucode
// Operating modes of the Xiaomi AX3200 / Redmi AX6S build: LuCI -> AX3200 / Redmi AX6S ->
// Operating mode and the "tuning" command. A mode sets flow offloading, WED, bridger, packet
// steering, the CPU frequency governor and SQM together; the measurements behind them are in
// RESEARCH.md (sections 9, 11-13).

'use strict';

import { readfile, writefile, popen } from 'fs';
import { cursor } from 'uci';
import { md5 } from 'digest';
import { init_enabled } from 'luci.sys';

const MODULES_CONF = '/etc/modules.conf';
const WED_PARAM = '/sys/module/mt7915e/parameters/wed_enable';
const CPUFREQ = '/sys/devices/system/cpu/cpufreq/policy0/';
// the updater's files, read directly: no dependency on luci-app-fwupdate
const FWUPDATE_STATUS = '/tmp/fwupdate/status.json';
const FWUPDATE_BUILD = '/usr/share/fwupdate/build.json';

const PROFILES = {
	balanced:   { offload: 'hardware', wed: true,  bridger: false, steering: '2', governor: 'schedutil',   sqm: false },
	throughput: { offload: 'hardware', wed: true,  bridger: true,  steering: '2', governor: 'performance', sqm: false },
	lowlatency: { offload: 'hardware', wed: false, bridger: false, steering: '2', governor: 'performance', sqm: false },
	sqm:        { offload: 'software', wed: false, bridger: false, steering: '1', governor: 'performance', sqm: true }
};
const ORDER = [ 'balanced', 'throughput', 'lowlatency', 'sqm' ];
const SETTINGS = [ 'offload', 'wed', 'bridger', 'steering', 'governor', 'sqm' ];

function sh(cmd) {
	return system(cmd + ' >/dev/null 2>&1');
}

function read_trim(path) {
	const value = readfile(path);
	return (value != null) ? trim(value) : null;
}

function first_section(c, config, type) {
	let name = null;
	c.foreach(config, type, (s) => {
		if (name == null)
			name = s['.name'];
	});
	return name;
}

// SQM shapes the configured WAN device, also with PPPoE. That is the device fw4 puts in the
// flowtable, and the software fast path takes a flow at its netfilter ingress hook, so the
// downloads of an offloaded PPPoE connection never reach the ingress of pppoe-wan and its
// shaper. tc ingress of the device itself runs before that hook.
function wan_device(c) {
	return c.get('network', 'wan', 'device') || 'wan';
}

// The device names netifd gives to a protocol device of the interface wan. The protocols of this
// image are ppp and pppoe (ppp.sh: ${proto:-ppp}-$config) and l2tp (xl2tpd: l2tp-$interface);
// pptp and pppoa need plugins the image does not install.
const WAN_PROTOCOL_DEVICES = map([ 'ppp', 'pppoe', 'l2tp' ], (p) => p + '-wan');

// The WAN device and the devices below it: the parent of a VLAN from its device section (8021q,
// 8021ad, also stacked), else the name without the .N suffix.
function wan_devices(c) {
	const list = [];
	let dev = wan_device(c);

	while (dev && !(dev in list)) {
		let parent = null;

		push(list, dev);
		c.foreach('network', 'device', (s) => {
			if (s.name == dev && (s.type == '8021q' || s.type == '8021ad') && type(s.ifname) == 'string')
				parent = s.ifname;
		});
		if (parent == null)
			parent = replace(dev, /\.[0-9]+$/, '');
		dev = (parent != dev) ? parent : null;
	}
	return list;
}

// The queues of sqm-scripts, one per section. Those of the WAN are on its device, on a device
// below it (the parent of a VLAN) or on a protocol device of interface wan; the others belong to
// the user.
function sqm_queues(c) {
	const devices = wan_devices(c);
	const list = [];

	c.foreach('sqm', 'queue', (s) => {
		push(list, {
			name: s['.name'],
			interface: s.interface || '',
			enabled: s.enabled == '1',
			download: +(s.download || 0),
			upload: +(s.upload || 0),
			wan: s.interface in devices || s.interface in WAN_PROTOCOL_DEVICES
		});
	});
	return list;
}

// the queue of the WAN: the one in use, else one that is off
function wan_queue(queues) {
	const list = filter(queues, (q) => q.wan);
	return filter(list, (q) => q.enabled)[0] || list[0];
}

// the example that sqm-scripts installs: nobody's, so SQM on the WAN may take it
function example_queue(queues) {
	return filter(queues, (q) => !q.enabled && q.interface == 'eth1' && q.download == 85000 && q.upload == 10000)[0];
}

function other_interfaces(queues) {
	return map(filter(queues, (q) => q.enabled && !q.wan), (q) => q.interface);
}

// WED as configured for the next boot; the driver default is off
function wed_configured() {
	const m = match(readfile(MODULES_CONF) || '', /wed_enable=([YNyn01])/);
	return m ? (m[1] == 'Y' || m[1] == 'y' || m[1] == '1') : false;
}

function set_wed(on) {
	const value = 'wed_enable=' + (on ? 'Y' : 'N');
	const lines = split(readfile(MODULES_CONF) || '', '\n');
	let found = false;

	for (let i = 0; i < length(lines); i++) {
		if (index(lines[i], 'options mt7915e') != 0)
			continue;
		found = true;
		lines[i] = match(lines[i], /wed_enable=/)
			? replace(lines[i], /wed_enable=[^ \t]*/, value)
			: lines[i] + ' ' + value;
	}
	if (!found) {
		if (length(lines) && lines[length(lines) - 1] == '')
			pop(lines);
		push(lines, 'options mt7915e ' + value, '');
	}
	writefile(MODULES_CONF, join('\n', lines));
}

// the settings in effect (WED: as configured, see wed_running for the running driver)
function current(c) {
	const fw = first_section(c, 'firewall', 'defaults');
	const fo = fw && c.get('firewall', fw, 'flow_offloading') == '1';
	const hw = fw && c.get('firewall', fw, 'flow_offloading_hw') == '1';

	return {
		offload: fo ? (hw ? 'hardware' : 'software') : 'none',
		wed: wed_configured(),
		bridger: init_enabled('bridger') ? true : false,
		steering: c.get('network', 'globals', 'packet_steering') || '1',
		governor: c.get('cpufreq', 'settings', 'governor') || 'schedutil',
		sqm: wan_queue(sqm_queues(c))?.enabled ? true : false
	};
}

// The settings that a mode changes, as a checksum. The page sends back the one of the settings it
// showed, so that those changed elsewhere meanwhile are not overwritten unseen. The two rates
// saved by this page are shown too, while SQM is off and the queue of the example is not used.
function state(c) {
	return md5(sprintf('%J', [ current(c), sqm_queues(c), wan_device(c),
		c.get('tuning', 'settings', 'sqm_download'), c.get('tuning', 'settings', 'sqm_upload') ]));
}

function match_profile(cur) {
	for (let name in ORDER) {
		let same = true;
		for (let k in SETTINGS)
			if (PROFILES[name][k] != cur[k])
				same = false;
		if (same)
			return name;
	}
	return 'custom';
}

function warnings(s, queues) {
	const w = [];
	if ((s.sqm || length(other_interfaces(queues))) && s.offload == 'hardware')
		push(w, 'sqm_hw_offload');
	if (s.bridger && !s.wed)
		push(w, 'bridger_without_wed');
	return w;
}

function count(text, needle) {
	return (text != null) ? length(split(text, needle)) - 1 : 0;
}

// bridger's rules in the PPE: tc marks each with the word in_hw. in_hw_count next to it and the
// not_in_hw of other filters are different words.
function bridger_hw_flows() {
	const p = popen('tc filter show dev eth0 ingress 2>/dev/null');
	if (!p)
		return 0;
	const text = p.read('all');
	p.close();
	return length(filter(split(text || '', /[ \t\n]+/), (word) => word == 'in_hw'));
}

// The governors of the kernel but userspace, which needs a program that sets the clock. A kernel
// without frequency scaling (the QEMU twin of the build) has none: then those of the modes, or
// no settings of the user's own would be accepted there.
function governors() {
	const list = filter(split(read_trim(CPUFREQ + 'scaling_available_governors') || '', ' '),
		(g) => g != '' && g != 'userspace');
	return length(list) ? list : [ 'schedutil', 'performance' ];
}

function json_file(path) {
	const s = readfile(path);
	if (s == null)
		return null;
	try {
		return json(s);
	}
	catch (e) {
		return null;
	}
}

// the same rule as the updater's support link: "" hides the line, an https URL up to 200
// characters without whitespace, quotes or angle brackets
function support_url(u) {
	if (type(u) != 'string')
		return null;
	if (u == '')
		return '';
	if (length(u) > 200 || index(u, 'https://') != 0 || match(u, /[[:space:]"'<>]/))
		return null;
	return u;
}

function support() {
	const st = json_file(FWUPDATE_STATUS);
	if (type(st) == 'object' && ('support' in st)) {
		const u = support_url(st.support);
		if (u != null)
			return u;
	}
	const b = json_file(FWUPDATE_BUILD);
	if (type(b) == 'object') {
		const u = support_url(b.support);
		if (u != null)
			return u;
	}
	return '';
}

function status() {
	const c = cursor();
	const cur = current(c);
	const queues = sqm_queues(c);
	const q = wan_queue(queues);
	const wed_running = read_trim(WED_PARAM);

	return {
		support: support(),
		profile: match_profile(cur),
		saved_profile: c.get('tuning', 'settings', 'profile'),
		settings: cur,
		state: state(c),
		warnings: warnings(cur, queues),
		wed_running: wed_running == 'Y',
		reboot_required: wed_running != null && (wed_running == 'Y') != cur.wed,
		bridger_running: sh('pidof bridger') == 0,
		governor_running: read_trim(CPUFREQ + 'scaling_governor'),
		governors: governors(),
		freq_khz: +(read_trim(CPUFREQ + 'scaling_cur_freq') || 0),
		cpu_stat: split(readfile('/proc/stat') || '', '\n')[0],
		ppe_bound: count(readfile('/sys/kernel/debug/ppe0/bind'), ' BND '),
		bridger_hw_flows: bridger_hw_flows(),
		sqm: {
			available: readfile('/etc/config/sqm') != null,
			interface: q?.interface,
			download: q ? q.download : 0,
			upload: q ? q.upload : 0,
			wan_queues: length(filter(queues, (o) => o.wan && o.enabled)),
			other_interfaces: other_interfaces(queues),
			saved_download: +(c.get('tuning', 'settings', 'sqm_download') || 0),
			saved_upload: +(c.get('tuning', 'settings', 'sqm_upload') || 0),
			wan_device: wan_device(c)
		}
	};
}

function validate(s) {
	if (type(s) != 'object')
		return null;
	const out = {
		offload: s.offload,
		wed: s.wed ? true : false,
		bridger: s.bridger ? true : false,
		steering: '' + s.steering,
		governor: s.governor,
		sqm: s.sqm ? true : false
	};
	if (!(out.offload in [ 'none', 'software', 'hardware' ]) || !(out.steering in [ '0', '1', '2' ]) ||
	    !(out.governor in governors()))
		return null;
	return out;
}

function apply(args) {
	const name = args.profile;
	let want;

	if (name in PROFILES)
		want = PROFILES[name];
	else if (name == 'custom')
		want = validate(args.settings);
	if (!want)
		return { error: 'invalid profile or settings' };

	const c = cursor();
	if (args.state && args.state != state(c))
		return { error: 'the settings were changed meanwhile', changed: true };

	const before = current(c);
	const queues = sqm_queues(c);
	const q = wan_queue(queues);

	// SQM that stays on keeps what the call does not set: the user's qdisc and script and a rate
	// of 0, with which sqm-scripts does not shape that direction
	const keep = before.sqm && want.sqm;
	const rate = function(dir) {
		const given = args['sqm_' + dir];
		return +((given > 0) ? given : keep ? q[dir] : c.get('tuning', 'settings', 'sqm_' + dir)) || 0;
	};
	const dl = rate('download'), ul = rate('upload');

	if (want.sqm && (readfile('/etc/config/sqm') == null || (!keep && (dl <= 0 || ul <= 0))))
		return { error: 'SQM needs sqm-scripts and the download and upload rates' };

	const fw = first_section(c, 'firewall', 'defaults');
	if (fw) {
		c.set('firewall', fw, 'flow_offloading', (want.offload != 'none') ? '1' : '0');
		c.set('firewall', fw, 'flow_offloading_hw', (want.offload == 'hardware') ? '1' : '0');
		c.commit('firewall');
	}

	if (!c.get('network', 'globals'))
		c.set('network', 'globals', 'globals');
	c.set('network', 'globals', 'packet_steering', want.steering);
	c.commit('network');

	if (!c.get('cpufreq', 'settings'))
		c.set('cpufreq', 'settings', 'settings');
	c.set('cpufreq', 'settings', 'governor', want.governor);
	c.commit('cpufreq');

	// one queue on the WAN with SQM, none without it; those of other interfaces stay as they are
	let used = null;
	if (want.sqm) {
		used = (q || example_queue(queues))?.name || c.add('sqm', 'queue');
		c.set('sqm', used, 'enabled', '1');
		c.set('sqm', used, 'interface', wan_device(c));
		c.set('sqm', used, 'download', '' + dl);
		c.set('sqm', used, 'upload', '' + ul);
		if (!keep) {
			c.set('sqm', used, 'qdisc', 'cake');
			c.set('sqm', used, 'script', 'piece_of_cake.qos');
		}
	}
	for (let o in queues)
		if (o.wan && o.enabled && o.name != used)
			c.set('sqm', o.name, 'enabled', '0');
	c.commit('sqm');

	if (!c.get('tuning', 'settings'))
		c.set('tuning', 'settings', 'settings');
	c.set('tuning', 'settings', 'profile', name);
	if (dl > 0 && ul > 0) {
		c.set('tuning', 'settings', 'sqm_download', '' + dl);
		c.set('tuning', 'settings', 'sqm_upload', '' + ul);
	}
	c.commit('tuning');

	// WED is a module parameter: it takes effect at the next boot
	if (want.wed != before.wed)
		set_wed(want.wed);

	if (want.bridger)
		sh('/etc/init.d/bridger enable; /etc/init.d/bridger start');
	else
		sh('/etc/init.d/bridger stop; /etc/init.d/bridger disable');

	sh('/etc/init.d/firewall reload');
	sh('/etc/init.d/packet_steering reload');
	sh('/etc/init.d/cpufreq restart');
	if (want.sqm || length(queues)) {
		if (want.sqm)
			sh('/etc/init.d/sqm enable');
		sh('/etc/init.d/sqm restart');
	}

	const wed_running = read_trim(WED_PARAM);
	return {
		result: 'ok',
		profile: name,
		reboot_required: wed_running != null && (wed_running == 'Y') != want.wed,
		warnings: warnings(want, queues)
	};
}

const methods = {
	profiles: {
		call: function() {
			return { order: ORDER, profiles: PROFILES };
		}
	},
	status: {
		call: function() {
			return status();
		}
	},
	apply: {
		args: { profile: 'profile', settings: {}, sqm_download: 0, sqm_upload: 0, state: 'state' },
		call: function(request) {
			return apply(request.args);
		}
	}
};

return { 'luci.tuning': methods };
