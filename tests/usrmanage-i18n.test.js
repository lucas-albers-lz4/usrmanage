#!/usr/bin/env node
'use strict';
/**
 * Guard: user-visible LuCI strings use _() and appear in the POT template.
 * Also requires menu.d / ACL description msgids for upstream i18n-scan parity.
 */
const fs = require('fs');
const path = require('path');

const views = [
	'usrmanage.js',
	'usrmanage-health.js'
].map(function(name) {
	return path.join(__dirname, '../openwrt-feed/luci-app-usrmanage/htdocs/luci-static/resources/view/system', name);
});
const pot = path.join(__dirname, '../openwrt-feed/luci-app-usrmanage/po/templates/luci-app-usrmanage.pot');

const potText = fs.readFileSync(pot, 'utf8');

/* Flatten gettext string bodies so multiline msgids are searchable. */
function flattenPoStrings(text) {
	const out = [];
	let buf = null;
	for (const line of text.split('\n')) {
		if (line.startsWith('msgid ')) {
			buf = line.slice(6);
			continue;
		}
		if (buf !== null) {
			if (line.startsWith('msgstr')) {
				const joined = buf.match(/"(?:\\.|[^"\\])*"/g);
				if (joined)
					out.push(joined.map(function(p) { return JSON.parse(p); }).join(''));
				buf = null;
			} else {
				buf += '\n' + line;
			}
		}
	}
	return out;
}
const potMsgids = flattenPoStrings(potText);

const re = /_\(\s*'((?:\\'|[^'])*)'\s*\)|_\(\s*"((?:\\"|[^"])*)"\s*\)/g;
const strings = new Set();

for (const view of views) {
	const src = fs.readFileSync(view, 'utf8');
	let m;
	while ((m = re.exec(src)) !== null) {
		strings.add((m[1] !== undefined ? m[1] : m[2]).replace(/\\'/g, "'").replace(/\\"/g, '"'));
	}
}

if (strings.size < 5) {
	console.error('expected more _() strings in views; found', strings.size);
	process.exit(1);
}

let missing = 0;
for (const s of strings) {
	if (!potMsgids.includes(s)) {
		console.error('missing from POT:', s);
		missing++;
	}
}

if (missing) {
	process.exit(1);
}

const dePo = path.join(__dirname, '../openwrt-feed/luci-app-usrmanage/po/de/luci-app-usrmanage.po');
if (!fs.existsSync(dePo)) {
	console.error('missing locale scaffolding:', dePo);
	process.exit(1);
}

/* Upstream i18n-scan bar: menu.d titles + ACL description strings. */
const required = [
	'User Management',
	'Device health',
	'Grant access to local UNIX user management',
	'Minimal LuCI shell for usrmanage web logins (no uci, no filesystem listing)',
	'Redacted device health for owned readonly LuCI logins',
	'Minimum ubus methods for stock diagnostic Status/Network pages (issue #156). No luci-base file list, no getWirelessDevices, no write.'
];
let requiredMissing = 0;
for (const s of required) {
	if (!potMsgids.includes(s)) {
		console.error('missing upstream-required from POT:', s);
		requiredMissing++;
	}
}
if (requiredMissing) {
	process.exit(1);
}

const rootRefs = ['#: root/usr/share/luci/menu.d/', '#: root/usr/share/rpcd/acl.d/'];
for (const prefix of rootRefs) {
	if (!potText.includes(prefix)) {
		console.error('missing POT #: prefix:', prefix);
		process.exit(1);
	}
}

console.log('usrmanage i18n tests passed (%d view strings + %d upstream-required)', strings.size, required.length);

