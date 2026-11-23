#!/bin/bash
# Print the app's version, MARKETING_VERSION in project.yml, on stdout.
#
#   bash scripts/app-version.sh                    # the app's project.yml
#   bash scripts/app-version.sh path/to/project.yml
#   bash scripts/app-version.sh --build [path]     # CURRENT_PROJECT_VERSION instead
#
# The one place the scripts read the version: run.sh exports it to the app as
# PRIMITIVE_APP_VERSION and build.sh writes it into the bundle's Info.plist.
# Exits non-zero, naming the file, when the key is missing.
set -euo pipefail

KEY="MARKETING_VERSION"
if [ "${1:-}" = "--build" ]; then
    KEY="CURRENT_PROJECT_VERSION"
    shift
fi
FILE="${1:-$(cd "$(dirname "$0")/.." && pwd)/project.yml}"

if [ ! -f "$FILE" ]; then
    echo "app-version: $FILE not found" >&2
    exit 1
fi

# The value is a YAML scalar: a quoted one ends at its closing quote, and a
# plain one ends before a ` #` comment (a `#` only starts a comment after
# whitespace), so `MARKETING_VERSION: "2.3" # App Store release` reads 2.3.
VALUE="$(awk -v k="$KEY" '$0 ~ "^[[:space:]]*"k"[[:space:]]*:" {
    v = $0
    sub("^[[:space:]]*"k"[[:space:]]*:[[:space:]]*", "", v)
    q = substr(v, 1, 1)
    if (q == "\"" || q == "'"'"'") {
        v = substr(v, 2); end = index(v, q)
        v = end ? substr(v, 1, end - 1) : ""
    } else {
        if (v ~ /^#/) v = ""
        sub(/[[:space:]]+#.*$/, "", v); sub(/[[:space:]]+$/, "", v)
    }
    print v; exit
}' "$FILE")"

if [ -z "$VALUE" ]; then
    echo "app-version: no $KEY in $FILE" >&2
    exit 1
fi
printf '%s\n' "$VALUE"
