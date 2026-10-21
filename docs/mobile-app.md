# Mobile app

What the infrastructure provides for the Axoview mobile app (React Native /
Expo). How the app signs in and calls the API is in the Axoview repository,
`docs/mobile-api.md`.

## What exists per environment

| | Dev | Prod |
|---|---|---|
| Cognito app client | `axoview-dev-mobile` | `axoview-prod-mobile` |
| Custom URL scheme | `axoview-dev` | `axoview` |
| Sign-in redirect | `axoview-dev://auth/callback` | `axoview://auth/callback` |
| Sign-out redirect | `axoview-dev://auth/logout` | `axoview://auth/logout` |
| API | `https://dev.<domain>/api/...` | `https://<domain>/api/...` |

- **Same accounts and workspaces as the web app.** The mobile client belongs to
  the same user pool, so a person signs in once per device and sees the same
  diagrams. The API accepts access tokens from both clients
  (`COGNITO_MOBILE_CLIENT_ID` in `axoview-runtime-config`).
- **A public client (no secret)**, authorization code with PKCE only. Google
  sign-in works through it like on the web, with no extra Google redirect URI:
  Google returns to Cognito, and Cognito returns to the app.
- **Tokens:** access 60 minutes, refresh 90 days (the web client keeps 30),
  revocable.
- **Separate schemes** for dev and prod, so a dev build and the store build can
  be installed side by side without catching each other's sign-ins.

Defined in `modules/environment/cognito.tf` (`mobile_app_scheme`, set in
`envs/<env>/main.tf`). The client ID and redirect reach the API through SSM
(`/axoview/<env>/deployment/cognito_mobile_*`) and `argocd-bootstrap.sh`. They
are also published in `GET /api/config` (`cognito.mobile`), so the app only
needs the site's URL.

## Building the app

Each Apply infrastructure run prints a `mobile_app_config` output:

```json
{
  "api_base_url": "https://<domain>",
  "cognito_domain": "https://axoview-prod-<account>.auth.ap-southeast-1.amazoncognito.com",
  "cognito_client_id": "...",
  "redirect_uri": "axoview://auth/callback",
  "logout_uri": "axoview://auth/logout",
  "identity_providers": ["Google"]
}
```

Only `api_base_url` has to be built into the app; the rest can be read from
`/api/config` at start. The Expo config needs the scheme (`"scheme": "axoview"`,
or `axoview-dev` for dev builds). Expo Go cannot be used for sign-in, because its
`exp://` redirect changes with every session. Use a development build.

## Things to know

- **Dev's WAF allowlist applies to phones too.** While `ACCESS_CONTROL_MODE` is
  `ON`, dev answers only the listed IPv4 addresses, so a phone on mobile data is
  blocked. Use Wi-Fi from an allowed network, or switch dev's access control to
  `OFF` while testing.
- **Changing the scheme** replaces the redirect URLs on the existing client (in
  place). Builds with the old scheme stop being able to sign in.
- **The custom scheme is a stopgap.** Another app can register the same scheme;
  PKCE keeps a stolen redirect useless without the app's verifier. Universal
  Links / App Links (an `https://` redirect plus `/.well-known` files on the
  site) close that gap. They need the iOS Team ID and bundle ID, and the Android
  package and signing-certificate fingerprint, once the app has them.
- **No rate limiting yet** on `/api/*`. Before a public app-store release,
  consider an AWS WAF rate-based rule on the prod distribution (about $6 a
  month).
