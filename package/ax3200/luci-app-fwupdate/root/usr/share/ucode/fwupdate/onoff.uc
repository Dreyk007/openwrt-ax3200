// The switch that turns the build updates off and on (luci-app-fwupdate). It is the only code
// that changes fwupdate.settings.disabled: '1' is off, absent or anything else is on.
// Off means: the init script starts neither the daemon nor the packages restore; fwupdate
// check and download and fwupdate-packages restore, retry, save and request refuse with
// "build updates are off"; the rpcd plugin answers every method but status and module with
// { error: 'off' }; the Overview page shows no notice; and /tmp/fwupdate is gone, so nothing
// of the last check, the download or the image is left.
// Reads /etc/config/fwupdate, /tmp/fwupdate/download.json and /etc/fwupdate/restore.json;
// writes /etc/config/fwupdate (disabled, enabled, notify), restarts /etc/init.d/fwupdate and
// removes /tmp/fwupdate. The task fwu-self-update adds its cache to turn_off().

'use strict';

import { stat } from 'fs';
import { cursor } from 'uci';
import { log, read_json, DIR, DOWNLOAD, CHECKING, STALE, RESTORE } from 'fwupdate.common';
import { features } from 'fwupdate.build';

function running(file) {
	const s = stat(file);
	return s != null && time() - s.mtime < STALE;
};

export function is_off() {
	return cursor().get('fwupdate', 'settings', 'disabled') == '1';
};

// null when the module is off now, 'busy' while a check, a download or the restore of the
// packages runs (let it finish first)
export function turn_off() {
	if (running(CHECKING))
		return 'busy';
	const dl = read_json(DOWNLOAD);
	if (dl && dl.state == 'downloading' && time() - (dl.started || 0) < STALE)
		return 'busy';
	const rs = read_json(RESTORE);
	if (rs && rs.state == 'running')
		return 'busy';

	if (features.packages && rs && (rs.state in [ 'pending', 'waiting' ])) {
		const api = require('fwupdate.packages_api');
		api.cancel();
	}

	const c = cursor();
	c.set('fwupdate', 'settings', 'disabled', '1');
	c.set('fwupdate', 'settings', 'enabled', '0');
	c.set('fwupdate', 'settings', 'notify', '0');
	c.commit('fwupdate');

	system('/etc/init.d/fwupdate restart >/dev/null 2>&1');
	system([ 'rm', '-rf', DIR ]);
	log('build updates turned off');
	return null;
};

export function turn_on() {
	const c = cursor();
	c.delete('fwupdate', 'settings', 'disabled');
	c.set('fwupdate', 'settings', 'enabled', '1');
	c.set('fwupdate', 'settings', 'notify', '1');
	c.commit('fwupdate');

	system('/etc/init.d/fwupdate restart >/dev/null 2>&1');
	log('build updates turned on');
};
