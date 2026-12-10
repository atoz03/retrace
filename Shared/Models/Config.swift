import Foundation
import AppKit

// MARK: - Keyboard Shortcuts Configuration

/// Modifier flags for keyboard shortcuts (mirrors NSEvent.ModifierFlags for storage)
public struct ShortcutModifiers: OptionSet, Codable, Sendable, Equatable {
    public let rawValue: UInt

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    public static let command = ShortcutModifiers(rawValue: 1 << 0)
    public static let shift = ShortcutModifiers(rawValue: 1 << 1)
    public static let option = ShortcutModifiers(rawValue: 1 << 2)
    public static let control = ShortcutModifiers(rawValue: 1 << 3)

    /// Convert to NSEvent.ModifierFlags
    public var nsModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if contains(.command) { flags.insert(.command) }
        if contains(.shift) { flags.insert(.shift) }
        if contains(.option) { flags.insert(.option) }
        if contains(.control) { flags.insert(.control) }
        return flags
    }

    /// Create from NSEvent.ModifierFlags
    public init(from nsFlags: NSEvent.ModifierFlags) {
        var value: UInt = 0
        if nsFlags.contains(.command) { value |= ShortcutModifiers.command.rawValue }
        if nsFlags.contains(.shift) { value |= ShortcutModifiers.shift.rawValue }
        if nsFlags.contains(.option) { value |= ShortcutModifiers.option.rawValue }
        if nsFlags.contains(.control) { value |= ShortcutModifiers.control.rawValue }
        self.rawValue = value
    }

    /// Display string with symbols
    public var displaySymbols: [String] {
        var symbols: [String] = []
        if contains(.control) { symbols.append("⌃") }
        if contains(.option) { symbols.append("⌥") }
        if contains(.shift) { symbols.append("⇧") }
        if contains(.command) { symbols.append("⌘") }
        return symbols
    }
}

/// Configuration for a keyboard shortcut (key + modifiers)
public struct ShortcutConfig: Codable, Sendable, Equatable {
    public let key: String
    public let modifiers: ShortcutModifiers

    public init(key: String, modifiers: ShortcutModifiers) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Display string like "⌘ ⇧ Space"
    public var displayString: String {
        (modifiers.displaySymbols + [key]).joined(separator: " ")
    }

    /// Menu bar key equivalent (lowercase single char or space)
    public var menuKeyEquivalent: String {
        key.lowercased() == "space" ? " " : key.lowercased()
    }

    // MARK: - Defaults

    /// Default timeline shortcut: Cmd+Shift+Space
    public static let defaultTimeline = ShortcutConfig(
        key: "Space",
        modifiers: [.command, .shift]
    )

    /// Default dashboard shortcut: Cmd+Shift+D
    public static let defaultDashboard = ShortcutConfig(
        key: "D",
        modifiers: [.command, .shift]
    )

    /// Default recording shortcut: Cmd+Shift+R
    public static let defaultRecording = ShortcutConfig(
        key: "R",
        modifiers: [.command, .shift]
    )

    /// Default system monitor shortcut: Cmd+Shift+M
    public static let defaultSystemMonitor = ShortcutConfig(
        key: "M",
        modifiers: [.command, .shift]
    )

    /// Default quick-comment shortcut: Cmd+Shift+C
    public static let defaultCommentCapture = ShortcutConfig(
        key: "C",
        modifiers: [.command, .shift]
    )
}

// MARK: - Capture Configuration

/// Configuration for screen capture behavior
public struct CaptureConfig: Codable, Sendable {
    /// Interval between captures in seconds
    public let captureIntervalSeconds: Double

    /// Whether to enable adaptive capture (skip similar frames)
    public let adaptiveCaptureEnabled: Bool

    /// Similarity threshold for frame deduplication (0-1)
    /// - Frames with similarity >= threshold are discarded as duplicates
    /// - Examples:
    ///   - 0.9985 (recommended): discard if 99.85%+ of sampled pixels are identical
    ///   - 0.997: discard if 99.7%+ of sampled pixels are identical
    ///   - 0.995 (more sensitive): discard if 99.5%+ of sampled pixels are identical
    /// - Default 0.9985 only discards nearly identical frames
    public let deduplicationThreshold: Double

