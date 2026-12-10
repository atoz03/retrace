
# Retrace

> ⚠️ **VERY EARLY DEVELOPMENT** - This project is in very early development. Expect breaking changes, incomplete features, and bugs.

A local-first screen recording and search application for macOS, inspired by Rewind AI. Retrace captures your screen activity, extracts text via OCR, and makes everything searchable—all locally on-device.

## What is Retrace?

Retrace is an open source alternative to Rewind AI that gives you photographic memory of everything you've seen on your screen. It captures the screen when something changes (switching apps or windows, clicking, pausing after typing or scrolling, copying) plus an occasional heartbeat, reads the text from the accessibility tree or with OCR, and stores everything in a searchable database—entirely on your Mac with no cloud dependencies.

## Current Status

### ✅ What's Working

- **Event-driven screen capture** on app, window and title changes, clicks, typing pauses, scrolling and clipboard changes, with an adaptive heartbeat; a fixed interval is still available
- **Text extraction** from the accessibility tree where it matches the screen, otherwise OCR using Apple's Vision framework (Simplified Chinese and English by default; Chinese, Japanese and Korean words are searchable without spaces)
- **Full-text search** with advanced filters (app, date, exclusions)
- **Timeline viewer** - Scrub through your screen history frame-by-frame
- **Dashboard analytics** - Visualize app usage, screen time, and activity patterns (stored locally on-device, not sent to third-party/developer analytics services)
- **Rewind AI import** - Seamless, resumable background import of existing Rewind data
- **Settings panel** - Capture (on activity or a fixed interval, triggers, heartbeat, 1x or Retina 2x), storage (library drive, storage mode, pixel retention, storage limit with an estimate), OCR languages, privacy, AI agents and shortcuts
- **Global hotkeys** - Quick access (Cmd+Shift+T for timeline, Cmd+Shift+D for dashboard)
- **Hybrid storage** - Each kept frame is saved as a HEIC still at one pixel per point and read by OCR at once; while the Mac is idle on power, stills older than six hours are compacted into HEVC video. Pixels expire after 30 days while their text stays searchable, within a 10 GB storage cap by default
- **Search highlighting** - Visual highlighting of search results in frames
- **Privacy controls** - Exclude apps and private browsing windows
- **AI agent access** (off by default) - `retrace mcp` serves your history to MCP clients such as Claude Code over stdio, and `retrace sql` runs read-only SELECTs over curated views; no network server

### 🚧 Coming Soon

- **Audio recording and transcription** - Whisper.cpp integration ready but disabled
- **Advanced keyboard shortcuts** - More customizable shortcuts
- **Decrypt and backup Rewind database** - Export your Rewind data

## Architecture

**Data Flow:**

```
CGWindowListCapture (every 2s)
    ↓
Frame Deduplication
    ↓
Split into two paths:
    ├─ OCR Path: Vision OCR → Text Extraction → SQLite Database
    └─ Pixel Path: HEIC still per frame → idle compaction into HEVC segments
    ↓
Full-Text Search (FTS5) → Timeline/Dashboard UI
```

Retrace is built with a modular architecture:

- **Database** - SQLite + FTS5 for metadata and full-text search
- **Storage** - HEIC stills and HEVC video for screen recordings
- **Capture** - Screen capture using CGWindowListCapture API
- **Processing** - OCR text extraction using Apple's Vision framework
- **Search** - Query parsing, FTS5 ranking, and result snippets
- **Migration** - Import from Rewind AI databases
- **App** - Coordination, lifecycle management, service container
- **UI** - SwiftUI interface with search, timeline, and settings

See [AGENTS.md](AGENTS.md) for detailed architecture documentation.

## Tech Stack

### Active

