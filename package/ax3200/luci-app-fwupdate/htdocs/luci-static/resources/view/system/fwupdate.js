'use strict';
'require view';
/* BEGIN SELF_UPDATE */
'require fwupdate.loader as loader';
/* END SELF_UPDATE */

/* The loader view of the update page of this build. It loads the active updater package's page
 * module through the rpcd plugin and runs it on this view; on any failure up to the end of the
 * first render it logs the reason to the browser console and runs the built-in page instead. */

const RESERVED = {
	constructor: 1, load: 1, render: 1, addFooter: 1,
	handleSave: 1, handleSaveApply: 1, handleReset: 1
};

function errorText(err) {
	if (!err)
		return 'unknown error';
	if (err.code)
		return err.message ? err.code + ': ' + err.message : err.code;
	return err.message || String(err);
}

function adopt(v, impl, fw_require, builtin, tag) {
	v.fw_require = fw_require;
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

function loadBuiltinPage(v) {
	return Promise.resolve(L.require('fwupdate.page')).then(function(impl) {
		adopt(v, impl, function(name) { return L.require('fwupdate.' + name); }, true, null);
	});
}

let loadPageImpl;

/* BEGIN SELF_UPDATE */
loadPageImpl = function(v) {
	return loader.loadPage().then(function(res) {
		adopt(v, res.impl, res.requireModule, false, res.tag);
		console.info('fwupdate: page from updater package ' + res.tag);
	}, function(err) {
		if (!(err && err.code == 'builtin'))
			console.warn('fwupdate: using the built-in page: ' + errorText(err));
		return loadBuiltinPage(v);
	});
};
/* END SELF_UPDATE */

/* BEGIN BUILTIN_ONLY */
loadPageImpl = function(v) {
	return loadBuiltinPage(v);
};
/* END BUILTIN_ONLY */

return view.extend({
	load: function() {
		const v = this;
		return loadPageImpl(v).then(function() {
			return Promise.resolve(v.__fwimpl.load.call(v));
		}).catch(function(err) {
			if (v.__fwbuiltin)
				throw err;
			console.warn('fwupdate: using the built-in page: ' + errorText(err));
			return loadBuiltinPage(v).then(function() {
				return Promise.resolve(v.__fwimpl.load.call(v));
			});
		});
	},

	render: function(loaded) {
		const v = this;
		return Promise.resolve().then(function() {
			return v.__fwimpl.render.call(v, loaded);
		}).catch(function(err) {
			if (v.__fwbuiltin)
				throw err;
			console.warn('fwupdate: using the built-in page: ' + errorText(err));
			return loadBuiltinPage(v).then(function() {
				return Promise.resolve(v.__fwimpl.load.call(v));
			}).then(function() {
				return Promise.resolve(v.__fwimpl.render.call(v));
			});
		});
	},

	/* the generic Save footer belongs to the settings form; off there is no form */
	addFooter: function() {
		if (this.data && this.data.off)
			return E([]);
		return this.super('addFooter', arguments);
	}
});
