#!/usr/bin/env python3
"""Talk to the App Store Connect API with the key already on this machine.

Why hand-rolled JWT instead of PyJWT: the whole flow needs one ES256 token, and
`cryptography` is already in `tools/venv`.  A dependency that has to be installed
on a clean checkout is a thing that breaks the next upload at 1am.

    tools/venv/bin/python tools/asc_api.py providers        # read-only smoke test
    tools/venv/bin/python tools/asc_api.py apps             # existing app records
    tools/venv/bin/python tools/asc_api.py builds --app 6851511268   # upload processing state
    tools/venv/bin/python tools/asc_api.py raw --path /v1/betaGroups  # anything not wrapped yet
    ASC_ISSUER=<uuid> tools/venv/bin/python tools/asc_api.py bundleids

Issuer comes from --issuer, $ASC_ISSUER or ~/.appstoreconnect/issuer (one UUID per line).
Nothing here writes to Apple's servers; the write verbs live in asc_publish.py.
"""

import argparse
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

KEY_GLOB = "AuthKey_*.p8"
API = "https://api.appstoreconnect.apple.com"


def private_key():
    dirn = Path.home() / ".appstoreconnect" / "private_keys"
    keys = sorted(dirn.glob(KEY_GLOB))
    if not keys:
        sys.exit(f"no .p8 key under {dirn}")
    return keys[0]


def issuer(cli=None):
    for value in (cli, os.environ.get("ASC_ISSUER")):
        if value:
            return value.strip()
    file = Path.home() / ".appstoreconnect" / "issuer"
    if file.exists():
        for line in file.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                return line
    sys.exit("no issuer: pass --issuer, set $ASC_ISSUER, or write it to ~/.appstoreconnect/issuer")


def b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def token(key_path: Path, kid: str, iss: str, provider: str | None = None) -> str:
    header = b64(json.dumps({"alg": "ES256", "typ": "JWT", "kid": kid}).encode())
    now = int(time.time())
    payload = {"iss": iss, "aud": "appstoreconnect-v1", "iat": now, "exp": now + 900}
    if provider:
        payload["bid"] = provider
    signing_input = f"{header}.{b64(json.dumps(payload).encode())}".encode()
    key = serialization.load_pem_private_key(key_path.read_bytes(), password=None)
    der = key.sign(signing_input, ec.ECDSA(hashes.SHA256()))
    # `.encode()` made signing_input bytes; interpolating it straight into the
    # f-string used to ship a token that literally started with `b'`, and Apple
    # answered every request with a bare 401 NOT_AUTHORIZED.
    return f"{signing_input.decode()}.{b64(_der_to_raw(der))}"


def _der_to_raw(der: bytes) -> bytes:
    """JOSE wants r||s (64 bytes); `cryptography` hands back DER."""
    if der[0] != 0x30:
        raise ValueError("unexpected signature encoding")
    index = 2
    if der[1] & 0x80:
        index += der[1] & 0x7F

    def integer(offset):
        assert der[offset] == 0x02, "expected INTEGER in DER signature"
        length = der[offset + 1]
        value = der[offset + 2:offset + 2 + length]
        return value.lstrip(b"\x00"), offset + 2 + length

    r, index = integer(index)
    s, _ = integer(index)
    return r.rjust(32, b"\x00") + s.rjust(32, b"\x00")


def call(method: str, path: str, iss: str, provider: str | None = None, body=None) -> dict:
    key_path = private_key()
    kid = key_path.stem.replace("AuthKey_", "")
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(API + path, data=data, method=method)
    request.add_header("Authorization", "Bearer " + token(key_path, kid, iss, provider))
    request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            raw = response.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as error:
        raw = error.read().decode("utf-8", "replace")
        print(f"HTTP {error.code} {method} {path}\n{raw}", file=sys.stderr)
        raise SystemExit(1)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("what", choices=["providers", "apps", "bundleids", "certs", "builds", "raw"])
    parser.add_argument("--issuer")
    parser.add_argument("--provider")
    parser.add_argument("--app", help="app id used to filter builds")
    parser.add_argument("--path", help="API path for the raw verb")
    parser.add_argument("--method", default="GET", help="HTTP method for the raw verb")
    args = parser.parse_args()

    iss = issuer(args.issuer)
    if args.what == "providers":
        print(json.dumps(call("GET", "/v1/providers", iss), indent=2, ensure_ascii=False))
    elif args.what == "apps":
        print(json.dumps(call("GET", "/v1/apps?limit=200", iss, args.provider), indent=2, ensure_ascii=False))
    elif args.what == "bundleids":
        print(json.dumps(call("GET", "/v1/bundleIds?limit=200", iss, args.provider), indent=2, ensure_ascii=False))
    elif args.what == "builds":
        path = "/v1/builds?limit=25&fields[builds]=version,processingState,uploadedDate,minOsVersion,usesNonExemptEncryption"
        if args.app:
            path += f"&filter[app]={args.app}"
        print(json.dumps(call("GET", path, iss, args.provider), indent=2, ensure_ascii=False))
    elif args.what == "raw":
        if not args.path:
            sys.exit("raw needs --path")
        print(json.dumps(call(args.method, args.path, iss, args.provider), indent=2, ensure_ascii=False))
    else:
        print(json.dumps(call("GET", "/v1/certificates?limit=100", iss, args.provider),
                         indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
