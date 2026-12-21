import type { KeyValueStore, Platform, StoreOffer, StorePurchase } from '../core/src/platform.js';
import { createSafetyGate } from '../core/src/safety/gate.js';
import { CALLBACK_URL } from './platform-constants.js';

export { AUTH_MESSAGE, CALLBACK_URL } from './platform-constants.js';

// Safari's side of the core: browser.storage, browser.tabs and the Wiro AI
// app's App Store purchases. Safari has no identity API (Apple: "Initiate an
// OAuth flow in a new tab"), so sign-in opens Wiro's sign-in page in a tab;
// Wiro sends the browser back to CALLBACK_URL, where the callback content
// script hands the address to the background, which finishes the sign-in
// (see background.ts).

// Safari checks a write against the area's quota as the characters already
// stored, minus the bytes of the value being replaced, plus the bytes of the
// new value. It counts a stored value that holds any non-ASCII character in
// UTF-16, two bytes a character, so replacing a long value like that (a job
// from a page whose title has an "é" or a "×") with a shorter one takes the
// sum below zero. The number wraps around, Safari refuses the write
// as "Exceeded storage quota" and keeps the old value, and every shorter write
// after it fails the same way: right-clicks stop opening anything until Safari
// restarts. With the old value removed there is nothing to subtract.
export async function setItem(area: browser.storage.StorageArea, key: string, value: unknown): Promise<void> {
  try {
    await area.set({ [key]: value });
  } catch (error) {
    if (!/quota/i.test(error instanceof Error ? error.message : String(error))) throw error;
    await area.remove(key);
    await area.set({ [key]: value });
  }
}

function store(area: browser.storage.StorageArea, areaName: string): KeyValueStore {
  return {
    async get<T>(key: string) {
      const values = await area.get(key);
      return values[key] as T | undefined;
    },
    set: (key, value) => setItem(area, key, value),
    remove: key => area.remove(key),
    onChanged(listener) {
      const handler = (changes: Record<string, browser.storage.StorageChange>, name: string) => {
        if (name !== areaName) return;
        listener(Object.fromEntries(Object.entries(changes).map(([key, change]) => [key, change.newValue])));
      };
      browser.storage.onChanged.addListener(handler);
      return () => browser.storage.onChanged.removeListener(handler);
    },
  };
}

// The Wiro AI app sells Wiro credit through the App Store, and the panel asks it
// through native messaging. Safari hands every message to the extension's
// handler in the app (SafariWebExtensionHandler.swift):
//   { type: 'store.open', offer }          -> { ok: true }
//   { type: 'store.pending' }              -> { purchases: StorePurchase[] }
//   { type: 'store.finish', transactionIds } -> { ok: true }
//   { type: 'store.signout' }              -> { ok: true }
// An answer with an `error` code is a refusal.
const NATIVE_APP = 'ai.wiro.safari.Extension';

const APP_REFUSALS: Record<string, string> = {
  APP_NOT_OPENED: 'The Wiro AI app did not open. Open it from the Applications folder, then try again.',
  OFFER_MISSING: 'The Wiro AI app did not get the offer. Try again.',
  NOT_SAVED: 'The Wiro AI app could not save this. Try again.',
  NOT_READ: 'The Wiro AI app could not read its purchases. Try again.',
  UNKNOWN_MESSAGE: 'This version of the Wiro AI app does not sell credits. Update it, then try again.',
};

async function askApp(message: Record<string, unknown>): Promise<Record<string, unknown>> {
  let answer: unknown;
  try {
    answer = await browser.runtime.sendNativeMessage(NATIVE_APP, message);
  } catch {
    throw new Error('The Wiro AI app did not answer. Open it once, then try again.');
  }
  if (!answer || typeof answer !== 'object') throw new Error('The Wiro AI app sent an answer the extension could not read.');
  const record = answer as Record<string, unknown>;
  const refusal = record['error'];
  if (typeof refusal === 'string' && refusal) throw new Error(APP_REFUSALS[refusal] ?? 'The Wiro AI app could not do this. Try again.');
  return record;
}

