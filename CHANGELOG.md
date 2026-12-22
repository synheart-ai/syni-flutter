## 0.7.0

### Added

- `SyniModelSpec.directory`: the model's own folder inside the models folder,
  for its GGUF and its `tokenizer.json`. Every model's tokenizer has the same
  name, so give one to each model a host installs beside another; otherwise
  deleting one model removes the other's tokenizer. Read from the manifest's
  `directory` key too. A spec without one keeps its files in the models folder
  itself, where earlier releases put them, so installed models are still found.
- `SyniModels.syni1Q4`: Syni 1, Synheart's fine-tune of Gemma 4 E2B (Q4_K_M,
  about 3.4 GB), in its own folder. It needs syni-runtime 0.9.0 or later; on
  iPhone use 0.9.1 or later, which keeps its Metal mapping within the app's
  memory limit. Offer it only on devices with plenty of memory.

## 0.6.2

### Fixed

- `dispose()` stops every run before it frees the engine. A run in progress,
  streaming or not, stops through `syni_engine_cancel` (runtime 0.9.0+), even
  while it reads its prompt; queued runs stop at a shared flag checked before
  each run starts and at each streamed token. A run stopped by dispose fails
  with `SyniRuntimeError` code `CANCELLED`, never a cut-off final reply.
- `dispose()` no longer kills the worker before it has freed the engine, which
  left the engine allocated. It waits up to 30 s; if the engine is still being
  freed then, the worker finishes in the background, and until it has,
  `SyniRuntime.initialize` fails with code `BUSY` (retryable) rather than load
  another model beside it.
- `SyniRuntime.initialize` (and so `loadModel`) waits for a `dispose` still
  freeing the previous engine, so two models are never loaded at once.
  Concurrent `initialize` calls share one worker. An `initialize` whose spawn a
  later `dispose` takes over fails with `disposed while initializing` instead of
  keeping a disposed worker.
- `runStream` on a disposed worker returns an error stream; it left an
  unhandled async error behind.

## 0.6.1

### Fixed

- Streaming no longer corrupts the native heap. `runStream` freed its cancel
  flag when the worker replied, then closed the stream, and closing a stream
  runs its `onCancel`, which wrote `1` into the freed flag. One 4-byte write
  into freed memory per completed turn; a few turns later an unrelated
  allocation aborted with "BUG IN CLIENT OF LIBMALLOC: memory corruption of
  free block" (seen on iPhone with Syni 1 and Qwen). The flag is now a
  `CancelFlag` that ignores cancels once freed.
- `SyniRuntimeWorker.dispose()` frees the native engine. It marked the worker
  disposed before sending the dispose command, and the send refuses on a
  disposed worker, so the engine (model weights, Metal buffers, KV cache) stayed
  allocated after every `uninstall`, `deleteModel` and `SyniRuntime.dispose`. A
  model switch on iPhone then held both models. Dispose now waits up to 30 s
  for a run in progress before the isolate is killed.

## 0.6.0

### Added

- Pause and resume a model download.
  - `SyniAgent.pauseInstall()` stops the download `install` is running and
    keeps the bytes on disk. `install` then emits the new
    `SyniInstallPaused(progress)` and returns; calling `install` again
    resumes from those bytes.
  - `restoreInstallIfReady` emits `SyniInstallPaused` when a download was
    left partway (paused, or cut off in an earlier run), so the host can
    offer Resume.
  - A resumed download reports its progress from the bytes already on disk
    straight away, instead of 0% until the server answers.
  - `SyniInstaller.pause()`, `SyniInstaller.partialProgress()` and
    `SyniDownloadPaused` for hosts that drive the installer directly.

### Breaking

- `SyniInstallState` has a new subtype, `SyniInstallPaused`. An exhaustive
  `switch` over the install state needs a case for it.

## 0.5.0

### Added

- State answers, with syni-runtime 0.8.0 (C ABI 2.0). The runtime answers
  questions about the person's state from the readings and facts the host
  sends, and checks its reply against them.
  - `SyniAgent.answersPlan` / `SyniRuntime.answersPlan` say which state a
    turn needs: a period (day, week or month), now, or neither. Null when
    the runtime predates it.
  - `SyniTurnRequest.state` / `SyniRuntimeRequest.state` carry that state to
    the runtime. On a state turn the persona's own prompt is left out of the
    system turn, because the runtime writes the persona itself.
  - `SyniTurnResult.answer` / `SyniRuntimeAnswer` say whether the reply was
    checked or replaced, and which fact it brought up.
  - `SyniRuntimeCapabilities.supportsAnswers`. Send `state` only when it is
    true: an older runtime ignores it.

### Fixed

- A model download that lost its connection (screen off, app suspended,
  network drop) now resumes from the bytes already on disk instead of
  starting again from 0.
  - The download goes to `<model>.part` and is renamed into place only when
    complete and verified, so a partial file never looks installed.
  - Resumes with a Range request, and falls back to a full download when the
    server ignores Range.
  - Short reads and stalled transfers are retried with backoff. A 5xx is
    retried; a 4xx fails at once.
  - A partial that runs out of attempts is kept for the next install.
    `deleteModel` and a checksum mismatch remove it.