    /// Keep frames (do not deduplicate) when the mouse pointer moved between captures.
    /// Useful when cursor movement should remain visible in timeline playback.
    public let keepFramesOnMouseMovement: Bool

    /// Maximum resolution to capture (will downscale if screen is larger)
    public let maxResolution: Resolution

    /// App bundle IDs to exclude from capture
    public let excludedAppBundleIDs: Set<String>

    /// Whether to redact private/incognito browser windows detected via AX title markers.
    public let excludePrivateWindows: Bool

    /// Custom patterns to detect private windows (in addition to defaults)
    public let customPrivateWindowPatterns: [String]

    /// Whether to show the mouse cursor in captures (default: true)
    public let showCursor: Bool

    /// Case-insensitive substring patterns for window titles that should be redacted.
    /// Matching frames are kept but replaced with black placeholder pixels.
    public let redactWindowTitlePatterns: [String]

    /// Case-insensitive substring patterns for browser URLs that should be redacted.
    /// Matching frames are kept but replaced with black placeholder pixels.
    public let redactBrowserURLPatterns: [String]

    /// Idle threshold in seconds - if no frames are captured for this duration,
    /// the current segment is closed and a new one is created on the next frame.
    /// This handles cases like screen sleep, lock screen, or extended AFK periods.
    /// Default is 2 minutes (120 seconds). Set to 0 to disable idle detection.
    public let idleThresholdSeconds: Double

    /// Whether to capture immediately when the active window changes (app switch or window focus change).
    /// When enabled, a frame is captured instantly on window change and the regular capture timer resets.
    /// Default is true.
    public let captureOnWindowChange: Bool

    /// Whether to record all connected displays simultaneously.
    /// When false (default), only the active/focused display is recorded (current behavior).
    /// When true, one capture instance runs per connected display.
    public let recordAllDisplays: Bool
    /// Whether to capture shortly after a mouse click settles. Typing-pause and
    /// scroll-settle triggers share the same listen-only input monitor, which
    /// records event times only. Needs Input Monitoring permission.
    public let captureOnMouseClick: Bool

    /// How capture times are chosen. Event-driven by default; `.timer` keeps the
    /// legacy fixed `captureIntervalSeconds` schedule.
    public let schedulingMode: CaptureSchedulingMode

    /// Pixel density of captured frames. `.nominal` (1x) by default.
    public let pixelDensity: CapturePixelDensity

    /// Event-driven triggers that can be turned off one by one (Settings > Capture). On by default.
    public let captureOnTypingPause: Bool
    public let captureOnScrollSettle: Bool
    public let captureOnClipboardChange: Bool

    /// Heartbeat interval while input is recent, in seconds; nil keeps the scheduler's default (10 s).
    /// The idle heartbeat (60 s) is never shorter than this.
    public let heartbeatIntervalSeconds: Double?