/** A purchase as the app lists it, or undefined without its id or signed transaction. */
function toPurchase(value: unknown): StorePurchase | undefined {
  if (!value || typeof value !== 'object') return undefined;
  const item = value as Record<string, unknown>;
  const id = item['transactionId'];
  const transactionId = typeof id === 'string' ? id : typeof id === 'number' && Number.isSafeInteger(id) ? String(id) : '';
  const { productId, signedTransaction, purchaseDate } = item;
  if (!transactionId || typeof signedTransaction !== 'string' || !signedTransaction) return undefined;
  // Wiro reads the product from the signed transaction too.
  return { transactionId, productId: typeof productId === 'string' ? productId : '', signedTransaction, ...(typeof purchaseDate === 'number' ? { purchaseDate } : {}) };
}

const appStore: NonNullable<Platform['store']> = {
  async openPaywall(offer: StoreOffer) {
    const answer = await askApp({ type: 'store.open', offer });
    if (answer['ok'] !== true) throw new Error('The App Store purchase window did not open. Try again.');
  },
  async pending() {
    const answer = await askApp({ type: 'store.pending' });
    const purchases = Array.isArray(answer['purchases']) ? answer['purchases'] : [];
    return purchases.map(toPurchase).filter((item): item is StorePurchase => item !== undefined);
  },
  async finish(transactionIds: string[]) {
    if (transactionIds.length === 0) return;
    const answer = await askApp({ type: 'store.finish', transactionIds });
    if (answer['ok'] !== true) throw new Error('The Wiro AI app did not close the purchases. They are checked again next time.');
  },
  // The app forgets the saved offer and its attribution customer id. The core
  // does not wait for the answer and ignores a failure.
  async signedOut() {
    await askApp({ type: 'store.signout' });
  },
};

const storage = store(browser.storage.local, 'local');
const safetyFile = (name: string) => browser.runtime.getURL(`safety/${name}`);

// By WebKit's rules a grant for *://*/* does not cover <all_urls>, so a check
// for <all_urls> can say no after "Always Allow on Every Website", and the panel
// asked again each time it opened. A check for *://*/* is right for both.
const everyWebsiteAllowed = () => browser.permissions.contains({ origins: ['*://*/*'] });

// Once some website is allowed, Safari answers a request for every website with
// yes, without asking and without allowing anything. It still asks about a
// website by name, so the request then also names wiro.ai, where the sign-in
// ends. This is read when the page opens: a request has to go out in the click.
const websitesToAsk = ['<all_urls>'];
void browser.permissions.getAll().then(({ origins = [] }) => {
  const every = origins.includes('<all_urls>') || origins.includes('*://*/*');
  if (origins.length > 0 && !every) websitesToAsk.push(`${new URL(CALLBACK_URL).origin}/*`);
});

export const safariPlatform: Platform = {
  name: 'safari',
  version: browser.runtime.getManifest().version,
  storage,
  session: store(browser.storage.session, 'session'),
  clientId: 'wiro-extension-safari',
  redirectUri: () => CALLBACK_URL,
  async launchAuth(url) {
    await browser.tabs.create({ url });
    // The background finishes the sign-in; the panel follows it through storage.
    return undefined;
  },
  openTab: url => void browser.tabs.create({ url }),
  // The panel counts in credits and sells them in the app.
  store: appStore,
  // Safari shows the right-click items only on websites the extension may use,
  // so the panel asks for every website (it must run inside a click).
  siteAccess: {
    granted: everyWebsiteAllowed,
    request: () => browser.permissions.request({ origins: websitesToAsk }).then(everyWebsiteAllowed),
  },
  // Prompts, pictures and clips are checked on the Mac before a run, and
  // results before they show, with the models packaged in safety/. Nothing is
  // sent anywhere to be checked.
  safety: createSafetyGate({
    storage,
    assets: { kernels: safetyFile('kernels.wasm'), image: safetyFile('image.bin'), text: safetyFile('text.bin'), vocabulary: safetyFile('vocab.txt') },
  }),
  // Templates that change real people stay out of the App Store build: effects
  // (Wiro's and PixVerse's effect templates), talking photos, lip sync and
  // dubbing, motion transfer (another clip's body movements and facial
  // expressions copied onto the person in a photo), try-on, face and identity
  // swaps, voice clones. Sound-effect models stay.
  hiddenCategories: ['wiro-effects', 'talking-head', 'virtual-try-on', 'face-swap', 'swap', 'voice-clone'],
  hiddenModels: /^pixverse\/effects |^sync\/|^\S*(?:lip-?sync|dubbing)|\bphotos? talk\b|face[ -]?swap|identity[ -]?swap|swaps? (?:a |the )?(?:person|people|faces?)\b|\bmotion[ -]?(?:control|transfer)\b|\bdreamactor\b/i,
};
