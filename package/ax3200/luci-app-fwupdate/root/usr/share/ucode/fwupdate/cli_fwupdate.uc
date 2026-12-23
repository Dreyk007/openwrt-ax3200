// The command code of /usr/libexec/fwupdate: check, download, selftest and rpc. The launcher
// checks the switch, runs the active updater package's copy of this code when there is one,
// and falls back to this built-in copy when the package fails.
// Reads release.json, /tmp/fwupdate/status.json and the other state files; check and download
// write in /tmp/fwupdate.

'use strict';

import { access } from 'fs';
import { check } from 'fwupdate.release';
import { download, download_start, download_cancel } from 'fwupdate.image';
import { run, read_json, q, DIR, ETC } from 'fwupdate.common';
import { installed } from 'fwupdate.build';
import { rollback_download, rollback_start, rollback_cancel, rollback_install } from 'fwupdate.rollback';

// methods that the rpc command answers besides the plugin's own
const rpc_methods = {};
rpc_methods.download_start = () => download_start();
rpc_methods.download_cancel = () => download_cancel();
rpc_methods.rollback_start = (args) => rollback_start(args.tag || '');
rpc_methods.rollback_cancel = () => rollback_cancel();
rpc_methods.rollback_install = (args) => rollback_install(args);
rpc_methods.packages_close = () => ({
	result: (system([ '/usr/libexec/fwupdate-packages', 'close' ]) == 0) ? 'ok' : 'error'
});

function self_root() {
	const s = (type(SCRIPT_NAME) == 'string') ? SCRIPT_NAME : '';
	const m = match(s, /^(.*)\/cmd\/fwupdate\.uc$/);
	return m ? m[1] : '/usr/share/fwupdate';
}

// loads every module of the updater code and reads every state file it knows; 0 or 100
function selftest() {
	try {
		const root = self_root();
		const cmd = root + '/cmd/fwupdate-packages.uc';
		if (access(cmd)) {
			const modroot = access(root + '/ucode/fwupdate') ? root + '/ucode' : '/usr/share/ucode';
			const r = run('ucode -L ' + q(modroot) + ' ' + q(cmd) + ' status');
			if (r[0] != 0)
				return 100;
		}
		for (let f in [ DIR + '/status.json', DIR + '/download.json', DIR + '/release.json',
		                DIR + '/updater.json', DIR + '/bad.json', ETC + '/packages.json',
		                ETC + '/restore.json', '/usr/share/fwupdate/build.json' ])
			read_json(f);
		installed();
		return 0;
	}
	catch (e) {
		warn('selftest failed: ' + ((e && e.message) || e) + '\n');
		return 100;
	}
}

function rpc(method, raw) {
	let args = {};
	if (raw) {
		try {
			args = json(raw);
		}
		catch (e) {
			args = null;
		}
	}
	const fn = rpc_methods[method];
	if (type(fn) != 'function')
		return { error: 'no_method' };
	try {
		return fn(args || {});
	}
	catch (e) {
		return { error: 'call' };
	}
}

export function main(args) {
	const cmd = args[0] || '';

	switch (cmd) {
	case 'check':
		return check();
	case 'download':
		return download();
	case 'selftest':
		return selftest();
	case 'rollback':
		return rollback_download(args[1] || '');
	case 'rpc':
		print(sprintf('%J\n', rpc(args[1] || '', args[2] || '')));
		return 0;
	default:
		warn('usage: fwupdate check|download|selftest|rpc <method> <json>|rollback <tag>\n');
		return 1;
	}
};
