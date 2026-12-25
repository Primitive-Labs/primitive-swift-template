#!/bin/bash
# Generate primitive.json from the selected Primitive environment (#2873).
#
# `primitive.json` is a BUILD PRODUCT, not a tracked file. The backend URL and
# app ID are typed once, in `primitive/config.json`, and this script writes
# the selected environment's values into the flat shape
# `PrimitiveCredentials.swift` already parses:
#
#   { "primitiveEnv": "...", "appId": "...", "appName": "...", "serverUrl": "...",
#     "webUrl": "..." }
#
# `webUrl` is written only when the selected environment has one — it is the
# app's web counterpart, and the emailed sign-in link points at it (#2982).
# `"performanceReporting": true` is written only when the project config's
# top-level answer is `true` (#7028); the client then reports its request
# timings. A non-boolean answer fails the build, as the CLI refuses it.
#
# The loader derives the WebSocket URL from serverUrl by scheme swap and
# ignores keys it doesn't know, so the `_generated` marker is harmless.
#
# Which environment (the same order the CLI and the Vue plugin apply):
#   1. --primitive-env <name>
#   2. PRIMITIVE_ENV
#   3. .primitive/local.json      (this machine's `primitive env use`)
#   4. "defaultEnvironment"       (the committed team default)
#   5. the sole environment, if there is exactly one
#
# Steps 1–3 may also name a machine-local environment (#4117): an entry in the
# "environments" map of .primitive/local.json — a child app, naming its own
# appId and apiUrl and, as "tree", the committed environment whose tree it
# shares. Its primitive.json carries the child's identity and no webUrl.
# Steps 4 and 5 consider committed environments only.
#
# ── why bash and not the CLI ─────────────────────────────────────────────────
# This runs on Xcode's pre-build path, including Archive and CI. Depending on
# a node binary being installed and on PATH there is a fragility we don't want
# in every scaffolded app. The port is pinned to the CLI's own resolver by a
# parity test (cli/tests/unit/swift-resolve-primitive-config.test.ts) that runs
# both over the same fixtures.
#
# ── the Xcode sandbox ────────────────────────────────────────────────────────
# Xcode's user-script sandbox permits a phase to read the files it declared as
# inputs and write the ones it declared as outputs — nothing else. project.yml
# declares the project config, this machine's selection beside it, and
# $(SRCROOT)/primitive.json, so inside that context this script reads ONLY
# those and deliberately ignores PRIMITIVE_PROJECT_CONFIG (whose target is by
# definition undeclared).
#
# The pre-#3153 anchor, $(SRCROOT)/.primitive/config.json, is declared as an
# input too — not to read it (nothing is ever read from the old tree) but so
# the walk may STAT it and refuse the build naming both anchors, exactly as
# the shell path does. The
# shipped template never sets ENABLE_USER_SCRIPT_SANDBOXING, but it is Xcode's
# default for new targets and a developer may switch it on. The profile Xcode
# writes for the phase denies `file-read*` on the whole $SRCROOT subtree and
# re-allows each declared input by literal path; whether a bare stat of an
# UNDECLARED path still answers is a property of that profile (on Xcode 26.4
# it did; reading the file's bytes did not), not a contract. Declaring the
# anchor is the contract (#3343): the refusal no longer depends on the
# profile's shape, and the message below covers an anchor this phase did not
# declare.
#
# The declared config is $(SRCROOT)/primitive/config.json in a standalone app,
# and an ancestor's when this client is one of several in one Primitive app —
# so the Xcode path walks up the same way the shell path does. Undeclared
# ancestors simply are not readable inside the sandbox, so the walk finds the
# declared file and nothing else.
#
# Usage:
#   bash scripts/resolve-primitive-config.sh [--primitive-env <name>]
#
# stdout stays EMPTY — progress and the resolved tuple go to stderr, because
# callers (regenerate-project.sh) capture stdout.

set -euo pipefail

APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRIMITIVE_ENV_FLAG=""

while [ $# -gt 0 ]; do
    case "$1" in
        --primitive-env)
            PRIMITIVE_ENV_FLAG="${2:-}"
            shift 2
            ;;
        --primitive-env=*)
            PRIMITIVE_ENV_FLAG="${1#--primitive-env=}"
            shift
            ;;
        *)
            echo "resolve-primitive-config.sh: unknown argument: $1" >&2
            echo "Usage: bash scripts/resolve-primitive-config.sh [--primitive-env <name>]" >&2
            exit 2
            ;;
    esac
