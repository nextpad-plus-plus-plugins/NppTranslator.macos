# NppTranslator for Nextpad++ (macOS)

macOS port of the Windows Notepad++ plugin **NppTranslator** (AndyD, GPL-3).
Translates the selected text in place — multi-selection aware, one undo step —
previews before applying, swaps languages, and has a **translate into CSV
column** mode for localization tables (header-aware, advances to the next row).

**Privacy note: the selected text is sent over HTTPS to the chosen provider.**
No local models, no offline mode:

- **Google Free** (default, no key): the unofficial `translate.googleapis.com`
  gtx endpoint — free, but rate-limited and occasionally captcha-blocked.
- **DeepL**: `api-free.deepl.com` / `api.deepl.com` with your API key
  (Settings).

Menu: Plugins ▸ NppTranslator — Translate and Replace (⌘⇧T) / Translate with
Preview… / Translate into CSV Column (⌘⌥T) / Swap Languages / Settings / About.
Config: `plugins/Config/NppTranslator.ini` (same keys as Windows).

## Port notes

- WinHTTP → NSURLSession (15 s timeout); response parsers ported verbatim
  (JSON `\u` escapes now combine surrogate pairs correctly).
- UTF-8 end-to-end — the Windows UTF-16 conversion layer collapses.
- The three Win32 dialogs are AppKit panels; UI is English (the host doesn't
  expose the N++ UI-language file).
- No 1.1.5-only API — works on host 1.1.3+.

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
make -C build -j8
make -C build install   # → ~/Library/Application Support/Nextpad++/plugins/NppTranslator/
```
