import SwiftUI
import AppKit
import Shared
import App
import Database

/// Settings > Storage: where the library lives (and whether its drive is there), how screen images are stored,
/// how long they are kept, and the storage limit. Text retention stays in the Retention Policy card.
extension SettingsView {

    // MARK: - Library drive

    @ViewBuilder
    var libraryDriveCard: some View {
        ModernSettingsCard(
            title: "Library Drive",
            icon: "externaldrive.connected.to.line.below",
            trailingAction: { refreshLibraryStatus() },
            trailingActionIcon: "arrow.clockwise",
            trailingActionTooltip: "Check the drive again"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("Library folder")
                                .font(.retraceCalloutMedium)
                                .foregroundColor(.retracePrimary)
                            Circle()
                                .fill(libraryVolumeColor)
                                .frame(width: 8, height: 8)
                        }
                        Text(libraryStatus?.storageRoot ?? AppPaths.expandedStorageRoot)
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Text(libraryVolumeText)
                            .font(.retraceCaption2)
                            .foregroundColor(libraryStatus?.volume.isAvailable == false ? .orange : .retraceSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Choose Folder...") {
                        selectRetraceDBLocation()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(coordinatorWrapper.isRunning)
                    .help(coordinatorWrapper.isRunning
                          ? "Stop recording to move the library"
                          : "Choose a folder for the library, for example on an external drive")
                }

                if let fraction = libraryUsageFraction {
                    ProgressView(value: fraction)
                        .tint(fraction >= 0.9 ? .orange : .retraceAccent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(libraryUsageText)
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                    if let freeText = libraryFreeSpaceText {
                        Text(freeText)
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary.opacity(0.8))
                    }
                }

                // A new folder takes effect at the next launch, like the Retrace Database Folder below.
                if retraceDBLocationChanged {
                    HStack(spacing: 8) {
                        Text("Retrace uses this folder after a restart.")
                            .font(.retraceCaption)
                            .foregroundColor(.retraceSecondary)
                        Spacer()
                        Button(action: restartApp) {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10))
                                Text("Restart")
                                    .font(.retraceCaption)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.retraceAccent)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.retraceAccent.opacity(0.1))
                    .cornerRadius(6)
                }
            }
        }
        .task { refreshLibraryStatus() }
        .onChange(of: customRetraceDBLocation) { _ in refreshLibraryStatus() }
    }

    /// Reads the drive status, free space and library size off the main thread.
    func refreshLibraryStatus() {
        let storageRoot = AppPaths.expandedStorageRoot
        let suiteName = AppPaths.settingsSuiteName
        Task { @MainActor in
            let snapshot = await Task.detached(priority: .utility) {
                LibraryStatusSnapshot.load(
                    storageRoot: storageRoot,
                    defaults: UserDefaults(suiteName: suiteName) ?? .standard
                )
            }.value
            libraryStatus = snapshot
        }
    }

    private var libraryVolumeColor: Color {
        switch libraryStatus?.volume {
        case .none: return .retraceSecondary
        case .startupDisk?, .mounted?: return .green
        case .unmounted?: return .orange
        }
    }

    private var libraryVolumeText: String {
        guard let volume = libraryStatus?.volume else { return L10n("Checking the drive…") }
        switch volume {
        case .startupDisk:
            return L10n("On this Mac's startup disk.")
        case .mounted(let mountPoint):
            return L10nFormat("On the external drive %@, connected.", Self.volumeName(mountPoint))
        case .unmounted(let mountPoint):
            return L10nFormat("The external drive %@ is not connected. Recording waits until it is back; nothing is written in its place.", Self.volumeName(mountPoint))
        }
    }

    private static func volumeName(_ mountPoint: String) -> String {
        "“\((mountPoint as NSString).lastPathComponent)”"
    }

    private var libraryUsageFraction: Double? {
        guard let used = libraryStatus?.usedBytes, let cap = libraryStatus?.capBytes, cap > 0 else { return nil }
        return min(max(Double(used) / Double(cap), 0), 1)
    }

    private var libraryUsageText: String {
        guard let status = libraryStatus else { return L10n("Measuring the library…") }
        guard let used = status.usedBytes else { return L10n("Size unknown while the drive is missing.") }
        let usedText = Self.byteText(used)
        if let cap = status.capBytes {
            return L10nFormat("Using %@ of the %@ storage limit (images, capture journal and database).", usedText, Self.byteText(cap))
        }
        return L10nFormat("Using %@ (images, capture journal and database). No storage limit.", usedText)
    }

    private var libraryFreeSpaceText: String? {
        guard let available = libraryStatus?.availableBytes else { return nil }
        return L10nFormat("%@ free on this drive.", Self.byteText(available))
    }

    static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Screen images (storage mode, pixel retention, storage limit)

    @ViewBuilder
    var screenImagesCard: some View {
        ModernSettingsCard(title: "Screen Images", icon: "photo.stack") {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("How screens are stored")
                        .font(.retraceCalloutMedium)
                        .foregroundColor(.retracePrimary)
                    ModernSegmentedPicker(
                        selection: storageModeSelection,
                        options: StorageMode.allCases
                    ) { mode in
                        Text(LocalizedStringKey(Self.storageModeLabel(mode)))
                    }
                    Text(LocalizedStringKey(Self.storageModeDescription(currentStorageMode)))
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()
                    .background(Color.white.opacity(0.1))

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Keep screen images for")
                            .font(.retraceCalloutMedium)
                            .foregroundColor(.retracePrimary)
                        Text("Text stays searchable after its images expire. Text is kept: \(L10n(retentionDisplayTextFor(retentionDays)).lowercased()) (Retention Policy below).")
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    ModernDropdown(selection: pixelRetentionSelection, options: pixelRetentionOptions)
                        .frame(width: 190)
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Storage limit")
                            .font(.retraceCalloutMedium)
                            .foregroundColor(.retracePrimary)
                        Text("Above the limit, the oldest screen images are removed first. Text, search and tags stay.")
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    ModernDropdown(selection: storageCapSelection, options: storageCapOptions)
                        .frame(width: 190)
                }

                HStack(spacing: 8) {
                    Image(systemName: "chart.bar.doc.horizontal")
                        .font(.system(size: 11))
                        .foregroundColor(.retraceSecondary)
                    Text(localizedStorageEstimateText)
                        .font(.retraceCaptionMedium)
                        .foregroundColor(.retracePrimary)
                }
                Text("Typical use: 8 active hours a day at the capture settings chosen in Capture. About 104 KB a HEIC still, 30 KB a frame of 6 Mbps video, 4 KB of text.")
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .alert(
            "Remove older screen images?",
            isPresented: Binding(
                get: { pendingPixelRetentionDays != nil },
                set: { if !$0 { pendingPixelRetentionDays = nil } }
            ),
            presenting: pendingPixelRetentionDays
        ) { days in
            Button("Cancel", role: .cancel) { pendingPixelRetentionDays = nil }
            Button(L10nFormat("Keep %@", L10n(pixelRetentionLabel(days)).lowercased()), role: .destructive) {
                applyPixelRetention(days)
            }
        } message: { days in
            Text("Screen images older than \(L10n(pixelRetentionLabel(days)).lowercased()) are removed at the next cleanup. Their text stays searchable.")
        }
        .alert(
            "Lower the storage limit?",
            isPresented: Binding(
                get: { pendingMaxStorageGB != nil },
                set: { if !$0 { pendingMaxStorageGB = nil } }
            ),
            presenting: pendingMaxStorageGB
        ) { gigabytes in
            Button("Cancel", role: .cancel) { pendingMaxStorageGB = nil }
            Button(L10nFormat("Use %@", L10n(Self.storageCapLabel(Int(gigabytes)))), role: .destructive) {
                applyStorageCap(gigabytes)
            }
        } message: { gigabytes in
            Text(L10nFormat("When the library is larger than %@, the oldest screen images are removed until it is 10%% below the limit. Text stays searchable.", L10n(Self.storageCapLabel(Int(gigabytes)))))
        }
    }

    var currentStorageMode: StorageMode {
        StorageMode.resolved(storedMode: storageModeRaw)
    }

    private var storageModeSelection: Binding<StorageMode> {
        Binding(
            get: { currentStorageMode },
            set: { newMode in
                guard newMode != currentStorageMode else { return }
                // Capture reads the mode for every frame; nothing else needs restarting.
                storageModeRaw = newMode.rawValue
                recordSettingsValueChanged(StorageMode.preferenceKey, value: newMode.rawValue, source: "settings.storage")
            }
        )
    }

    static func storageModeLabel(_ mode: StorageMode) -> String {
        switch mode {
        case .hybrid: return "Hybrid"
        case .leanVideo: return "Video"
        case .eventStills: return "Stills"
        case .textOnly: return "Text only"
        }
    }

    static func storageModeDescription(_ mode: StorageMode) -> String {
        switch mode {
        case .hybrid:
            return "Recommended. Each kept screen is saved as a HEIC still and read at once. While the Mac is idle on power, stills older than 6 hours are compacted into 6 Mbps video, about a third of the size."
        case .leanVideo:
            return "Screens go straight into 6 Mbps HEVC video. The smallest way to keep images; text is read once a video segment is written."
        case .eventStills:
            return "Every kept screen stays a HEIC still: quickest to browse, about three times the space of Hybrid."
        case .textOnly:
            return "No screen images are kept, only the text read from each screen. The timeline shows no pictures for new recordings; existing images stay until they expire."
        }
    }

    private var pixelRetentionOptions: [(Int, String)] {
        var days = [7, 14, 30, 60, 90, 180, 365, 0]
        if !days.contains(pixelRetentionDays), pixelRetentionDays > 0 {
            days.append(pixelRetentionDays)
            days.sort { ($0 == 0 ? Int.max : $0) < ($1 == 0 ? Int.max : $1) }
        }
        return days.map { ($0, pixelRetentionLabel($0)) }
    }

    func pixelRetentionLabel(_ days: Int) -> String {
        switch days {
        case 0: return "As long as the text"
        case SettingsDefaults.pixelRetentionDays: return "30 days (default)"
        default: return retentionDisplayTextFor(days)
        }
    }

    private var pixelRetentionSelection: Binding<Int> {
        Binding(
            get: { StorageMode.resolvedPixelRetentionDays(stored: pixelRetentionDays) ?? 0 },
            set: { newDays in
                let current = StorageMode.resolvedPixelRetentionDays(stored: pixelRetentionDays) ?? 0
                guard newDays != current else { return }
                if Self.isShorterRetention(newDays, than: current) {
                    pendingPixelRetentionDays = newDays
                } else {
                    applyPixelRetention(newDays)
                }
            }
        )
    }

    /// Whether `days` keeps less than `current`, where 0 means no limit.
    static func isShorterRetention(_ days: Int, than current: Int) -> Bool {
        guard days > 0 else { return false }
        return current == 0 || days < current
    }

    func applyPixelRetention(_ days: Int) {
        pendingPixelRetentionDays = nil
        pixelRetentionDays = days
        recordSettingsValueChanged(StorageMode.pixelRetentionPreferenceKey, value: days, source: "settings.storage")
    }

    private var storageCapOptions: [(Int, String)] {
        var values = [5, 10, 20, 50, 100, 200, 500, 0]
        let current = Int(maxStorageGB.rounded())
        if !values.contains(current), current > 0 {
            values.append(current)
            values.sort { ($0 == 0 ? Int.max : $0) < ($1 == 0 ? Int.max : $1) }
        }
        return values.map { ($0, Self.storageCapLabel($0)) }
    }

    static func storageCapLabel(_ gigabytes: Int) -> String {
        switch gigabytes {
        case 0: return "No limit"
        case Int(SettingsDefaults.maxStorageGB): return "\(gigabytes) GB (default)"
        default: return "\(gigabytes) GB"
        }
    }

    private var storageCapSelection: Binding<Int> {
        Binding(
            get: { max(0, Int(maxStorageGB.rounded())) },
            set: { newValue in
                let current = max(0, Int(maxStorageGB.rounded()))
                guard newValue != current else { return }
                if Self.isShorterRetention(newValue, than: current) {
                    pendingMaxStorageGB = Double(newValue)
                } else {
                    applyStorageCap(Double(newValue))
                }
            }
        )
    }

    func applyStorageCap(_ gigabytes: Double) {
        pendingMaxStorageGB = nil
        maxStorageGB = gigabytes
        recordSettingsValueChanged("maxStorageGB", value: Int(gigabytes), source: "settings.storage")
        refreshLibraryStatus()
    }

    // MARK: - Metrics

    /// `settings_value_changed` for controls without a dedicated metric. Values are enum names, numbers or
    /// language codes only.
    func recordSettingsValueChanged(_ settingKey: String, value: Any, source: String) {
        UIMetricsRecorder.recordDictionary(
            coordinator: coordinatorWrapper.coordinator,
            type: .settingsValueChanged,
            payload: ["settingKey": settingKey, "value": value, "source": source]
        )
    }
}