    public init(
        captureIntervalSeconds: Double = 2.0,
        adaptiveCaptureEnabled: Bool = true,
        deduplicationThreshold: Double = CaptureConfig.defaultDeduplicationThreshold,
        keepFramesOnMouseMovement: Bool = false,
        maxResolution: Resolution = .uhd4K,
        excludedAppBundleIDs: Set<String> = [],
        excludePrivateWindows: Bool = true,
        customPrivateWindowPatterns: [String] = [],
        showCursor: Bool = true,
        redactWindowTitlePatterns: [String] = [],
        redactBrowserURLPatterns: [String] = [],
        idleThresholdSeconds: Double = 120.0,
        captureOnWindowChange: Bool = true,
        recordAllDisplays: Bool = false,
        captureOnMouseClick: Bool = true,
        schedulingMode: CaptureSchedulingMode = .eventDriven,
        pixelDensity: CapturePixelDensity = .nominal,
        captureOnTypingPause: Bool = true,
        captureOnScrollSettle: Bool = true,
        captureOnClipboardChange: Bool = true,
        heartbeatIntervalSeconds: Double? = nil
    ) {
        self.captureIntervalSeconds = captureIntervalSeconds
        self.adaptiveCaptureEnabled = adaptiveCaptureEnabled
        self.deduplicationThreshold = deduplicationThreshold
        self.keepFramesOnMouseMovement = keepFramesOnMouseMovement
        self.maxResolution = maxResolution
        self.excludedAppBundleIDs = excludedAppBundleIDs
        self.excludePrivateWindows = excludePrivateWindows
        self.customPrivateWindowPatterns = customPrivateWindowPatterns
        self.showCursor = showCursor
        self.redactWindowTitlePatterns = redactWindowTitlePatterns
        self.redactBrowserURLPatterns = redactBrowserURLPatterns
        self.idleThresholdSeconds = idleThresholdSeconds
        self.captureOnWindowChange = captureOnWindowChange
        self.recordAllDisplays = recordAllDisplays
        self.captureOnMouseClick = captureOnMouseClick
        self.schedulingMode = schedulingMode
        self.pixelDensity = pixelDensity
        self.captureOnTypingPause = captureOnTypingPause
        self.captureOnScrollSettle = captureOnScrollSettle
        self.captureOnClipboardChange = captureOnClipboardChange
        self.heartbeatIntervalSeconds = heartbeatIntervalSeconds.flatMap(CaptureTriggerPreferences.clampedHeartbeat)
    }

    public func updating(
        captureIntervalSeconds: Double? = nil,
        adaptiveCaptureEnabled: Bool? = nil,
        deduplicationThreshold: Double? = nil,
        keepFramesOnMouseMovement: Bool? = nil,
        maxResolution: Resolution? = nil,
        excludedAppBundleIDs: Set<String>? = nil,
        excludePrivateWindows: Bool? = nil,
        customPrivateWindowPatterns: [String]? = nil,
        showCursor: Bool? = nil,
        redactWindowTitlePatterns: [String]? = nil,
        redactBrowserURLPatterns: [String]? = nil,
        idleThresholdSeconds: Double? = nil,
        captureOnWindowChange: Bool? = nil,
        recordAllDisplays: Bool? = nil,
        captureOnMouseClick: Bool? = nil,
        schedulingMode: CaptureSchedulingMode? = nil,
        pixelDensity: CapturePixelDensity? = nil,
        captureOnTypingPause: Bool? = nil,
        captureOnScrollSettle: Bool? = nil,
        captureOnClipboardChange: Bool? = nil,
        heartbeatIntervalSeconds: Double?? = nil
    ) -> Self {
        Self(
            captureIntervalSeconds: captureIntervalSeconds ?? self.captureIntervalSeconds,
            adaptiveCaptureEnabled: adaptiveCaptureEnabled ?? self.adaptiveCaptureEnabled,
            deduplicationThreshold: deduplicationThreshold ?? self.deduplicationThreshold,
            keepFramesOnMouseMovement: keepFramesOnMouseMovement ?? self.keepFramesOnMouseMovement,
            maxResolution: maxResolution ?? self.maxResolution,
            excludedAppBundleIDs: excludedAppBundleIDs ?? self.excludedAppBundleIDs,
            excludePrivateWindows: excludePrivateWindows ?? self.excludePrivateWindows,
            customPrivateWindowPatterns: customPrivateWindowPatterns ?? self.customPrivateWindowPatterns,
            showCursor: showCursor ?? self.showCursor,
            redactWindowTitlePatterns: redactWindowTitlePatterns ?? self.redactWindowTitlePatterns,
            redactBrowserURLPatterns: redactBrowserURLPatterns ?? self.redactBrowserURLPatterns,
            idleThresholdSeconds: idleThresholdSeconds ?? self.idleThresholdSeconds,
            captureOnWindowChange: captureOnWindowChange ?? self.captureOnWindowChange,
            recordAllDisplays: recordAllDisplays ?? self.recordAllDisplays,
            captureOnMouseClick: captureOnMouseClick ?? self.captureOnMouseClick,
            schedulingMode: schedulingMode ?? self.schedulingMode,
            pixelDensity: pixelDensity ?? self.pixelDensity,
            captureOnTypingPause: captureOnTypingPause ?? self.captureOnTypingPause,
            captureOnScrollSettle: captureOnScrollSettle ?? self.captureOnScrollSettle,
            captureOnClipboardChange: captureOnClipboardChange ?? self.captureOnClipboardChange,
            heartbeatIntervalSeconds: heartbeatIntervalSeconds ?? self.heartbeatIntervalSeconds
        )
    }

