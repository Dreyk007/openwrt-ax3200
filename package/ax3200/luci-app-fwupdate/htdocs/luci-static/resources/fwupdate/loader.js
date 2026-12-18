'use strict';
'require rpc';
'require baseclass';

/* Loads the page and Overview notice of the active updater package (luci-app-fwupdate): it asks
 * the rpcd plugin for the source of a file in the active package, runs the leading require
 * statements the way LuCI does and compiles the module. A require of fwupdate.<name> resolves
 * to the package's own htdocs/fwupdate/<name>.js; every other require goes to L.require().
 * The package's translations are merged into window.TR before its code runs. */

const callSource = rpc.declare({ object: 'luci.fwupdate', method: 'source', params: [ 'path' ] });
const modules = {};
const kinds = {};

function makeError(code, message) {
	const e = new Error(message || code);
	e.code = code;
	return e;
}

function reason(err) {
	if (!err)
		return 'error';
	return err.code || err.message || String(err);
}

function source(path, tag) {
	return Promise.resolve(callSource(path)).then(function(res) {
		if (!res || typeof res.source != 'string' || typeof res.tag != 'string' || !res.tag)
			throw makeError((res && res.error) || 'source', (res && res.error) || 'no source');
		if (tag && res.tag != tag)
			throw makeError('tag', 'package tag changed');
		return res;
	}, function(err) {
		throw makeError('rpc', (err && err.message) || 'source request failed');
	});
}

function loadTranslations(tag) {
	const lang = ((document.documentElement.lang || '').split(/[-_]/)[0] || '').toLowerCase();
	if (!lang)
		return Promise.resolve();
	return source('i18n/' + lang + '.json', tag).then(function(res) {
		let tr;
		try {
			tr = JSON.parse(res.source);
		}
		catch (e) {
			return;
		}
		if (tr && typeof tr == 'object')
			window.TR = Object.assign(window.TR || {}, tr);
	}, function() {
		return;
	});
}

function compile(tag, path, sourceText) {
	const requirematch = /^require[ \t]+(\S+)(?:[ \t]+as[ \t]+([a-zA-Z_]\S*))?$/;
	const strictmatch = /^use[ \t]+strict$/;
	const depends = [];
	let args = '';

	for (let i = 0, off = -1, prev = -1, quote = -1, comment = -1, esc = false; i < sourceText.length; i++) {
		const chr = sourceText.charCodeAt(i);

		if (esc) {
			esc = false;
		}
		else if (comment != -1) {
			if ((comment == 47 && chr == 10) || (comment == 42 && prev == 42 && chr == 47))
				comment = -1;
		}
		else if ((chr == 42 || chr == 47) && prev == 47) {
			comment = chr;
		}
		else if (chr == 92) {
			esc = true;
		}
		else if (chr == quote) {
			const s = sourceText.substring(off, i), m = requirematch.exec(s);

			if (m) {
				const dep = m[1], as = m[2] || dep.replace(/[^a-zA-Z0-9_]/g, '_');
				if (dep.indexOf('fwupdate.') == 0)
					depends.push(loadModule(tag, 'htdocs/fwupdate/' + dep.substring(9).replace(/\./g, '/') + '.js'));
				else
					depends.push(L.require(dep));
				args += ', ' + as;
			}
			else if (!strictmatch.exec(s)) {
				break;
			}

			off = -1;
			quote = -1;
		}
		else if (quote == -1 && (chr == 34 || chr == 39)) {
			off = i + 1;
			quote = chr;
		}

		prev = chr;
	}

	return Promise.all(depends).then(function(instances) {
		let factory, cls;

		try {
			factory = eval('(function(window, document, L' + args + ') { ' + sourceText + ' })\n\n//# sourceURL=fwupdate-package-' + tag.replace(/[^A-Za-z0-9_.-]/g, '_') + '-' + path.replace(/[^A-Za-z0-9_.-]/g, '_') + '\n');
		}
		catch (e) {
			throw makeError('compile', (e && e.message) || 'syntax error');
		}

		try {
			cls = factory.apply(factory, [ window, document, L ].concat(instances));
		}
		catch (e) {
			throw makeError('run', (e && e.message) || 'exception');
		}

		if (typeof cls != 'function')
			throw makeError('class', 'module returned no class');

		try {
			return new cls();
		}
		catch (e) {
			throw makeError('instantiate', (e && e.message) || 'exception');
		}
	});
}

function loadModule(tag, path) {
	const key = tag + '\n' + path;
	if (!(key in modules)) {
		modules[key] = source(path, tag).then(function(res) {
			return compile(tag, path, res.source);
		});
	}
	return modules[key];
}

function loadKind(kind) {
	if (kinds[kind])
		return kinds[kind];

	const path = 'htdocs/fwupdate/' + kind + '.js';
	kinds[kind] = source(path).then(function(res) {
		const tag = res.tag;
		return loadTranslations(tag).then(function() {
			return compile(tag, path, res.source).then(function(impl) {
				return {
					tag: tag,
					impl: impl,
					requireModule: function(name) {
						return loadModule(tag, 'htdocs/fwupdate/' + name.replace(/\./g, '/') + '.js');
					}
				};
			});
		});
	});
	return kinds[kind];
}

/* LuCI takes a module's factory for a class and hands out an instance with these members. */
return baseclass.extend({
	loadPage: function() { return loadKind('page'); },
	loadNotice: function() { return loadKind('notice'); },
	reason: reason
});
