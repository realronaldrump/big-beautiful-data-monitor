#!/bin/zsh
# Run from the checkout on the Mac. Reuse the Swift package's debug build.
set -eu
cd "$(dirname "$0")/.."
(cd Engine && swift build --build-tests -j 2)
out=Engine/.build/debug
swiftc -swift-version 6 -target arm64-apple-macos26.0 -parse-as-library -D DEBUG \
    -I "$out" -L "$out" -lUsageStore -lsqlite3 \
    -Xcc "-fmodule-map-file=$PWD/Engine/.build/out/Intermediates.noindex/GeneratedModuleMaps/SpawnSupport.modulemap" \
    -Xcc "-fmodule-map-file=$PWD/Engine/.build/checkouts/GRDB.swift/Sources/GRDBSQLite/module.modulemap" \
    App/Sources/Model/*.swift App/Sources/Views/Water.swift Tools/CheckBackground.swift \
    -o "$out/check-background"
"$out/check-background"
