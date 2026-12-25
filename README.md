# negscan

A command-line tool for macOS that scans film negatives on an Epson Perfection V600 and converts
them to 16-bit positives, ready for editing in Darktable or any other raw-style editor.

It scans the whole film holder in one pass, finds the frames, inverts them, and writes one TIFF
per frame with shooting data in EXIF.

> **This is an AI-written project.** All code, tests and documentation were written by Claude
> (Anthropic's AI model) in Claude Code, directed and tested by the owner on his own scanner and
> film. It is a hobby tool, checked on one machine and one scanner. Read the limitations below
> before relying on it.

## Why

The usual scanning software scans each frame in a separate pass (about a minute per frame),
and the common workflow ends in an 8-bit JPEG with clipped highlights. negscan takes a different
route:

- **One pass per holder.** About 5.5 minutes for the whole holder at 3200 ppi, however many
  frames it holds, plus a few seconds of processing.
- **16-bit masters.** The scanner's real 16-bit data is kept end to end; output is 16-bit TIFF.
- **No clipped tones.** Black and white points are set per frame so that at most 0.01 % of
  pixels are cut off at either end. The result looks flat on purpose: contrast is your call
  in the editor. `--tone normal` gives a more finished picture instead.
- **Reproducible.** The raw holder scan is kept, so frames can be converted again with other
  settings without rescanning.

It will not make the scanner sharper than its optics allow. The V600 resolves roughly 1500 ppi
of real detail; negscan applies a mild deconvolution matched to the scanner's blur, which helps
a little and amplifies grain a little.

## Status

| Film | State |
|---|---|
| B&W 35 mm (135) | working |
| B&W medium format (120) | working (`--film bw120`), tried on 6×6 and 6×4.5; 6×7 not tried on real film yet |
| Colour negative (C-41, ECN-2) | working (`--film color135`, `color120`), tried on 35 mm ECN-2, 120 C-41 and 35 mm Harman Phoenix II |
| Infrared dust removal | working for colour film (`--ice`), tried on one holder of 35 mm C-41 |

## Requirements

- macOS 13 or later. Developed and tested on Apple Silicon only.
- Epson Perfection V600 with its transparency unit, connected by USB.
- The Epson ICA scanner driver (the "EPSON Scanner" Image Capture module). If the scanner shows
  up in the macOS Image Capture app, the driver is installed.
- Xcode or the Xcode command-line tools (Swift 5.9 or later) to build.

No third-party packages are used: only ImageCaptureCore, ImageIO and Accelerate from macOS.

## Build

```sh
git clone https://github.com/kovalyshyn/negscan.git
cd negscan
swift build -c release
swift test -c release        # optional
```

The binary is `.build/release/negscan`. To have it on your `PATH`:

```sh
cp .build/release/negscan ~/.local/bin/negscan
```

## Use

Quit any other scanning software first (SilverFast, Epson Scan): only one program can hold the
scanner.

Load the film strips into the 35 mm holder and run:

```sh
negscan scan --roll 261207-Dynax7-Bergger
```

After about 5.5 minutes the folder `~/Pictures/scan/261207-Dynax7-Bergger/` contains:

```
261207-Dynax7-Bergger_01.tif …   positives, 16-bit gray, 3200 ppi
raw/holder-01.tiff               the raw scan of the whole holder (about 565 MB)
raw/holder-01.json               what was found in it
contact-holder-01.html           contact sheet of this holder
thumbs/                          thumbnails for the contact sheet
```

Load the next strips and run the same command again: frame numbering continues.

### Options for `scan`

| Option | Meaning |
|---|---|
| `--roll NAME` | Roll name; used for the folder and the file names. Required. |
| `--out DIR` | Where roll folders are created. Default `~/Pictures/scan`. |
| `--res N` | Scan resolution in ppi, 300–6400. Default 3200. |
| `--sharpen off\|low\|medium\|high` | Strength of the deconvolution. Default `medium`. |
| `--tone flat\|normal` | `flat` (default) spreads the frame's whole density range evenly: low contrast, nothing lost. `normal` gives a finished-looking picture: black at film base and an S-curve for contrast. |
| `--start N` | Number of the first frame in this holder, instead of continuing the roll. |
| `--no-keep-raw` | Delete the raw holder scan after a successful conversion. |
| `--raw-only` | Scan and keep the raw file, do not convert. |
| `--ice` | Colour film only: a second pass with the scanner's infrared lamp (about 7 more minutes at 3200 ppi), from which dust, hairs and scratches are found and filled in. Works at 800, 1600 and 3200 ppi. With `convert`, uses the infrared pass saved next to the raw scan. |
| `--film bw135\|bw120\|color135\|color120` | Film type: `bw135` (default) or `bw120` for medium format; `color135` / `color120` for colour negatives, scanned as 48-bit RGB. On 120 a frame is whatever lies between two gaps, so 6×4.5, 6×6 and 6×7 need no separate setting; square frames are turned 180° (right for a twin-lens 6×6), other sizes 90° like 35 mm (right for a 6×4.5 folder held level). |
| `--format tiff\|jpeg` | `tiff` (default) writes 16-bit masters for editing. `jpeg` writes finished 8-bit JPEGs about a tenth of the size and switches to `--tone normal` unless `--tone` is given. |

### Converting again

```sh
negscan convert ~/Pictures/scan/261207-Dynax7-Bergger/raw/holder-01.tiff --sharpen low
```

This redoes the frames of one holder from its raw scan, without the scanner. Frame numbers and
EXIF data are kept. It needs the raw file, so it is not available after `--no-keep-raw`.

`--frames 1,3` (or `2-4`) redoes only the frames with these numbers, as in the file names, and
leaves the other frames of the holder as they are, for example to get a 16-bit TIFF of two
frames from a roll scanned as JPEG.

### Shooting data (EXIF)

Both `scan` and `convert` accept:

```
--date "2026:12:07 17:00:00"   --iso 320   --fnumber 5.6   --exposure 1/125
--make "Canon"   --model "Canon P"   --lens "28-105mm"   --focal 50
```

The values are written into every frame of that holder.

Camera data can be stored once as a profile and reused:

```sh
negscan camera add canonp50 --make "Canon" --model "Canon P" --focal 50
negscan camera list
negscan scan --roll 261207-CanonP-HP5 --camera canonp50 --iso 400 --date "2026-12-07 17:00"
```

Profiles live in `~/.config/negscan/cameras.json`. Options given on the command line override
the profile.

### Checking the scanner

```sh
negscan info
```

prints what the driver offers: scan area, optical resolution, bit depths, and the state of the
driver's own corrections (negscan switches all of them off).

## How it works

1. The holder is scanned through the driver's "positive transparency" unit as 16-bit gray. That
   unit delivers the negative as it is, without inversion or corrections.
2. The data is converted to linear light (the driver encodes it with gamma 2.2).
3. Film strips are separated from the black holder; frames are found by the bare-film gaps
   between them. Blank film and empty windows are skipped.
4. Each frame is sharpened by Richardson–Lucy deconvolution with a Gaussian blur model.
5. Density is measured relative to the film base, and the frame's density range is mapped to
   the output without clipping.
6. The frame is written as an uncompressed 16-bit TIFF tagged Gray Gamma 2.2.

Colour negatives go through the same steps once per channel. Each channel has its own film
base, which removes the orange mask, and its own density scale, because the dye layers differ in
contrast. Both are measured once for the whole holder, so all its frames share one colour
balance and only brightness is fitted frame by frame. Output is 16-bit RGB tagged sRGB.

## Limitations

- Only the Epson Perfection V600 has been tried. Other scanners with an ICA driver may or may
  not work.
- Only B&W 35 mm film is supported.
- Frames are numbered by their position in the holder, not by the numbers printed on the film.
- An unexposed frame is skipped and does not get a number.
- If a strip lies skewed in the holder, a sliver of film base or sprocket holes can end up at
  the frame edge and has to be cropped in the editor.
- Very thin (underexposed) frames, whose shadows sit almost at film-base level, are the hardest
  case for frame detection and may be cut short.
- Dust removal (`--ice`) needs colour film: the silver of black-and-white film blocks infrared.
  The infrared pass talks to the scanner through a module of Epson's own driver
  (`Interpreter A1.bundle`), so it depends on that driver staying installed.
- Frames are not rotated to their shooting orientation.
- Command-line messages are in Ukrainian.

## Project layout

| Path | Contents |
|---|---|
| `Sources/NegscanCore/` | Processing: frame finding, inversion, sharpening, TIFF, manifest |
| `Sources/negscan/` | Command line and scanner control |
| `Tests/NegscanCoreTests/` | Unit tests on synthetic images |
| `docs/` | Design notes and project state (in Ukrainian) |

## License

MIT. See [LICENSE](LICENSE).
