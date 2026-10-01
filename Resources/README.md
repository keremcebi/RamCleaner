# RamCleaner app icon

`RamCleaner.png` is the generated master artwork with a transparent outer background.
`RamCleaner.icns` contains the macOS icon sizes and is generated from that artwork
by `scripts/build-icon.sh`. `scripts/build-app.sh` copies it into the app bundle and
sets `CFBundleIconFile` before signing.

The original image was created using the built-in image generation tool. Its full
prompt is saved in `logo-prompt.txt`.
