"""Read-only PostIt3K deployment check. Requires a Supabase publishable key."""
import getpass
import json
import os
import sys
import urllib.error
import urllib.request

BASE = "https://frqxdwiovtcqhrdmxgnz.supabase.co"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def fetch(path, profile=None):
    headers = {"apikey": key, "Accept": "application/json"}
    if profile:
        headers["Accept-Profile"] = profile
    request = urllib.request.Request(BASE + path, headers=headers)
    try:
        response = opener.open(request, timeout=10)
    except urllib.error.HTTPError as err:
        response = err
    with response:
        return response.status, json.load(response)


if __name__ == "__main__":
    key = os.environ.get("SUPABASE_PUBLISHABLE_KEY") or getpass.getpass("Project publishable key: ")
    if not key.startswith("sb_publishable_"):
        sys.exit("Use only the project's sb_publishable_ key.")
    opener = urllib.request.build_opener(NoRedirect)
    try:
        status, body = fetch("/rest/v1/rooms?select=id&limit=0", "postit3k_private")
        if status == 406 and isinstance(body, dict) and body.get("code") == "PGRST106":
            print("PASS: PostgREST explicitly rejects postit3k_private.")
        else:
            sys.exit(f"UNVERIFIED: HTTP {status}. Require 406/PGRST106. Inspect Data API settings.")
        status, settings = fetch("/auth/v1/settings")
        anonymous = settings.get("external", {}).get("anonymous") if isinstance(settings, dict) else None
        if status != 200 or anonymous is not True:
            sys.exit("Anonymous sign-ins are disabled or could not be confirmed.")
        print("PASS: Auth reports anonymous sign-ins enabled.")
    except (OSError, ValueError) as exc:
        sys.exit(f"Check incomplete ({type(exc).__name__}). Verify connectivity and project settings.")