#!/bin/bash
set -euo pipefail

: "${KEYCHAIN_PATH:?}"

# `import-signing-certificate.sh` left the signing keychain as the default and the only one searched.
login_keychain="$HOME/Library/Keychains/login.keychain-db"
security list-keychains -d user -s "$login_keychain"
security default-keychain -s "$login_keychain"
security delete-keychain "$KEYCHAIN_PATH"
echo "Deleted the signing keychain"