    /// Default deduplication threshold (99.85% similarity)
    /// Frames with similarity >= this threshold are discarded as duplicates
    public static let defaultDeduplicationThreshold: Double = 0.9985

    /// Default patterns for detecting private/incognito windows
    /// NOTE: These are now only used for custom patterns added by users.
    /// The actual detection uses stricter suffix patterns in PrivateWindowDetector
    /// to avoid false positives (e.g., pages with "private" in the title).
    public static let defaultPrivateWindowPatterns: [String] = []

    /// All patterns to check for private windows (default + custom)
    public var allPrivateWindowPatterns: [String] {
        Self.defaultPrivateWindowPatterns + customPrivateWindowPatterns
    }

    public static let `default` = CaptureConfig()
}

public struct Resolution: Codable, Sendable, Equatable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public static let hd720 = Resolution(width: 1280, height: 720)
    public static let hd1080 = Resolution(width: 1920, height: 1080)
    public static let qhd1440 = Resolution(width: 2560, height: 1440)
    public static let uhd4K = Resolution(width: 3840, height: 2160)
    /// No cap: frames keep the size given by the pixel density.
    public static let original = Resolution(width: Int(Int32.max), height: Int(Int32.max))

    /// Uniform scale (<= 1) that fits `width` x `height` inside this cap,
    /// comparing long edge to long edge so portrait displays are capped alike.
    public func downscaleFactor(width: Int, height: Int) -> Double {
        guard width > 0, height > 0, self.width > 0, self.height > 0 else { return 1 }
        let longEdge = Double(max(width, height)), shortEdge = Double(min(width, height))
        let capLong = Double(max(self.width, self.height)), capShort = Double(min(self.width, self.height))
        return min(1, capLong / longEdge, capShort / shortEdge)
    }
}

/// How capture times are chosen.
public enum CaptureSchedulingMode: String, Codable, Sendable, CaseIterable {
    /// Capture on app switches, window focus and title changes, settled clicks,
    /// typing pauses, scroll settles and clipboard changes, plus an adaptive
    /// heartbeat (10 s while input is recent, 60 s otherwise, suspended when idle).
    case eventDriven = "event"
    /// Legacy fixed schedule every `captureIntervalSeconds`, plus enabled event triggers.
    case timer
}

extension CaptureSchedulingMode {
    /// Preference key for an explicit choice: "event" or "timer".
    public static let preferenceKey = "captureMode"
    /// The fixed interval that counts as never customized.
    public static let defaultIntervalSeconds = 2.0

    /// Scheduling from stored preferences. An explicit choice wins. Otherwise a
    /// customized fixed interval (including 0, no periodic captures) keeps the
    /// legacy timer, so older settings behave as before; event-driven otherwise.
    public static func resolved(storedMode: String?, captureIntervalSeconds: Double?) -> CaptureSchedulingMode {
        if let storedMode, let mode = CaptureSchedulingMode(rawValue: storedMode) { return mode }
        if let interval = captureIntervalSeconds, abs(interval - defaultIntervalSeconds) > 0.0001 { return .timer }
        return .eventDriven
    }
}

extension CapturePixelDensity {
    /// Preference key: "nominal" (1x, default) or "native".
    public static let preferenceKey = "capturePixelDensity"
}

