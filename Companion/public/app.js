'use strict';
const $ = id => document.getElementById(id);
const DRAFT_KEY = 'vaulty.pending.v1';
let session = null, pending = null, sending = false, locked = false, storageOK = true;
let registration = null, installPrompt = null, booting = false;
const ios = /iPad|iPhone|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
const standalone = matchMedia('(display-mode: standalone)').matches || navigator.standalone;
try {
  const saved = JSON.parse(localStorage.getItem(DRAFT_KEY) || 'null');
  if (saved && typeof saved.text === 'string' && saved.text.length <= 2000 && /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(saved.requestId)) {
    pending = { text: saved.text, requestId: saved.requestId };
    locked = true;
  }
} catch { storageOK = false; }
function show(id, visible = true) { $(id).hidden = !visible; }
function text(id, value) { $(id).textContent = value; }
function savePending() {
  try {
    if (pending) localStorage.setItem(DRAFT_KEY, JSON.stringify({ text: pending.text, requestId: pending.requestId }));
    else localStorage.removeItem(DRAFT_KEY);
  } catch { storageOK = false; }
  text('draft-note', storageOK ? 'Only your pending draft is stored on this device.' : 'Device storage unavailable. Keep this page open to retain your draft.');
}
function connection(message, state = 'offline') {
  text('connection-text', message); $('connection').dataset.state = state;
  show('reconnect', state !== 'online');
}
class APIError extends Error { constructor(message, status) { super(message); this.status = status; } }
async function api(path, { body, timeout = 20000 } = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeout);
  try {
    const response = await fetch(path, {
      method: body === undefined ? 'GET' : 'POST', credentials: 'same-origin', cache: 'no-store',
      headers: body === undefined ? {} : { 'Content-Type': 'application/json', ...(path === '/api/pair' ? {} : { 'X-Vaulty-CSRF': session?.csrf || '' }) },
      body: body === undefined ? undefined : JSON.stringify(body), signal: controller.signal
    });
    const data = await response.json().catch(() => ({}));
    if (!response.ok) {
      if (response.status === 401) unpair();
      throw new APIError(typeof data.error === 'string' ? data.error : `Request failed (${response.status}).`, response.status);
    }
    return data;
  } catch (error) {
    if (!(error instanceof APIError)) {
      connection(navigator.onLine ? 'Mac unreachable · check Vaulty and your connection' : 'You’re offline · reconnect to reach your Mac');
      throw new APIError(error.name === 'AbortError' ? 'The Mac did not respond in time. Your pending message is safe to retry.' : 'Can’t reach your Mac. Check that Vaulty is running and your private connection is on.', 0);
    }
    throw error;
  } finally { clearTimeout(timer); }
}
function unpair() {
  session = null;
  $('messages').replaceChildren();
  show('pair-view'); show('chat-view', false); show('composer-wrap', false);
  text('device-name', 'Not paired yet.');
  for (const id of ['disconnect', 'enable-push', 'disable-push', 'test-push']) show(id, false);
  text('push-status', 'Pair this device first. Notification previews never include your conversation.');
  connection('Pair this device to your Mac');
}
function applySession(data) {
  if (!data.paired || !data.csrf) throw new Error('The Mac returned an incomplete session. Try reconnecting.');
  session = data;
  show('pair-view', false); show('chat-view'); show('composer-wrap'); show('disconnect');
  text('device-name', data.device?.name || 'This device');
  connection(data.agentOnline === false ? 'Mac connected · Momentum is not running' : 'Connected to your Mac', data.agentOnline === false ? 'offline' : 'online');
  configured(data.configured);
  pushState(); renderDraft();
}
function configured(value) {
  show('account-state', value === false || session?.agentOnline === false);
  text('account-state', value === false ? 'Momentum needs an account. Sign in to Momentum in Vaulty on your Mac, then reconnect here.' : 'Momentum is not running on your Mac. Open Vaulty there, then try again.');
}
function renderHistory(data) {
  if (!Array.isArray(data.messages)) throw new Error('The Mac returned an incomplete conversation. Reload to try again.');
  $('messages').replaceChildren();
  for (const item of data.messages) {
    if (typeof item.text !== 'string' || !['user', 'assistant', 'system'].includes(item.role)) continue;
    const node = document.createElement('p');
    node.className = `message ${item.role}`;
    node.textContent = item.text;
    node.setAttribute('aria-label', item.role === 'user' ? 'You' : item.role === 'assistant' ? 'Momentum' : 'Status');
    $('messages').append(node);
  }
  configured(data.configured);
  show('empty-state', !$('messages').children.length);
  const error = data.error || (data.ok === false ? 'Conversation unavailable. Try reloading.' : '');
  text('history-error', typeof error === 'string' ? error : 'Conversation unavailable.');
  show('history-error', !!error); show('refresh-history', !!error);
}
async function loadHistory() {
  try { renderHistory(await api('/api/history')); }
  catch (error) { text('history-error', error.message); show('history-error', !!session); show('refresh-history', !!session); }
}
async function boot() {
  if (booting || sending) return;
  booting = true; $('reconnect').disabled = true;
  try { applySession(await api('/api/session')); await loadHistory(); }
  catch (error) {
    if (!session) { show('pair-view'); text('pair-error', error.status === 401 ? '' : error.message); }
    else { text('history-error', error.message); show('history-error'); }
  } finally { booting = false; $('reconnect').disabled = false; }
}
function resizeComposer() {
  $('message').style.height = 'auto';
  $('message').style.height = `${Math.min($('message').scrollHeight, 132)}px`;
  text('char-count', `${$('message').value.length} / 2000`);
}
function renderDraft() {
  $('message').value = pending?.text || '';
  $('message').readOnly = locked || sending;
  $('send').disabled = sending || locked || !pending?.text.trim();
  $('disconnect').disabled = sending;
  show('pending-state', !!pending && locked);
  show('retry-send', !!pending && locked && !sending);
  show('discard-pending', !!pending && locked && !sending);
  text('pending-status', sending ? 'Momentum is thinking. This can take a few minutes. Keep this page open.' : 'A message is pending. Retry uses the same message ID, so your Mac can avoid sending it twice.');
  resizeComposer(); savePending();
}
$('message').addEventListener('input', () => {
  if (locked || sending) return;
  const value = $('message').value;
  pending = value ? { text: value, requestId: pending?.requestId || crypto.randomUUID() } : null;
  savePending(); $('send').disabled = !value.trim(); resizeComposer();
});
async function send() {
  if (sending || !pending?.text.trim() || !session) return;
  sending = true; locked = true; renderDraft();
  try {
    // Refresh CSRF without replaying a failed mutation automatically.
    applySession(await api('/api/session'));
    const result = await api('/api/chat', { body: { requestId: pending.requestId, text: pending.text }, timeout: 285000 });
    renderHistory(result);
    if (result.ok !== true) throw new Error(typeof result.error === 'string' ? result.error : 'Momentum couldn’t finish. Retry this same message when your Mac is ready.');
    pending = null; locked = false; savePending();
  } catch (error) {
    text('pending-status', `${error.message} Retry keeps the same message ID.`);
    if (!session) text('pair-error', 'Your session has ended. Pair again to retry your pending message.');
  } finally {
    const status = $('pending-status').textContent;
    sending = false; renderDraft();
    if (pending) text('pending-status', status);
    if (session) $('pending-state').scrollIntoView({ block: 'nearest', behavior: 'auto' });
  }
}
$('composer').addEventListener('submit', event => { event.preventDefault(); send(); });
$('message').addEventListener('keydown', event => {
  if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) { event.preventDefault(); if (!locked) send(); }
});
$('retry-send').addEventListener('click', send);
$('discard-pending').addEventListener('click', () => {
  if (!confirm('Discard this pending message from this device? If the Mac already received it, this won’t remove it from the conversation.')) return;
  pending = null; locked = false; renderDraft(); $('message').focus();
});
$('pair-form').addEventListener('submit', async event => {
  event.preventDefault(); $('pair-button').disabled = true; text('pair-error', 'Connecting…');
  try {
    const code = $('pair-code').value.trim().toUpperCase();
    const name = $('pair-name').value.trim();
    if (!/^[A-Z0-9]{8}$/.test(code) || !name) throw new Error('Enter the 8-character code and a name for this device.');
    await api('/api/pair', { body: { code, name } });
    $('pair-code').value = '';
    applySession(await api('/api/session')); text('pair-error', ''); await loadHistory();
  } catch (error) { text('pair-error', error.message); }
  finally { $('pair-button').disabled = false; }
});
$('reconnect').addEventListener('click', boot);
$('refresh-history').addEventListener('click', loadHistory);
function settings(open) { show('settings', open); $('settings-toggle').setAttribute('aria-expanded', String(open)); if (open) pushState(); }
$('settings-toggle').addEventListener('click', () => settings($('settings').hidden));
$('settings-close').addEventListener('click', () => settings(false));
const installHelp = ios ? (standalone ? 'Vaulty is on your Home Screen. Notifications need iOS / iPadOS 16.4 or later.' : 'On iPhone or iPad: open this page in Safari, tap Share, then Add to Home Screen → Open as Web App. Open Vaulty from that icon to enable notifications.') : /Android/.test(navigator.userAgent) ? 'For an app-like view, use your browser menu → Install app or Add to Home screen.' : 'Keep your Mac awake and Vaulty running. You can install this app from a supported browser’s address bar.';
text('install-help', installHelp); text('pair-install', installHelp);
window.addEventListener('beforeinstallprompt', event => { event.preventDefault(); installPrompt = event; show('install-button'); });
$('install-button').addEventListener('click', async () => {
  if (!installPrompt) return;
  await installPrompt.prompt(); installPrompt = null; show('install-button', false);
});
window.addEventListener('appinstalled', () => { installPrompt = null; show('install-button', false); });
function pushSupported() { return isSecureContext && 'serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window && (!ios || standalone); }
function pushState() {
  for (const id of ['enable-push', 'disable-push', 'test-push']) show(id, false);
  if (!session) return;
  if (!pushSupported()) { text('push-status', ios && !standalone ? 'Add Vaulty to your Home Screen, then open it there to enable notifications. No permission is requested until you tap Enable.' : 'Push isn’t supported here. Use an up-to-date browser over HTTPS. You can still chat while this page is open.'); return; }
  if (Notification.permission === 'denied') {
    text('push-status', 'Notifications are blocked. Allow them in your browser or device notification settings for Vaulty, then reopen this app.');
    show('disable-push', !!session.pushEnabled); return;
  }
  text('push-status', session.pushEnabled ? 'Enabled for this device. Previews only say to open Vaulty.' : 'Get a quiet nudge when Momentum has a message. Conversation text stays private.');
  show('enable-push', !session.pushEnabled); show('disable-push', !!session.pushEnabled); show('test-push', !!session.pushEnabled);
}
function vapidKey(value) {
  const base64 = value.replace(/-/g, '+').replace(/_/g, '/');
  return Uint8Array.from(atob(base64.padEnd(Math.ceil(base64.length / 4) * 4, '=')), char => char.charCodeAt(0));
}
$('enable-push').addEventListener('click', async () => {
  if (!session || !pushSupported()) return;
  $('enable-push').disabled = true; text('settings-feedback', '');
  let subscription = null, created = false;
  try {
    // Permission is requested only here, directly in the explicit click handler.
    const permission = await Notification.requestPermission();
    if (permission !== 'granted') { pushState(); text('settings-feedback', 'Notifications are off. You can enable them later in settings.'); return; }
    applySession(await api('/api/session'));
    if (!session.publicKey) throw new Error('Push is not configured on your Mac yet.');
    const worker = await workerReady();
    subscription = await worker.pushManager.getSubscription();
    if (!subscription) { subscription = await worker.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: vapidKey(session.publicKey) }); created = true; }
    await api('/api/push/subscribe', { body: { subscription: subscription.toJSON() } });
    session.pushEnabled = true; pushState(); text('settings-feedback', 'Notifications enabled.');
  } catch (error) {
    if (created && subscription) await subscription.unsubscribe().catch(() => {});
    text('settings-feedback', error.message);
  } finally { $('enable-push').disabled = false; }
});
async function workerReady() {
  if (!registration) throw new Error('The app shell is not ready yet. Reopen Vaulty and try again.');
  if (registration.active) return registration;
  return Promise.race([navigator.serviceWorker.ready, new Promise((_, reject) => setTimeout(() => reject(new Error('App installation is still finishing. Try again shortly.')), 12000))]);
}
async function browserUnsubscribe() {
  if (!registration) return;
  const subscription = await registration.pushManager.getSubscription();
  if (subscription && !(await subscription.unsubscribe())) throw new Error('Your browser could not remove its push subscription.');
}
$('disable-push').addEventListener('click', async () => {
  $('disable-push').disabled = true;
  try {
    applySession(await api('/api/session'));
    await api('/api/push/unsubscribe', { body: {} });
    session.pushEnabled = false; pushState();
    await browserUnsubscribe(); text('settings-feedback', 'Notifications turned off.');
  } catch (error) { text('settings-feedback', error.message); }
  finally { $('disable-push').disabled = false; }
});
$('test-push').addEventListener('click', async () => {
  $('test-push').disabled = true;
  try {
    applySession(await api('/api/session'));
    const result = await api('/api/push/test', { body: {} });
    text('settings-feedback', result.accepted === true ? 'The push service accepted the test. This does not confirm delivery; check your device notifications.' : 'The test was not accepted. Try again later.');
  } catch (error) { text('settings-feedback', error.message); }
  finally { $('test-push').disabled = false; }
});
$('disconnect').addEventListener('click', async () => {
  if (sending || !confirm('Disconnect this device? Its session and notifications will be revoked, and its pending draft will be cleared. Your Mac conversation stays intact.')) return;
  $('disconnect').disabled = true;
  try {
    applySession(await api('/api/session'));
    await api('/api/logout', { body: {} });
    pending = null; locked = false; savePending(); unpair();
    let message = 'This device is disconnected.';
    try { await browserUnsubscribe(); } catch { message += ' The Mac revoked notifications, but your browser could not clear its subscription. Remove Vaulty’s notification permission in device settings.'; }
    text('pair-error', message); settings(false);
  } catch (error) { text('settings-feedback', `Couldn’t confirm disconnection. ${error.message}`); }
  finally { $('disconnect').disabled = false; }
});
window.addEventListener('offline', () => connection('You’re offline · chat needs your Mac'));
window.addEventListener('online', boot);
if ('serviceWorker' in navigator && isSecureContext) {
  navigator.serviceWorker.register('/sw.js', { scope: '/' }).then(value => { registration = value; }).catch(() => text('settings-feedback', 'Offline app shell unavailable. Chat still works while connected.'));
}
renderDraft(); boot();