done

fail() {
    echo "[primitive-config] error-kind: $1" >&2
    shift
    for line in "$@"; do
        echo "[primitive-config] $line" >&2
    done
    exit 1
}

# Xcode sets these; a shell invocation does not.
IN_XCODE=0
if [ -n "${SRCROOT:-}" ] && { [ -n "${BUILT_PRODUCTS_DIR:-}" ] || [ -n "${XCODE_VERSION_ACTUAL:-}" ]; }; then
    IN_XCODE=1
    APP_ROOT="$SRCROOT"
fi

OUTPUT="$APP_ROOT/primitive.json"

# ── an unmigrated project is refused, never read ─────────────────────────────
# A `.primitive/config.json` with no `primitive/config.json` beside it: the one
# message the CLI core and the Vite plugin give, so a project that never
# migrated fails identically wherever it is built from. One sentence naming the
# file found and the file expected; no document (the migration page was never
# published, #3392). Anything else left under `.primitive/` beside a migrated
# tree is machine-local junk and is ignored.
#   $1 the old anchor that was found; $2 the new anchor that is expected
unmigrated_project() {
    fail "stale-layout" \
        "Found $1 but no $2: this project still uses the retired layout under .primitive/, which is never read."
}

# ── locate primitive/config.json ─────────────────────────────────────────────
CONFIG_PATH=""
if [ "$IN_XCODE" = "1" ]; then
    # Declared inputs only. PRIMITIVE_PROJECT_CONFIG is deliberately not read.
    # The walk covers the app that owns several clients, whose config sits
    # above this one; the phase declares whichever file it lands on.
    # The old anchor beside $SRCROOT is a declared input (#3343), so with the
    # user-script sandbox on it may be stat'd and the refusal is the same as
    # the shell path's. An old anchor the phase did NOT declare — an
    # ancestor's, or a project whose .xcodeproj predates the declaration — is
    # only as visible as the sandbox profile happens to make it, and when it
    # is not, this falls through to missing-config below.
    dir="$APP_ROOT"
    while :; do
        if [ -f "$dir/primitive/config.json" ]; then
            CONFIG_PATH="$dir/primitive/config.json"
            break
        fi
        if [ -f "$dir/.primitive/config.json" ]; then
            unmigrated_project "$dir/.primitive/config.json" "$dir/primitive/config.json"
        fi
        parent="$(dirname "$dir")"
        [ "$parent" = "$dir" ] && break
        dir="$parent"
    done
    if [ -z "$CONFIG_PATH" ]; then
        if [ -f "$OUTPUT" ]; then
            # This is how a repo gate builds the template tree: the config-less
            # tree already had primitive.json generated (unsandboxed) by
            # regenerate-project.sh from a fixture. Reaching for that fixture
            # here would be an undeclared read.
            echo "[primitive-config] No readable primitive/config.json; keeping the" >&2
            echo "[primitive-config] pre-generated primitive.json. Skipping resolution." >&2
            exit 0
        fi
        # Inside the sandbox "never initialized" and "still on the pre-#3153
        # layout at a path this phase did not declare" can look the same, so
        # the text names the second reason and the old anchor rather than
        # sending the developer after a file that is present, merely in the
        # old place.
        fail "missing-config" \
            "No primitive/config.json under \$SRCROOT or a declared parent, and no pre-generated primitive.json." \
            "Either this project was never initialized — run 'primitive init' in it — or it is still on" \
            "the pre-#3153 layout (.primitive/config.json), which this phase may not see from inside" \
            "Xcode's user-script sandbox unless that path is a declared input. The configuration tree" \
            "lives at primitive/config.json; nothing is read from the old one." \
            "To generate the file outside Xcode first:" \
            "  bash scripts/resolve-primitive-config.sh"
    fi
