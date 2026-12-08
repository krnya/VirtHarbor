#!/bin/sh
set -eu

version=$(/usr/bin/git -C "$SRCROOT" describe --tags --match 'v[0-9]*' --abbrev=0 2>/dev/null || echo "v$MARKETING_VERSION")
commit=$(/usr/bin/git -C "$SRCROOT" rev-parse --short HEAD 2>/dev/null || echo '—')
if [ "${GITHUB_REF_TYPE:-}" = tag ]; then version=$GITHUB_REF_NAME; fi

/usr/bin/plutil -create xml1 -o - -- - |
    /usr/bin/plutil -insert version -string "$version" -o - -- - |
    /usr/bin/plutil -insert commit -string "$commit" -o - -- - |
    /usr/bin/plutil -insert built -string "$(date -u '+%Y-%m-%d %H:%M UTC')" -o - -- - |
    /usr/bin/plutil -insert configuration -string "$CONFIGURATION" -o - -- - > "$SCRIPT_OUTPUT_FILE_0"
