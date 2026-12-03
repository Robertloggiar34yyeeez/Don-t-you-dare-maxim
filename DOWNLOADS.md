# Native Download / Offline Feed Requirements

The web app records downloads but cannot provide the same persistent in-app experience as a native app. The iOS port should make this a first-class native feature.

## Direct files

Resolve an accessible direct media URL through the same provider/media endpoints used by web. Use background-capable URLSession downloads where practical. Move successful files from the temporary URL into an app-owned persistent directory such as `Application Support/Quicktick/Downloads/<provider>/<postKey>/`.

Persist a local thumbnail copy in the same record/directory so the Downloads feed works offline.

## HLS

For non-DRM HLS that the provider permits to be stored normally, use `AVAssetDownloadURLSession` / `AVAggregateAssetDownloadTask`. Persist the asset package location. Never attempt to remove DRM or bypass access restrictions.

## Hanime’s website downloads

For an episode with a valid Hanime page, QuickTick can open the original page in Safari. Use the site's Download control, then select the saved MP4, M4V, or MOV in QuickTick's **Import from Files** picker. The app copies only the selected local file and verifies that it can play offline before listing it in Downloads. The website handles access and any applicable download permissions; QuickTick does not import protected HLS packages, inspect browser credentials, or promise a file when the site does not offer one.

## Offline UI

Downloads must be viewable inside Quicktick in two ways:

1. **Downloads Feed** — normal scrolling cards with thumbnail, provider, tags/title, progress/state, play, retry/delete.
2. **Offline Immersive** — TikTok-style vertical feed backed exclusively by downloaded local file URLs / HLS asset packages. It must work in airplane mode.

Use the same pause/resume/double-tap-like/scrub/mute behavior where meaningful. Likes should still update Favorites and recommendations while offline, then cloud-sync those supported fields later.

## Sync boundary

Cloud sync should continue to sync Favorites/exclusions/preferences/supported auth state only. Do not upload local video files, local URLs or downloaded HLS packages. Keep download metadata local unless a future versioned, backwards-compatible cloud schema is explicitly introduced.

## Version 1.1: native HLS persistence

The downloader adapts the local URL bookmark persistence pattern from [AssetDownloadWrapper](https://github.com/t-osawa-009/AssetDownloadWrapper) (MIT, copyright 2020 Takuya Ohsawa; see THIRD_PARTY_ASSET_DOWNLOAD_WRAPPER_LICENSE.md). The current AVAssetDownloadConfiguration and background task machinery remain native to QuickTick. A verified local HLS package is playable in-app but not offered as a standalone export. Direct, verified video files remain exportable. No remote segment extraction, DRM removal or access-control bypass is implemented. Actual provider compatibility must be verified on a physical iOS device.
