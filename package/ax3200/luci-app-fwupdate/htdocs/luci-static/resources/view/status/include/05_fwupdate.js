'use strict';
'require baseclass';
/* BEGIN SELF_UPDATE */
'require fwupdate.loader as loader';
/* END SELF_UPDATE */

/* The loader include of the Overview notice of this build. It loads the active updater
 * package's notice module through the rpcd plugin and runs it; on any failure it logs the
 * reason to the browser console and runs the built-in notice instead. */

const RESERVED = { constructor: 1, title: 1, load: 1, render: 1 };

function errorText(err) {
	if (!err)
		return 'unknown error';
	if (err.code)
		return err.message ? err.code + ': ' + err.message : err.code;
	return err.message || String(err);
}

function adopt(v, impl, builtin, tag) {
	v.__fwimpl = impl;
	v.__fwbuiltin = builtin;
	v.__fwtag = tag || null;
	const proto = Object.getPrototypeOf(impl);
	if (!proto)
		return;
	Object.getOwnPropertyNames(proto).forEach(function(name) {
		if (name in RESERVED)
			return;
		if (typeof impl[name] == 'function')
			v[name] = impl[name].bind(v);
	});
}

function loadBuiltinNotice(v) {
	return Promise.resolve(L.require('fwupdate.notice')).then(function(impl) {
		adopt(v, impl, true, null);
	});
}

let loadNoticeImpl;

/* BEGIN SELF_UPDATE */
loadNoticeImpl = function(v) {
	if (v.__fwfallback)
		return loadBuiltinNotice(v);
	return loader.loadNotice().then(function(res) {
		adopt(v, res.impl, false, res.tag);
		console.info('fwupdate: notice from updater package ' + res.tag);
	}, function(err) {
		if (!(err && err.code == 'builtin'))
			console.warn('fwupdate: using the built-in Overview notice: ' + errorText(err));
		return loadBuiltinNotice(v);
	});
};
/* END SELF_UPDATE */

/* BEGIN BUILTIN_ONLY */
loadNoticeImpl = function(v) {
	return loadBuiltinNotice(v);
};
/* END BUILTIN_ONLY */

return baseclass.extend({
	title: _('Build updates'),

	load: function() {
		const v = this;
		return loadNoticeImpl(v).then(function() {
			return Promise.resolve(v.__fwimpl.load.call(v));
		}).catch(function(err) {
			if (v.__fwbuiltin)
				throw err;
			console.warn('fwupdate: using the built-in Overview notice: ' + errorText(err));
			return loadBuiltinNotice(v).then(function() {
				return Promise.resolve(v.__fwimpl.load.call(v));
			});
		});
	},

	/* called on every refresh of the Overview page; the include itself shows no section */
	render: function(d) {
		const v = this;
		const fallback = function(err) {
			if (v.__fwbuiltin)
				throw err;
			console.warn('fwupdate: using the built-in Overview notice: ' + errorText(err));
			v.__fwfallback = true;
			return null;
		};
		try {
			const res = v.__fwimpl.render.call(v, d);
			if (res && typeof res.then == 'function')
				return res.catch(fallback);
			return res;
		}
		catch (err) {
			return fallback(err);
		}
	}
});