- **Language**: Swift 5.9+ with async/await, Actors, Sendable
- **Platform**: macOS 13.0+ (Apple Silicon required)
- **UI**: SwiftUI with custom design system
- **Screen Capture**: CGWindowListCapture API (legacy, no privacy indicator)
- **OCR**: Vision framework (macOS native)
- **Video**: VideoToolbox (HEVC encoding)
- **Database**: SQLite with FTS5 full-text search
- **Semantic search** (optional, off by default): EmbeddingGemma 2 on llama.cpp, over OCR text and optionally screenshots; run `scripts/build_llama_embedding.sh` before building to include it

### Planned for Future Releases

- **Audio transcription**: whisper.cpp (bundled, ready but disabled)
- **Stored-data encryption**: AES-256-GCM encryption is in progress

## Requirements

- **macOS 13.0+** (Ventura or later)
- **Apple Silicon** (M1/M2/M3) - Intel not supported
- **Xcode 15.0+** or Swift 5.9+ for building from source

### Permissions Required

Retrace needs the following macOS permissions:

- **Screen Recording** - To capture your screen
- **Accessibility** - For enhanced context extraction (app names, window titles, browser URLs)

## Quick Start

### 1. Clone the Repository

```bash
git clone https://github.com/haseab/retrace.git
cd retrace
```

### 2. Build and Run

**Option A: Using Xcode (Recommended)**

```bash
open Package.swift
```

1. Wait for Swift Package Manager to resolve dependencies
2. Select the `Retrace` scheme in Xcode
3. Build and run (⌘R)

**Option B: Command Line**

```bash
# Build the project
swift build -c release

# Run the executable
.build/release/Retrace
```

**First Launch:**

1. Grant **Screen Recording** permission when prompted (System Settings → Privacy & Security)
2. Grant **Accessibility** permission for enhanced context extraction
3. Complete the onboarding flow
4. Optionally import existing Rewind AI data
5. Configure settings (capture interval, excluded apps, shortcuts)

The app will create its database at the default location (`~/Library/Application Support/Retrace/`) or a custom location if configured in Settings.

**Semantic search (optional):**

Semantic search needs llama.cpp, which is built separately (needs git, cmake and Xcode). Build it once, then build Retrace as usual:

```bash
# Build the pinned llama.cpp into Vendors/llamacpp (not tracked by git)
scripts/build_llama_embedding.sh

# Build Retrace; the embedding helper is now included
swift build        # or ./dev.sh
```

Then turn it on in Settings → Advanced → Semantic Search. Without the first step Retrace builds and runs without semantic search.

### 3. Development Scripts

**Retrace Dev identity:** Keep both `CFBundleIdentifier` and the code-signing identifier pinned to `io.retrace.app.dev`. Dev packaging uses `python3 scripts/dev_app_identity.py sign "<app bundle>" --identity "<existing signing certificate>"`; verify installed packages with the same command using `verify "<app bundle>"`. Reuse the existing signing certificate across updates to preserve privacy-permission continuity.

**Reset database** (keeps settings):

```bash
./scripts/reset_database.sh
```

**Reset onboarding** (safe, preserves data):

```bash
./scripts/reset_onboarding_safe.sh
```

**Hard reset** (deletes everything):

```bash
./scripts/hardreset_onboarding.sh
```

**Draft or submit a bug issue**:

```bash
# Start from the canonical AI issue template
cp AI_ISSUE_TEMPLATE.md /tmp/retrace-issue.md

# After filling it in, create the issue with gh if needed
gh issue create --title "Crash on launch" --body-file /tmp/retrace-issue.md
```

## Development

Retrace follows a Test-Driven Development (TDD) approach. See [CONTRIBUTING.md](CONTRIBUTING.md) for:

- Development workflow and conventions
- Testing requirements (TDD, mocking protocols)
- AI-assisted development guidelines
- AI bug issue template
- Module boundaries and architecture decisions
- Code style and Swift patterns

### Running Tests

```bash
swift test
```

### Project Structure

