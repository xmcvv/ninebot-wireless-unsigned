# Third-Party Notices

## iOS TFT emulator

`TFTEmulator/` adapts the BES2600 machine from the supplied E80MK2 debug console.
The iOS variant embeds QEMU 11.1.3 with native TCG JIT and TCI interpreter
backends, plus an in-memory AP. Runtime memory permission checks select JIT when
available and otherwise retain the interpreter. QEMU as a whole is distributed
under GNU GPL version 2. The original MIT notices
for the app remain in effect for its own source files. The combined build with
QEMU is distributed under GPLv2. QEMU is a trademark of Fabrice Bellard.

`TFTEmulator/sources.txt` pins the upstream archives used to build both frameworks
with GLib, proxy-libintl, PCRE2, libffi, Pixman and libfdt. `Notices.txt` in each
framework contains the license texts. The `NinebotDebug-iOS-source.tar.gz`
release asset includes the app source, patches, build scripts and upstream
archives. Extract it and run `Scripts/package-unsigned-ipa.sh` on a Mac with
Xcode and the build tools listed in the README to rebuild the app. No dashboard
firmware, fonts, screenshots or extracted media are linked into either framework.

## BFG battery diagnostics

The BFG profile capacity table, voltage mappings and read-only register layout
were checked against `yangslhappy/NinebotDebug-web` at `4f0c6cec24a97e572ad50a472980cb947440498f`
(`src/protocol/bfg.ts` and `src/protocol/vendor/client.ts`).

Copyright (c) 2026 NinebotDebug-web contributors

Copyright (c) 2025 EVWD1337 (恶世) — upstream NinebotDebug

These components use the MIT License. The permission notice, conditions and
warranty disclaimer in [LICENSE](LICENSE) apply with the copyrights above.

## AndroidX and Material Components

This project uses AndroidX and Material Components for Android under the
Apache License 2.0.

## Ninebot names and firmware

Ninebot, Segway-Ninebot, Mz MIX and related product names are trademarks of
their respective owners. This repository is not an official Ninebot project.

The repository includes only the firmware packages referenced by the built-in
recommended-firmware buttons. Experimental boot-animation packages, extracted
commercial assets and unrelated firmware are not included. Users remain
responsible for obtaining and using any additional firmware only where they
have the necessary rights and authorization.

The MZMIX2024 lighting v13 package and the MMAX110 Mk2 stock package were
synchronized from `EVWD1337/NinebotDebug` mainline commit
`551612ff9b7e82ee999178cb5ca1f33b35423759` on December 14, 2026. Their sizes
and SHA-256 values are recorded in `package_firmware.json`; the MMAX110 package
is mapped to the `2VDA` model prefix and is not a generic replacement for
other display boards.

## Protocol implementation

The Bluetooth and firmware container implementations are provided for
interoperability research and maintenance of the user's own equipment. Review
the source before redistributing it or using it with a different vehicle model.

## iOS firmware cipher

`Sources/NinebotCore.swift` includes a Swift implementation of Ninebot TEA/XTEA firmware container processing based on the MIT-licensed `scooterhacking/NinebotTEA` project. The upstream project is available at https://github.com/scooterhacking/NinebotTEA.

MIT License

Copyright (c) 2024 ScooterHacking

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
