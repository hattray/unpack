# Unpack

A small Mac app that extracts archives when you double-click them, or from the right-click menu ("Extract with Unpack").
It uses `bsdtar`, which ships with macOS, so there is nothing else to install.

- **Opens:** zip (including password-protected), rar, 7z, tar, tgz, tbz2, txz
- **Doesn't open:** password-protected rar or 7z, and rar files split into parts

## Install

Needs Xcode or its command line tools.

    ./build.sh
    /Applications/Unpack.app/Contents/MacOS/Unpack --make-default

The first command builds and installs the app; the second makes it the default for the formats above.

## Test

    ./test.sh /path/to/new-folder [real.rar]

## License

[MIT](LICENSE)
