import SwiftUI
import Shared
import AppKit
import App
import Database
import Carbon.HIToolbox
import ScreenCaptureKit
import SQLCipher
import ServiceManagement
import Darwin
import Carbon
import UniformTypeIdentifiers

extension SettingsView {
    var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header: back to Dashboard, then the window's title
            HStack(spacing: 8) {
                Button(action: {
                    NotificationCenter.default.post(name: .openDashboard, object: nil)
                }) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.retraceSecondary)
                        .frame(width: 24, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.retraceControlFill)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("[", modifiers: .command)
                .help("Dashboard")

                Text("Settings")
                    .font(RetraceFont.font(size: 15, weight: .semibold))
                    .foregroundColor(.retracePrimary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.top, 40)
            .padding(.bottom, 14)

            // Search field (opens the settings search overlay)
            Button(action: {
                openSettingsSearch(source: "sidebar_button")
            }) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.retraceTertiary)

                    Text("Search")
                        .font(.retraceCaption)
                        .foregroundColor(.retraceTertiary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(verbatim: "⌘K")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.retraceTertiary)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.retraceControlFill)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.bottom, 10)

            // Navigation items
            VStack(spacing: 1) {
                ForEach(SettingsTab.allCases) { tab in
                    sidebarButton(tab: tab)
                }
            }
            .padding(.horizontal, 10)

            Spacer()

            // Version info
            VStack(alignment: .leading, spacing: 2) {
                Group {
                    if let url = BuildInfo.commitURL {
                        Text(verbatim: "Retrace \(BuildInfo.displayVersion)")
                            .onTapGesture { NSWorkspace.shared.open(url) }
                            .onHover { hovering in
                                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                            }
                    } else {
                        Text(verbatim: "Retrace \(BuildInfo.displayVersion)")
                    }
                }
                .font(.retraceCaption2)
                .foregroundColor(.retraceTertiary)

                if let branch = BuildInfo.displayBranch {
                    Text(verbatim: branch)
                        .font(.system(size: 9))
                        .foregroundColor(.retraceTertiary)
                }

                #if DEBUG
                Text("Debug Build")
                    .font(.system(size: 9))
                    .foregroundColor(.orange.opacity(0.7))
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.bottom, 16)
        }
        .background(Color.black.opacity(0.18))
    }

    func sidebarButton(tab: SettingsTab) -> some View {
        let isSelected = shellViewModel.selectedTab == tab
        let isHovered = shellViewModel.hoveredTab == tab

        return Button(action: { shellViewModel.selectedTab = tab }) {
            HStack(spacing: 9) {
                Image(systemName: tab.tileIcon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(tab.tileColor)
                    )

                Text(LocalizedStringKey(tab.rawValue))
                    .font(.retraceCalloutMedium)
                    .foregroundColor(isSelected ? .retracePrimary : .retracePrimary.opacity(0.82))
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.white.opacity(0.11) : (isHovered ? Color.white.opacity(0.05) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            shellViewModel.hoveredTab = hovering ? tab : (shellViewModel.hoveredTab == tab ? nil : shellViewModel.hoveredTab)
        }
    }

    // MARK: - Content

    @ViewBuilder
    var content: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    // Content header
                    contentHeader

                    // Settings content
                    VStack(alignment: .leading, spacing: 22) {
                        switch shellViewModel.selectedTab {
                        case .general:
                            generalSettings
                        case .capture:
                            captureSettings
                        case .storage:
                            storageSettings
                        case .privacy:
                            privacySettings
                        case .power:
                            powerSettings
                        case .tags:
                            tagManagementSettings
                        case .advanced:
                            advancedSettings
                        }
                    }
                    .padding(.horizontal, 28)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.bottom, shellViewModel.selectedTab == .capture ? 108 : 32)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if shellViewModel.selectedTab == .capture {
                    floatingStorageEstimateCard(
                        valueText: storageEstimateValueText,
                        deltaDirection: storageEstimateDeltaDirection
                    )
                        .padding(.trailing, 32)
                        .padding(.bottom, 18)
                        .allowsHitTesting(false)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onAppear {
                synchronizeStorageEstimateTrackingIfNeeded()
                scrollToPendingTarget(using: proxy)
            }
            .onChange(of: shellViewModel.selectedTab) { _ in
                synchronizeStorageEstimateTrackingIfNeeded()
                scrollToPendingTarget(using: proxy)
            }
            .onChange(of: shellViewModel.pendingScrollTargetID) { _ in
                scrollToPendingTarget(using: proxy)
            }
            .onChange(of: storageEstimateRange) { newRange in
                guard shellViewModel.selectedTab == .capture else {
                    lastObservedStorageEstimateRange = newRange
                    storageEstimateDeltaDirection = nil
                    return
                }

                if let previousRange = lastObservedStorageEstimateRange {
                    storageEstimateDeltaDirection = Self.storageEstimateDeltaDirection(
                        previous: previousRange,
                        current: newRange
                    )
                }
                lastObservedStorageEstimateRange = newRange
            }
            .animation(.easeInOut(duration: 0.2), value: shellViewModel.selectedTab)
            .animation(.easeInOut(duration: 0.18), value: storageEstimateDeltaDirection)
        }
    }

    func synchronizeStorageEstimateTrackingIfNeeded() {
        guard shellViewModel.selectedTab == .capture else {
            storageEstimateDeltaDirection = nil
            return
        }

        lastObservedStorageEstimateRange = storageEstimateRange
        storageEstimateDeltaDirection = nil
    }

    func requestNavigation(to targetID: String) {
        switch targetID {
        case Self.pauseReminderIntervalTargetID:
            shellViewModel.selectedTab = .capture
        case Self.timelineScrollOrientationTargetID:
            shellViewModel.selectedTab = .general
        case Self.powerOCRCardTargetID:
            shellViewModel.selectedTab = .power
        case Self.powerOCRPriorityTargetID:
            shellViewModel.selectedTab = .power
        default:
            break
        }
        shellViewModel.pendingScrollTargetID = targetID
    }

    func postSelectedTabNotification(_ tab: SettingsTab) {
        NotificationCenter.default.post(
            name: .settingsSelectedTabDidChange,
            object: nil,
            userInfo: ["tab": tab.rawValue]
        )
    }

    func scrollToPendingTarget(using proxy: ScrollViewProxy) {
        guard let targetID = shellViewModel.pendingScrollTargetID,
              !shellViewModel.isScrollingToTarget else { return }

        // Ensure tab content is visible before scrolling to a row inside it.
        switch targetID {
        case Self.pauseReminderIntervalTargetID:
            guard shellViewModel.selectedTab == .capture else { return }
        case Self.timelineScrollOrientationTargetID:
            guard shellViewModel.selectedTab == .general else { return }
        case Self.powerOCRCardTargetID:
            guard shellViewModel.selectedTab == .power else { return }
        case Self.powerOCRPriorityTargetID:
            guard shellViewModel.selectedTab == .power else { return }
        default:
            shellViewModel.pendingScrollTargetID = nil
            return
        }

        let anchorID: String
        switch targetID {
        case Self.pauseReminderIntervalTargetID:
            anchorID = Self.pauseReminderCardAnchorID
        case Self.timelineScrollOrientationTargetID:
            anchorID = Self.timelineScrollOrientationAnchorID
        case Self.powerOCRCardTargetID:
            anchorID = Self.powerOCRCardAnchorID
        case Self.powerOCRPriorityTargetID:
            anchorID = Self.powerOCRPriorityAnchorID
        default:
            shellViewModel.pendingScrollTargetID = nil
            return
        }

        shellViewModel.isScrollingToTarget = true
        Task { @MainActor in
            // Wait one layout pass so the target row is in the tree.
            try? await Task.sleep(for: .nanoseconds(Int64(60_000_000)), clock: .continuous)
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(anchorID, anchor: .top)
            }
            if targetID == Self.pauseReminderIntervalTargetID {
                try? await Task.sleep(for: .nanoseconds(Int64(140_000_000)), clock: .continuous)
                shellViewModel.triggerPauseReminderCardHighlight()
            }
            if targetID == Self.timelineScrollOrientationTargetID {
                try? await Task.sleep(for: .nanoseconds(Int64(140_000_000)), clock: .continuous)
                shellViewModel.triggerTimelineScrollOrientationHighlight()
            }
            if targetID == Self.powerOCRCardTargetID {
                try? await Task.sleep(for: .nanoseconds(Int64(140_000_000)), clock: .continuous)
                shellViewModel.triggerOCRCardHighlight()
            }
            if targetID == Self.powerOCRPriorityTargetID {
                try? await Task.sleep(for: .nanoseconds(Int64(140_000_000)), clock: .continuous)
                shellViewModel.triggerOCRPrioritySliderHighlight()
            }
            shellViewModel.pendingScrollTargetID = nil
            shellViewModel.isScrollingToTarget = false
        }
    }

    var contentHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(LocalizedStringKey(shellViewModel.selectedTab.rawValue))
                    .font(.retraceTitle2)
                    .foregroundColor(.retracePrimary)

                Text(LocalizedStringKey(shellViewModel.selectedTab.description))
                    .font(.retraceCaption)
                    .foregroundColor(.retraceSecondary)
            }

            Spacer()

            // System Monitor button (only for Power tab)
            if shellViewModel.selectedTab == .power {
                ModernButton(title: "System Monitor", icon: "waveform.path.ecg", style: .secondary) {
                    NotificationCenter.default.post(name: .openSystemMonitor, object: nil)
                }
            }

            // Reset section button (only for sections with resettable settings)
            if shellViewModel.selectedTab.resetAction(for: self) != nil {
                ModernButton(title: "Reset to Defaults", icon: "arrow.counterclockwise", style: .secondary) {
                    shellViewModel.showingSectionResetConfirmation = true
                }
                .alert(
                    L10nFormat("Reset %@ Settings?", L10n(shellViewModel.selectedTab.rawValue)),
                    isPresented: $shellViewModel.showingSectionResetConfirmation
                ) {
                    Button("Cancel", role: .cancel) {}
                    Button("Reset", role: .destructive) {
                        shellViewModel.selectedTab.resetAction(for: self)?()
                    }
                } message: {
                    Text(L10nFormat("This will reset all %@ settings to their defaults.", L10n(shellViewModel.selectedTab.rawValue)))
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 40)
        .padding(.bottom, 22)
        .frame(maxWidth: 760, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: - General Settings
}