elif [ -n "${PRIMITIVE_PROJECT_CONFIG:-}" ]; then
    # Checked before the file is read: the override bypasses the walk, so
    # without this it would be the one way past the cutover. An override
    # inside a `.primitive/` directory IS the old layout, named explicitly.
    if [ "$(basename "$(dirname "$PRIMITIVE_PROJECT_CONFIG")")" = ".primitive" ]; then
        unmigrated_project "$PRIMITIVE_PROJECT_CONFIG" "$(dirname "$(dirname "$PRIMITIVE_PROJECT_CONFIG")")/primitive/config.json"
    fi
    if [ -f "$PRIMITIVE_PROJECT_CONFIG" ]; then
        CONFIG_PATH="$PRIMITIVE_PROJECT_CONFIG"
    else
        fail "missing-config" \
            "PRIMITIVE_PROJECT_CONFIG points at $PRIMITIVE_PROJECT_CONFIG, which does not exist."
    fi
else
    dir="$APP_ROOT"
    while :; do
        if [ -f "$dir/primitive/config.json" ]; then
            CONFIG_PATH="$dir/primitive/config.json"
            break
        fi
        if [ -f "$dir/.primitive/config.json" ]; then
            unmigrated_project "$dir/.primitive/config.json" "$dir/primitive/config.json"
        fi
        parent="$(dirname "$dir")"
        [ "$parent" = "$dir" ] && break
        dir="$parent"
    done
    if [ -z "$CONFIG_PATH" ]; then
        # The remedy names `primitive init` and nothing else (#3154): `env add`
        # now requires a project config to already exist.
        fail "missing-config" \
            "No primitive/config.json in $APP_ROOT or any parent directory." \
            "It is the single source of truth for the backend URL and app ID." \
            "Run 'primitive init' to create one."
    fi
fi

# Machine-local state lives under the PROJECT ROOT's `.primitive/`, not beside
# the committed config (#3153). The root is the parent of `primitive/`, or the
# containing directory for a bare PRIMITIVE_PROJECT_CONFIG fixture.
CONFIG_DIR="$(dirname "$CONFIG_PATH")"
if [ "$(basename "$CONFIG_DIR")" = "primitive" ]; then
    PROJECT_ROOT_DIR="$(dirname "$CONFIG_DIR")"
else
    PROJECT_ROOT_DIR="$CONFIG_DIR"
fi
LOCAL_PATH="$PROJECT_ROOT_DIR/.primitive/local.json"

if ! command -v python3 >/dev/null 2>&1; then
    fail "missing-config" "python3 is required to read primitive/config.json."
fi

# ── resolve and write ────────────────────────────────────────────────────────
# The JSON work happens in python3 (present on every macOS with the developer
# tools); the shell above only decides WHICH files it may look at.
# NOTE: the heredoc is deliberately NOT inside a `$(...)` capture — bash 3.2,
# which is what /bin/bash still is on macOS, mis-parses that combination. The
# python below therefore does its own reporting to stderr rather than handing a
# line back to the shell.
PRIMITIVE_CONFIG_PATH="$CONFIG_PATH" \
PRIMITIVE_LOCAL_PATH="$LOCAL_PATH" \
PRIMITIVE_OUTPUT_PATH="$OUTPUT" \
PRIMITIVE_ENV_FLAG="$PRIMITIVE_ENV_FLAG" \
PRIMITIVE_ENV_VAR="${PRIMITIVE_ENV:-}" \
python3 - <<'PYTHON'
import json
import os
import re
import sys
from urllib.parse import urlsplit

CONFIG_VERSION = 1

config_path = os.environ["PRIMITIVE_CONFIG_PATH"]
local_path = os.environ["PRIMITIVE_LOCAL_PATH"]
output_path = os.environ["PRIMITIVE_OUTPUT_PATH"]
flag = os.environ.get("PRIMITIVE_ENV_FLAG") or ""
env_var = os.environ.get("PRIMITIVE_ENV_VAR") or ""


def fail(kind, *lines):
    print("error-kind: %s" % kind, file=sys.stderr)
    for line in lines:
        print(line, file=sys.stderr)
    sys.exit(1)


# ECMAScript's WhiteSpace + LineTerminator, which is what `String.prototype.trim`
# strips in the CLI core this file is a port of. Python's `str.strip()` is NOT
# the same set -- it leaves U+FEFF alone and strips U+001C-U+001F and U+0085,
# which JavaScript does not -- so a config with a visually blank appId of
# U+FEFF would be rejected by the CLI and the Vite build while this script read
# it as a real app id and stamped it into primitive.json. One algorithm, one
# whitespace set.
JS_WHITESPACE = (
    "\t\n\v\f\r \u00a0\u1680\ufeff"
    "\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a"
    "\u2028\u2029\u202f\u205f\u3000"
)


