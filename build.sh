#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app=build/Crosstalk.app/Contents
mkdir -p "$app/MacOS"
cp Info.plist "$app/Info.plist"
clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter -framework Cocoa -framework CoreAudio -framework AVFoundation -framework ServiceManagement main.m -o "$app/MacOS/Crosstalk"
codesign --force --sign - build/Crosstalk.app
