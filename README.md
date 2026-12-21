<div align="center">

<img src="https://raw.githubusercontent.com/wiroai/Wiro-Safari-Extension/main/.github/assets/wiro-logo.png" alt="Wiro AI" width="240">

# Wiro AI Extension for Safari on the Mac

Right-click any image, video, audio clip, text or page in Safari to run Wiro AI models: make a video, edit or upscale an image, restore a photo, read text aloud, transcribe, translate and more, with the price shown before every run.

**[Install Chrome Extension](https://chromewebstore.google.com/detail/wiro-ai-tools-for-images/cehkhdmppbnfeahegjjkdhangjelehab)** · **[Install Edge Add-on](https://microsoftedge.microsoft.com/addons/detail/wiro-ai-tools-for-images/obkibkhehpojlejdoinhlmoofalgaddg)** · **[Install Firefox Add-on](https://addons.mozilla.org/firefox/addon/wiro-ai/)** · **[Install on Naver Whale](https://store.whale.naver.com/detail/elgobhnkemhlhfakdmpijbknhehnkgle)**

[![Manifest V3](https://img.shields.io/badge/Manifest-V3-111111?style=for-the-badge&color=111111)](./manifest.json) [![Safari 16.4+ on macOS](https://img.shields.io/badge/Safari-16.4%2B%20on%20macOS-111111?style=for-the-badge&color=111111)](#build) [![TypeScript](https://img.shields.io/badge/TypeScript-111111?style=for-the-badge&color=111111)](./tsconfig.json) [![License: MIT](https://img.shields.io/badge/license-MIT-111111?style=for-the-badge&color=111111)](./LICENSE)

[Website](https://wiro.ai) · [Models](https://wiro.ai/models) · [Docs](https://wiro.ai/docs) · [Dashboard](https://wiro.ai/panel)

<img src="https://wiro.ai/images/koala/accent-heavy-koala.png" alt="Wiro AI koala mascot" width="60" />

</div>

Wiro puts its AI models one right-click away. Pick what you want done with an image, a video, an audio clip, selected text or the page, choose a model from the live Wiro catalog, and the result comes back in the Wiro panel. You sign in with your Wiro account, runs are paid with Wiro credits bought in the app through the App Store, and the panel shows the price before you start.

<p align="center">
  <img src=".github/assets/screenshots/01-photo-to-video.png" alt="The Wiro panel turning a photo of a dog into a video" width="49%">
  <img src=".github/assets/screenshots/02-page-to-video.png" alt="The Wiro panel sending a page to Wiro Studio to make a video" width="49%">
</p>
<p align="center">
  <img src=".github/assets/screenshots/03-brief-to-image.png" alt="The Wiro panel turning selected text into a magazine cover image" width="49%">
  <img src=".github/assets/screenshots/04-edit-video.png" alt="The Wiro panel editing a bike video so the trail is covered in snow" width="49%">
</p>
<p align="center">
  <img src=".github/assets/screenshots/05-models.png" alt="The models made for a job, sorted by price, popularity or date" width="49%">
  <img src=".github/assets/screenshots/06-song.png" alt="The Wiro panel turning selected lines into a song" width="49%">
</p>
<p align="center">
  <img src=".github/assets/screenshots/07-read-aloud.png" alt="The Wiro panel reading selected text aloud in a chosen voice" width="49%">
  <img src=".github/assets/screenshots/08-every-action.png" alt="Every Wiro action for an image, one right-click away" width="49%">
</p>
<p align="center">
  <img src=".github/assets/screenshots/09-translate.png" alt="The Wiro panel translating selected Spanish text into English" width="49%">
  <img src=".github/assets/screenshots/10-price.png" alt="The Wiro panel showing the price of an image edit before the run" width="49%">
</p>

## What you can do

| Right-click on | Actions |
| --- | --- |
| An image | make a video, edit with a prompt, upscale, restore an old photo, remove the background, blur faces, find objects, make a 3D model, ask about it, extract or translate its text, make a product ad, make a song from it |
| A video | edit with a prompt, upscale, add music, ask about it |
| An audio clip | transcribe it, change the voice |
| Selected text | generate an image or a video, read it aloud, turn it into a song, translate it, summarize it |
| A page | turn it into a video with Wiro Studio, ask about it |

Each action lists the Wiro models made for it, so new models show up without an update. Sort them by price, popularity or date and pick one; the panel asks only for what that model needs.

## How Safari differs

- **No side panel.** The toolbar button opens the panel as a popup. A right-click opens the panel in a tab (a second click reuses that tab), because Safari's popup closes as soon as focus moves.
- **No identity API.** Apple's guidance is to start the OAuth flow in a new tab. The sign-in opens Wiro's sign-in page in a tab; Wiro sends the browser back to `https://wiro.ai/extension/callback`; the callback content script hands that address to the background, which checks it and trades the one-time code for tokens (PKCE, the verifier never leaves the extension), then closes the tab. The panel follows the sign-in through storage. Sign-in uses Wiro's OAuth 2.1 server on `api.wiro.ai` with the extension's own OAuth client, `wiro-extension-safari`, and the extension then calls the Wiro API (`https://api.wiro.ai/v1`) directly. Version 0.2.0 asks everyone to sign in once more: the sign-in of earlier versions is ended and removed.
- **Credits from the App Store.** The Wiro AI app sells Wiro credit through the App Store. The panel shows prices and the balance in credits (1 credit = $0.01), Get credits opens the app's purchase window, and the extension hands each purchase to Wiro, which adds the credit to the signed-in account. Links to the wallet and run history on wiro.ai are left out.
- **Content rules, checked on the Mac.** Before a run, the extension checks the prompt, each picture and frames from each clip on the Mac, with word rules and two small models packaged in the app (`public/safety/`, about 8 MB). Before a result shows, it checks the result the same way. Nothing is sent anywhere to be checked, and a refused request is never sent or charged. Each model's own content filter runs at its strictest, and the settings that loosen it are not shown. Templates that change real people are left out of this build: Effects, Make it talk, Try it on, face swap, voice clone, lip sync and dubbing, motion transfer, and the fields that take a voice to copy or a sound for a video to follow. Uncensored models are left out of every build. A photo or clip of a person needs a one-time consent first. Repeated refused requests pause runs for 30 minutes, and every result has a Report button.
- **On the Mac.** Safari on iOS has no right-click menus for extensions.

## Install

Wiro AI for Safari comes inside the Wiro AI app for the Mac, which sells Wiro credit through the App Store. To run it from source, build it from this repository on your Mac, as below. In Chrome, Brave, Vivaldi or Arc, install Wiro AI from the [Chrome Web Store](https://chromewebstore.google.com/detail/wiro-ai-tools-for-images/cehkhdmppbnfeahegjjkdhangjelehab); in Edge, from [Microsoft Edge Add-ons](https://microsoftedge.microsoft.com/addons/detail/wiro-ai-tools-for-images/obkibkhehpojlejdoinhlmoofalgaddg); in Whale, from the [Naver Whale Store](https://store.whale.naver.com/detail/elgobhnkemhlhfakdmpijbknhehnkgle); in Firefox, from [Firefox Add-ons](https://addons.mozilla.org/firefox/addon/wiro-ai/).

## Build

Requirements: macOS with Xcode, Node.js 22 or newer and npm 10 or newer.

```bash
git clone --recurse-submodules https://github.com/wiroai/Wiro-Safari-Extension.git
cd Wiro-Safari-Extension
npm install
(cd core && npm install)
npm run typecheck
npm run build
npm test
npm run xcode
```

`npm test` opens the built panel in your Mac's own WebKit extension runtime with different website permissions and checks what the panel asks for. It needs macOS 15.4 or newer.

`npm run xcode` builds the app without signing, as a compile check. To run it, open `xcode/Wiro/Wiro.xcodeproj`, choose your team under Signing & Capabilities for both targets, and run the Wiro scheme. Then turn the extension on in Safari Settings > Extensions. A build signed only for development needs Develop > Allow Unsigned Extensions (show the Develop menu under Settings > Advanced).

After a core change: `git -C core pull origin main`, rebuild, and commit the new `core` pointer. After adding a file to `dist/`, add it to the extension target in Xcode as well.

## How it is built

The shared code (sign-in, the Wiro API client, actions, model gateway, pricing and the panel UI) lives in [Wiro-Extension-Core](https://github.com/wiroai/Wiro-Extension-Core), included here as the `core/` submodule. This repo adds the Safari parts:

- `src/platform.ts`: storage, tabs and the app's App Store purchases for the core. It asks the app through native messaging: `store.open` opens the purchase window, `store.pending` lists the purchases Wiro has not confirmed yet, and `store.finish` closes the ones Wiro took.
- `src/background.ts`: the background page (non-persistent; Safari did not always start a service worker at launch, and it keeps no right-click menus across a restart). It builds the right-click menus each time it starts, opens the panel for a click and finishes the sign-in.
- `src/callback.ts`: a content script that runs only on `https://wiro.ai/extension/callback`.
- `src/panel.ts`, `public/panel.html`: the panel, shown as the toolbar popup and in a tab.
- `manifest.json`: Manifest V3 for Safari 16.4 and later.
- `xcode/Wiro/`: the macOS app that carries the extension, made with `xcrun safari-web-extension-converter`. Its extension target points at the files in `dist/`.

## Mac App Store

Shipping the app on the Mac App Store needs an Apple Developer Program membership. The app sells Wiro credit as in-app purchases. In Xcode, choose Product > Archive, then upload to App Store Connect. The bundle identifiers are `ai.wiro.safari` (app) and `ai.wiro.safari.Extension` (extension).

## Permissions

| Permission | Why |
| --- | --- |
| `contextMenus` | the Wiro entries in the right-click menu |
| `storage` | the sign-in tokens, the tray, run history and the last model picked per action |
| `nativeMessaging` | asking the Wiro AI app for its App Store purchases of Wiro credit |
| content script on `https://wiro.ai/extension/callback*` | finishing the sign-in |
| website access (`<all_urls>`) | Safari shows an extension's right-click items only on websites it may use. The Sign in button asks for every website once (Always Allow on Every Website); the panel offers the same button until it is granted. If only some websites are allowed, Safari no longer asks about all of them: the Sign in button then asks for wiro.ai, where the sign-in ends, and the panel says where to allow the rest. The extension still reads only what you right-click. |

The extension reads only what a right-click hands it (the item's address, the selected text or the page address) and sends it to Wiro when you start a run. See the [Wiro privacy policy](https://wiro.ai/agreement/privacy-policy).

## More from Wiro AI

| Repository | What it is |
| --- | --- |
| [Wiro-Chromium-Extension](https://github.com/wiroai/Wiro-Chromium-Extension) | Wiro AI extension for Chrome, Edge, Opera, Whale and Brave |
| [Wiro-Firefox-Extension](https://github.com/wiroai/Wiro-Firefox-Extension) | Wiro AI add-on for Firefox |
| [Wiro-Extension-Core](https://github.com/wiroai/Wiro-Extension-Core) | Shared core of the Wiro AI browser extensions |
| [Wiro-MCP](https://github.com/wiroai/Wiro-MCP) | Official MCP server for Wiro AI, [`@wiro-ai/wiro-mcp` on npm](https://www.npmjs.com/package/@wiro-ai/wiro-mcp) |
| [Wiro-Agent-Connectors](https://github.com/wiroai/Wiro-Agent-Connectors) | MCP connectors for Gmail, Shopify, YouTube, Notion and other services without an official MCP server, [`@wiro-ai/wiro-agent-connectors` on npm](https://www.npmjs.com/package/@wiro-ai/wiro-agent-connectors) |
| [Wiro-Plugin](https://github.com/wiroai/Wiro-Plugin) | Wiro AI plugin for Cursor, Claude Code, Gemini CLI, Devin, Antigravity and Kiro |
| [Wiro-Skills](https://github.com/wiroai/Wiro-Skills) | Agent skills for images, image edits, video, music, speech, transcripts, 3D and model search |
| [Wiro-LLM](https://github.com/wiroai/Wiro-LLM) | Vercel AI SDK provider for chat, images, speech, transcription and video |
| [Swift-QuickStart](https://github.com/wiroai/Swift-QuickStart) | WiroKit, the Wiro AI SDK for iOS |
| [Kotlin-QuickStart](https://github.com/wiroai/Kotlin-QuickStart) | WiroKit, the Wiro AI SDK for Android |
| [Dart-QuickStart](https://github.com/wiroai/Dart-QuickStart) | Wiro AI SDK for Dart and Flutter, [`wiro` on pub.dev](https://pub.dev/packages/wiro) |
| [ReactNative-QuickStart](https://github.com/wiroai/ReactNative-QuickStart) | Wiro AI SDK for React Native and Expo, [`@wiro-ai/wiro-react-native` on npm](https://www.npmjs.com/package/@wiro-ai/wiro-react-native) |
| [Swift-Realtime](https://github.com/wiroai/Swift-Realtime) | Realtime voice AI example for iOS |
| [Kotlin-Realtime](https://github.com/wiroai/Kotlin-Realtime) | Realtime voice AI example for Android |
| [Dart-Realtime](https://github.com/wiroai/Dart-Realtime) | Realtime voice AI example for Flutter |
| [ReactNative-Realtime](https://github.com/wiroai/ReactNative-Realtime) | Realtime voice AI example for React Native |
| [n8n-nodes-wiro](https://github.com/wiroai/n8n-nodes-wiro) | One Wiro AI node for n8n with a searchable model picker, [`@wiro-ai/n8n-nodes-wiro` on npm](https://www.npmjs.com/package/@wiro-ai/n8n-nodes-wiro) |
| [Wiro-Dify-Plugin](https://github.com/wiroai/Wiro-Dify-Plugin) | Wiro AI plugins for Dify: the LLM gateway as a model provider, plus image, video, speech and music tools |
| [Wiro-ComfyUI](https://github.com/wiroai/Wiro-ComfyUI) | Wiro AI nodes for ComfyUI |
| [Wiro-Hermes](https://github.com/wiroai/Wiro-Hermes) | Wiro AI plugins for Hermes Agent: image, video, audio and 3D tools, plus the LLM gateway as a model provider |
| [Wiro-Zed](https://github.com/wiroai/Wiro-Zed) | Wiro AI MCP server extension for Zed |
| [Wiro-Action](https://github.com/wiroai/Wiro-Action) | GitHub Action for Wiro AI models and the LLM gateway, [on the GitHub Marketplace](https://github.com/marketplace/actions/wiro-ai-action) |
| [Wiro-Raycast](https://github.com/wiroai/Wiro-Raycast) | Wiro AI extension for Raycast: image and video generation, LLM chat and model search |
| [Wiro-WordPress](https://github.com/wiroai/Wiro-WordPress) | Wiro AI plugin for WordPress: featured images, image edits, alt text, narration and SEO suggestions |
| [Wiro-Obsidian](https://github.com/wiroai/Wiro-Obsidian) | Wiro AI plugin for Obsidian: images, video, speech, music, transcription and text tools |
| [Wiro-Blender](https://github.com/wiroai/Wiro-Blender) | Wiro AI add-on for Blender: text to 3D, image to 3D and textures |
| [Wiro-Figma](https://github.com/wiroai/Wiro-Figma) | Wiro AI plugin for Figma: images, vectors, image edits and text |
| [Wiro-Next-Starter](https://github.com/wiroai/Wiro-Next-Starter) | Next.js starter for Wiro AI: Playground, image, video and audio tools, and LLM chat, ready for Vercel and Railway |
| [Wiro-Docs](https://github.com/wiroai/Wiro-Docs) | Source of the Wiro AI API docs |
| [wiroai.github.io](https://wiroai.github.io) | Every open-source project from Wiro AI on one page, with a page for each repository |

[Website](https://wiro.ai) · [Models](https://wiro.ai/models) · [Docs](https://wiro.ai/docs) · [X](https://x.com/wiroai)

## License

MIT, see [LICENSE](./LICENSE).
