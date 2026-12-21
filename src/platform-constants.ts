// Shared by the callback content script, the background and the panel. Kept
// apart from platform.ts so the content script stays a few lines long.

export const CALLBACK_URL = 'https://wiro.ai/extension/callback';
export const AUTH_MESSAGE = 'wiro.auth.callback';
// The background asks the open panel tab for its id before a right-click opens another one.
export const PANEL_WHERE = 'wiro.safari.panel.where';
