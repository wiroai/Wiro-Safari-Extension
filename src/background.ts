import { buildMenus, jobFromClick, JOB_KEY, type MenusApi } from '../core/src/background/menus.js';
import { loadCatalog, withoutCategories } from '../core/src/catalog/catalog.js';
import { DEFAULT_CONFIG } from '../core/src/config.js';
import { OAuth } from '../core/src/auth/oauth.js';
import { AUTH_MESSAGE, CALLBACK_URL, safariPlatform } from './platform.js';
import { PANEL_WHERE } from './platform-constants.js';

// The background: builds the right-click menus, opens the panel for a click,
// and finishes the sign-in when wiro.ai sends the browser back.

const menus: MenusApi = {
  removeAll: () => browser.contextMenus.removeAll(),
  create(item) {
    browser.contextMenus.create({
      id: item.id,
      parentId: item.parentId,
      title: item.title,
      type: item.type ?? 'normal',
      contexts: item.contexts as browser.contextMenus.ContextType[] | undefined,
    });
  },
};

async function buildAllMenus(): Promise<void> {
  const catalog = withoutCategories(await loadCatalog(safariPlatform.storage, DEFAULT_CONFIG.catalogUrl), safariPlatform.hiddenCategories);
  await buildMenus(menus, catalog);
}

// One build at a time: two runs side by side would create the same ids twice.
let menusBuilt: Promise<void> = Promise.resolve();
function setUpMenus(): Promise<void> {
  menusBuilt = menusBuilt.then(buildAllMenus, buildAllMenus);
  return menusBuilt;
}

// Safari keeps no right-click menus across a restart, and does not always
// start the background on launch, so the menus are built every time this
// page starts, not only on install and startup.
void setUpMenus();
browser.runtime.onInstalled.addListener(() => void setUpMenus());
browser.runtime.onStartup.addListener(() => void setUpMenus());

// Safari has no side panel, and its toolbar popup closes when focus moves, so a
// right-click opens the panel in a tab. A second click reuses that tab.
// Safari does not fail tabs.update() for a tab that was closed, so a saved tab
// id cannot tell whether the panel is still open: the open panel tab answers
// with its id instead, and with no answer a new tab opens.
async function openPanelTab(): Promise<number | undefined> {
  const answer: unknown = await Promise.race([
    browser.runtime.sendMessage({ type: PANEL_WHERE }).catch(() => undefined),
    new Promise<undefined>(resolve => setTimeout(resolve, 500)),
  ]);
  const tabId = (answer as { tabId?: unknown } | undefined)?.tabId;
  return typeof tabId === 'number' ? tabId : undefined;
}

async function showPanel(): Promise<void> {
  const open = await openPanelTab();
  if (open !== undefined) {
    try {
      await browser.tabs.update(open, { active: true });
      return;
    } catch {
      // That tab closed a moment ago.
    }
  }
  await browser.tabs.create({ url: browser.runtime.getURL('panel.html') });
}

browser.contextMenus.onClicked.addListener((info, tab) => {
  const job = jobFromClick(info, tab);
  if (!job) return;
  void safariPlatform.session.set(JOB_KEY, job).then(showPanel, (error: unknown) => {
    console.error('Wiro could not keep the right-click job for the panel.', error);
  });
});

const oauth = new OAuth(safariPlatform, DEFAULT_CONFIG);

// Versions before 0.2.0 signed in somewhere else. After the update that sign-in
// is ended and dropped, and the panel asks for a new one.
browser.runtime.onInstalled.addListener(() => void oauth.dropOldSignIn());

interface AuthCallback {
  type: string;
  url: string;
}

browser.runtime.onMessage.addListener((message: unknown, sender: browser.runtime.MessageSender) => {
  const callback = message as AuthCallback | undefined;
  if (callback?.type !== AUTH_MESSAGE || typeof callback.url !== 'string') return undefined;
  // Only the callback content script on wiro.ai may finish a sign-in.
  if (sender.id !== browser.runtime.id || !sender.url?.startsWith(CALLBACK_URL) || !callback.url.startsWith(CALLBACK_URL)) return undefined;
  return oauth.completeSignIn(callback.url).then(
    () => {
      if (sender.tab?.id !== undefined) void browser.tabs.remove(sender.tab.id);
      return { ok: true };
    },
    (error: unknown) => ({ ok: false, error: error instanceof Error ? error.message : String(error) }),
  );
});
