#!/bin/bash
# Build and run the Primitive app template (macOS)
set -euo pipefail
cd "$(dirname "$0")"

# ────────────────────────────────────────────────────────────────────────────
# Which Primitive environment
# ────────────────────────────────────────────────────────────────────────────
# `--primitive-env <name>` overrides `primitive env use` for this run. It is
# exported as PRIMITIVE_ENV so every downstream step sees the same choice, and
# stripped from the arguments forwarded to the app.
APP_ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --primitive-env)
            if [ -z "${2:-}" ]; then
                echo "--primitive-env requires an environment name" >&2
                exit 1
            fi
            export PRIMITIVE_ENV="$2"; shift 2 ;;
        --primitive-env=*)
            export PRIMITIVE_ENV="${1#--primitive-env=}"; shift ;;
        *) APP_ARGS+=("$1"); shift ;;
    esac
done

# primitive.json is generated from primitive/config.json — the one place the
# backend URL and app ID are typed (#2873). build.sh copies it into the bundle;
# `swift run` reads it from the app root.
bash scripts/resolve-primitive-config.sh

# ────────────────────────────────────────────────────────────────────────────
# Codegen — mirror to source tree for SourceKit
# ────────────────────────────────────────────────────────────────────────────
# `swift run` below triggers `swift build`, which compiles the committed
# `Models/Generated/` and `Functions/Generated/` and runs no codegen of its own.
# The shared entry point regenerates them into the source tree first, where the
# compiler and SourceKit (Xcode / VS Code) both read them — see its header.
bash scripts/codegen.sh

# ────────────────────────────────────────────────────────────────────────────
# The app's version
# ────────────────────────────────────────────────────────────────────────────
# A bare `swift run` has no bundle, so no version for the client to report.
# Hand it MARKETING_VERSION from project.yml as PRIMITIVE_APP_VERSION, which a
# debug build (this one) reports in place of the bundle version; a value the
# caller already set wins, which is how to preview the update banner and gate.
if [ -z "${PRIMITIVE_APP_VERSION:-}" ]; then
    PRIMITIVE_APP_VERSION="$(bash scripts/app-version.sh)"
fi
export PRIMITIVE_APP_VERSION
echo "App version: $PRIMITIVE_APP_VERSION" >&2

swift run primitive-app-template ${APP_ARGS+"${APP_ARGS[@]}"}