/// Preference keys for the event-driven triggers and heartbeat that Settings and the CLI can change.
public enum CaptureTriggerPreferences {
    public static let typingPauseKey = "captureOnTypingPause"
    public static let scrollSettleKey = "captureOnScrollSettle"
    public static let clipboardChangeKey = "captureOnClipboardChange"
    /// Active heartbeat interval in seconds (event-driven mode). Unset means the default, 10 s.
    public static let heartbeatSecondsKey = "captureHeartbeatSeconds"
    public static let defaultHeartbeatSeconds: Double = 10
    public static let heartbeatRange: ClosedRange<Double> = 5...120

    /// A finite heartbeat clamped to `heartbeatRange`; nil for non-finite or non-positive values.
    public static func clampedHeartbeat(_ seconds: Double) -> Double? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        return min(max(seconds, heartbeatRange.lowerBound), heartbeatRange.upperBound)
    }
}

extension Resolution {
    /// The storage cap for the "captureResolution" preference values
    /// ("Original", "4K", "1080p", "720p"); unknown or missing values mean no cap.
    public static func capturePreference(_ value: String?) -> Resolution {
        switch value {
        case "4K": return .uhd4K
        case "1080p": return .hd1080
        case "720p": return .hd720
        default: return .original
        }
    }
}

/// How kept frames store their pixels. Text (OCR/AX and search) is stored the same way in every mode.
public enum StorageMode: String, Codable, Sendable, CaseIterable {
    /// Each kept frame is written as a 1x HEIC still (`stills/YYYY-MM-DD/<frameID>.heic`) and OCR'd at once.
    /// While the Mac is idle on AC power, older stills whose OCR and redaction are final are compacted into
    /// 1x HEVC video segments at an explicit bitrate (`compactionTargetBitrate`).
    case hybrid
    /// The video path: frames go through the capture journal into 1x HEVC segments, encoded at an explicit
    /// bitrate (`leanVideoTargetBitrate`) instead of the display-derived bitrate floors.
    case leanVideo
    /// Like `hybrid`, but stills are never compacted.
    case eventStills
    /// No pixels are written at all. Frames keep their text; OCR reads the in-memory capture only.
    case textOnly
}

extension StorageMode {
    /// Preference key: "hybrid" (default), "leanVideo", "eventStills" or "textOnly".
    public static let preferenceKey = "storageMode"
    /// Preference key for pixel retention in days; 0 keeps pixels as long as the text.
    public static let pixelRetentionPreferenceKey = "pixelRetentionDays"
    public static let defaultPixelRetentionDays = 30
    /// Explicit HEVC bitrate for `leanVideo` segments and for compacted stills. Every segment is timed at
    /// 30 fps whatever the capture rate, so this is a budget per 30 kept frames: 6 Mbps is about 25 KB a
    /// frame. Measured at 1x with real Vision OCR (`HEVCLegibilityTests`), 6 Mbps is the lowest rate that
    /// keeps at least 98% of screen text both in a typical session (99.8%) and when every frame is a
    /// different screen (99.0%), at about 30 KB a 1440x900 frame against 104 KB for the HEIC still.
    /// 2 Mbps keeps 80% and 27%.
    public static let leanVideoTargetBitrate = 6_000_000
    public static let compactionTargetBitrate = 6_000_000
    /// HEIC quality for still frames (ImageIO lossy compression quality).
    public static let stillHEICQuality = 0.5
    /// Stills younger than this stay HEIC (fast timeline reads); older final stills may be compacted.
    public static let compactionHotWindow: TimeInterval = 6 * 60 * 60
    /// Compaction starts only after this much time without keyboard or mouse input, on AC power.
    public static let compactionIdleSeconds: TimeInterval = 5 * 60

    /// The stored mode; missing or unknown values mean `hybrid`.
    public static func resolved(storedMode: String?) -> StorageMode {
        storedMode.flatMap(StorageMode.init(rawValue:)) ?? .hybrid
    }

