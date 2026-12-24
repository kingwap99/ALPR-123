#!/usr/bin/env python3
"""Create the App Store Connect records a first upload needs, then say what is left.

Read-only verbs never touch Apple's data; the two write verbs (`bundleid`, `app`)
are idempotent, so re-running after a partial run is safe:

    tools/venv/bin/python tools/asc_publish.py plan        # what exists / what is missing
    tools/venv/bin/python tools/asc_publish.py bundleid     # register com.kingwap99.whosecar
    tools/venv/bin/python tools/asc_publish.py app          # create the "誰的車" app record

Why the records are created here instead of inside Xcode: an App Store build also
needs a distribution certificate plus an App Store profile, and every one of those
steps has its own error message.  Creating them one call at a time keeps the failure
readable instead of buried in an xcodebuild log.
"""

import argparse
import json
import sys

from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import asc_api

BUNDLE_ID = "com.kingwap99.whosecar"
APP_NAME = "誰的車"
SKU = "whosecar-ios-001"
LOCALE = "zh-Hant"


def existing(what, iss):
    reply = asc_api.call("GET", f"/v1/{what}?limit=200", iss)
    return reply.get("data", [])


def try_existing(what, iss):
    """Some catalog endpoints answer 404 for this account; a read must not kill `plan`."""
    try:
        return existing(what, iss)
    except SystemExit:
        print(f"  ({what}: endpoint unavailable for this key)")
        return []


def find_bundle_id(iss):
    for item in existing("bundleIds", iss):
        if item["attributes"]["identifier"] == BUNDLE_ID:
            return item
    return None


def find_app(iss):
    for item in existing("apps", iss):
        if item["attributes"]["bundleId"] == BUNDLE_ID:
            return item
    return None


def report(iss, label, item):
    if item:
        print(f"  {label}: OK {json.dumps(item['attributes'], ensure_ascii=False)[:160]}")
    else:
        print(f"  {label}: MISSING")
    return item


def cmd_plan(args):
    iss = asc_api.issuer(args.issuer)
    print(f"bundle id {BUNDLE_ID}")
    bundle = report(iss, "bundleId", find_bundle_id(iss))
    app = report(iss, "app record", find_app(iss))
    certs = [c for c in existing("certificates", iss)
             if c["attributes"]["certificateType"] == "DISTRIBUTION"]
    print(f"  distribution certificates: {len(certs)}")
    for cert in certs:
        print("    serial", cert["attributes"]["serialNumber"], "expires", cert["attributes"]["expirationDate"])
    profiles = [p for p in try_existing("provisioningProfiles", iss)
                if p["attributes"].get("bundleId") == BUNDLE_ID or
                (p.get("relationships", {}).get("app", {}).get("data") or {}).get("id") == BUNDLE_ID]
    print(f"  provisioning profiles for this app: {len(profiles)}")
    builds = try_existing("builds", iss)
    print(f"  builds already uploaded to this account: {len(builds)}")
    return 0 if (bundle and app) else 1


def cmd_bundleid(args):
    iss = asc_api.issuer(args.issuer)
    found = find_bundle_id(iss)
    if found:
        print("bundle id already registered:", found["id"])
        return 0
    body = {"data": {"type": "bundleIds", "attributes": {
        "identifier": BUNDLE_ID, "name": args.name, "platform": "IOS"}}}
    if args.dry_run:
        print(json.dumps(body, ensure_ascii=False, indent=2)); return 0
    reply = asc_api.call("POST", "/v1/bundleIds", iss, body=body)
    print("created bundle id:", reply["data"]["id"])
    return 0


def cmd_app(args):
    iss = asc_api.issuer(args.issuer)
    found = find_app(iss)
    if found:
        print("app record already exists:", found["id"], found["attributes"]["name"])
        return 0
    bundle = find_bundle_id(iss)
    if not bundle:
        sys.exit("register the bundle id first: tools/asc_publish.py bundleid")
    body = {"data": {"type": "apps", "attributes": {
                "name": args.name, "sku": args.sku, "primaryLocale": LOCALE},
            "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": bundle["id"]}}}}}
    if args.dry_run:
        print(json.dumps(body, ensure_ascii=False, indent=2)); return 0
    reply = asc_api.call("POST", "/v1/apps", iss, body=body)
    print("created app:", reply["data"]["id"], reply["attributes"]["name"])
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", choices=["plan", "bundleid", "app"])
    parser.add_argument("--issuer")
    parser.add_argument("--name", default=APP_NAME)
    parser.add_argument("--sku", default=SKU)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    sys.exit({"plan": cmd_plan, "bundleid": cmd_bundleid, "app": cmd_app}[args.what](args))


if __name__ == "__main__":
    main()
