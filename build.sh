#!/bin/zsh
set -euo pipefail
cd ${0:A:h}

APP="Sticker Import.app"
SUPPORT_DIR="$HOME/Library/Application Support/StickerImport"
PINNED_IDENTITY_FILE="$SUPPORT_DIR/sign-identity"
PERMISSIONS_REPO="https://github.com/kbdevs/permissions.git"
PERMISSIONS_REF="0.1.2"
PERMISSIONS_DIR="${PERMISSIONS_PATH:-.build/permissions}"

ensure_permissions_package() {
  if [[ -n "${PERMISSIONS_PATH:-}" ]]; then
    if [[ ! -d "$PERMISSIONS_DIR/Sources/Permissions" ]]; then
      print -u2 "PERMISSIONS_PATH does not contain Sources/Permissions: $PERMISSIONS_DIR"
      exit 1
    fi
    return 0
  fi

  if [[ ! -d "$PERMISSIONS_DIR/.git" ]]; then
    mkdir -p "${PERMISSIONS_DIR:h}"
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$PERMISSIONS_REF" "$PERMISSIONS_REPO" "$PERMISSIONS_DIR"
  else
    local current_tag
    current_tag=$(git -C "$PERMISSIONS_DIR" describe --tags --exact-match 2>/dev/null || true)
    if [[ "$current_tag" != "$PERMISSIONS_REF" ]]; then
      git -C "$PERMISSIONS_DIR" fetch --quiet --depth 1 origin "refs/tags/${PERMISSIONS_REF}:refs/tags/${PERMISSIONS_REF}"
      git -C "$PERMISSIONS_DIR" -c advice.detachedHead=false checkout --quiet "$PERMISSIONS_REF"
    fi
  fi
}

list_sign_candidates() {
  if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    print -r -- "$SIGN_IDENTITY"$'\t'"$SIGN_IDENTITY"
    return 0
  fi

  python3 - "$PINNED_IDENTITY_FILE" <<'PY'
import datetime
import os
import pwd
import re
import subprocess
import sys

pinned_file = sys.argv[1]

def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=False).stdout

# 1. Gather valid, locally non-revoked code-signing identities from Keychain.
raw = run(["security", "find-identity", "-v", "-p", "codesigning"])
identities = []
for line in raw.splitlines():
    if "CSSMERR_" in line:
        continue
    m = re.match(r'\s*\d+\)\s+([0-9A-F]{40})\s+"([^"]+)"', line)
    if m:
        identities.append((m.group(1), m.group(2)))

valid_shas = {sha: name for sha, name in identities}
ordered = []
seen = set()

# 2. Try the pinned identity first so TCC permissions persist across rebuilds/worktrees.
if os.path.isfile(pinned_file):
    pinned = open(pinned_file, encoding="utf-8").read().strip()
    if pinned in valid_shas:
        ordered.append((pinned, valid_shas[pinned]))
        seen.add(pinned)
    else:
        for sha, name in identities:
            if pinned == name and sha not in seen:
                ordered.append((sha, name))
                seen.add(sha)
                break

# 3. Parse certificate expiry dates & subjects so we prefer the current user's long-lived cert.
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
os_full_name = (pwd.getpwuid(os.getuid()).pw_gecos or "").split(",", 1)[0].strip().lower()
now_ts = datetime.datetime.now(datetime.timezone.utc).timestamp()

candidates = []
for sha, name in identities:
    if sha in seen:
        continue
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
    full_name_match = 1 if (os_full_name and len(os_full_name) >= 2 and os_full_name in haystack) else 0
    git_name_match = 1 if (git_name and len(git_name) >= 2 and git_name in haystack) else 0
    kind_rank = 2 if is_dev_id else (1 if is_apple_dev else 0)
    candidates.append(((kind_rank, email_match, full_name_match, git_name_match, end_ts), sha, name))

candidates.sort(reverse=True)
for _, sha, name in candidates:
    ordered.append((sha, name))

for sha, name in ordered:
    print(f"{sha}\t{name}")
print("-\tad-hoc")
PY
}

ensure_permissions_package

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Deterministic compilation flags keep the binary hash identical across rebuilds and worktrees.
export ZERO_AR_DATE=1
PERMISSIONS_SOURCES=("$PERMISSIONS_DIR"/Sources/Permissions/*.swift)
xcrun swiftc -O \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -target arm64-apple-macos15.0 \
  -file-prefix-map "$PWD=." \
  -debug-prefix-map "$PWD=." \
  -file-prefix-map "${PERMISSIONS_DIR:A}=./.build/permissions" \
  -debug-prefix-map "${PERMISSIONS_DIR:A}=./.build/permissions" \
  -framework AppKit -framework SwiftUI -framework CoreData -framework ApplicationServices \
  App.swift StickerStore.swift TextStickerRenderer.swift "${PERMISSIONS_SOURCES[@]}" \
  -o "$APP/Contents/MacOS/Sticker Import"

cp Info.plist "$APP/Contents/Info.plist"
if [[ -f AppIcon.icns ]]; then
  cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

SIGN_ID="-"
SIGN_LABEL="ad-hoc"
while IFS=$'\t' read -r candidate_id candidate_label; do
  [[ -z "$candidate_id" ]] && continue
  if [[ "$candidate_id" == "-" ]]; then
    codesign --force --sign - "$APP"
    SIGN_ID="-"
    SIGN_LABEL="ad-hoc"
    print -u2 "Warning: signed ad-hoc (no valid non-revoked Apple Development / Developer ID certificate found). TCC permissions reset when code changes."
    break
  fi

  if ! codesign --force --sign "$candidate_id" --timestamp=none "$APP" 2>/dev/null; then
    print -u2 "Skipping unusable signing identity: $candidate_label ($candidate_id)"
    continue
  fi

  # Verify online revocation via Gatekeeper/spctl; macOS blocks apps signed with revoked certs as malware.
  spctl_out=$(spctl --assess --type execute -vvv "$APP" 2>&1 || true)
  if [[ "$spctl_out" == *CSSMERR_TP_CERT_REVOKED* || "$spctl_out" == *CSSMERR_TP_CERT_EXPIRED* || "$spctl_out" == *CSSMERR_TP_CERT_SUSPENDED* ]]; then
    print -u2 "Skipping revoked/expired signing identity: $candidate_label ($candidate_id)"
    continue
  fi

  SIGN_ID="$candidate_id"
  SIGN_LABEL="$candidate_label"
  if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    mkdir -p "$SUPPORT_DIR"
    chmod 700 "$SUPPORT_DIR"
    print -r -- "$SIGN_ID" > "$PINNED_IDENTITY_FILE"
    chmod 600 "$PINNED_IDENTITY_FILE"
  fi
  break
done < <(list_sign_candidates)

touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true

CDHASH=$(codesign -dvvv "$APP" 2>&1 | awk -F= '/^CDHash=/ && !seen++ {print $2}')
DESIGNATED=$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => //p')
print "Built $APP"
print "  Identity:   $SIGN_LABEL ($SIGN_ID)"
print "  CDHash:     $CDHASH"
print "  Designated: $DESIGNATED"