    /// Pixel retention from a stored day count: unset means 30 days, 0 keeps pixels as long as the text (nil),
    /// and negative values are treated as unset.
    public static func resolvedPixelRetentionDays(stored: Int?) -> Int? {
        guard let stored else { return defaultPixelRetentionDays }
        if stored == 0 { return nil }
        return stored > 0 ? stored : defaultPixelRetentionDays
    }

    /// Measured pixel bytes per kept 1440x900 1x frame (`HEVCLegibilityTests`): a HEIC still at quality 0.5 is
    /// about 104 KB; a frame in a 6 Mbps HEVC segment about 30 KB when every frame differs, and less in a typical
    /// session. Used by the Settings storage estimate.
    public static let measuredStillBytesPerFrame = 104_000
    public static let measuredCompactedBytesPerFrame = 30_000

    /// Long-run pixel bytes per kept frame: hybrid stills are compacted after `compactionHotWindow`, so only the
    /// last six hours stay at the still size.
    public var estimatedPixelBytesPerFrame: Int {
        switch self {
        case .hybrid, .leanVideo: return Self.measuredCompactedBytesPerFrame
        case .eventStills: return Self.measuredStillBytesPerFrame
        case .textOnly: return 0
        }
    }

    /// Kept frames are written as HEIC stills.
    public var writesStills: Bool { self == .hybrid || self == .eventStills }
    /// Kept frames go through the capture journal and video encoder.
    public var writesVideo: Bool { self == .leanVideo }
    /// Idle compaction turns old stills into video.
    public var compactsStills: Bool { self == .hybrid }
    /// Frames are recorded with pixels at all.
    public var keepsPixels: Bool { self != .textOnly }
}

/// Pixel density of captured frames.
public enum CapturePixelDensity: String, Codable, Sendable, CaseIterable {
    /// One pixel per point (1x). Apps whose accessibility text is too poor to
    /// replace OCR get a transient 2x copy for OCR only; storage stays 1x.
    case nominal
    /// Native backing pixels (2x on Retina displays) for every frame.
    case native
}

// MARK: - Storage Configuration

/// Configuration for data storage
public struct StorageConfig: Codable, Sendable {
    /// Root directory for all stored data
    public let storageRootPath: String

    /// How long to retain data in days (nil = forever). This is the text retention: frames, OCR text and
    /// search entries older than this are deleted.
    public let retentionDays: Int?

    /// Maximum storage size in GB (nil = unlimited)
    public let maxStorageGB: Double?

    /// Duration of each video segment in seconds
    public let segmentDurationSeconds: Int

    /// How kept frames store their pixels (`storageMode` preference).
    public let storageMode: StorageMode

    /// How long pixels (video and still files) are kept in days (nil = as long as the text).
    /// Expired frames keep their text and search entries (`pixelRetentionDays` preference).
    public let pixelRetentionDays: Int?

    public init(
        storageRootPath: String = AppPaths.defaultStorageRoot,
        retentionDays: Int? = 90,
        maxStorageGB: Double? = 10.0,
        segmentDurationSeconds: Int = 300,  // 5 minutes
        storageMode: StorageMode = .hybrid,
        pixelRetentionDays: Int? = StorageMode.defaultPixelRetentionDays
    ) {
        self.storageRootPath = storageRootPath
        self.retentionDays = retentionDays
        self.maxStorageGB = maxStorageGB
        self.segmentDurationSeconds = segmentDurationSeconds
        self.storageMode = storageMode
        self.pixelRetentionDays = pixelRetentionDays
    }

    public static let `default` = StorageConfig()

    public var expandedStorageRootPath: String {
        NSString(string: storageRootPath).expandingTildeInPath
    }
}

// MARK: - Processing Configuration

/// Configuration for OCR and text processing
public struct ProcessingConfig: Codable, Sendable {
    /// Whether to use Accessibility API for text extraction
    public let accessibilityEnabled: Bool

