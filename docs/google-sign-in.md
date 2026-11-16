# Google sign-in

"Continue with Google" goes through Cognito: Google signs the person in,
Cognito issues its own tokens, and the API and workspaces work exactly as for
email sign-in. Defined in `modules/identity/google_sign_in.tf`.

## Turning it on

1. **Google Cloud console** -> APIs & Services -> Credentials -> Create
   credentials -> OAuth client ID -> **Web application**. One client serves dev
   and prod. Under *Authorized redirect URIs* add each environment's
   `google_redirect_uri` output (shown at the end of its Apply infrastructure run):
   `https://axoview-<env>-<account>.auth.<region>.amazoncognito.com/oauth2/idpresponse`.
   Scopes used are `openid email profile` (basic; no Google verification review).
   Keep it separate from the Google Drive client.
2. **GitHub** -> Settings -> Secrets and variables -> Actions -> *Repository
   secrets*: `GOOGLE_OAUTH_CLIENT_ID` and `GOOGLE_OAUTH_CLIENT_SECRET`.
3. Run **Apply infrastructure** for dev (then prod).

Each environment has its own Cognito domain, so each needs its own redirect
URI in the Google client. If "Continue with Google" fails on one environment
with `redirect_uri_mismatch`, its `google_redirect_uri` is missing there.
Email sign-in works either way.

## Where the secret lives

```text
GitHub secrets  --Apply infrastructure, foundation step (EC2 runner)-->  Secrets Manager axoview/google-oauth
Secrets Manager  --each environment's Terraform-->  Cognito Google identity provider
```

- **Apply infrastructure** copies the GitHub secrets into the shared Secrets
  Manager secret `axoview/google-oauth` before any environment is planned:
  created when missing, updated when the GitHub secrets changed (rotation),
  left alone when they match.
- **No GitHub secrets set:** the stored secret is kept and used as is. After the
  first apply you can delete the GitHub secrets; Google sign-in keeps working.
- **Destroy shared infrastructure** keeps the secret unless you tick
  `delete_google_oauth_secret`. Kept, the next Apply infrastructure reuses it
  even with no GitHub secrets; deleted, it is gone immediately (no recovery
  window) and Google sign-in returns once the GitHub secrets are set again.
- Environment destroys never touch it.
- Without the secret, nothing about Google is created and the app shows email
  sign-in only.

The value is also copied into each environment's Cognito identity provider and
therefore its Terraform state (the private, encrypted state bucket). The EC2
runner may manage only this one secret (statement `ManageGoogleOAuthSecret` in
the runner-discovery policy, `envs/bootstrap/artifacts/main.tf`).

## One account per person

A pre sign-up Lambda (`lambda/cognito_pre_signup.py`) keeps one account per
email address:

- Google sign-in with the address of an existing **verified** email + password
  account is linked to that account: both methods open the same diagrams.
  Cognito refuses the very first sign-in right after linking; the app retries it
  once automatically.
- An unverified email + password account is never linked, so registering
  someone else's address cannot capture their Google sign-in.
- Email sign-up with an address that already signs in with Google is refused
  with "Use Continue with Google".

## Cost

Google users count as ordinary Cognito monthly active users (no separate
federation charge).
