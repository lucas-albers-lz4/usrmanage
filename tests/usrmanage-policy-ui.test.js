#!/usr/bin/env node
'use strict';
// Exercise the actual view handlers with the CLI/rpcd policy reply shape.
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const source = fs.readFileSync(path.join(__dirname, '../openwrt-feed/luci-app-usrmanage/htdocs/luci-static/resources/view/system/usrmanage.js'), 'utf8');
String.prototype.format = function(...args) { let i = 0; return this.replace(/%s/g, () => args[i++]); };
const policy = { preset: 'standard', label: 'Standard', min_length: 10, reject_username: true, require_lower: true, require_upper: true, require_digit: true, require_special: false };
const base = [{ users: [] }, { events: [] }, { ok: true, checks: [], incomplete: [] }, { preset: 'standard', label: 'Standard' }];
let reply, roleReply, readFails = false, modal, notifications = [], permission = true;
function E(tag, attrs = {}, children = []) {
 const node = { tag, attrs, children: Array.isArray(children) ? children : [children], value: '', checked: false,
  setAttribute(k, v) { this.attrs[k] = v; }, removeAttribute(k) { delete this.attrs[k]; }, getAttribute(k) { return this.attrs[k]; },
  addEventListener() {}, querySelector(tag) { return find(this, n => n.tag === tag); } };
 return node;
}
function find(node, pred) {
 if (!node || typeof node !== 'object') return null;
 if (pred(node)) return node;
 for (const child of node.children || []) { const found = find(child, pred); if (found) return found; }
 return null;
}
const byId = (root, id) => find(root, n => n.attrs && n.attrs['data-testid'] === id);
const rpc = { declare: ({ method }) => () => {
 if (method === 'set_policy') return Promise.resolve(reply);
 if (method === 'set_role') return Promise.resolve(roleReply);
 if (method === 'list' && readFails) return Promise.reject(new Error('Read unavailable'));
 return Promise.resolve(method === 'get_policy' ? policy : base[['list','audit','doctor','policy'].indexOf(method)]);
} };
const ui = {
 createHandlerFn: (target, method) => () => target[method](),
 addNotification: (a, node, kind) => notifications.push({ node, kind }),
 showModal: (title, children) => { modal = E('div', {}, children); },
 hideModal: () => { modal = null; }
};
const dom = { content: (node, children) => { node.children = Array.isArray(children) ? children : [children]; } };
const L = { hasViewPermission: () => permission };
const viewRoot = E('div');
const document = { getElementById: id => id === 'view' ? viewRoot : null };
const view = new Function('view', 'rpc', 'ui', 'dom', 'poll', 'E', 'L', '_', 'document', source)({ extend: x => x }, rpc, ui, dom, {}, E, L, s => s, document);
(async () => {
 const refreshView = view.refreshView;
 let refreshes = 0, refreshed;
 view.refreshView = () => { refreshes++; refreshed = view.render(base.concat([policy])); return Promise.resolve(); };
 const wrap = E('div');
 view.togglePolicyEditor(wrap, policy);
 const save = byId(wrap, 'usrmanage-policy-save');
 reply = { ...policy }; // Exact successful CLI response: no ok field.
 await save.attrs.click();
 assert.equal(refreshes, 1); assert.equal(notifications.pop().kind, 'info');
 assert(find(refreshed, n => n.children && n.children.includes('Password policy: Standard')));
 for (const rejected of [{ ok: false, error: 'invalid_policy' }, {}, { ...policy, ok: false }]) {
  reply = rejected; await save.attrs.click(); assert.equal(refreshes, 1); assert.equal(notifications.pop().kind, 'danger');
 }
 permission = true;
 let root = view.render(base.concat([null]));
 assert(byId(root, 'usrmanage-policy-unavailable')); assert(!byId(root, 'usrmanage-view-only-banner')); assert(!byId(root, 'usrmanage-add-user')); assert(!byId(root, 'usrmanage-configure-policy'));
 permission = false;
 root = view.render(base.concat([null]));
 assert(byId(root, 'usrmanage-view-only-banner')); assert(!byId(root, 'usrmanage-policy-unavailable')); assert(!byId(root, 'usrmanage-add-user'));
 root = view.render(base.concat([policy]));
 assert(!byId(root, 'usrmanage-add-user')); assert(!byId(root, 'usrmanage-configure-policy'));
 permission = true;
 root = view.render(base.concat([policy]));
 assert(byId(root, 'usrmanage-add-user')); assert(byId(root, 'usrmanage-configure-policy'));
 view.refreshView = refreshView;
 await view.refreshView();
 assert(byId(viewRoot, 'usrmanage-add-user'));
 roleReply = { ok: true };
 readFails = true;
 view.handleSetRole('example', 'readonly');
 await byId(modal, 'usrmanage-set-role-apply').attrs.click();
 assert.deepStrictEqual(notifications.map(({ node, kind }) => [node.children[0], kind]), [['Role updated', 'info']]);
 assert(find(viewRoot, n => n.children.includes('Unable to refresh User Management.')));
 assert(!byId(viewRoot, 'usrmanage-add-user'));
 readFails = false;
 await find(viewRoot, n => n.tag === 'button' && n.children.includes('Refresh')).attrs.click();
 assert(byId(viewRoot, 'usrmanage-add-user'));

 notifications = [];
 readFails = true;
 reply = { ...policy };
 const retryPolicyWrap = E("div");
 view.togglePolicyEditor(retryPolicyWrap, policy);
 await byId(retryPolicyWrap, "usrmanage-policy-save").attrs.click();
 assert.deepStrictEqual(notifications.map(({ node, kind }) => [node.children[0], kind]), [['Password policy saved', 'info']]);
 assert(find(viewRoot, n => n.children.includes('Unable to refresh User Management.')));

 notifications = [];
 roleReply = { ok: false, error: 'last_admin' };
 view.handleSetRole('example', 'admin');
 await byId(modal, 'usrmanage-set-role-apply').attrs.click();
 assert.deepStrictEqual(notifications.map(({ node, kind }) => [node.children[0], kind]), [['Failed: last_admin', 'danger']]);
 console.log('usrmanage policy and mutation UI tests passed');
})().catch(err => { console.error(err); process.exitCode = 1; });