```
retrace/
├── App/                 # App coordination and lifecycle
├── UI/                  # SwiftUI views and view models
├── Database/            # SQLite + FTS5 implementation
├── Storage/             # HEVC video encoding and file management
├── Capture/             # Screen capture (CGWindowListCapture)
├── Processing/          # OCR and text extraction
├── Search/              # Query parsing and FTS5 ranking
├── Migration/           # Rewind import tools
├── Shared/              # Protocols and shared models
└── scripts/             # Build and utility scripts
```

## Roadmap

### Current Release ✅

- [x] Screen capture with deduplication
- [x] OCR text extraction (Vision framework)
- [x] Full-text search (SQLite FTS5)
- [x] Dashboard with app usage analytics
- [x] Timeline frame viewer
- [x] HEVC video encoding (working but not optimized)
- [x] Settings and preferences
- [x] Rewind AI import (resumable)
- [x] Menu bar and global hotkeys
- [x] Search highlighting

### Future Releases - TBD

_Roadmap for future releases to be determined based on user feedback and priorities._

## Performance

**Current Metrics:**

- **Capture Rate**: On screen events, at most once a second, plus a heartbeat every 10 s while you are active (60 s otherwise, paused when idle, locked or asleep); a fixed interval of 1-60 seconds is still configurable
- **OCR Speed**: ~200-500ms per frame on Apple Silicon
- **Search Speed**: <100ms for typical queries

**Storage:**

- **Per frame** (1440x900 screen at one pixel per point, measured): about 104 KB as a HEIC still, about 30 KB once compacted into HEVC at 6 Mbps, with at least 98% of the screen text still readable by OCR in both
- **Bounded**: pixels older than 30 days are removed (their text is kept) and the library stays under a 10 GB cap by default

## Known Limitations

- **macOS 13.0+ and Apple Silicon only** - Intel Macs not supported
- **Compaction needs idle time on power** - Stills are compacted only while the Mac is idle on AC power; on battery alone they stay HEIC until pixel retention or the storage cap removes them
- **No audio capture** - Audio recording and transcription infrastructure exists but is currently disabled

