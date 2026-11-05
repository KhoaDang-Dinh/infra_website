"""Cognito pre sign-up trigger: one account per person across sign-in methods.

Without it, signing up with email + password and later using "Continue with
Google" (same address) creates two separate Cognito users with separate
workspaces.

- External provider sign-up (Google): if a native (email + password) user
  with the same address exists AND both sides have a verified address, link the
  Google identity to that user, so both sign-in methods open the same account.
  The Google user is confirmed automatically (Google verified the address).
- Native sign-up: refused when the address already belongs to a Google
  account, with a message telling the person to use Google.

Only verified addresses are ever linked: an unverified native account with
someone else's address must never receive their Google identity.

Cognito rejects the first sign-in right after a link ("Already found an entry
for username"); the app retries once automatically (cognitoSessionStore.ts).
"""

import os

import boto3

cognito = boto3.client("cognito-idp")

# Identity provider names as configured on the pool, e.g. "Google".
PROVIDERS = {p.strip().lower(): p.strip() for p in os.environ.get("PROVIDERS", "").split(",") if p.strip()}


def _is_true(value):
    return str(value).lower() == "true"


def _users_with_email(pool_id, email):
    # The filter value is quoted; an address containing a quote is not valid.
    if '"' in email or "\\" in email:
        return []
    users, token = [], None
    while True:
        kwargs = {"UserPoolId": pool_id, "Filter": f'email = "{email}"', "Limit": 60}
        if token:
            kwargs["PaginationToken"] = token
        page = cognito.list_users(**kwargs)
        users.extend(page.get("Users", []))
        token = page.get("PaginationToken")
        if not token:
            return users


def _attributes(user):
    return {a["Name"]: a["Value"] for a in user.get("Attributes", [])}


def handler(event, _context):
    trigger = event.get("triggerSource")
    pool_id = event["userPoolId"]
    attributes = event.get("request", {}).get("userAttributes", {})
    email = (attributes.get("email") or "").strip().lower()
    if not email:
        return event

    if trigger == "PreSignUp_ExternalProvider":
        # event["userName"] is "<provider>_<provider user id>", e.g. "google_1093...".
        prefix, _, provider_user_id = event["userName"].partition("_")
        provider = PROVIDERS.get(prefix.lower())
        if not provider or not provider_user_id:
            return event
        if _is_true(attributes.get("email_verified")):
            event["response"]["autoConfirmUser"] = True
            event["response"]["autoVerifyEmail"] = True
            for user in _users_with_email(pool_id, email):
                if user.get("UserStatus") == "EXTERNAL_PROVIDER":
                    continue
                if not _is_true(_attributes(user).get("email_verified")):
                    continue
                cognito.admin_link_provider_for_user(
                    UserPoolId=pool_id,
                    DestinationUser={"ProviderName": "Cognito", "ProviderAttributeValue": user["Username"]},
                    SourceUser={
                        "ProviderName": provider,
                        "ProviderAttributeName": "Cognito_Subject",
                        "ProviderAttributeValue": provider_user_id,
                    },
                )
                break
        return event

    if trigger == "PreSignUp_SignUp":
        for user in _users_with_email(pool_id, email):
            if user.get("UserStatus") == "EXTERNAL_PROVIDER":
                provider = user["Username"].partition("_")[0]
                name = PROVIDERS.get(provider.lower(), provider.capitalize())
                raise Exception(f"This email already signs in with {name}. Use Continue with {name}.")
        return event

    return event
