#!/bin/zsh
set -euo pipefail
cd ${0:A:h}

APP="Sticker Import.app"
SUPPORT_DIR="$HOME/Library/Application Support/StickerImport"
PINNED_IDENTITY_FILE="$SUPPORT_DIR/sign-identity"

resolve_sign_identity() {
  if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    print -r -- "$SIGN_IDENTITY"$'\t'"$SIGN_IDENTITY"
    return 0
  fi

  local python_out
  python_out=$(python3 - "$PINNED_IDENTITY_FILE" <<'PY'
import datetime
import os
import re
import subprocess
import sys

pinned_file = sys.argv[1]

def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=False).stdout

# 1. Gather valid, non-revoked code-signing identities from Keychain.
raw = run(["security", "find-identity", "-v", "-p", "codesigning"])
identities = []
for line in raw.splitlines():
    if "CSSMERR_" in line:
        continue
    m = re.match(r'\s*\d+\)\s+([0-9A-F]{40})\s+"([^"]+)"', line)
    if m:
        identities.append((m.group(1), m.group(2)))

valid_shas = {sha: name for sha, name in identities}

# 2. Reuse pinned identity across rebuilds and worktrees if still valid.
if os.path.isfile(pinned_file):
    pinned = open(pinned_file, encoding="utf-8").read().strip()
    if pinned in valid_shas:
        print(f"{pinned}\t{valid_shas[pinned]}")
        sys.exit(0)
    for sha, name in identities:
        if pinned == name:
            print(f"{sha}\t{name}")
            sys.exit(0)

# 3. Parse certificate expiry dates & subjects so we pick a long-lived personal dev cert.
certs_pem = run(["security", "find-certificate", "-a", "-Z", "-p"])
cert_blocks = {}
current_sha = None
in_cert = False
buf = []
for line in certs_pem.splitlines():
    if line.startswith("SHA-1 hash:"):
        current_sha = line.split(":", 1)[1].strip().upper()
    elif "-----BEGIN CERTIFICATE-----" in line:
        in_cert = True
        buf = [line]
    elif "-----END CERTIFICATE-----" in line and in_cert:
        buf.append(line)
        in_cert = False
        if current_sha:
            cert_blocks[current_sha] = "\n".join(buf)
    elif in_cert:
        buf.append(line)

def cert_meta(sha):
    pem = cert_blocks.get(sha)
    if not pem:
        return ("", 0.0)
    proc = subprocess.run(
        ["openssl", "x509", "-noout", "-subject", "-enddate"],
        input=pem,
        capture_output=True,
        text=True,
        check=False,
    )
    subject = ""
    end_ts = 0.0
    for line in proc.stdout.splitlines():
        if line.startswith("subject="):
            subject = line[len("subject="):]
        elif line.startswith("notAfter="):
            raw_date = line[len("notAfter="):].strip()
            for fmt in ("%b %d %H:%M:%S %Y %Z", "%b  %d %H:%M:%S %Y %Z"):
                try:
                    dt = datetime.datetime.strptime(raw_date, fmt).replace(
                        tzinfo=datetime.timezone.utc
                    )
                    end_ts = dt.timestamp()
                    break
                except ValueError:
                    pass
    return (subject, end_ts)

git_email = run(["git", "config", "user.email"]).strip().lower()
git_name = run(["git", "config", "user.name"]).strip().lower()
now_ts = datetime.datetime.now(datetime.timezone.utc).timestamp()

candidates = []
for sha, name in identities:
    is_dev_id = name.startswith("Developer ID Application:")
    is_apple_dev = name.startswith("Apple Development:")
    is_local = name == "Sticker Import Local"
    if not (is_dev_id or is_apple_dev or is_local):
        continue
    subject, end_ts = cert_meta(sha)
    if end_ts and end_ts <= now_ts:
        continue
    haystack = f"{name} {subject}".lower()
    email_match = 1 if (git_email and git_email in haystack) else 0
    name_match = 1 if (git_name and len(git_name) >= 2 and git_name in haystack) else 0
    kind_rank = 2 if is_dev_id else (1 if is_apple_dev else 0)
    candidates.append(((kind_rank, email_match, name_match, end_ts), sha, name))

if candidates:
    candidates.sort(reverse=True)
    _, best_sha, best_name = candidates[0]
    os.makedirs(os.path.dirname(pinned_file), mode=0o700, exist_ok=True)
    with open(pinned_file, "w", encoding="utf-8") as f:
        f.write(best_sha + "\n")
    os.chmod(pinned_file, 0o600)
    print(f"{best_sha}\t{best_name}")
else:
    print("-\tad-hoc")
PY
)
  print -r -- "$python_out"
}

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Deterministic compilation flags keep the binary hash identical across rebuilds and worktrees.
export ZERO_AR_DATE=1
xcrun swiftc -O \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -target arm64-apple-macos15.0 \
  -file-prefix-map "$PWD=." \
  -debug-prefix-map "$PWD=." \
  -framework AppKit -framework SwiftUI -framework CoreData \
  App.swift StickerStore.swift \
  -o "$APP/Contents/MacOS/Sticker Import"

cp Info.plist "$APP/Contents/Info.plist"
if [[ -f AppIcon.icns ]]; then
  cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

resolved=$(resolve_sign_identity)
SIGN_ID="${resolved%%$'\t'*}"
SIGN_LABEL="${resolved#*$'\t'}"

if [[ "$SIGN_ID" == "-" ]]; then
  codesign --force --sign - "$APP"
  print -u2 "Warning: signed ad-hoc (no Apple Development / Developer ID certificate found). TCC permissions reset when code changes."
else
  codesign --force --sign "$SIGN_ID" --timestamp=none "$APP"
fi

touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true

CDHASH=$(codesign -dvvv "$APP" 2>&1 | awk -F= '/^CDHash=/ && !seen++ {print $2}')
DESIGNATED=$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => //p')
print "Built $APP"
print "  Identity:   $SIGN_LABEL ($SIGN_ID)"
print "  CDHash:     $CDHASH"
print "  Designated: $DESIGNATED"
