# peek

Minimal QuickLook viewer for the macOS command line.

`peek <file>` opens a preview window and gives you your shell back right away.
The preview reloads when the file changes and keeps your page and zoom in PDFs,
so it works well next to an editor or a build that writes the file again and again.

## Usage

```
peek [-n] <file>
```

- `peek file.pdf` opens the file. If peek is already running, the file opens in
  that window instead of a new one.
- `-n` always opens a new window.
- To close it, press `q`, `Esc`, `Cmd-W` or `Cmd-Q`.

Any file type QuickLook can show works. PDFs use PDFKit, so they reload without
going blank.

## Install

With Nix:

```
nix run github:WhyAge36/peek -- file.pdf
nix profile install github:WhyAge36/peek
```

The flake also exports `overlays.default`, which adds `pkgs.peek`.

Without Nix (needs the Xcode command line tools):

```
swiftc -O peek.swift -o peek
mv peek /usr/local/bin/
```

## License

GPL-3.0. See [LICENSE](LICENSE).
