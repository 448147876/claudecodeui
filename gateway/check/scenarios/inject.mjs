import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

import { APP_ROOT } from '../../config.mjs';

const INJECT = fs.readFileSync(path.join(APP_ROOT, 'gateway', 'public', 'static', 'inject.js'), 'utf8');

/** Runs inject.js in jsdom (a dev dependency) with a pre-filled localStorage. */
async function runInject(ctx, bootstrap, storage, prepare = () => {}) {
  let JSDOM;
  let VirtualConsole;
  try {
    ({ JSDOM, VirtualConsole } = await import('jsdom'));
  } catch {
    ctx.skip('未安装 jsdom（开发依赖）');
  }
  const navigations = [];
  const virtualConsole = new VirtualConsole();
  virtualConsole.on('jsdomError', (error) => {
    if (/navigation/i.test(error.message)) navigations.push(error.message);
  });
  const dom = new JSDOM('<!doctype html><html><head></head><body></body></html>', { url: 'http://gateway.test/', runScripts: 'outside-only', virtualConsole });
  for (const [key, value] of Object.entries(storage)) dom.window.localStorage.setItem(key, value);
  dom.window.__GW__ = bootstrap;
  prepare(dom.window);
  dom.window.eval(INJECT);
  return { window: dom.window, navigations };
}

