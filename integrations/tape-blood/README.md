# tape-blood

Ultra-fast native [Blood](https://github.com/anomalyco/blood) companion CLI, search index, PDF exporter, folder watcher, and stdio MCP server for `~/Documents/Tape`.

## Features

- **Incremental `bsqlite` Index + Sub-ms Fuzzy & Khmer Search** (`index.blood`):
  - Scans `~/Documents/Tape` (or `--dir` / `TAPE_DIR`) for `.transcript.txt`, `.recap.md`, `.md`, and `.txt` files.
  - Stores content, mtime, size, and BLAKE3 digest in `~/.local/state/tape-blood/index.db`; unchanged files are skipped on re-index in `< 1 ms`.
  - Combines Blood's `fuzzy.Matcher` (`CaseMode.Smart`) with Khmer-friendly UTF-8 substring and token scoring + contextual highlighted snippets.
- **Native Stdio MCP Server** (`mcp.blood`):
  - Newline-delimited JSON-RPC 2.0 (`initialize`, `notifications/initialized`, `ping`, `tools/list`, `tools/call`).
  - Tools: `search_tapes`, `list_tapes`, `read_tape`, `export_pdf`.
- **Pure-Blood Markdown -> PDF 1.4 Exporter** (`pdf_export.blood`):
  - Parses Markdown via Blood's `md` package with zero WebKit startup (`< 5 ms`).
  - Embeds `/System/Library/Fonts/Supplemental/Khmer Sangam MN.ttf` as compressed TrueType CIDFontType2 (`Identity-H` + `/ToUnicode` CMap) when available on macOS, with Helvetica Type1 fallback.
- **Headless Folder Watcher Daemon** (`watcher.blood` + `gemini.blood`):
  - Watches `~/Documents/Tape` via Blood's `watch` (`FSEvents` / `DarwinWatch` on macOS) for newly dropped `.m4a`, `.mp3`, `.wav`, `.ogg`, `.flac` recordings.
  - Transcribes with `gemini-4-helium` (direct pass-through + single-alloc base64 + BLAKE3 deduplication) -> `<stem>.transcript.txt`, generates structured recap with `gemini-3.5-flash` -> `<stem>.recap.md`, and optionally `<stem>.pdf` (`--pdf`).

## Build & Install

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood pkg fetch
blood check --all-errors
blood test
blood lint *.blood
./scripts/install.sh
```

`scripts/install.sh` builds with `--release --opt 3 --lto full` and matched-LTO PGO (`--pgo generate` -> `tape-blood bench` -> `llvm-profdata merge` -> `--pgo use`), installing to `~/.local/bin/tape-blood`.

## Usage

```sh
tape-blood index [--dir ~/Documents/Tape]
tape-blood search "Sakura" [--dir DIR] [--limit 10] [--json]
tape-blood list [--dir DIR] [--limit 25] [--json]
tape-blood read "Sakura" [--dir DIR] [--kind recap|transcript]
tape-blood pdf input.recap.md [output.pdf]
tape-blood mcp [--dir ~/Documents/Tape]
tape-blood watch [--dir ~/Documents/Tape] [--pdf]
tape-blood bench
```

## Claude Desktop / MCP Configuration

Add to `~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "tape": {
      "command": "/Users/<you>/.local/bin/tape-blood",
      "args": ["mcp", "--dir", "/Users/<you>/Documents/Tape"]
    }
  }
}
```
