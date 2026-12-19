#!/bin/sh
# SPDX-FileCopyrightText: 2026 starsalwaysineyes
# SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
set -eu

if [ "$#" -ne 1 ]; then
    printf 'Usage: sh %s <output-directory>\n' "$0" >&2
    exit 2
fi

source_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
mkdir -p "$1"
output_dir=$(CDPATH='' cd -- "$1" && pwd)
bundle="$output_dir/Deskflow Bluetooth Bridge.app"
mkdir -p "$bundle/Contents/MacOS"
cp -X "$source_dir/Info.plist" "$bundle/Contents/Info.plist"
xcrun swiftc -O -warnings-as-errors -target "$(uname -m)-apple-macosx12.0" \
    "$source_dir/../../src/apps/deskflow-core/BluetoothBridge.swift" \
    "$source_dir/main.swift" -o "$bundle/Contents/MacOS/DeskflowBLEBridge"
xattr -cr "$bundle"
codesign --force --sign - "$bundle"
printf '%s\n' "$bundle"
