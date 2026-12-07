# QuickTick 1.3 (build 45) — experimental release candidate

- Includes the isolated JoyTag photographic scene-metadata benchmark and a CI syntax/CLI smoke check. No JoyTag weights are packaged in the IPA, no production model routing is changed, and actual inference accuracy or device latency has not yet been measured.
- Corrects the WebKit destination callback signature reported by Xcode 26.3 in the prior archive failure.
- Keeps existing playback/cache paths unchanged; model evaluation must not introduce inference on the first-paint or playback path.
- Native archive, simulator tests, device playback, and provider-authorized offline transfers remain verification gates. A successful archive does not prove offline provider compatibility.

This is a stacked draft release candidate based on PR #29, not a merge into main.
