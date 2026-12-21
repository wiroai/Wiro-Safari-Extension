import '../core/src/ui/styles.css';
import './popup-size.css';
import { mountPanel } from '../core/src/ui/app.js';
import { safariPlatform } from './platform.js';
import { PANEL_WHERE } from './platform-constants.js';

const root = document.getElementById('app');
if (root) mountPanel(root, safariPlatform);

// A right-click shows this tab again instead of opening another one, so the
// panel tab tells the background its id. The toolbar popup is not a tab and
// does not answer.
void browser.tabs.getCurrent().then(tab => {
  const tabId = tab?.id;
  if (tabId === undefined) return;
  browser.runtime.onMessage.addListener((message: unknown) =>
    (message as { type?: unknown } | undefined)?.type === PANEL_WHERE ? Promise.resolve({ tabId }) : undefined);
});