## 0.4.1

### Added

- `SyniRuntime` keeps the prefilled prompt prefix on disk, in the app's cache
  directory (`syni_kv/`), so the first turn after a cold start skips reading
  it again. On a Galaxy A12 that took a 268-token prefix from 40 s to 0.27 s
  to first token. On by default; `SyniRuntime(sessionCache: false)` turns it
  off. Runtimes without the feature are left alone.
- `SyniInferenceMetric.phases` (`SyniPhaseStats`): prefill and decode token
  counts and times, with `prefillTokensPerSecond` and
  `decodeTokensPerSecond`. Null with runtimes that do not report them.

## 0.4.0

### Removed

- iOS: the podspec no longer reads `SyniRuntime.xcframework` from the package
  root (`synheart/vendor/syni-runtime/SyniRuntime.xcframework`), the layout of
  syni-runtime before 0.6.0. 0.3.8 still used that copy with a notice. It now
  reads only `synheart/vendor/syni-runtime/ios/`. When only the old copy
  exists, `pod install` stops and says to re-run `synheart install runtime
  syni`.

## 0.3.8

### Changed

- iOS: the podspec links `SyniRuntime.xcframework` from
  `synheart/vendor/syni-runtime/ios/`, where syni-runtime 0.6.0 and later
  install it, beside `android/jniLibs/`. The old location at the package root
  (`synheart/vendor/syni-runtime/SyniRuntime.xcframework`, syni-runtime before
  0.6.0) still works in this release: `pod install` uses it and prints a notice
  to re-run `synheart install runtime syni`. The next release reads only
  `ios/`. When both exist, `ios/` is used.

### Fixed

- Android: the plugin now reads `libsyni_ffi.so` from
  `synheart/vendor/syni-runtime/android/jniLibs`, where `synheart install syni`
  puts it and where the iOS podspec already looks. It used to read
  `synheart/vendor/syni/android/jniLibs`, so apps set up with the CLI failed to
  load the runtime unless they added the directory to their own `sourceSets`.
  An app module that adds this directory itself can drop that line; keeping it
  is harmless. An app module that adds a different directory (such as the old
  `synheart/vendor/syni/android/jniLibs`) takes precedence over the plugin, so
  point it at `syni-runtime` or remove it. The `syni.runtime.android.jniLibs`
  property still overrides the path. When the directory is missing, the build
  logs a warning naming it.

## 0.3.7

### Added

- `SyniAgent.turnStream()`, the streaming form of `turn()`: emits
  `SyniTurnDelta` text as the model writes, then exactly one `SyniTurnFinal`
  with the same `SyniTurnResult` that `turn()` returns. On slow devices the
  first words arrive as soon as the prompt has been read.
- Cancelling the subscription of an on-device `chatStream()` or
  `turnStream()` stops the generation, so a turn the host gave up on no
  longer holds the model. The runtime reports tokens only once it is
  writing, so a turn cancelled while still reading its prompt stops at its
  first token.

### Changed

- Bump `crypto` from 3.0.7 to 3.0.8.

## 0.3.6

### Added

- `SyniAgent.turn()` for structured on-device conversations.
- Typed turn contracts: `SyniTurnRequest`, `SyniTurnMessage`,
  `SyniTaskContract`, `SyniGenerationProfile`, and `SyniTurnResult`.
- Runtime API 2.0 capability negotiation.
- Request IDs, Runtime provenance, and structured generation controls.

### Changed

- Preserve user and assistant roles instead of flattening conversations into
  one prompt.
- Expose request identity through on-device telemetry.
- Keep existing chat APIs backward compatible.

## 0.3.5

### Added
- Fallback metadata on `SyniChatResponse` / `SyniRuntimeResponse`:
  `isFallback`, `fallbackReason`, `underlyingErrorCode`, `retryable`.
- `SyniRuntimeError` now carries stable `code` + `retryable` (exported from
  `package:syni/agent.dart`).
- `SyniAgent.telemetry()` — drain on-device inference metrics / fallback
  diagnostics (`SyniInferenceMetric`, `SyniFallbackDiagnostics`,
  `SyniAttemptDiagnostic`).

## 0.3.4

### Added
- `SyniModelSpec` for Qwen2.5-3B Instruct (Q4_K_M).

### Fixed
- Close the cloud HTTP client when the agent is disposed (resource leak in
  the hybrid local/cloud chat path); value-equality on `SyniCloudConfig`.

## 0.3.3

### Changed
- OSS launch cleanup: scrubbed internal-implementation references
  (e.g. "Rust core" → "native core"), aligned all install commands to
  `synheart install runtime syni`, corrected podspec author email,
  added LICENSE/CONTRIBUTING/SECURITY parity files, added
  `.pubignore`. No functional change to the public API.
- iOS podspec version synced to 0.3.3 (was drifted at 1.0.0).

