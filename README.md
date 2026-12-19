# Crosstalk

A macOS menu bar app for two people wearing headsets on one Mac: each person's microphone plays only in the other person's headset, on top of whatever audio the Mac is playing.

It prefers microphones that keep a Bluetooth headset in its music mode (a wired headset's own mic, the Mac's built-in mic, an iPhone used as a mic), because opening a Bluetooth headset's mic drops it to call quality. When a headset is connected both by cable and Bluetooth, the wired side is used.

## Build and install

```
./build.sh
ditto build/Crosstalk.app /Applications/Crosstalk.app
open /Applications/Crosstalk.app
```

Requires the Xcode command line tools. The app is ad-hoc signed.

## Use

Click the two-person icon in the menu bar and choose **Talk to each other**. The menu also sets which mic each person speaks into, the voice volume, noise gating between sentences, and opening at login.

## Command line

```
Crosstalk --list                     devices, sample rates and reported delay
Crosstalk --check MIC OUT SECONDS    run one route with its output muted and print levels
Crosstalk --multi NAME MAIN OTHER    create a Multi-Output Device clocked by MAIN and make it the default output
Crosstalk --login on|off|status      open at login
```

The binary is `Crosstalk.app/Contents/MacOS/Crosstalk`.

## Licence

Copyright (C) 2026 Olivier Bonde Petersen.

This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. See `LICENSE`.
