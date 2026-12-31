# Vaulty for Chrome

<img src="../Brand/vaulty-extension.png" alt="Vaulty blue safe" width="96">

[Chrome Web Store](https://chromewebstore.google.com/detail/okggojbahglmdnjbobloajijhoegfmop) (available after approval) · [Download Vaulty for Chrome 0.14.0](https://github.com/Jackson-G2/focusvault/releases/download/chrome-v0.14.0/vaulty-chrome-0.14.0.zip) · [Privacy policy](PRIVACY.md) · [Report a problem](https://github.com/Jackson-G2/focusvault/issues)

Vaulty blocks YouTube Shorts, Instagram Reels and Stories, Facebook Reels, fb.watch and TikTok. It hides known short-video links in supported feeds. The extension allows Facebook Ads Library, regular posts and Facebook and Instagram sign-in redirects. A separate system-wide site block can still prevent a page from loading.

**YouTube is restricted by default.** Without the Mac helper, the home feed, search and unlisted channels are blocked. The initial allowed channels are Alex Hormozi and MoreMozi. Change these in **Channel settings**. Shorts stay blocked even on allowed channels.

## Install from the Chrome Web Store

After approval, open the [Vaulty listing](https://chromewebstore.google.com/detail/okggojbahglmdnjbobloajijhoegfmop) in Chrome and choose **Add to Chrome**. Until then, use the ZIP below. Keep only one copy enabled per browser profile. The two builds have separate settings, so save your channel list before switching.

## Install the GitHub download

1. Download the ZIP above and extract it into a permanent folder.
2. Open `chrome://extensions`, enable **Developer mode** and select **Load unpacked**.
3. Choose the extracted folder containing `manifest.json`. Pin Vaulty for quick access to channel settings.
4. Reload open social tabs. Repeat the installation in each Chrome profile where you want filtering.

For source installs, select the `BrowserExtension` directory. To update an unpacked copy, replace its files in the same folder and click **Reload** on the extensions page.

## Choose channels

Open Vaulty in the toolbar, then **Channel settings**. Enter one @handle or channel ID per line. For a named channel you can also use the following format.

```text
Name | @handle | channel ID
```

Chrome may sync your channel choices across devices. No Vaulty account is needed.

## Optional Mac integration

The Mac helper accepts the GitHub build (`apgojdoelgpjfpmiohffnbkfcbjhjhob`) and the Chrome Web Store build (`okggojbahglmdnjbobloajijhoegfmop`). Use the YouTube control in the Mac app once to install the helper. For older installations, update Vaulty for Mac and complete a normal YouTube unlock to refresh the helper. When paired, the Mac lock replaces channel filtering. Complete a challenge and approve a 45-minute session on your Mac to watch longer videos. The extension can end a session early. If a paired helper disappears, YouTube stays locked.

## Build and test

From the repository root, run the following with Node.js and Python 3.

```sh
make extension-test
python3 scripts/package-extension.py
```

The script writes two ZIPs under `dist/`. The `vaulty-chrome` build keeps the development public key for the Mac helper. The `vaulty-store` upload leaves signing to the Chrome Web Store. Both builds share the same runtime files.

Site layouts change over time. [Open an issue](https://github.com/Jackson-G2/focusvault/issues) if a Reel slips through. Use a public example and remove private URL parameters.