## 0.3.2

### Added
- `SyniAgent.bindPersona(SyniPersona)` — bind a persona without
  installing a local model. Cloud chat only needs a persona plus a
  configured `SyniCloudConfig`, so hosts that pick
  `SyniExecutionMode.cloudOnly` no longer have to download a model
  just to attach a persona.

### Fixed
- `chat` / `chatStream` no longer throw "Syni is not installed" in
  `cloudOnly` mode. The chat gate now requires the install state only
  when the request would actually run on device (local / localFirst);
  `cloudOnly` proceeds as long as a persona is bound. `localFirst`
  still wants a model on disk — its fallback-to-cloud path is
  unchanged.

## 0.3.1

### Added
- New bundled spec persona: **`life.companion.v1`** — a reflective
  behavioral-insights companion. Non-prescriptive by default, hedged
  probabilistic language, no emotional or medical labels, frames live
  signals as the user's CURRENT state. Sister to the existing
  `focus.coach.v1` (which prescribes); useful for conversational /
  daily-companion apps where reflection is the goal.

### Changed
- **`focus.coach.v1`** tightened against framing-language drift: live
  signal values are now explicitly framed as the user's CURRENT state.
  Session language (`recent session`, `last session`, `session today`)
  is only used when the provided context includes a non-empty
  `history.recent_sessions` array. If the user asks about a session but
  that array is missing or empty, the model says so plainly instead of
  dressing live state in session language.

Both changes ship via `tool/sync_personas.sh` from `syni-spec`. No
Dart API changes — consumers pick the new persona up via
`SyniSpecPersona.load('life.companion.v1')`, and Focus Coach consumers
benefit from the tightening automatically.

## 0.3.0

### Changed (breaking)
- `SyniCloudConfig.authToken` (a static `Future<String?> Function()` bearer
  provider) is replaced by `authHeaders`, a request-aware
  `Future<Map<String, String>> Function(String method, String url)`. Cloud
  auth headers are now resolved per request — required for `X-Synheart-Proof`
  device attestation, which signs the request method and URL.
- Host SDKs that previously passed a static token provider must update to
  the new shape; the SDK never holds or stores credentials itself.

### Fixed
- `SyniChatResponse.fromCloudReply` now extracts the JSON payload from
  replies wrapped in Markdown code fences (e.g. ` ```{...}``` `) — some
  cloud models emit structured-output JSON inside fences. Plain-text
  replies and unfenced JSON continue to parse as before.

## 0.2.0

### Changed (breaking)
- iOS podspec switched from static `.a` + `force_load` to a vendored
  dynamic framework via `prepare_command` symlink. Consumer apps
  install `SyniRuntime.xcframework` via `synheart install runtime syni`; the
  podspec walks up from `POD_DIR` (or honors `SYNHEART_APP_ROOT`) to
  find it.
- `library_loader.dart` uses `DynamicLibrary.process()` on iOS so
  symbols resolve from the auto-loaded embedded framework (matches the
  pattern in core-flutter v0.5.0).

### Other
- `.gitignore` excludes the symlink the podspec creates at pod-install
  time so it doesn't show up as untracked.

## 0.1.0

First public release.

### Agent layer (`package:syni/agent.dart`)

- `SyniAgent` — install lifecycle, model catalog, persona binding,
  chat / chatStream orchestration, hybrid local/cloud routing via
  `SyniExecutionMode`.
- `SyniInstaller` — model download, tokenizer fetch, SHA-256
  verification, cold-start restore from disk.
- `SyniCloudClient` — HTTP + SSE client for the Syni cloud chat
  endpoint, sticky session id, HSI forwarded as request `context`.
- `SyniSpecPersona.load(id)` — resolves persona JSON from the bundled
  spec assets so the same persona id consistently produces the same
  behavior on both client and server.

### Runtime layer (`package:syni/runtime.dart`)

- `SyniRuntime` — worker-isolate wrapper over the on-device inference
  engine. Engine load + token generation run on a worker so the UI
  thread is free.
- `SyniRuntimeRequest` / `SyniRuntimeResponse` for direct inference.

### Models

- `SyniModels` catalog with two pre-pinned entries:
  - `qwen25_15bInstructQ4` (Qwen 2.5 1.5B Instruct Q4_K_M, ~1.1 GB).
  - `gemma3_1bInstructQ4` (Gemma 3 1B Instruct Q4_K_M, ~770 MB,
    Synheart-hosted mirror).
- Both ship with pinned SHA-256 verified by `SyniInstaller` at install
  time.

### Personas (bundled assets)

Five spec personas mirrored from `syni-spec` and bundled under
`assets/personas/prod/`:

- `focus.coach.v1`
- `stress.coach.v1`
- `cognitive.companion.v1`
- `performance.coach.v1`
- `wellness.guide.v1`

Refresh via `tool/sync_personas.sh`.

### Notes

- The legacy `Syni.initialize` / `Syni.generate` platform-channel API
  remains exported for backwards compatibility but new code should use
  the agent layer.
