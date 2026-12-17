// Injected into messages.google.com at document start (page world).
// Bridges web notifications to native ones, reports the unread count,
// and exposes helpers the native app calls (reply, open, new conversation).
(() => {
  if (window.__gm) return;

  const post = (msg) => {
    try { window.webkit.messageHandlers.gm.postMessage(msg); } catch (e) {}
  };
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const waitFor = async (fn, timeout = 4000, step = 100) => {
    const end = Date.now() + timeout;
    while (Date.now() < end) {
      try { const v = fn(); if (v) return v; } catch (e) {}
      await sleep(step);
    }
    return null;
  };

  // ---------------------------------------------------------------------------
  // Notifications -> native
  // ---------------------------------------------------------------------------
  const prefix = Math.random().toString(36).slice(2, 8);
  let seq = 0;
  const live = new Map();
  const recent = new Map();

  function fire(n, type) {
    const ev = new Event(type, { cancelable: true });
    try { n.dispatchEvent(ev); } catch (e) {}
    const h = n['on' + type];
    if (typeof h === 'function') { try { h.call(n, ev); } catch (e) {} }
  }

  class GMNotification extends EventTarget {
    constructor(title, options) {
      super();
      options = options || {};
      this.title = String(title == null ? '' : title);
      this.body = String(options.body == null ? '' : options.body);
      this.tag = String(options.tag == null ? '' : options.tag);
      this.icon = String(options.icon || '');
      this.badge = String(options.badge || '');
      this.image = String(options.image || '');
      this.data = options.data == null ? null : options.data;
      this.silent = !!options.silent;
      this.renotify = !!options.renotify;
      this.requireInteraction = !!options.requireInteraction;
      this.dir = options.dir || 'auto';
      this.lang = options.lang || '';
      this.actions = [];
      this.timestamp = Date.now();
      this.onclick = this.onshow = this.onclose = this.onerror = null;
      this.__id = prefix + '-' + (++seq);

      live.set(this.__id, this);
      if (live.size > 300) live.delete(live.keys().next().value);

      const key = this.title + '\u0000' + this.body;
      const last = recent.get(key);
      if (!last || Date.now() - last > 2500) {
        recent.set(key, Date.now());
        post({ type: 'notify', id: this.__id, title: this.title, body: this.body, tag: this.tag, silent: this.silent });
      }
      setTimeout(() => fire(this, 'show'), 0);
    }
    close() {
      if (live.delete(this.__id)) {
        post({ type: 'close', id: this.__id });
        fire(this, 'close');
      }
    }
    static get permission() { return 'granted'; }
    static requestPermission(cb) {
      if (typeof cb === 'function') { try { cb('granted'); } catch (e) {} }
      return Promise.resolve('granted');
    }
    static get maxActions() { return 2; }
  }
  try {
    Object.defineProperty(window, 'Notification', { value: GMNotification, writable: true, configurable: true });
  } catch (e) { window.Notification = GMNotification; }

  if (window.ServiceWorkerRegistration) {
    const p = ServiceWorkerRegistration.prototype;
    p.showNotification = function (title, options) { new GMNotification(title, options); return Promise.resolve(); };
    p.getNotifications = function () { return Promise.resolve([]); };
  }

  if (navigator.permissions && navigator.permissions.query) {
    const query = navigator.permissions.query.bind(navigator.permissions);
    navigator.permissions.query = (d) => {
      if (d && d.name === 'notifications') {
        return Promise.resolve({
          name: 'notifications', state: 'granted', status: 'granted', onchange: null,
          addEventListener() {}, removeEventListener() {}, dispatchEvent() { return false; },
        });
      }
      return query(d);
    };
  }

  // ---------------------------------------------------------------------------
  // Unread count -> dock badge
  // ---------------------------------------------------------------------------
  const UNREAD = '[data-e2e-is-unread="true"], .unread';
  function countUnread() {
    const items = document.querySelectorAll('mws-conversation-list-item');
    if (items.length) {
      let n = 0;
      items.forEach((it) => { if (it.matches(UNREAD) || it.querySelector(UNREAD)) n++; });
      return n;
    }
    const m = /\((\d+)\)/.exec(document.title || '');
    return m ? parseInt(m[1], 10) : 0;
  }
  let lastCount = -1;
  let countTimer = null;
  function scheduleCount() {
    if (countTimer) return;
    countTimer = setTimeout(() => {
      countTimer = null;
      const n = countUnread();
      if (n !== lastCount) { lastCount = n; post({ type: 'unread', count: n }); }
    }, 500);
  }
  function startObserver() {
    new MutationObserver(scheduleCount).observe(document.documentElement, {
      subtree: true, childList: true, characterData: true, attributes: true,
      attributeFilter: ['class', 'data-e2e-is-unread'],
    });
    scheduleCount();
  }
  if (document.documentElement) startObserver();
  else document.addEventListener('DOMContentLoaded', startObserver, { once: true });

  // ---------------------------------------------------------------------------
  // Conversation helpers
  // ---------------------------------------------------------------------------
  const norm = (s) => String(s || '').normalize('NFKC').replace(/\s+/g, ' ').trim().toLowerCase();
  const convPath = /\/web\/conversations\/(?!new\b)[^/?#]+/;

  function conversationLinks() {
    const all = [...document.querySelectorAll('a[href*="/web/conversations/"]')]
      .filter((a) => convPath.test(a.getAttribute('href') || ''));
    const inList = all.filter((a) => a.closest('mws-conversation-list-item'));
    return inList.length ? inList : all;
  }
  function nameOf(a) {
    const el = a.querySelector('[data-e2e-conversation-name], .name');
    const text = el ? el.textContent : (a.innerText || '').split('\n').find((s) => s.trim());
    return norm(text);
  }
  const isUnread = (a) => a.matches(UNREAD) || !!a.querySelector(UNREAD) ||
    !!(a.closest('mws-conversation-list-item') && a.closest('mws-conversation-list-item').querySelector(UNREAD));

  // Finds the conversation a notification belongs to. Exact name match first;
  // otherwise a single unread conversation whose name appears in the title.
  function findConversation(title) {
    const t = norm(title);
    if (!t) return null;
    const links = conversationLinks();
    const exact = links.filter((a) => nameOf(a) === t);
    if (exact.length) return exact.find(isUnread) || exact[0];
    const loose = links.filter((a) => {
      const n = nameOf(a);
      return n.length > 2 && isUnread(a) && (t.includes(n) || n.includes(t));
    });
    return loose.length === 1 ? loose[0] : null;
  }
  const pathOf = (a) => new URL(a.getAttribute('href'), location.href).pathname;
  const onConversation = () => convPath.test(location.pathname);

  // Opens the conversation for a notification: lets Google's own click handler
  // run first, then falls back to matching the conversation by name.
  async function openFor(id, title) {
    const before = location.pathname;
    const n = live.get(id);
    if (n) fire(n, 'click');
    const moved = await waitFor(() => onConversation() && location.pathname !== before, n ? 2500 : 1);
    if (moved) return location.pathname;
    const link = findConversation(title);
    if (!link) return null;
    const target = pathOf(link);
    if (location.pathname !== target) link.click();
    return (await waitFor(() => location.pathname === target, 5000)) ? target : null;
  }

  function composer() {
    return document.querySelector('[data-e2e-message-input-box]') ||
      document.querySelector('mws-message-compose textarea, mws-message-compose [contenteditable="true"]') ||
      document.querySelector('mws-conversation-container textarea, main textarea');
  }
  function composerText(el) { return el ? (el.isContentEditable ? el.textContent : el.value) || '' : ''; }
  function setText(el, text) {
    el.focus();
    if (el.isContentEditable) {
      document.execCommand('selectAll', false);
      document.execCommand('insertText', false, text);
    } else {
      const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set;
      setter.call(el, text);
    }
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
  }
  function sendButton() {
    return document.querySelector('[data-e2e-send-text-button]') ||
      document.querySelector('mws-message-send-button button, mws-message-send-button [role="button"]');
  }

  async function reply(id, title, text) {
    const path = await openFor(id, title);
    if (!path) return { ok: false, reason: 'no-conversation' };
    const box = await waitFor(composer, 5000);
    if (!box) return { ok: false, reason: 'no-composer' };
    if (location.pathname !== path) return { ok: false, reason: 'no-conversation' };
    setText(box, text);
    await sleep(150);
    const btn = await waitFor(() => { const b = sendButton(); return b && !b.disabled ? b : null; }, 1500);
    if (btn) btn.click();
    else {
      const opts = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true };
      box.dispatchEvent(new KeyboardEvent('keydown', opts));
      box.dispatchEvent(new KeyboardEvent('keypress', opts));
      box.dispatchEvent(new KeyboardEvent('keyup', opts));
    }
    const sent = await waitFor(() => !composerText(composer()).trim(), 4000);
    return sent ? { ok: true } : { ok: false, reason: 'not-confirmed' };
  }

  function newConversation() {
    const a = document.querySelector('[data-e2e-start-button], a[href$="/web/conversations/new"]');
    if (a) a.click();
    else location.href = 'https://messages.google.com/web/conversations/new';
  }

  window.__gm = { reply, openFor, newConversation, countUnread };
})();
