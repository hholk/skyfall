# AGENTS.md — this fork

Personal fork of `PycKamil/skyfall` (`upstream`), set up as a T3 Code project
on this Mac. Everything here is deliberate; keep it in sync when changing the
setup, and never commit secrets or personal absolute paths.

## Fork baseline

- `origin` = `hholk/skyfall`, `upstream` = `PycKamil/skyfall` (`main` tracks
  `origin/main`). Upstream changes: `git fetch upstream && git merge upstream/main`.
- Local-only setup (gitignored, do not commit):
  - runtime dylibs from `scripts/fetch_runtime.sh` in `build/runtime/`;
  - models from `config/models.lock` in `~/Library/Application Support/Skyfall/models/`
    (onboarding does the same downloads and checks the same SHA-256);
  - self-signed signing identity "Skyfall Local Development" from
    `scripts/setup_local_codesign.sh`, so privacy grants survive rebuilds.

## Fork-only voice change: shared FluidAudio ASR

- `VoiceEngineKind.fluidAudio` is the default speech engine
  (`skyfall.voiceEngine = "fluidAudio"`): it sends each endpointed 16 kHz
  utterance to the shared FluidAudio ASR service every project on this Mac
  uses (`~/Library/LaunchAgents/com.hholk.fluidaudio-asr.plist`, model
  `ultra`, socket `~/.local/state/fluidaudio/asr.sock`). Protocol: one JSON
  line `{"audio": "/absolute/path.wav"}` in, one JSON line with `text` out;
  audio never leaves the Mac.
- `swift/Sources/SkyfallSession/EnergyVad.swift` is the pure-Swift endpoint
  detector for that path (same `SegmentDetector` contract as the sherpa VAD),
  so voice no longer needs the sherpa dylib or the in-app Parakeet models.
  The upstream `.parakeet` (sherpa-onnx) and `.appleSpeechAnalyzer` choices
  remain selectable.
- Override the socket with `SKYFALL_FLUIDAUDIO_SOCKET` (falls back to
  `FLUIDAUDIO_ASR_SOCKET`, then the default path). If the service is not
  running, Skyfall shows "Voice off: shared FluidAudio ASR not running" and
  the fix is `launchctl kickstart -k gui/$(id -u)/com.hholk.fluidaudio-asr`.
- `Skyfall.app/Contents/MacOS/Skyfall --real-check <16k-mono.wav>` runs one
  WAV through VAD + ASR without the mic (verified with the shared service).

## Build, run, test

- Apple silicon, macOS 27+, Xcode 27+ (Swift 6.4+).
- `scripts/build_app.sh --release` → `build/Skyfall.app`
  (`scripts/fetch_runtime.sh` must have run first).
- `cd swift && swift build -c release`, `swift test` (real-model tests need
  `SKYFALL_REAL_MODEL=1`, live-input tests need `SKYFALL_LIVE_TESTS=1`).
- `scripts/lint_names.sh` must be clean before committing: no personal home
  paths, `/private/tmp`, emails, or denylisted product names in tracked or
  untracked files.

## Design rules (upstream)

- Local-first: no hosted inference, no non-loopback model endpoint; screen
  frames, prompts, transcripts and logs stay on this Mac.
- Ask before acting; irreversible actions always confirm; coding agents can
  never approve anything (the person clicks Allow).
- Model processes run one at a time under `scripts/memguard.sh` when
  measuring or verifying (`CONTRIBUTING.md`).

## T3 Code integration on this Mac

- The repo is registered as a T3 Code project (workspace root = this folder).
- Local builds are signed with the self-signed "Skyfall Local Development"
  identity under the hardened runtime; `config/Skyfall.entitlements` grants
  `com.apple.security.cs.disable-library-validation` so the bundled runtime
  dylibs (liblitert-lm, libsherpa-onnx, dispatch) load (amfid rejects a
  self-signed signer with "unknown certificate chain" otherwise). A Developer
  ID release does not need that exception.
- The app is a menu-bar extra; its coding-agent bridge is `Skyfall --mcp`
  (stdio MCP → private socket in `~/Library/Application Support/Skyfall/agents.sock`).
  It needs the running app and Settings › Agents › "Let coding agents use
  Skyfall" turned on (UserDefaults keys `skyfall.agents`, `skyfall.agentAccess`,
  `skyfall.agentsAskForEachApp` in bundle `io.github.pyckamil.skyfall`).
- The T3 Code MCP server `skyfall` points at
  `build/Skyfall.app/Contents/MacOS/Skyfall --mcp`. If the app is not running
  or agents are off, calls return an error asking the person to open Skyfall
  and enable Settings › Agents.
- Accessibility and Screen Recording are granted by the person to Skyfall.app
  in System Settings; the agent cannot grant them.

## Working here

- Keep changes scoped to the task; do not add hosted model calls or widen the
  agent permissions without being asked.
- Do not commit `models/`, `.venv-litert/`, `build/`, `config/denylist.local`
  or anything under Application Support.
