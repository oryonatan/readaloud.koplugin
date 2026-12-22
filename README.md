# Read Aloud for KOReader

Listen to your e-books on a jailbroken Kindle. Read Aloud sends the text,
sentence by sentence, to a natural-sounding voice on your own computer (or
an online speech service) and plays it through the Kindle's own Bluetooth, so
you need nothing but the Kindle and your headphones while listening.

![Reading, looking around, and the panel](docs/screenshots.png)

- **Highlights the sentence being read** and turns the pages.
- **Look around while it reads.** Leaf through the book freely; the bar at
  the bottom brings you back or starts reading from where you are.
- **No gaps**: the next sentences are always ready before they are needed.
- **Headphone buttons** pause, go on and skip. If the headphones disconnect,
  reading pauses at that sentence and the Kindle tries to reconnect them.
- **Works offline** once a book is prepared; heard sentences are kept too.
- **A second voice for dialogue**, if you like.
- Speed, sleep timer (also "end of chapter"), voices, all in one panel.
- Free and private with the included server: the text never leaves your home.

**Status: first release (0.1.0).** It has been used on one Kindle model so
far. Please report how it does on yours.

## What you need

- A **jailbroken Kindle with Bluetooth** and [KOReader](https://koreader.rocks).
  Tested on a Paperwhite 12 (firmware 5.20.3, KOReader v2026.07.1). Others
  with Bluetooth may work; please report.
- Bluetooth **headphones or a speaker**, paired once in the Kindle's own
  settings.
- A **voice**: a Mac, Windows or Linux computer on the same network for the included
  [Kokoro](https://huggingface.co/hexgrad/Kokoro-82M) server, or an account
  with any service that speaks the OpenAI speech format.
- An **EPUB** or another book whose text flows. PDFs are not supported.

## Setting up

**1. Start the voice server** on your computer: unzip
`readaloud-server.zip` and, in a terminal in that folder, run

```sh
./run.sh
```

It brings its own Python (through [uv](https://docs.astral.sh/uv/)) and
installs nothing outside its folder.

On Windows, double-click `run.bat` instead. With an NVIDIA graphics card it
uses the card (3 GB to download, about 6 GB on the disk). There, run
`run.bat test` once: it finds out how many copies of the voice prepare a book
fastest on your card (three until then; each takes 1 to 2 GB of the card's memory
and 2 to 4 GB of the computer's, only while a book is being prepared).

The first time, this downloads the voice (0.5 to 1 GB elsewhere), which can
take several minutes; it shows how far it is. It prints an address such as
`192.168.1.20:8880` and is ready when it says `listening`. Leave the window
open while you listen. `./run.sh test` (`run.bat test`) tells how fast the
computer speaks.

**2. Install the plugin**: connect the Kindle by USB, unzip
`readaloud.koplugin.zip` and copy the `readaloud.koplugin` folder into `koreader/plugins/`, and restart KOReader.

**3. Open a book** and tap **Read aloud** at the bottom of the page. The
first time it looks for the server on your Wi-Fi and shows what it finds; tap
your computer. If it finds nothing, type the address from step 1.

To use an online service instead, enter its address (for OpenAI:
`https://api.openai.com`), your key, and the model name (for example
`gpt-4o-mini-tts`), and pick a voice. Such services charge for use and
receive the text of the book. (Written to the published format but not yet
tested with a paid service; reports are welcome.)

## Using it

| | |
|---|---|
| Tap **Read aloud** | start with the first sentence on the page, or where you left off if that is on this page |
| Tap the chapter name or ⚙ in the bar, or hold the bar | the panel: speed, voices, sleep timer, prepare book |
| Turn pages while it reads | reading goes on; the bar offers **Go back** and **Read from here** |
| Headphones icon in KOReader's bottom menu | tap to start or pause, hold for the panel |
| Gestures | "Read aloud: …" actions are in KOReader's gesture manager |

**Listening away from home**: open the panel and tap *Prepare this book for
offline reading*. While it works, the panel shows how many words per second it
manages and how long it will take. Count on about 15 MB for each hour of
listening (170 MB with compression turned off). Changing voice or speed means
preparing the book again.

**Space**: all audio is kept on the Kindle; the server stores nothing. By
default up to 2 GB, then what was played longest ago goes first. The settings
can also remove sentences as soon as they have been heard, or everything
already heard of the open book.

More settings are in the top menu under *Tools → Read aloud*.

## When something is wrong

- **"The voice service cannot be reached"**: is `run.sh` still running, is
  the computer awake, and are both on the same Wi-Fi? Its address can change:
  *Tools → Read aloud → Find the voice server* looks for it again. Or try
  `http://<address>:8880/health` in a browser. A firewall may be asking
  whether to let Python accept connections (on a Mac: *System Settings →
  Network → Firewall → Options*). Security software on a work computer can
  block it with no question asked; use another computer then.
- **"No headphones connected"**: connect them once in the Kindle's own
  Bluetooth settings, then try again.
- Anything else: attach `koreader/crash.log` to an issue. It can contain
  book titles and file names.

Use only one of Read Aloud and audiobook.koplugin at a time (*Tools → More
tools → Plugin management*).

## Credits

Read Aloud grew out of
**[audiobook.koplugin](https://github.com/stradichenko/audiobook.koplugin)**
by stradichenko and contributors, which does far more (recorded audiobooks,
on-device voices, Kobo and others). From it come:

- `audioout`, the program that makes sound over a Kindle's Bluetooth
  possible, unchanged (source in `audioout/`);
- the ideas and much of the logic for headphone buttons, for finding
  dialogue, and for talking to `audioout`;
- the headphones icon.

Kept audio is compressed with [Opus](https://opus-codec.org) 1.5.2 (BSD
licence; how it was built is in `opus/`).

The voices are [Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M)
(Apache-2.0), run through [mlx-audio](https://github.com/Blaizzy/mlx-audio)
or [kokoro-onnx](https://github.com/thewh1teagle/kokoro-onnx).

## Licence

[AGPL-3.0](LICENSE), like audiobook.koplugin.

## Development

`tests/` holds the tests: `sentences.lua` runs with plain LuaJIT;
`stream.lua` and `listen.lua` run inside KOReader on a computer, with
stand-ins for the audio program, the Kindle's Bluetooth and the voice service.
`tools/pack.sh` makes the release files.
