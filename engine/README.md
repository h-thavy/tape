# tape-engine (Blood processing engine for Tape)

Native [Blood](https://github.com/anomalyco/blood) CLI bundled into `Tape.app/Contents/MacOS/tape-engine` to accelerate meeting transcription and recap generation.

## Highlights

- **Gemini 4 Helium (`gemini-4-helium`)** primary transcription with `gemini-3.5-flash` fallback and `thinkingBudget: 0` default.
- **Zero external dependencies on macOS:** converts recordings via built-in `/usr/bin/afconvert` (supporting `WAVE_FORMAT_EXTENSIBLE` PCM WAV), with `ffmpeg` fallback.
- **Fast parallel long-recording pipeline:** O(1) WAV header duration, pure-Blood integer VAD silence-boundary splitting (<0.3 ms), zero-copy single-allocation WAV-header + base64 JSON payload builder, and single-reactor multiplexed `http.Client.execute_all` (up to 6 chunks concurrently) with Tape-compatible timestamp cleaning, shifting, and recursive halving down to 45 s.
- **Recap summary support:** supports both **Gemini** (`gemini-4-helium`, allowing Gemini-only setups) and **Anthropic Claude** (`claude-opus-5-5` streaming SSE with `fallback` block handling).
- **Graceful fallback:** if `tape-engine` is not built/bundled (or `TAPE_ENGINE=swift` is set), `Tape.app` falls back cleanly to its existing Swift `Gemini` / `Claude` implementation.

## Build & Test

```sh
cd engine
blood test
blood check
blood build tape_engine.main --release --opt 3 --lto full -o ./tape-engine
```

`scripts/build-app.sh` automatically compiles, bundles, and signs `tape-engine` inside `Tape.app` whenever `blood` is installed.