def js_trim(value):
    """`String.prototype.trim` for a str, character-for-character."""
    return value.strip(JS_WHITESPACE)


def normalized_web_origin(value):
    """The app's web counterpart as a normalized ORIGIN, or None (#2982).

    The port of `normalizeWebOrigin` in the CLI's env-resolver-core, pinned to
    it by the parity test. This value is not merely carried into the build: the
    app points its emailed sign-in link at <webUrl>/oauth/callback and trusts
    incoming universal links from the same origin, so a value that is not an
    origin -- non-loopback http (which the server refuses to allow-list, and
    which would carry the magic token in clear), a path (a callback neither the
    web client nor the association file uses), a query, a fragment, embedded
    credentials -- is read as "this environment has no web counterpart" rather
    than written into primitive.json. `primitive env add --web-url` rejects
    those shapes with a message; a hand-edited config never passes through it.
    """
    if not isinstance(value, str):
        return None
    trimmed = js_trim(value)
    if not trimmed:
        return None
    parts = urlsplit(trimmed)
    scheme = parts.scheme.lower()
    if scheme not in ("http", "https"):
        return None
    try:
        host = parts.hostname
        port = parts.port
    except ValueError:
        return None
    if not host:
        return None
    if scheme == "http" and host not in ("localhost", "127.0.0.1"):
        return None
    if parts.username or parts.password:
        return None
    if parts.path not in ("", "/"):
        return None
    if parts.query or parts.fragment:
        return None
    # Bracket an IPv6 literal, and drop the scheme's default port, exactly as
    # the URL origin the TypeScript side produces does.
    authority = "[%s]" % host if ":" in host else host
    if port is not None and port != (443 if scheme == "https" else 80):
        authority = "%s:%d" % (authority, port)
    return "%s://%s" % (scheme, authority)


try:
    with open(config_path, "r") as handle:
        config = json.load(handle)
except ValueError as err:
    fail("malformed-config", "Failed to parse %s: %s" % (config_path, err))
except OSError as err:
    fail("malformed-config", "Failed to read %s: %s" % (config_path, err))

if not isinstance(config, dict):
    fail("malformed-config", "%s must contain a JSON object at the top level." % config_path)

version = config.get("version")
if not isinstance(version, int) or isinstance(version, bool):
    fail("malformed-config", '%s is missing required integer field "version".' % config_path)
if version != CONFIG_VERSION:
    fail(
        "unsupported-version",
        "%s has version %s, but this script understands version %d."
        % (config_path, version, CONFIG_VERSION),
        "Upgrade the Primitive CLI and this template together.",
    )

# The project's answer to `primitive init`'s performance question (#7028): one
# per project, at the top level, never per environment and never from
# .primitive/local.json. The port of the CLI core's check.
performance_reporting = config.get("performanceReporting")
if "performanceReporting" in config and not isinstance(performance_reporting, bool):
    fail(
        "malformed-config",
        '"performanceReporting" in primitive/config.json (%s) must be true or false if set.' % config_path,
    )
performance_reporting = performance_reporting is True

environments = config.get("environments")
if not isinstance(environments, dict):
    fail("malformed-config", '%s is missing required "environments" object.' % config_path)

# Every environment names exactly one app, and the check is per ENVIRONMENT at
# parse rather than after the selection -- parity with the CLI resolver core,
# which enforces it on the whole file. Non-string and blank-after-trim are the
# same failure as absent: an app id the Swift app could not use, which must
# never be read as a silent None.
def missing_app_id_message(name):
    return (
        'Environment "%s" in %s has no "appId". '
        "Every environment names exactly one app -- add \"appId\": \"<app-id>\" to that "
        "environment in primitive/config.json." % (name, config_path)
    )


APP_ID_DISCOVERY = (
    "Find the app id in the Primitive admin UI, with 'primitive apps list' run from a "
    'directory outside this project, or as the residual "currentAppId" in '
    ".primitive/credentials.json if this environment was ever pointed at an app by the "
    "retired per-machine app selection."
)


def read_app_id(value):
    if not isinstance(value, str):
        return None
    trimmed = js_trim(value)
    return trimmed or None


