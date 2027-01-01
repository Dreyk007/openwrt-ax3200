// The command code of /usr/libexec/fwupdate-packages: the packages a user added to this build,
// installed again after an update made on the update page (*Build updates*). The
// launcher checks the switch, runs the active updater package's copy of this code when there is
// one, and falls back to this built-in copy when the package fails.
// Reads and writes the state files under /etc/fwupdate through fwupdate.packages.

'use strict';

import * as packages from 'fwupdate.packages';

export function main(args) {
	const cmd = args[0] || '';

	switch (cmd) {
	case 'list':
		print(sprintf('%J\n', packages.list()));
		return 0;
	case 'save': {
		const l = packages.save();
		print(sprintf('%J\n', l));
		return l ? 0 : 1;
	}
	case 'request':
		return packages.request(args[1]) ? 0 : 1;
	case 'forget':
		packages.forget();
		return 0;
	case 'boot':
		return packages.boot();
	case 'pending':
		return packages.pending();
	case 'restore':
		return packages.restore();
	case 'retry':
		return packages.retry();
	case 'cancel':
		return packages.cancel();
	case 'dismiss':
		return packages.dismiss();
	case 'close':
		return packages.close();
	case 'status':
		print(sprintf('%J\n', packages.status()));
		return 0;
	default:
		warn('usage: fwupdate-packages list|save|request <tag>|forget|boot|pending|restore|retry|cancel|dismiss|close|status\n');
		return 1;
	}
};