    /// OCR recognition level (fast vs accurate)
    public let ocrAccuracyLevel: OCRAccuracyLevel

    /// Languages to recognize (ISO codes)
    public let recognitionLanguages: [String]

    /// Minimum confidence threshold for OCR results (0-1)
    public let minimumConfidence: Float

    /// Hint to Vision to prefer background processing (lower resource usage)
    public let preferBackgroundProcessing: Bool

    public init(
        accessibilityEnabled: Bool = true,
        ocrAccuracyLevel: OCRAccuracyLevel = .accurate,
        recognitionLanguages: [String] = ProcessingConfig.defaultRecognitionLanguages,
        minimumConfidence: Float = 0.5,
        preferBackgroundProcessing: Bool = false
    ) {
        self.accessibilityEnabled = accessibilityEnabled
        self.ocrAccuracyLevel = ocrAccuracyLevel
        self.recognitionLanguages = recognitionLanguages
        self.minimumConfidence = minimumConfidence
        self.preferBackgroundProcessing = preferBackgroundProcessing
    }

    public static let `default` = ProcessingConfig()

    /// Simplified Chinese plus English. Vision's accurate recognizer reads mixed
    /// Chinese/English screens with this pair; Latin-only screens are unaffected.
    public static let defaultRecognitionLanguages = ["zh-Hans", "en-US"]

    /// Preference key: Vision language codes in priority order, comma separated ("zh-Hans,en-US").
    /// Read when processing starts, so a change applies after a restart.
    public static let recognitionLanguagesPreferenceKey = "ocrRecognitionLanguages"

    /// Languages from the stored preference. Missing, empty or malformed values mean the defaults; duplicates
    /// are dropped and at most eight codes are kept.
    public static func resolvedRecognitionLanguages(stored: String?) -> [String] {
        guard let stored else { return defaultRecognitionLanguages }
        var seen = Set<String>()
        let codes = stored
            .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { code in
                !code.isEmpty && code.count <= 16
                    && code.allSatisfy { ($0.isASCII && $0.isLetter) || $0 == "-" || $0 == "_" }
            }
            .filter { seen.insert($0.lowercased()).inserted }
        return codes.isEmpty ? defaultRecognitionLanguages : Array(codes.prefix(8))
    }
}

public enum OCRAccuracyLevel: String, Codable, Sendable {
    case fast
    case accurate
}

// MARK: - Audio Capture Configuration

/// Configuration for audio capture behavior
public struct AudioCaptureConfig: Codable, Sendable {
    /// Enable microphone capture (Pipeline A)
    public let microphoneEnabled: Bool

    /// Enable system audio capture (Pipeline B)
    public let systemAudioEnabled: Bool

    /// Enable Voice Processing (Voice Isolation) for microphone
    /// This is non-negotiable as per privacy policy - must always be true
    public let voiceProcessingEnabled: Bool

    /// User has explicitly consented to recording system audio during meetings
    /// When false, system audio is auto-muted when meetings are detected
    public let hasConsentedToMeetingRecording: Bool

    /// Buffer duration for audio chunks in seconds
    public let bufferDurationSeconds: Double

    /// Target sample rate (should be 16000 for AI transcription)
    public let targetSampleRate: Int

    /// Target channels (should be 1 for mono)
    public let targetChannels: Int

    /// Meeting detection bundle IDs to monitor
    public let meetingAppBundleIDs: Set<String>

    public init(
        microphoneEnabled: Bool = true,
        systemAudioEnabled: Bool = false,
        voiceProcessingEnabled: Bool = true,  // Must always be true
        hasConsentedToMeetingRecording: Bool = false,
        bufferDurationSeconds: Double = 10.0,
        targetSampleRate: Int = 16000,
        targetChannels: Int = 1,
        meetingAppBundleIDs: Set<String> = AudioCaptureConfig.defaultMeetingApps
    ) {
        self.microphoneEnabled = microphoneEnabled
        self.systemAudioEnabled = systemAudioEnabled
        self.voiceProcessingEnabled = voiceProcessingEnabled
        self.hasConsentedToMeetingRecording = hasConsentedToMeetingRecording
        self.bufferDurationSeconds = bufferDurationSeconds
        self.targetSampleRate = targetSampleRate
        self.targetChannels = targetChannels
        self.meetingAppBundleIDs = meetingAppBundleIDs
    }