for name, entry in environments.items():
    if not isinstance(entry, dict):
        fail("malformed-config", 'Environment "%s" must be an object in %s.' % (name, config_path))
    api_url = entry.get("apiUrl")
    if not isinstance(api_url, str) or not api_url:
        fail(
            "malformed-config",
            'Environment "%s" must have a non-empty "apiUrl" string in %s.' % (name, config_path),
        )
    if read_app_id(entry.get("appId")) is None:
        fail("missing-app-id", missing_app_id_message(name), APP_ID_DISCOVERY)

# This machine's selection and machine-local environments, if any.
local_selection = None
local = {}
if os.path.exists(local_path):
    try:
        with open(local_path, "r") as handle:
            local = json.load(handle)
    except ValueError as err:
        fail(
            "corrupt-local-state",
            "%s is unreadable: %s." % (local_path, err),
            "Delete the file or re-run 'primitive env use <name>'.",
        )
    if not isinstance(local, dict):
        fail(
            "corrupt-local-state",
            "%s is unreadable: expected a JSON object." % local_path,
            "Delete the file or re-run 'primitive env use <name>'.",
        )
    selected = local.get("selectedEnvironment")
    if selected is not None and not isinstance(selected, str):
        fail(
            "corrupt-local-state",
            '%s is unreadable: "selectedEnvironment" must be a string.' % local_path,
            "Delete the file or re-run 'primitive env use <name>'.",
        )
    local_selection = selected or None

LOCAL_REMEDY = "Fix or remove the \"%s\" entry under \"environments\" in .primitive/local.json."
ENVIRONMENT_NAME = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_-]*")


def bad_local_entry(name, detail):
    fail(
        "corrupt-local-state",
        '%s: machine-local environment "%s" %s.' % (local_path, name, detail),
        LOCAL_REMEDY % name,
    )


# Machine-local environments (#4117), validated at the read whether or not one
# is selected -- the port of `parseLocalEnvironments` in the CLI core, so a file
# one reader refuses is refused by every reader, with the same error kind.
local_environments = {}
# Only an absent key reads as empty: an explicit null is refused, as the core
# refuses it.
if "environments" in local:
    raw_local_environments = local["environments"]
    if not isinstance(raw_local_environments, dict):
        fail(
            "corrupt-local-state",
            '%s is unreadable: "environments" must be an object keyed by environment name.'
            % local_path,
            'Fix or remove "environments" in .primitive/local.json.',
        )
    committed_names = list(environments.keys())
    for name, entry in raw_local_environments.items():
        if not ENVIRONMENT_NAME.fullmatch(name):
            bad_local_entry(
                name,
                "is not a valid environment name (letters, digits, dashes and underscores, "
                "starting with a letter or digit)",
            )
        if not isinstance(entry, dict):
            bad_local_entry(name, "must be an object")
        local_api_url = entry.get("apiUrl")
        if not isinstance(local_api_url, str) or not js_trim(local_api_url):
            bad_local_entry(name, 'has no "apiUrl" string')
        local_app_id = read_app_id(entry.get("appId"))
        if local_app_id is None:
            bad_local_entry(name, 'has no "appId" naming the app it selects')
        tree = entry.get("tree")
        if not isinstance(tree, str) or not js_trim(tree):
            bad_local_entry(
                name,
                'has no "tree" naming the committed environment whose configuration tree it uses',
            )
        tree = js_trim(tree)
        if name in environments:
            bad_local_entry(
                name,
                "has the name of a committed environment in primitive/config.json; "
                "a machine-local environment needs a name of its own",
            )
        if tree not in environments:
            bad_local_entry(
                name,
                'has "tree": "%s", which is not an environment in primitive/config.json '
                "(available: %s)" % (tree, ", ".join(committed_names) or "(none)"),
            )
        local_api_url = js_trim(local_api_url)
        if local_api_url.endswith("/"):
            local_api_url = local_api_url[:-1]
        local_app_name = entry.get("appName")
        local_environments[name] = {
            "apiUrl": local_api_url,
            "appId": local_app_id,
            "appName": local_app_name if isinstance(local_app_name, str) else None,
            "tree": tree,
        }

available = sorted(environments.keys())
listing = ", ".join(
    available + ["%s (local)" % name for name in local_environments]
) or "(none)"


def require_known(name, origin, committed_only=False):
    if name not in environments and (committed_only or name not in local_environments):
        fail(
            "unknown-environment",
            'Environment "%s" is not defined in %s (selected %s). Available: %s'
            % (name, config_path, origin, listing),
        )
    return name