export const injectScenarios = [
  ['POL-09b', '普通账号不再轮询用量或拦截发送快捷键（jsdom）', async (ctx) => {
    const requests = [];
    const timers = [];
    const { window } = await runInject(ctx, { account: 'projA', role: 'member', token: 't' }, { 'gw-account': 'projA' }, (win) => {
      win.fetch = async (url) => { requests.push(url); return { ok: true, json: async () => ({ blocked: true }) }; };
      win.setInterval = (fn, ms) => { timers.push(ms); return 1; };
      win.document.body.innerHTML = '<form data-slot="prompt-input"><textarea></textarea><button type="submit">Send</button></form>';
    });
    try {
      await Promise.resolve();
      await Promise.resolve();
      window.document.dispatchEvent(new window.Event('visibilitychange'));
      const textarea = window.document.querySelector('textarea');
      for (const modifiers of [{}, { ctrlKey: true }, { metaKey: true }, { altKey: true }, { shiftKey: true }]) {
        const event = new window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true, ...modifiers });
        textarea.dispatchEvent(event);
        assert.equal(event.defaultPrevented, false, JSON.stringify(modifiers));
      }
      assert.deepEqual(requests, [], 'no quota polling, including on visibility change');
      assert.deepEqual(timers, [], 'no quota polling timer');
      assert.equal(window.document.documentElement.classList.contains('gw-usage-blocked'), false);
      assert.doesNotMatch([...window.document.querySelectorAll('style')].map((style) => style.textContent).join('\n'), /gw-usage|prompt-input/);
    } finally {
      window.close();
    }
  }],

  ['AUTH-06', '切换账号时清空本地数据并写入新 token（jsdom）', async (ctx) => {
    const { window, navigations } = await runInject(ctx, { account: 'projB', role: 'member', token: 'token-B' }, { 'gw-account': 'projA', 'auth-token': 'token-A', 'draft-A': 'draft text' });
    assert.equal(window.localStorage.getItem('draft-A'), null, 'drafts of the previous account are gone');
    assert.equal(window.localStorage.getItem('gw-account'), 'projB');
    assert.equal(window.localStorage.getItem('auth-token'), 'token-B');
    assert.deepEqual(navigations, [], 'the internal clear does not log out');
  }],

  ['AUTH-14b', '同一账号重新打开页面只刷新 token，保留草稿（jsdom）', async (ctx) => {
    const { window } = await runInject(ctx, { account: 'projA', role: 'member', token: 'token-new' }, { 'gw-account': 'projA', 'auth-token': 'token-old', 'draft-A': 'keep me' });
    assert.equal(window.localStorage.getItem('draft-A'), 'keep me');
    assert.equal(window.localStorage.getItem('auth-token'), 'token-new');
  }],

  ['AUTH-07b', '上游退出（移除 token）会跳转到网关退出页（jsdom）', async (ctx) => {
    const { window, navigations } = await runInject(ctx, { account: 'projA', role: 'member', token: 't' }, {});
    window.localStorage.removeItem('some-other-key');
    assert.deepEqual(navigations, [], 'other keys do not log out');
    window.localStorage.removeItem('auth-token');
    assert.equal(navigations.length, 1, 'removing auth-token navigates away');
  }],

  ['AUTH-08b', '悬浮菜单：管理员有账号管理入口，普通账号没有（jsdom）', async (ctx) => {
    const admin = await runInject(ctx, { account: 'admin', role: 'admin', token: 't' }, {});
    const adminLinks = [...admin.window.document.querySelectorAll('#gw-menu a')].map((link) => link.getAttribute('href'));
    assert.deepEqual(adminLinks, ['/__gw/admin', '/__gw/logout']);
    const member = await runInject(ctx, { account: 'projA', role: 'member', token: 't' }, {});
    const memberLinks = [...member.window.document.querySelectorAll('#gw-menu a')].map((link) => link.getAttribute('href'));
    assert.deepEqual(memberLinks, ['/__gw/logout']);
  }],

  ['POL-06b', '仅管理员可见的插件：普通账号隐藏推荐卡片、离开已打开的插件 tab，管理员不变（jsdom）', async (ctx) => {
    const hiddenPlugins = [{ name: 'agent-monitor', repoUrl: 'https://github.com/notetook/cloudcli-plugin-agent-monitor' }];
    const card = (repoUrl) => `<div class="relative flex border border-dashed"><div class="p-4"><a href="${repoUrl}">repo</a><button>Install</button></div></div>`;
    const member = await runInject(ctx, { account: 'projA', role: 'member', token: 't', hiddenPlugins }, { 'gw-account': 'projA', activeTab: 'plugin:agent-monitor' });
    assert.equal(member.window.localStorage.getItem('activeTab'), 'chat');
    const rule = [...member.window.document.querySelectorAll('style')].map((style) => style.textContent).find((text) => text.includes('border-dashed'));
    assert.ok(rule, 'member page gets the hiding rule');
    const selector = rule.slice(0, rule.indexOf('{'));
    member.window.document.body.innerHTML = card(hiddenPlugins[0].repoUrl) + card('https://github.com/HandyS11/cloudcli-plugin-claude-usage');
    const cards = [...member.window.document.querySelectorAll('div.border-dashed')];
    assert.deepEqual(cards.map((element) => element.matches(selector)), [true, false], 'only the admin-only card is hidden');

    const kept = await runInject(ctx, { account: 'projA', role: 'member', token: 't', hiddenPlugins }, { 'gw-account': 'projA', activeTab: 'plugin:claude-usage' });
    assert.equal(kept.window.localStorage.getItem('activeTab'), 'plugin:claude-usage', 'other plugin tabs stay open');
    const admin = await runInject(ctx, { account: 'admin', role: 'admin', token: 't' }, { 'gw-account': 'admin', activeTab: 'plugin:agent-monitor' });
    assert.equal(admin.window.localStorage.getItem('activeTab'), 'plugin:agent-monitor');
    assert.ok(![...admin.window.document.querySelectorAll('style')].some((style) => style.textContent.includes('border-dashed')), 'admin page has no hiding rule');
  }],

  ['POL-08b', '提供方 CLI：普通账号隐藏更新按钮、仍显示版本，管理员不变（jsdom）', async (ctx) => {
    const row = '<div data-testid="provider-cli-version"><span id="version">Installed 1.0.0</span><button id="update">Update</button></div><button id="other">Other</button>';
    const rule = (window) => [...window.document.querySelectorAll('style')].map((style) => style.textContent).find((text) => text.includes('provider-cli-version'));
    const member = await runInject(ctx, { account: 'projA', role: 'member', token: 't' }, { 'gw-account': 'projA' });
    const memberRule = rule(member.window);
    assert.ok(memberRule, 'member page gets the hiding rule');
    const selector = memberRule.slice(0, memberRule.indexOf('{'));
    member.window.document.body.innerHTML = row;
    const { document } = member.window;
    assert.deepEqual(['update', 'other', 'version'].map((id) => document.getElementById(id).matches(selector)), [true, false, false], 'only the updater is hidden');
    const admin = await runInject(ctx, { account: 'admin', role: 'admin', token: 't' }, { 'gw-account': 'admin' });
    assert.equal(rule(admin.window), undefined, 'admin page has no hiding rule');
  }],
];
