// The build's values from /usr/share/fwupdate/build.json, which the package writes at build
// time, and the release file they name (/etc/<id>_release): installed(), the release tag
// pattern, tag ordering and the GitHub URL of the repository. Reads build.json and the release
// file; writes nothing.

'use strict';

import { readfile } from 'fs';

const BUILD = '/usr/share/fwupdate/build.json';

const value = (() => {
	const s = readfile(BUILD);
	const b = s ? (() => { try { return json(s); } catch (e) { return null; } })() : null;
	return (type(b) == 'object') ? b : {};
})();

export const build = value;
export const name = value.name || '';
// written only by the update script of a build for an image older than the modular updater,
// whose release file may name no repository; a build names it in the release file
export const repo = value.repo || '';
export const id = value.id || '';
export const protected_packages = (type(value.protected) == 'array') ? value.protected : [];
export const features = (type(value.features) == 'object') ? value.features : {};
export const api = (type(value.api) == 'int') ? value.api : 1;
export const support = (type(value.support) == 'string') ? value.support : '';
// the lowest release rollback offers when release.json names none (CONFIG_FWUPDATE_ROLLBACK_MIN)
export const rollback_min = (type(value.rollback_min) == 'string') ? value.rollback_min : '';
export const RELEASE = '/etc/' + id + '_release';

// vX.Y.Z-<id>-rN, the groups tag_key() numbers: the three version parts, then N
export const TAG_RE = regexp('^v([0-9]+)\\.([0-9]+)\\.([0-9]+)-' +
	replace(id, /[^A-Za-z0-9_]/g, '\\$&') + '-r([0-9]+)$');

export function installed() {
	const s = readfile(RELEASE) || '';
	const get = (k) => {
		const m = match(s, regexp('(^|\n)' + k + "='([^']*)'"));
		return m ? m[2] : '';
	};
	return { release: get('RELEASE'), repo: get('REPO'), commit: get('COMMIT') };
};

// The GitHub URL of the repository that publishes the releases: the REPO of the release file,
// else the repo of build.json; null when neither names one (a local build without a GitHub
// remote), so that there is nothing to check.
export function github(inst) {
	const ok = (r) => type(r) == 'string' && match(r, /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/);
	const r = (inst || {}).repo;
	return ok(r) ? 'https://github.com/' + r : ok(repo) ? 'https://github.com/' + repo : null;
};

export function tag_key(tag) {
	const m = (type(tag) == 'string') ? match(tag, TAG_RE) : null;
	return m ? map(slice(m, 1), (x) => +x) : null;
};

// a is a later release than b
export function later(a, b) {
	for (let i = 0; i < 4; i++)
		if (a[i] != b[i])
			return a[i] > b[i];
	return false;
};
