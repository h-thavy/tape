# tape-engine (Blood processing engine for Tape)

Native [Blood](https://github.com/anomalyco/blood) CLI bundled into `Tape.app/Contents/MacOS/tape-engine` to accelerate meeting transcription and recap generation.

## Highlights

- **Gemini 4 Helium (`gemini-4-helium`)** primary transcription with `gemini-3.5-flash` fallback and `thinkingBudget: 0` default (matching `sttkhmerbot`).
- **Direct zero-conversion pass-through** for compact `.m4a` (`audio/mp4`), `.ogg`, `.wav`, `.flac`, and `.mp3` recordings—0 subprocesses, 0 temp files, single-allocation 10 GB/s `base64_encode_into`.
- **Zero external dependencies on macOS:** converts long recordings via built-in `/usr/bin/afconvert` (supporting `WAVE_FORMAT_EXTENSIBLE` PCM WAV), with `ffmpeg` fallback.
- **Fast parallel long-recording pipeline:** O(1) WAV header duration, pure-Blood integer VAD silence-boundary splitting (<0.3 ms) every 90 s, zero-copy WAV-header + base64 payload builder, persistent BLAKE3 transcript cache (<1 ms on retries/re-imports), and single-reactor multiplexed `http.Client.execute_all` (up to **8 chunks concurrently**) with Tape-compatible timestamp cleaning, shifting, and recursive halving down to 45 s.
- **Configurable recap summary:** defaults to **Gemini (`gemini-3.5-flash`, no Anthropic key required)** and supports any user-chosen Gemini or Claude (`claude-opus-5-5` streaming SSE) model via Settings or `--provider`/`--model`.
- **PGO + O3 + full LTO:** `scripts/build-app.sh` automatically runs two-stage Profile-Guided Optimization (`--pgo generate` → `--bench` → `--pgo use --opt 3 --lto full`) when `llvm-profdata` is available.
- **Graceful fallback:** if `tape-engine` is not built/bundled (or `TAPE_ENGINE=swift` is set), `Tape.app` falls back cleanly to its existing Swift `Gemini` / `Claude` implementation.

## Build & Test

```sh
cd engine
blood test
blood check
blood build tape_engine.main --release --opt 3 --lto full -o ./tape-engine
```

`scripts/build-app.sh` automatically compiles, bundles, and signs `tape-engine` inside `Tape.app` whenever `blood` is installed.
