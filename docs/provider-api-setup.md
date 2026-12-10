# Erome and Hanime provider access

QuickTick now offers **Erome** and **Hanime** alongside Rule34, RedGIFs,
Pornhub, Eporner, Coomer, Kemono and NHentai. Hentai Haven is retained only for
previously saved content and is no longer a new feed choice.

The app attempts each provider's public endpoints directly. Direct access can
be denied by the provider, including HTTP 403 and Cloudflare verification. It
does not bypass those restrictions.

Two optional provider packages were supplied with the integration:

- `QuickTick-3romeadeon.zip`: Erome read-only album/search API, default port 8787.
- `QuickTick-Hanime-API-v0.1.0.zip`: Hanime catalog and normal-browser HLS
  resolver, default port 8788. Stream resolution requires `HANIME_BROWSER=1`
  and your own legitimate browser verification/session when required.

For either package, unpack it on a machine you control, run `npm ci
--ignore-scripts`, then `npm start`. Follow its README for settings, prerequisites,
limits and tests. Its default `127.0.0.1` listener is local to that machine.
If an iPhone must reach the service, expose **only an authorized HTTPS origin**
with appropriate authentication, TLS and rate limits; do not publish an
unprotected public scraping endpoint. Set the resulting `https://...` address
under **Settings → Provider access → Erome API URL / Hanime API URL**.

Leaving these fields empty preserves direct mode. Provider-specific URLs and
session state are never shared between providers. The app preserves older
downloads and their original provider identities.

Hanime's suggested Home topics are keywords/tags; quoted phrases such as
`"dark skin"` search as one phrase, and `-"dark skin"` excludes it. The
generated API and the direct v11 catalog both apply the same filters locally.

Neither ZIP is a pre-deployed service. Native playback is still subject to the
provider's actual network and account access rules.

## Hanime website account session

In QuickTick Settings → Provider access → Hanime account, select Sign in / manage Hanime account. Complete authentication using Hanime's own website. The isolated persistent WebKit data store retains the site's own session if the provider permits it. The existing website download panel uses the same store. No API key, password capture, cookie extraction, native authentication injection, or session sync is implemented. Sign-in success and offline entitlements are not inferred. Clear saved Hanime website session removes the local browser data only; use the website's own logout controls to revoke its session. Third-party top-level sign-in redirects are not supported. Live account login and permitted offline downloads require device testing.

### Troubleshooting website sign-in (build 46)

If the website reports a password-length error despite a correctly entered password, use the account panel's Browser options menu to try Desktop website or Mobile website. Changing mode reloads the page and retains the isolated website data store. Type the password again using the website's own form, without AutoFill for the first comparison. Reload or clear local website data if stale site state is suspected. Check the same sign-in in Safari if necessary; Safari uses a separate session and does not link the QuickTick account. No script reads or changes password fields, and website-side authentication rules are unchanged. The reported login issue has not been reproduced with a real account; these changes provide compatibility options and clearer navigation diagnostics, not a verified fix.

### Build 47 follow-up

New account-browser preferences default to Desktop website. Existing preferences are preserved; use the visible switch-mode button to reload in the alternate mode. Authentication remains entirely within the provider's own form. The actual password-validation issue still requires a real-device comparison. Shows now tries explicit portrait episode and series poster candidates in order, rejects decoded landscape/square frames, and displays a placeholder rather than a general preview if no suitable artwork is available. Real provider artwork has not been verified; landscape or square official artwork may also be excluded by this conservative policy.

## Build 48: provider reliability candidate

Explicit catalog poster fields are used without portrait-only rejection; known video still fields are still excluded. Hanime category chips are structured exact metadata filters. Erome adapter selection preserves attachment identity; archive Home retains a separate budget of up to 48 non-image and 12 image attachments within the existing 256 source-attachment safety cap. SpankBang uses a short bounded cache for identical queries and retains metadata only on transient transport/server errors. Explicit RedGIFs keyword filters are validated locally; the personalized ranker is unchanged. Pornhub has an isolated first-party website account panel; native access is separate. No password capture, cookie extraction or access bypass is implemented. Hanime password validation, live provider availability, original logo licensing, and the previous Home UI-test failure remain unverified. The UI test includes additional failure diagnostics; it has not been weakened. No actual provider assets have been bundled.