See [GitHub Issues](https://github.com/haseab/retrace/issues) for known bugs and feature requests.

## Privacy & Security

- **100% Local** - All processing happens on your device
- **Stored-data encryption in progress** - AES-256-GCM support is being worked on
- **No Telemetry** - No data sent to external servers
- **Open Source** - Audit the code yourself

## Dependencies

Retrace uses minimal external dependencies:

- **[swift-sqlcipher](https://github.com/skiptools/swift-sqlcipher)** - SQLite with encryption for Rewind database import
- **[Sparkle](https://github.com/sparkle-project/Sparkle)** - Auto-update framework
- **llama.cpp** (built from a pinned commit by `scripts/build_llama_embedding.sh`, not tracked in the repo) - embeddings for semantic search
- **Apple Frameworks**: CoreGraphics, Vision, AppKit, SwiftUI, VideoToolbox, CryptoKit

Future releases will add:
- **whisper.cpp** (bundled in Vendors/) - Local audio transcription

Licence notices for llama.cpp and for code ported from DigUp are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Contributing

Contributions are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines on:

- Code conventions and testing requirements
- How to work with AI assistants (Claude, GitHub Copilot)
- Architecture decisions and module boundaries
- Submitting pull requests

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## Attribution

Created with ♥ by [@haseab](https://github.com/haseab)

- GitHub: [haseab/retrace](https://github.com/haseab/retrace)
- Twitter/X: [@haseab\_](https://x.com/haseab_)

## Acknowledgments

- Inspired by [Rewind AI](https://www.rewind.ai/)
- Future audio transcription will use [whisper.cpp](https://github.com/ggerganov/whisper.cpp) by @ggerganov
- Semantic search uses [llama.cpp](https://github.com/ggml-org/llama.cpp) by @ggerganov and code ported from [DigUp](https://github.com/ARahim3/DigUp) (MIT)

---

**Would appreciate a Github Star if the project is useful!** ⭐


### Terminal CLI (development)

The app bundles `RetraceCLI`. In Settings → Advanced, show the CLI installation
controls and install `retrace`. Production uses `/Applications/Retrace.app`; Dev uses `/Applications/Retrace Dev.app`
and a separate `retrace-dev` launcher;
use Remove to uninstall the selected app’s launcher. Hiding the controls leaves an installed command usable.

Run `retrace --help` for the JSON command interface. Start with `retrace help guide`
for task routing and search strategy, or read its `history`, `visual`, `analytics`,
and `troubleshooting` subtopics. The guide covers date/app/URL/window clues,
verification of incidental sidebar matches, visual retrieval limits, and JSON
usage exports for custom calculations. Search, usage, and extraction
read local recordings. Relevance search uses the same opt-in Smarter Search index
and text reranker as the app. Each command waits for cold model preparation,
then returns the final bounded reranking order. It does not start recording or
background indexing. Image export requires the app to be running. Relative export
paths resolve from your terminal's current directory; existing files require
`--overwrite`.

Select candidate sources with `--retrieval hybrid|fts|semantic` (default: hybrid).
The search overlay offers the same Hybrid, Keywords, and Semantic choices.
FTS requires all separate terms by default; unquoted uppercase `AND` is explicit
intersection and `OR` is union. AND binds more tightly than OR. Quoted phrases,
including quoted operator words, stay literal; exclusions apply to every branch.
Parentheses are not supported. For example:

```bash
retrace search 'cobalt amber OR violet' --retrieval fts
retrace search 'exact phrase' --exact --retrieval fts
retrace search 'red umbrella in a park' --retrieval semantic --rerank off
```

Boolean requirements apply to FTS, while semantic candidates match meaning and
need not contain the query words or phrase. Semantic-only mode never falls back
to FTS and requires Smarter Search enabled and an available index/model. Retrieval
choices do not enable Smarter Search or download a model. FTS-only commands skip
semantic model preparation. Hybrid retains the existing FTS fallback when Smarter
Search is disabled. Reranking is independent of candidate selection.

Use `retrace search "blue bicycle" --rerank off` to keep hybrid retrieval order,
or `--rerank on` (the default) to request the configured, enabled Ettin text reranker.
Ettin scores OCR and window titles, not screenshot pixels. It can therefore move
strong image matches lower; agents should compare both orders for visual queries.
This flag affects only the current command and does not change app settings or
enable Smarter Search. The JSON `query.rerank` field records the request; models
that are unavailable or disabled still fall back to retrieval order.

`status` and `inspect` provide database information. Live app recording, OCR queue,
and encoder state are currently unavailable and are explicitly marked that way.
Process/memory information describes the CLI; power information describes the machine.
`--result` refers to the last stored search, shared between invocations. Use stable
frame IDs when running concurrent searches.

Config commands edit shared preferences without opening the recording database.
Storage locations and encryption must be changed in Settings. Runtime changes may
need an app refresh or restart. Config/help metrics are buffered (up to 128 events)
and saved to daily metrics when the app or a database command next initializes;
command metrics exclude queries, URLs, and setting values.

### AI agents: `retrace mcp` and `retrace sql`

Both are off until you turn on **Allow AI agents** in Settings → Advanced (or run
`retrace config set cli.enabled true` and `retrace config set agents.enabled true`).
The card shows the command that registers the server with Claude Code, for example:

```bash
claude mcp add retrace -- /Applications/Retrace.app/Contents/MacOS/RetraceCLI mcp
```

`retrace mcp` speaks MCP (JSON-RPC 2.0) on stdin and stdout; there is no HTTP server.
Its read-only tools are `search`, `frames_around`, `frame_text` (text with its source and
regions), `frame_image` (a JPEG exported by the running app, only once the frame's OCR and
redaction are final), `usage` and `sql`. Hidden segments and frames being deleted are not
served, and redacted text stays blank. If the library is on an external drive that is not
connected, the tools answer `storage_unavailable` until it is back; a running session keeps the
library open, so end it (and quit Retrace) before ejecting that drive.

`retrace sql "<SELECT>"` (add `--csv` for CSV) runs one read-only statement over three views:
`agent_frames` (one row per frame: time, app, window title, URL, capture trigger, media kind,
text source and status), `agent_text` (the frames' indexed text) and `agent_apps` (per-app
segments, frames and active time). Base tables, image paths, writes, PRAGMA and ATTACH are
refused; queries stop after 2 seconds and results after 1,000 rows or 4 MiB.

```bash
retrace sql "SELECT appName, count(*) AS frames FROM agent_frames WHERE createdAt >= '2026-12-01' GROUP BY appName ORDER BY frames DESC LIMIT 10"
```

Agent requests are counted (counts only, no queries or results) in the local daily metrics.

### Optional local relevance reranking

An optional Ettin 68M cross-encoder reranks the first twenty hybrid results in
Relevance order using their indexed OCR, application and window title. It does
not create another per-frame index or remove results based on a score threshold.
Date order and subsequent pages keep their original order. If local inference
fails, search keeps the hybrid order.

This development integration uses a separate Python 3.11+ runtime with pinned
PyTorch, Sentence Transformers and Transformers packages. Prepare the optional
runtime and checksum-verified model with:

```sh
python3.12 scripts/setup_ettin_reranker.py --configure
```

Existing verified local assets can be registered without downloading or installing
again by supplying `--python` and `--model-directory`. Restart an updated Retrace
build after initial setup, then use Settings → Semantic Search → Improve relevance
with a local reranker. The runtime is not bundled into the app or automatically
downloaded by that switch. Disabling the switch unloads its model; it also unloads
after two idle minutes. Inference requires Metal and never falls back to the CPU.
Cold Python/model loading can take substantially longer than warm reranking.


### Smarter Search rollout

Smarter Search is opt-in. The Dashboard invitation opens a storage estimate before
any models are downloaded. Closing the confirmation leaves the invitation visible;
its own close button dismisses it. Activation remains available in Advanced
Settings. EmbeddingGemma 2 produces 256-dimensional Float16 OCR and screenshot
vectors; Ettin 68M locally reranks a bounded OCR/title shortlist. The UI publishes
retrieval first and accepts one timely refinement before result interaction.
System Monitor shows independent text/screenshot coverage and observed indexing
activity. Background preparation follows the existing OCR power controls and
pauses for memory pressure, heat, or unavailable recording storage.

Release preparation must freeze a standalone reranker with
`scripts/build_ettin_runtime.py --python <verified-runtime-python>`. This uses the
pinned inference environment prepared by `scripts/setup_ettin_reranker.py`, installs
build tools separately, and generates the ignored `Vendors/ettin-runtime/Runtime`.
Only full-profile builds (`RETRACE_PROFILE=full`) bundle it; for those the release
script requires that helper and signs nested runtime code before archiving. The
default lean profile ships without Smart Search. End users do not install Python. Model weights are downloaded separately
from the pinned manifest after confirmation. Verify the packaged helper with actual
Metal inference and verify the signed/notarized app before publishing.

### Model distribution

AI model weights are downloaded only when their feature is enabled, from
Retrace’s R2-backed CDN at `https://cdn.retrace.to/models/`. Downloads use immutable
revision paths and pinned SHA-256 checksums. Valid existing models are reused;
search and inference run locally after download, including while offline.
The app bundle includes the inference runtime and attribution, but no model weights.

Before changing a model URL or revision, mirror the upstream files unchanged into
R2, retain their model cards and applicable licenses alongside them, and download
every public CDN object to verify its exact size and SHA-256 against the pinned
identity. Publish the objects before releasing an app that references them. Never
overwrite a revision with different bytes or remove versions used by released apps.
The release builder rejects bundled model weights. Run its filesystem checks with
`python3 scripts/test_no_bundled_models.py`.
