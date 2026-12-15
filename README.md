# Floating Input

A free, offline English writing tutor for the Mac. Press a shortcut anywhere, type in the floating box,
and it corrects your English as you type and explains each mistake so you learn from it.
Press Return and the corrected text is copied, and you're back where you were, ready to paste.

Everything runs on your Mac: no account, no subscription, nothing is sent anywhere.

![The writing box](docs/writing-box.png)

## Requirements

- A Mac with Apple silicon (M1 or later) and macOS 14 Sonoma or later
- About 6 GB of free memory while you write (the model unloads itself when you stop)
- About 5 GB of disk space for the model
- Xcode or the Xcode Command Line Tools (`xcode-select --install`) to build the app
- [Homebrew](https://brew.sh), to install llama.cpp

## Install

1. **Install llama.cpp**, which runs the AI model:
   ```bash
   brew install llama.cpp
   ```
2. **Build and install the app:**
   ```bash
   git clone https://github.com/DreamC0der-AI/floating-input.git
   cd floating-input
   ./build.sh
   ```
   This puts **Floating Input.app** in `~/Applications`.
3. **Open Floating Input** from `~/Applications`. It lives in the menu bar (a page with a check mark).
   The first time, the Setup screen opens and shows what's still missing.
4. **Download the model:** click **Download Model** on the Setup screen. It fetches
   [Gemma 4 E4B](https://huggingface.co/unsloth/gemma-4-E4B-it-GGUF) (about 5 GB, Apache 2.0 license),
   checks the file, and saves it to `~/models`.
   To download it yourself instead, put `gemma-4-E4B-it-Q4_K_M.gguf` in `~/models` and click **Check Again**.

![Setup screen](docs/setup.png)

5. **Allow Accessibility** (recommended): System Settings → Privacy & Security → Accessibility → Floating Input.
   This lets the box open next to your text cursor and paste the result for you.
   Without it the box opens near the top of the screen and Return only copies.

## Use it

1. Anywhere, press **⌃⌥Space** (Control + Option + Space). The box appears.
2. Type in English. When you pause, the corrected text appears with the changes marked
   (red = removed, green = added), followed by a short explanation of each change.
3. **Return** pastes the corrected text into the app you were typing in (it also stays on the clipboard).
   This needs the Accessibility permission; without it, or with "Paste into the app automatically" off in Settings,
   Return copies the text and takes you back, and you paste with **⌘V**.
   - **⌥Return** does the same with exactly what you typed.
   - **⇧Return** starts a new line.
   - **Esc** closes the box (your text is kept for next time).
4. Click the **pin** to keep the box open, and drag the pin to move the box.

The first time after a restart, the model takes about 5 seconds to load. After that, a sentence is
corrected in about a second and explained a couple of seconds later. Only the sentences you change are checked again.

## Settings

Menu bar icon → **Settings…**

- **Shortcut:** click it and press new keys. It needs ⌃, or ⌘⌥ together, or an F-key, so it can't clash with
  typing or normal app shortcuts.
- **Paste into the app automatically** (on by default).
- **Open next to the text cursor**, **Open at login** (on by default), and how many idle minutes before the model's memory is freed.
- **Writing box look:** light or dark, frosted glass or solid, colors for the typing and correction areas,
  opacity, border, corner roundness, and text size, with a live preview.

## How it works

- The model is **Gemma 4 E4B** (instruction tuned, 4-bit), run by llama.cpp's `llama-server`.
  If Gemma is missing, `Qwen3.5-4B-Q4_K_M.gguf` in `~/models` is used instead.
- The server starts when you open the box and stops after a few idle minutes, so its memory is only used while you write.
  It listens only on `127.0.0.1` and requires a random key that changes every launch.
- Text is split into sentences. Each sentence is checked once and remembered.
- Logs: `~/Library/Logs/FloatingInput/`

## Building and signing

`./build.sh` builds a release version, wraps it in an app bundle, signs it, and copies it to `~/Applications`.

- If you have an **Apple Development** certificate (any free Apple ID in Xcode gives you one), the app is signed with it,
  and macOS keeps the Accessibility permission when you rebuild.
- Without a certificate the app is signed ad hoc. It works the same, but macOS asks for the Accessibility permission again after each rebuild.
- To pick a certificate yourself: `SIGN_IDENTITY="Apple Development: …" ./build.sh`

### Tests

```bash
swift build -c release
.build/release/FloatingInput --split-test "Hi. I said no. 1. First item."   # how text is split into sentences
.build/release/FloatingInput --selftest sentences.txt                       # correct each line of a file
.build/release/FloatingInput --incremental-test                             # check that only changed sentences are re-sent
```

### Source

`Sources/FloatingInput/`

| File | What it does |
| --- | --- |
| `AppDelegate.swift` | Menu bar item, floating panel, keys, clipboard |
| `ContentView.swift` | The writing box |
| `Tutor.swift` | Sentence splitting, prompt, streaming, caching |
| `LlamaServer.swift` | Starts, checks, and stops `llama-server` |
| `Setup.swift` | First-run checks and the model download |
| `Settings.swift` | Settings window and shortcut recording |
| `Theme.swift` | Look of the box |
| `CaretLocator.swift` | Finds the text cursor (Accessibility API) |
| `HotKey.swift` | Global shortcut (Carbon, needs no permission) |
| `Diff.swift` | Word-level diff |