    public static let `default` = AudioCaptureConfig()

    /// Default meeting app bundle IDs to monitor
    public static let defaultMeetingApps: Set<String> = [
        "us.zoom.xos",                    // Zoom
        "com.microsoft.teams2",           // Microsoft Teams
        "com.microsoft.teams",            // Microsoft Teams (legacy)
        "com.google.Meet",                // Google Meet
        "com.webex.meetingmanager",       // Webex
        "com.skype.skype",                // Skype
        "com.discord",                    // Discord
        "com.tinyspeck.slackmacgap",      // Slack
        "us.zoom.ringcentral",            // RingCentral
        "com.cisco.webexteams",           // Webex Teams
    ]
}

// MARK: - Search Configuration

/// Configuration for search behavior
public struct SearchConfig: Codable, Sendable {
    /// Whether semantic search is enabled
    public let semanticSearchEnabled: Bool

    /// Default number of results to return
    public let defaultResultLimit: Int

    /// Minimum relevance score to include in results (0-1)
    public let minimumRelevanceScore: Double

    public init(
        semanticSearchEnabled: Bool = false,
        defaultResultLimit: Int = 50,
        minimumRelevanceScore: Double = 0.1
    ) {
        self.semanticSearchEnabled = semanticSearchEnabled
        self.defaultResultLimit = defaultResultLimit
        self.minimumRelevanceScore = minimumRelevanceScore
    }

    public static let `default` = SearchConfig()
}

// MARK: - App Configuration

/// Complete application configuration
public struct AppConfig: Codable, Sendable {
    public let capture: CaptureConfig
    public let audioCapture: AudioCaptureConfig
    public let storage: StorageConfig
    public let processing: ProcessingConfig
    public let search: SearchConfig

    public init(
        capture: CaptureConfig = .default,
        audioCapture: AudioCaptureConfig = .default,
        storage: StorageConfig = .default,
        processing: ProcessingConfig = .default,
        search: SearchConfig = .default
    ) {
        self.capture = capture
        self.audioCapture = audioCapture
        self.storage = storage
        self.processing = processing
        self.search = search
    }

    public static let `default` = AppConfig()

    /// How kept frames store their pixels.
    public var storageMode: StorageMode { storage.storageMode }
}

/// Each node records its mode, independently of later settings changes.
public enum PhraseRedactionMode: String, CaseIterable, Codable, Sendable {
    case scramble
    case permanent

    public static let didFinishNotification = Notification.Name("PhraseRedactionDidFinish")

    public static func configuredPhrases(in defaults: UserDefaults) -> [String] {
        guard let raw = defaults.string(forKey: "phraseLevelRedactionPhrases") else { return [] }
        let phrases: [String]
        if let data = raw.data(using: .utf8), let decoded = try? JSONDecoder().decode([String].self, from: data) {
            phrases = decoded
        } else {
            phrases = raw.split(whereSeparator: { $0 == "," || $0 == "\n" }).map(String.init)
        }
        return phrases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    public static func isEnabled(in defaults: UserDefaults) -> Bool {
        if let enabled = defaults.object(forKey: "phraseLevelRedactionEnabled") as? Bool { return enabled }
        return !configuredPhrases(in: defaults).isEmpty
    }

    public static let defaultsKey = "phraseLevelRedactionMode"
    /// A non-recoverable marker in the existing protected-text column, containing no original text.
    public static let permanentTextMarker = "rtx-permanent-v1"

    public static func load(from defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: defaultsKey) ?? "") ?? .scramble
    }

    public init(storedText: String?) {
        self = storedText == Self.permanentTextMarker ? .permanent : .scramble
    }
}
