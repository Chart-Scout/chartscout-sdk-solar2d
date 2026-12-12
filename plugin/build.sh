#!/bin/sh
# Builds the self-hosted Solar2D plugin archive for require("plugin.chartscout").
# Not tested in a Solar2D build yet; see README.md. The plain chartscout.lua is the supported way.
# Output: build/plugin.chartscout/data.tgz, a flat archive with plugin.chartscout.lua and metadata.lua.
set -e
cd "$(dirname "$0")/.."
out=build/plugin.chartscout
rm -rf "$out"
mkdir -p "$out/files"
cp chartscout.lua "$out/files/plugin.chartscout.lua"
cp plugin/metadata.lua "$out/files/metadata.lua"
(cd "$out/files" && COPYFILE_DISABLE=true tar -czf ../data.tgz plugin.chartscout.lua metadata.lua)
echo "$out/data.tgz"
