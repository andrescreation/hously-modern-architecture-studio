#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [Gate] Running Anti-Malware, Anti-Obfuscation & Anti-Injection Scan ==="
FAILURES=0

# 1. Forbidden Dropped Files & Directories
echo "[1/4] Checking for forbidden dropped files & directories..."
if [ -d ".vscode" ] || [ -d ".idea" ]; then
  echo "ERROR: Forbidden IDE directory (.vscode or .idea) detected."
  FAILURES=$((FAILURES + 1))
fi

FORBIDDEN_FILES="$(find . \
  -path ./node_modules -prune -o \
  -path ./.next -prune -o \
  -path ./.git -prune -o \
  \( -iname "*.bat" -o -iname "*.cmd" -o -iname "*.ps1" -o -iname "*.vbs" \
     -o -iname "*.exe" -o -iname "*.dll" -o -iname "*.scr" -o -iname "*.msi" \
     -o -iname "*.com" -o -iname "*.pif" \) -print)"

if [ -n "$FORBIDDEN_FILES" ]; then
  echo "ERROR: Forbidden executable/script files detected:"
  echo "$FORBIDDEN_FILES"
  FAILURES=$((FAILURES + 1))
fi

UNAUTHORIZED_SH="$(find . \
  -path ./node_modules -prune -o \
  -path ./.next -prune -o \
  -path ./.git -prune -o \
  -path ./scripts -prune -o \
  -iname "*.sh" -print)"

if [ -n "$UNAUTHORIZED_SH" ]; then
  echo "ERROR: Unauthorized .sh scripts detected outside scripts/:"
  echo "$UNAUTHORIZED_SH"
  FAILURES=$((FAILURES + 1))
fi

# 2. Remote Code Injection & Arbitrary Execution
echo "[2/4] Scanning source files for remote code injection & arbitrary execution..."
SOURCE_DIRS=("app" "components" "hooks" "lib")
EXISTING_DIRS=()
for d in "${SOURCE_DIRS[@]}"; do
  [ -d "$d" ] && EXISTING_DIRS+=("$d")
done

if [ ${#EXISTING_DIRS[@]} -gt 0 ]; then
  INJECTION_MATCHES="$(grep -RInE '(\beval\s*\(|new\s+Function\s*\(|child_process|\bexecSync\b|\bspawnSync\b|setTimeout\s*\(\s*["'\''`]|setInterval\s*\(\s*["'\''`]|curl\s+[^|]*\|\s*(ba)?sh|wget\s+[^|]*\|\s*(ba)?sh|dangerouslySetInnerHTML)' "${EXISTING_DIRS[@]}" || true)"
  if [ -n "$INJECTION_MATCHES" ]; then
    echo "ERROR: Potential code injection or unsafe execution pattern found:"
    echo "$INJECTION_MATCHES"
    FAILURES=$((FAILURES + 1))
  fi
fi

# 3. Obfuscated or Malformed Code
echo "[3/4] Scanning for obfuscated code, escape chains, Trojan-Source & oversized single-line blobs..."
if [ ${#EXISTING_DIRS[@]} -gt 0 ]; then
  HEX_MATCHES="$(grep -RInE '(\\x[0-9a-fA-F]{2}){8,}' "${EXISTING_DIRS[@]}" || true)"
  if [ -n "$HEX_MATCHES" ]; then
    echo "ERROR: Hex escape chain detected:"
    echo "$HEX_MATCHES"
    FAILURES=$((FAILURES + 1))
  fi

  UNICODE_MATCHES="$(grep -RInE '(\\u00[0-9a-fA-F]{2}){8,}' "${EXISTING_DIRS[@]}" || true)"
  if [ -n "$UNICODE_MATCHES" ]; then
    echo "ERROR: Unicode escape chain detected:"
    echo "$UNICODE_MATCHES"
    FAILURES=$((FAILURES + 1))
  fi

  BASE64_EXEC="$(grep -RInE '(atob\s*\(|Buffer\.from\s*\([^)]*base64)' "${EXISTING_DIRS[@]}" || true)"
  if [ -n "$BASE64_EXEC" ]; then
    echo "ERROR: Base64 decoding / execution pattern detected:"
    echo "$BASE64_EXEC"
    FAILURES=$((FAILURES + 1))
  fi

  # Trojan-Source bidirectional Unicode control characters
  BIDI_MATCHES="$(python3 -c '
import os, sys
bidi = {"\u202a","\u202b","\u202c","\u202d","\u202e","\u2066","\u2067","\u2068","\u2069"}
for root_dir in sys.argv[1:]:
    for r, _, files in os.walk(root_dir):
        for f in files:
            p = os.path.join(r, f)
            try:
                with open(p, "r", encoding="utf-8", errors="ignore") as fh:
                    for idx, line in enumerate(fh, 1):
                        if any(ch in line for ch in bidi):
                            print(f"{p}:{idx}: Trojan-Source BiDi character")
                        if len(line) > 4000:
                            print(f"{p}:{idx}: Single-line blob > 4000 chars ({len(line)} chars)")
            except Exception:
                pass
' "${EXISTING_DIRS[@]}")"

  if [ -n "$BIDI_MATCHES" ]; then
    echo "ERROR: Obfuscation or Trojan-Source detected:"
    echo "$BIDI_MATCHES"
    FAILURES=$((FAILURES + 1))
  fi
fi

# 4. Supply-Chain & Secret Leaks
echo "[4/4] Auditing package.json lifecycle hooks, pnpm-lock.yaml URLs, and secret prefixes..."
LIFECYCLE_HOOKS="$(python3 -c '
import json
with open("package.json") as f:
    pkg = json.load(f)
scripts = pkg.get("scripts", {})
bad = [k for k in ("preinstall", "install", "postinstall") if k in scripts]
if bad:
    print("Forbidden lifecycle hooks:", ", ".join(bad))
')"
if [ -n "$LIFECYCLE_HOOKS" ]; then
  echo "ERROR: $LIFECYCLE_HOOKS"
  FAILURES=$((FAILURES + 1))
fi

if [ -f "pnpm-lock.yaml" ]; then
  BAD_LOCK_URLS="$(grep -nE '(\bhttp://|git\+|ssh://|\bfile:)' pnpm-lock.yaml || true)"
  if [ -n "$BAD_LOCK_URLS" ]; then
    echo "ERROR: Non-HTTPS or untrusted tarball URLs in pnpm-lock.yaml:"
    echo "$BAD_LOCK_URLS"
    FAILURES=$((FAILURES + 1))
  fi
fi

SECRET_LEAKS="$(grep -RInE '(sk_live_[0-9a-zA-Z]+|service_role["'\''\s:=]+[0-9a-zA-Z._-]{16,}|ghp_[0-9a-zA-Z]{20,}|AIza[0-9A-Za-z_-]{35}|-----BEGIN (RSA |EC |OPENSSH |PRIVATE )?KEY-----)' "${EXISTING_DIRS[@]}" package.json next.config.mjs 2>/dev/null || true)"
if [ -n "$SECRET_LEAKS" ]; then
  echo "ERROR: Hardcoded secret prefix detected:"
  echo "$SECRET_LEAKS"
  FAILURES=$((FAILURES + 1))
fi

if [ "$FAILURES" -gt 0 ]; then
  echo "=== [Gate] FAILED with $FAILURES error(s) ==="
  exit 1
fi

echo "=== [Gate] PASSED: 0 malware, obfuscation, injection, or supply-chain findings ==="
exit 0