default_environment = config.get("defaultEnvironment") or None

if flag:
    chosen = require_known(flag, "explicitly")
    source = "explicit"
elif env_var:
    chosen = require_known(env_var, "via PRIMITIVE_ENV")
    source = "env-var"
elif local_selection:
    chosen = require_known(local_selection, "in .primitive/local.json")
    source = "local"
elif default_environment:
    chosen = require_known(default_environment, 'as "defaultEnvironment"', committed_only=True)
    source = "default"
elif len(available) == 1:
    chosen = available[0]
    source = "sole"
elif not available:
    fail(
        "no-selection",
        "%s has no environments defined. Run 'primitive env add <name>' or 'primitive init'."
        % config_path,
    )
else:
    fail(
        "no-selection",
        "No environment selected. Run 'primitive env use <name>', set "
        '"defaultEnvironment" in %s, or export PRIMITIVE_ENV. Available: %s'
        % (config_path, listing),
    )

if chosen in environments:
    entry = environments[chosen]
    tree = chosen
    api_url = entry["apiUrl"].rstrip("/")
    # Typed, not merely present — matching the CLI resolver core, which reads a
    # non-string "appId"/"appName" as absent rather than writing it into the
    # app's runtime config. Without this a numeric or object appId would reach
    # PrimitiveCredentials as a JSON value it cannot use.
    app_id = read_app_id(entry.get("appId"))
    app_name = entry.get("appName")
    if not isinstance(app_name, str):
        app_name = None
    # The app's web counterpart for THIS environment (#2982): the origin whose
    # /oauth/callback the emailed sign-in link points at, and the origin an
    # incoming universal link is trusted from. Only the selected environment's
    # value is written, so a dev build never carries the production callback,
    # and only an origin is written (see normalized_web_origin) -- anything
    # else is a web counterpart this app could not actually use.
    web_url_raw = entry.get("webUrl")
    web_url = normalized_web_origin(web_url_raw)
else:
    # A machine-local environment: the child's own app and server. It has no
    # web counterpart of its own, so nothing web-related is read from it.
    local_entry = local_environments[chosen]
    tree = local_entry["tree"]
    api_url = local_entry["apiUrl"]
    app_id = local_entry["appId"]
    app_name = local_entry["appName"]
    web_url_raw = None
    web_url = None

document = {
    "_generated": "by scripts/resolve-primitive-config.sh — do not edit",
    "primitiveEnv": chosen,
    "appId": app_id,
    "serverUrl": api_url,
}
if app_name:
    document["appName"] = app_name
if web_url:
    document["webUrl"] = web_url
if performance_reporting:
    document["performanceReporting"] = True

with open(output_path, "w") as handle:
    json.dump(document, handle, indent=2)
    handle.write("\n")

# Every build logs the resolved tuple — a build that cannot be traced back to
# an environment is how a stale bundle goes unnoticed. stderr, so stdout stays
# empty for callers that capture it.
report = [
    "[primitive-config] Primitive environment: %s (selected: %s)" % (chosen, source),
    "[primitive-config]   tree:    %s%s"
    % (tree, " (machine-local, .primitive/local.json)" if chosen in local_environments else ""),
    "[primitive-config]   apiUrl:  %s" % api_url,
    "[primitive-config]   appId:   %s" % app_id,
    "[primitive-config]   appName: %s" % (app_name or "(unset)"),
    "[primitive-config]   webUrl:  %s" % (web_url or "(unset)"),
    "[primitive-config]   performanceReporting: %s" % ("true" if performance_reporting else "false"),
]
if web_url is None and isinstance(web_url_raw, str) and js_trim(web_url_raw):
    # Said out loud: a dropped value looks exactly like an unset one in the
    # app, and "my sign-in email has no link" is a hard symptom to trace back
    # to a typo'd origin.
    report.append(
        '[primitive-config]   IGNORED webUrl "%s" — it is not a web origin '
        "(https, or http on localhost/127.0.0.1; no credentials, path, query "
        "or fragment). This environment is treated as having no web "
        "counterpart." % web_url_raw
    )
report += [
    "[primitive-config]   config:  %s" % config_path,
    "[primitive-config]   wrote:   %s" % output_path,
]
print("\n".join(report), file=sys.stderr)
PYTHON
