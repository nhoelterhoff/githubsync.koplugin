#!/bin/sh
# Build dist/githubsync.koplugin.zip with githubsync.koplugin/ at the zip root.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
PLUGIN_SRC="$ROOT/githubsync.koplugin"
DIST="$ROOT/dist"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

if [ ! -f "$PLUGIN_SRC/_meta.lua" ] || [ ! -f "$PLUGIN_SRC/main.lua" ]; then
    echo "plugin sources are missing" >&2
    exit 1
fi

mkdir -p "$STAGE/githubsync.koplugin" "$DIST"

# Runtime plugin files only. Tests, git metadata, and local secrets stay out.
for file in \
    _meta.lua \
    main.lua \
    compat.lua \
    json.lua \
    base64.lua \
    hash.lua \
    fsutil.lua \
    lua_parser.lua \
    config.lua \
    auth.lua \
    github_api.lua \
    highlights.lua \
    notes_export.lua \
    sync_engine.lua \
    updater.lua \
    reading_progress.lua \
    reading_streak.lua \
    streak_view.lua \
    library_setup.lua \
    progress_dialog.lua \
    config.example.lua
do
    if [ ! -f "$PLUGIN_SRC/$file" ]; then
        echo "missing runtime file: $file" >&2
        exit 1
    fi
    cp "$PLUGIN_SRC/$file" "$STAGE/githubsync.koplugin/$file"
done

# Never ship real token or auth files.
rm -f "$STAGE/githubsync.koplugin/githubsync_config.lua"
rm -f "$STAGE/githubsync.koplugin/githubsync_auth.json"

ZIP="$DIST/githubsync.koplugin.zip"
rm -f "$ZIP"
(
    cd "$STAGE"
    zip -r -X "$ZIP" githubsync.koplugin >/dev/null
)

echo "Wrote $ZIP"
unzip -l "$ZIP"
