#!/usr/bin/env bash
#
#  build-site.sh
#  Builds the site: the page at the root, the DocC reference under /docs.
#
#  The symbol graph comes from the built module, so extensions in every source
#  file appear in the reference. DocC turns it and the catalogue into the site.
#
#  The reference is served from /docs wherever the site stands, so it is always
#  built to say so. Serve build/site and both halves work.
#
#  Copyright © 2026 LAYERED. All rights reserved.
#

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

moduleName="AirplayKit"
symbolDirectory="build/symbol-graph"
siteDirectory="build/site"

rm -rf "$symbolDirectory" "$siteDirectory"
mkdir -p "$symbolDirectory" "$siteDirectory"

# The library and its dependencies must exist before symbols can be extracted.
swift build > /dev/null
binPath="$(swift build --show-bin-path)"

# Where a built module lands differs by build system: beside the products under
# one and in a Modules directory under the other. Both are offered and the
# compiler takes whichever exists.
moduleSearch=(-I "$binPath")
if [[ -d "$binPath/Modules" ]]; then
    moduleSearch+=(-I "$binPath/Modules")
fi

# Xcode 26.3 requires an explicit target for symbol extraction. Take it from
# the same Swift toolchain that built the module, so the runner and a local Mac
# do not silently extract for different platform versions.
targetTriple="$(swift -print-target-info | python3 -c 'import json,sys; print(json.load(sys.stdin)["target"]["triple"])')"
symbolArguments=(-module-name "$moduleName" -output-dir "$symbolDirectory" -target "$targetTriple"
    -minimum-access-level public -I Sources/CAirplayKit/include
    "${moduleSearch[@]}")
if command -v xcrun > /dev/null 2>&1; then
    symbolArguments+=(-sdk "$(xcrun --sdk macosx --show-sdk-path)")
fi
swift symbolgraph-extract "${symbolArguments[@]}"

# docc lives in the toolchain, which is reached through xcrun on macOS and is
# on the path everywhere else.
docc=docc
if command -v xcrun > /dev/null 2>&1; then
    docc="$(xcrun --find docc)"
fi

# A link to a symbol that was renamed away is documentation that lies, and the
# only moment it is cheap to find is this one.
"$docc" convert "Sources/$moduleName/$moduleName.docc" \
    --fallback-display-name "$moduleName" \
    --fallback-bundle-identifier "work.layered.airplaykit" \
    --fallback-bundle-version "1" \
    --additional-symbol-graph-dir "$symbolDirectory" \
    --output-path "$siteDirectory/docs" \
    --warnings-as-errors \
    --hosting-base-path "docs"

cp -R Website/. "$siteDirectory/"

# The page holds a marker where a snippet goes, and the snippet comes out of the
# example that CI compiles. So the page cannot show code that stopped working.
python3 Scripts/fill-snippets.py "$siteDirectory/index.html" Sources/Demo/Demo.swift

# DocC opens on its own landing page, which is one click further in than the
# link from the site suggests. This sends a reader straight there.
documentationPath="/docs/documentation/$(echo "$moduleName" | tr '[:upper:]' '[:lower:]')/"

# The reference is the renderer's own application and brings its own
# stylesheet. This adds the site's typefaces and its dark look to it, on every
# page, because each page carries its own shell.
cp Website/docs-theme/fonts.css "$siteDirectory/docs/airplaykit-fonts.css"
python3 Scripts/dress-reference.py "$siteDirectory/docs" /docs/airplaykit-fonts.css

# Every page says in its own HTML what it is about, and the sitemap lists them.
python3 Scripts/describe-reference.py "$siteDirectory" "https://$(tr -d '[:space:]' < Website/CNAME)"

# DocC writes its own icon under this name, and every page of the reference
# links to it. The site's icon takes its place.
cp Website/favicon.ico "$siteDirectory/docs/"

cat > "$siteDirectory/docs/index.html" <<HTML
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="color-scheme" content="dark">
<title>$moduleName reference</title>
<meta http-equiv="refresh" content="0; url=$documentationPath">
<link rel="canonical" href="$documentationPath">
</head>
<body><a href="$documentationPath">$moduleName reference</a></body>
</html>
HTML

echo "site written to $siteDirectory"
