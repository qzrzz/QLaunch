import AppKit
import Combine
import CoreServices
import Foundation
import os
import QLaunchpadCore

private let layoutLogger = Logger(subsystem: "com.qzrzz.qlaunchpad", category: "layout")

enum QLaunchpadPreferences {
    static let showMenuBarIconKey = "showMenuBarIcon"
    static let showDockIconKey = "showDockIcon"

    // Default to a Dock-visible app. The menu bar icon is opt-in.
    static let defaultShowMenuBarIcon = false
    static let defaultShowDockIcon = true
}

enum LaunchpadHotKeyPreferences {
    static let keyCodeKey = "launchpadHotKeyCode"
    static let modifiersKey = "launchpadHotKeyModifiers"
    static let defaultKeyCode = 49 // Space
    static let defaultModifiers = Int(NSEvent.ModifierFlags.command.rawValue)
    static let shortcutModifierMask: NSEvent.ModifierFlags = [
        .command, .option, .control, .shift
    ]

    static var keyCode: UInt16 {
        UInt16(UserDefaults.standard.object(forKey: keyCodeKey) as? Int ?? defaultKeyCode)
    }

    static var modifiers: NSEvent.ModifierFlags {
        let rawValue = UserDefaults.standard.object(forKey: modifiersKey) as? Int
            ?? defaultModifiers
        return NSEvent.ModifierFlags(rawValue: UInt(rawValue))
            .intersection(shortcutModifierMask)
    }

    static func displayName(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> String {
        let modifierName = [
            (NSEvent.ModifierFlags.control, "⌃"),
            (NSEvent.ModifierFlags.option, "⌥"),
            (NSEvent.ModifierFlags.shift, "⇧"),
            (NSEvent.ModifierFlags.command, "⌘")
        ]
        .filter { modifiers.contains($0.0) }
        .map(\.1)
        .joined()

        let keyName: String
        switch keyCode {
        case 49: keyName = "Space"
        case 36: keyName = "Return"
        case 48: keyName = "Tab"
        case 51: keyName = "Delete"
        case 53: keyName = "Esc"
        case 123: keyName = "←"
        case 124: keyName = "→"
        case 125: keyName = "↓"
        case 126: keyName = "↑"
        case 122: keyName = "F1"
        case 120: keyName = "F2"
        case 99: keyName = "F3"
        case 118: keyName = "F4"
        case 96: keyName = "F5"
        case 97: keyName = "F6"
        case 98: keyName = "F7"
        case 100: keyName = "F8"
        case 101: keyName = "F9"
        case 109: keyName = "F10"
        case 103: keyName = "F11"
        case 111: keyName = "F12"
        default:
            keyName = [
                0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
                8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y",
                17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
                24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
                32: "U", 33: "[", 34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K",
                41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 50: "`"
            ][Int(keyCode)] ?? "Key \(keyCode)"
        }
        return modifierName + keyName
    }
}

struct AppInfo: Identifiable, Hashable, Sendable {
    let id: String
    let appName: AppName
    var name: String { appName.display }
    let url: URL
    /// Pre-normalized once because icon cache lookups run for every visible item
    /// on every frame.
    let resourceSourcePath: String
    let bundleIdentifier: String
    /// Search metadata generated once while the application catalog is built.
    /// Full pinyin and initials include polyphone variants so 音乐 matches
    /// both `yy` / `yinyue` and the Unihan default `yl` / `yinle`.
    var pinyin: PinyinSearchMetadata { appName.pinyin }
    let installedAt: Date?
    let lastUsedAt: Date?

    init(
        id: String,
        name: String,
        url: URL,
        bundleIdentifier: String,
        pinyin: PinyinSearchMetadata? = nil,
        installedAt: Date? = nil,
        lastUsedAt: Date? = nil,
        customName: String? = nil
    ) {
        self.id = id
        self.appName = AppName(original: name, custom: customName, originalPinyin: pinyin)
        self.url = url
        self.resourceSourcePath = url.standardizedFileURL.path
        self.bundleIdentifier = bundleIdentifier
        self.installedAt = installedAt
        self.lastUsedAt = lastUsedAt
    }

    func withCustomName(_ customName: String?) -> AppInfo {
        AppInfo(id: id, name: appName.original, url: url, bundleIdentifier: bundleIdentifier,
                pinyin: appName.originalPinyin, installedAt: installedAt, lastUsedAt: lastUsedAt,
                customName: customName)
    }
}

enum QLaunchAppLauncher {
    static func open(_ app: AppInfo) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        // Multiple copies can share a bundle identifier. Always launch the
        // selected bundle instead of substituting another running copy.
        configuration.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.openApplication(
            at: app.url,
            configuration: configuration,
            completionHandler: nil
        )
    }
}

typealias AppFolder = QLaunchpadCore.AppFolder

enum LaunchpadItem: Identifiable, Hashable {
    case app(AppInfo)
    case folder(AppFolder)

    var id: String {
        switch self {
        case .app(let app): app.id
        case .folder(let folder): folder.id
        }
    }
}

struct AppIconCache {
    /// `NSWorkspace` is already backed by the system icon cache. Returning the
    /// original multi-representation image preserves its ICC profile until the
    /// renderer performs the single linear Display P3 rasterization.
    func image(for app: AppInfo, size: CGFloat = 512) -> NSImage {
        let source = NSWorkspace.shared.icon(forFile: app.url.path)
        return (source.copy() as? NSImage) ?? source
    }
}

enum AppScanner {
    static var defaultRoots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Applications/Utilities"),
            home.appendingPathComponent("Applications")
        ]
    }

    /// Real bundles for system apps whose `/Applications` entries are only
    /// cryptex symlinks. Kept as a fallback when that front-door link is missing.
    private static var implicitRoots: [URL] {
        [
            URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications"),
            URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications")
        ]
    }

    static func scan(
        additionalRoots: [URL] = [],
        recordPath: ((String) -> Void)? = nil
    ) -> [AppInfo] {
        struct Candidate {
            let url: URL
            let bundleIdentifier: String
            let displayName: String
            let fileName: String
        }

        let appURLs = collectApplicationURLs(
            from: defaultRoots + implicitRoots + additionalRoots,
            recordPath: recordPath
        )

        var candidates: [Candidate] = []
        var seenPaths = Set<String>()

        for url in appURLs {
            let standardizedPath = url.standardizedFileURL.path
            guard seenPaths.insert(standardizedPath).inserted else { continue }
            // An installer may create the bundle directory before its Info.plist.
            recordPath?(url.appendingPathComponent("Contents/Info.plist").path)
            guard let identity = bundleIdentity(at: url) else { continue }
            // Skip background-only / agent helpers without a UI when possible.
            if identity.isBackgroundOnly {
                continue
            }
            candidates.append(
                Candidate(
                    url: url,
                    bundleIdentifier: identity.identifier,
                    displayName: identity.displayName,
                    fileName: url.deletingPathExtension().lastPathComponent
                )
            )
        }

        let candidatesByIdentifier = Dictionary(grouping: candidates, by: \.bundleIdentifier)
        let apps = candidates.map { candidate -> AppInfo in
            let siblings = candidatesByIdentifier[candidate.bundleIdentifier] ?? [candidate]
            let sameNameSiblings = siblings.filter { $0.displayName == candidate.displayName }
            let useFileName = sameNameSiblings.count > 1
                && Set(sameNameSiblings.map(\.fileName)).count > 1

            // Keep the old bundle ID for the first path so existing hidden-app
            // and folder preferences continue to resolve after an extra copy
            // of the app is discovered.
            let primaryPath = siblings.min {
                $0.url.standardizedFileURL.path < $1.url.standardizedFileURL.path
            }?.url.standardizedFileURL.path
            let id: String
            if siblings.count == 1 || candidate.url.standardizedFileURL.path == primaryPath {
                id = candidate.bundleIdentifier
            } else {
                id = "\(candidate.bundleIdentifier)#\(candidate.url.standardizedFileURL.path)"
            }

            let dates = AppUsageMetadata.dates(for: candidate.url)
            return AppInfo(
                id: id,
                name: useFileName ? candidate.fileName : candidate.displayName,
                url: candidate.url,
                bundleIdentifier: candidate.bundleIdentifier,
                installedAt: dates.installedAt,
                lastUsedAt: dates.lastUsedAt
            )
        }

        return apps.sorted {
            let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return $0.url.path < $1.url.path
        }
    }

    /// `FileManager.enumerator` does not yield symbolic-link packages, so
    /// `/Applications/Safari.app` (a cryptex symlink) is invisible to it.
    /// Walk with `contentsOfDirectory` and resolve `.app` links ourselves.
    private static func collectApplicationURLs(
        from roots: [URL],
        recordPath: ((String) -> Void)?
    ) -> [URL] {
        let fileManager = FileManager.default
        var urls: [URL] = []
        var seenDirectories = Set<String>()
        var seenApps = Set<String>()
        var stack: [URL] = []

        for root in roots {
            recordPath?(root.path)
            let resolved = root.resolvingSymlinksInPath().standardizedFileURL
            guard fileManager.fileExists(atPath: resolved.path) else { continue }
            if resolved.pathExtension == "app" {
                if seenApps.insert(resolved.path).inserted {
                    urls.append(resolved)
                }
            } else {
                stack.append(resolved)
            }
        }

        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey
        ]
        while let directory = stack.popLast() {
            let directoryPath = directory.standardizedFileURL.path
            guard seenDirectories.insert(directoryPath).inserted else { continue }
            recordPath?(directoryPath)
            // Do not pass `.skipsHiddenFiles`: `/Applications/Safari.app` is a
            // cryptex symlink that reports `isHidden == true` and would be dropped.
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys),
                options: []
            ) else { continue }

            for entry in entries {
                let values = try? entry.resourceValues(forKeys: keys)
                let isSymlink = values?.isSymbolicLink == true
                let resolved = (isSymlink ? entry.resolvingSymlinksInPath() : entry)
                    .standardizedFileURL
                let isApp = entry.pathExtension == "app" || resolved.pathExtension == "app"
                if isSymlink || isApp || (values?.isHidden == true && values?.isDirectory == true) {
                    recordPath?(entry.path)
                }
                // Preserve the previous hidden-file behavior for ordinary
                // bundles. Hidden symbolic-link apps are inspected because
                // cryptex front doors such as Safari report themselves hidden.
                if values?.isHidden == true, !isSymlink { continue }
                if isApp {
                    if seenApps.insert(resolved.path).inserted {
                        urls.append(resolved)
                    }
                    continue
                }
                if values?.isHidden == true { continue }
                if isSymlink { continue }
                if values?.isPackage == true { continue }
                if values?.isDirectory == true {
                    stack.append(resolved)
                }
            }
        }
        return urls
    }

    private static func bundleIdentity(at url: URL) -> (
        identifier: String,
        displayName: String,
        isBackgroundOnly: Bool
    )? {
        let fileName = url.deletingPathExtension().lastPathComponent
        if let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier {
            let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? fileName
            let backgroundOnly = bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool ?? false
            return (identifier, displayName, backgroundOnly)
        }

        // Cryptex / stub bundles sometimes fail `Bundle(url:)` even though
        // Info.plist is readable after resolving the symlink.
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        guard let identifier = info?["CFBundleIdentifier"] as? String,
              !identifier.isEmpty else { return nil }
        let displayName = (info?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleName"] as? String)
            ?? fileName
        let backgroundOnly: Bool
        if let flag = info?["LSBackgroundOnly"] as? Bool {
            backgroundOnly = flag
        } else if let flag = info?["LSBackgroundOnly"] as? NSNumber {
            backgroundOnly = flag.boolValue
        } else {
            backgroundOnly = false
        }
        return (identifier, displayName, backgroundOnly)
    }
}

enum AppUsageMetadata {
    static func dates(for url: URL) -> (installedAt: Date?, lastUsedAt: Date?) {
        let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
        let installedAt = values?.addedToDirectoryDate ?? values?.creationDate
        return (installedAt, spotlightLastUsed(url: url))
    }

    private static func spotlightLastUsed(url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }
}

// MARK: - Presentation state (fade / scale window)

enum LaunchpadPresentation: Equatable {
    case hidden
    case presenting
    case visible
    case dismissing
}

/// Icon raster + Metal filter + residency profile for Launchpad sprites.
enum IconRenderQuality: String, CaseIterable, Identifiable {
    /// 4× float16 + binomial; full catalog resident for max smoothness.
    case quality
    /// 2× 8-bit sRGB; full catalog resident for smooth paging.
    case performance
    /// Same bake as performance, but page-window lazy load / prune for low RAM.
    case lowMemory

    static let defaultsKey = "iconRenderQuality"
    static let defaultQuality: Self = .performance

    var id: Self { self }

    var title: String {
        L10n.tr("renderQuality.\(rawValue).title")
    }

    var detail: String {
        L10n.tr("renderQuality.\(rawValue).detail")
    }

    /// Source pixels per layout point when baking icon textures.
    var rasterScale: CGFloat {
        switch self {
        case .quality: 4
        case .performance, .lowMemory: 2
        }
    }

    /// `true` when icons use the linear float16 bake path (quality only).
    var usesLinearFloat16Textures: Bool {
        switch self {
        case .quality: true
        case .performance, .lowMemory: false
        }
    }

    /// `true` = page-window cache + async miss; `false` = full-catalog resident.
    var usesLazyTextureLoading: Bool {
        switch self {
        case .quality, .performance: false
        case .lowMemory: true
        }
    }

    /// Fragment path: 1 = binomial (quality), 0 = bilinear (performance / low memory).
    var shaderQualityMode: Float {
        switch self {
        case .quality: 1
        case .performance, .lowMemory: 0
        }
    }

    /// Quality keeps a float16 drawable. Performance and low memory present 8-bit Display P3.
    var usesUnorm8Drawable: Bool {
        switch self {
        case .quality: false
        case .performance, .lowMemory: true
        }
    }

    /// Triple buffer for fluent animation; double buffer to drop one 4K surface.
    var maximumDrawableCount: Int { self == .lowMemory ? 2 : 3 }

    static var current: Self {
        guard let rawValue = UserDefaults.standard.string(forKey: defaultsKey),
              let quality = Self(rawValue: rawValue) else {
            return defaultQuality
        }
        return quality
    }
}

enum LaunchpadAnimationStyle: String, CaseIterable, Identifiable {
    case fly
    case classic
    case zoom
    case lift
    case fade
    case none
    case corner

    static let defaultsKey = "presentationAnimationStyle"

    var id: Self { self }

    static let selectableStyles = allCases.filter { $0 != .corner }

    var title: String {
        L10n.tr("animation.\(rawValue)")
    }

    var duration: CFTimeInterval {
        switch self {
        case .fly: 1.2
        case .classic: 0.33
        case .zoom: 0.57
        case .lift: 0.36
        case .fade: 0.24
        case .none: 0
        case .corner: 0.50
        }
    }

    var dismissalDuration: CFTimeInterval {
        switch self {
        case .fly: 0.48
        case .classic: 0.26
        case .zoom: 0.22
        case .lift: 0.22
        case .fade: 0.25
        case .none: 0
        case .corner: 0.29
        }
    }

    static var current: Self {
        guard let rawValue = UserDefaults.standard.string(forKey: defaultsKey),
              let style = Self(rawValue: rawValue), style != .corner else {
            return .fly
        }
        return style
    }

    static func resolved(forHotCorner: Bool = false) -> Self {
        let preferred = current
        if preferred == .none { return .none }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .fade }
        return forHotCorner ? .corner : preferred
    }
}

enum GridNavigationDirection {
    case left
    case right
    case up
    case down
}

// MARK: - App store + paging

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var apps: [AppInfo] = []
    /// Stable-ID lookup used heavily by folder previews and texture planning.
    /// Updated by catalog scans and renames. Reordering keeps these values valid.
    private var appsByID: [String: AppInfo] = [:]
    @Published private var searchResults: [LaunchpadItem] = []
    @Published private(set) var launchpadItems: [LaunchpadItem] = []
    @Published private(set) var folders: [AppFolder] = []
    @Published private(set) var openedFolderID: String?
    @Published private(set) var isDraggingFolderApp = false
    @Published private(set) var isFolderRemovalTargeted = false
    private var appNotes: [String: String]
    lazy var noteEditor = AppNoteEditor(store: self)
    private var appCustomNames: [String: String]
    lazy var renameEditor = AppRenameEditor(store: self)

    @Published private(set) var searchText = ""
    @Published private(set) var isLoading = true
    @Published private(set) var isApplyingRenderQuality = false
    @Published private(set) var keyboardFocusID: String?
    @Published private(set) var isKeyboardNavigationActive = false
    @Published private(set) var hiddenAppIDs: Set<String>
    @Published private(set) var hiddenAppOrderIDs: [String] = []
    @Published private(set) var customApplicationSourcePaths: [String]
    @Published private(set) var layoutProfiles: [LaunchpadLayoutProfile]
    @Published private(set) var activeLayoutProfileID: String
    @Published private(set) var layoutMode: LaunchpadLayoutMode
    @Published var showHiddenAppsInSearch: Bool {
        didSet {
            UserDefaults.standard.set(showHiddenAppsInSearch, forKey: LaunchpadPersistence.showHiddenAppsKey)
            refreshFilteredApps(resetPage: true)
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        }
    }

    /// Continuous page position (0 = first page). Driven by the active gesture.
    ///
    /// Not `@Published`: Metal reads this every frame during a drag, and
    /// publishing would rebuild the SwiftUI overlay on every pointer sample.
    /// Integer page chrome observes `targetPage` / explicit `objectWillChange`.
    var pageOffset: Double = 0

    /// Target page used for snapping after a gesture ends.
    @Published private(set) var targetPage: Double = 0

    /// 0…1 presentation progress for window fade / content scale-in.
    ///
    /// Metal updates this once per display-link tick. SwiftUI does not render
    /// from it, so publishing every change only invalidates all AppStore views
    /// (and used to make PageIndicator rebuild the automatic layout each frame).
    var presentationProgress: CGFloat = 0

    @Published private(set) var presentation: LaunchpadPresentation = .hidden

    /// Horizontal page velocity in pages/second (trackpad momentum).
    private(set) var pageVelocity: Double = 0
    private(set) var pageSettlementVelocity: Double?

    /// `true` while the user is actively scrolling (finger / wheel phase).
    @Published private(set) var isPageGestureActive = false

    var pageCapacity: Int {
        let preset = GridLayoutPreset.current
        return preset.columns * preset.exportedRows(itemCount: activeDisplayItems.count)
    }

    func setApplyingRenderQuality(_ applying: Bool) {
        if isApplyingRenderQuality != applying {
            isApplyingRenderQuality = applying
        }
    }
    private var scrollAccumulated: Double = 0
    private var lastScrollTime: CFTimeInterval = 0
    /// Locked for the whole trackpad gesture so noisy Y samples cannot reverse X.
    private var scrollAxis: PageScrollAxis = .undecided
    private var scrollAxisAccumX: Double = 0
    private var scrollAxisAccumY: Double = 0
    /// After finger-up settle, leftover trackpad momentum must not start a new flip.
    private var ignoreScrollMomentum = false
    private var lastDiscreteWheelAcceptedAt: CFTimeInterval = -.infinity
    private let discreteWheelCooldown: CFTimeInterval = 0.8
    /// Un-rubber-banded page at mouse-down. Pointer X maps 1:1 onto this origin.
    private var pagePanOrigin: Double = 0
    /// The renderer owns adaptive infinite-canvas geometry because it depends
    /// on the live viewport. Keyboard navigation reads the same column count.
    private var infiniteCanvasNavigationMetrics: InfiniteCanvasMetrics?
    /// Root-grid page captured when a folder opens, restored when it closes.
    private(set) var pageBeforeFolder: Double?
    /// Root-grid page captured when search starts, restored when search clears.
    private var pageBeforeSearch: Double?
    private var scanTask: Task<Void, Never>?
    private var catalogCheckTask: Task<Void, Never>?
    private var catalogSnapshot: ApplicationCatalogSnapshot?
    private var layoutGeneration: UInt64 = 0
    /// Bumped by import / external reload so Metal can drop an in-flight drag.
    private(set) var dragGeneration: UInt64 = 0
    /// Blocked icon-drags while an automatic layout is active. The hint is
    /// shown on the second attempt so a single accidental drag stays quiet.
    private var autoLayoutReorderHintAttempts = 0

    private enum PageScrollAxis {
        case undecided
        case horizontal
        case vertical
    }

    /// Points of scroll delta that equal one full page turn.
    private let pageScrollUnit: Double = 320
    private let scrollAxisLockPoints: Double = 8

    private var itemOrderIDs: [String]
    private var freePlacementSlots: [String: Int] = [:]
    private(set) var freePlacementRevision: UInt64 = 0
    private var freePlacementDragActive = false
    private static let freePlacementKey = "freePlacementSlots"
    static let freePlacementEnabledKey = "freePlacementEnabled"
    private var freePlacementStorageKey: String {
        "\(Self.freePlacementKey).\(activeLayoutProfileID)"
    }

    var usesFreePlacementOnRoot: Bool {
        UserDefaults.standard.bool(forKey: Self.freePlacementEnabledKey)
            && !GridLayoutPreset.current.isInfiniteCanvas
            && layoutMode.isUser
    }

    var usesFreePlacement: Bool {
        usesFreePlacementOnRoot && !isSearching && openedFolderID == nil
    }

    func storedRootSlot(for item: LaunchpadItem, fallback index: Int) -> Int {
        freePlacementSlots[item.id] ?? index
    }

    func slot(for item: LaunchpadItem, fallback index: Int) -> Int {
        usesFreePlacement ? storedRootSlot(for: item, fallback: index) : index
    }

    func itemIndex(atSlot slot: Int) -> Int? {
        activeDisplayItems.enumerated().first {
            self.slot(for: $0.element, fallback: $0.offset) == slot
        }?.offset
    }

    func freePlacementChanges(
        _ selectedIDs: Set<String>,
        anchoredAt source: Int,
        intoSlot destination: Int,
        allowNextPage: Bool = false
    ) -> [String: Int]? {
        guard usesFreePlacement, launchpadItems.indices.contains(source) else { return nil }
        let slots = Dictionary(uniqueKeysWithValues: launchpadItems.enumerated().map { index, item in
            (item.id, slot(for: item, fallback: index))
        })
        return LaunchpadGridReorder.placements(
            selectedIDs,
            in: slots,
            anchorID: launchpadItems[source].id,
            destination: destination,
            slotLimit: (pageCount + (allowNextPage ? 1 : 0)) * pageCapacity
        )
    }

    func placeItems(
        _ selectedIDs: Set<String>,
        anchoredAt source: Int,
        intoSlot destination: Int,
        allowNextPage: Bool = false
    ) {
        guard let changes = freePlacementChanges(
            selectedIDs, anchoredAt: source, intoSlot: destination, allowNextPage: allowNextPage
        ) else { return }
        freePlacementSlots.merge(changes) { _, new in new }
        freePlacementRevision &+= 1
        persistFreePlacementSlots()
        objectWillChange.send()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func organizeMoveItems(_ selectedIDs: Set<String>, anchorID: String, toSlot destination: Int) {
        guard allowsUserLayoutEditing, openedFolderID == nil,
              let source = launchpadItems.firstIndex(where: { $0.id == anchorID }) else { return }
        if GridLayoutPreset.current.isInfiniteCanvas {
            moveItems(selectedIDs, to: destination, folderID: nil)
            return
        }
        guard usesFreePlacement else {
            moveItems(selectedIDs, to: destination, folderID: nil)
            return
        }
        enableFreePlacementForOrganizing()
        let capacity = pageCapacity
        let destPage = destination / capacity
        let anchor = launchpadItems[source]
        let anchorSlot = slot(for: anchor, fallback: source)
        let sourcePage = anchorSlot / capacity

        let indexed = launchpadItems.enumerated().map {
            (item: $0.element, slot: slot(for: $0.element, fallback: $0.offset))
        }.sorted { $0.slot < $1.slot }

        let moving = indexed.filter { selectedIDs.contains($0.item.id) }
        guard !moving.isEmpty else { return }

        if let targetOccupant = indexed.first(where: { $0.slot == destination && !selectedIDs.contains($0.item.id) }) {
            if sourcePage == destPage && moving.allSatisfy({ $0.slot / capacity == destPage }) {
                let pageItems = indexed.filter { $0.slot / capacity == destPage }
                let remaining = pageItems.filter { !selectedIDs.contains($0.item.id) }
                guard let targetRank = remaining.firstIndex(where: { $0.item.id == targetOccupant.item.id }) else { return }
                let movingBefore = moving.filter { $0.slot < targetOccupant.slot }.count
                let anchorOffset = moving.firstIndex(where: { $0.item.id == anchorID }) ?? 0
                let rawInsertion = targetRank + movingBefore - anchorOffset
                let insertion = min(max(rawInsertion, 0), remaining.count)
                var newPageItems = remaining
                newPageItems.insert(contentsOf: moving, at: insertion)
                let occupiedSlots = pageItems.map(\.slot)
                for (entry, newSlot) in zip(newPageItems, occupiedSlots) {
                    freePlacementSlots[entry.item.id] = newSlot
                }
            } else {
                let destPageItems = indexed.filter { $0.slot / capacity == destPage }
                let remainingDest = destPageItems.filter { !selectedIDs.contains($0.item.id) }
                let targetRank = remainingDest.firstIndex(where: { $0.item.id == targetOccupant.item.id }) ?? remainingDest.count
                let anchorOffset = moving.firstIndex(where: { $0.item.id == anchorID }) ?? 0
                let rawInsertion = targetRank - anchorOffset
                let insertion = min(max(rawInsertion, 0), remainingDest.count)
                var newDestItems = remainingDest
                newDestItems.insert(contentsOf: moving, at: insertion)

                let startSlot = max(destPage * capacity, destination - anchorOffset)
                var nextSlot = startSlot
                let reassignedIDs = Set(newDestItems.dropFirst(insertion).map { $0.item.id })
                    .union(moving.map { $0.item.id })
                var occupied = Set(indexed.compactMap { entry in
                    reassignedIDs.contains(entry.item.id) ? nil : entry.slot
                })
                for (i, entry) in newDestItems.enumerated() {
                    if i < insertion {
                        freePlacementSlots[entry.item.id] = entry.slot
                    } else {
                        while occupied.contains(nextSlot) { nextSlot += 1 }
                        freePlacementSlots[entry.item.id] = nextSlot
                        occupied.insert(nextSlot)
                        nextSlot += 1
                    }
                }
            }
            freePlacementRevision &+= 1
            persistFreePlacementSlots()
            objectWillChange.send()
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        } else {
            placeItems(selectedIDs, anchoredAt: source, intoSlot: destination, allowNextPage: true)
        }
        syncOrganizedOrder()
    }

    func organizeMovePage(from source: Int, to destination: Int) {
        guard allowsUserLayoutEditing, openedFolderID == nil,
              !GridLayoutPreset.current.isInfiniteCanvas,
              source >= 0, destination >= 0,
              source < pageCount, destination < pageCount,
              source != destination else { return }
        guard usesFreePlacement else {
            let capacity = max(pageCapacity, 1)
            let ids = launchpadItems.map(\.id)
            let sourceStart = source * capacity
            let sourceEnd = min(sourceStart + capacity, ids.count)
            guard sourceStart < sourceEnd else { return }
            let moving = Array(ids[sourceStart..<sourceEnd])
            var remaining = ids
            remaining.removeSubrange(sourceStart..<sourceEnd)
            let insertion = source < destination
                ? min((destination + 1) * capacity - moving.count, remaining.count)
                : min(destination * capacity, remaining.count)
            remaining.insert(contentsOf: moving, at: insertion)
            guard remaining != ids else { return }
            itemOrderIDs = remaining
            persistItemOrder()
            reconcileLaunchpadItems()
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            return
        }
        enableFreePlacementForOrganizing()
        let capacity = pageCapacity
        for (index, item) in launchpadItems.enumerated() {
            let oldSlot = slot(for: item, fallback: index)
            let page = oldSlot / capacity
            let newPage: Int
            if page == source {
                newPage = destination
            } else if source < destination && page > source && page <= destination {
                newPage = page - 1
            } else if destination < source && page >= destination && page < source {
                newPage = page + 1
            } else {
                newPage = page
            }
            freePlacementSlots[item.id] = newPage * capacity + oldSlot % capacity
        }
        freePlacementRevision &+= 1
        persistFreePlacementSlots()
        syncOrganizedOrder()
        objectWillChange.send()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    @discardableResult
    func organizeCreateFolder(draggedID: String, targetID: String) -> AppFolder? {
        guard let targetIndex = launchpadItems.firstIndex(where: { $0.id == targetID }) else { return nil }
        let preserveFreePlacement = usesFreePlacement
        if preserveFreePlacement { enableFreePlacementForOrganizing() }
        let targetSlot = slot(for: launchpadItems[targetIndex], fallback: targetIndex)
        guard let folder = createFolder(draggedAppID: draggedID, targetAppID: targetID) else { return nil }
        guard preserveFreePlacement else { return folder }
        freePlacementSlots.removeValue(forKey: draggedID)
        freePlacementSlots.removeValue(forKey: targetID)
        freePlacementSlots[folder.id] = targetSlot
        reconcileFreePlacementSlots()
        freePlacementRevision &+= 1
        persistFreePlacementSlots()
        syncOrganizedOrder()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return folder
    }

    @discardableResult
    func organizeCreateFolder(with appIDs: [String], targetID: String) -> AppFolder? {
        guard let targetIndex = launchpadItems.firstIndex(where: { $0.id == targetID }) else { return nil }
        let preserveFreePlacement = usesFreePlacement
        if preserveFreePlacement { enableFreePlacementForOrganizing() }
        let targetSlot = slot(for: launchpadItems[targetIndex], fallback: targetIndex)
        var allIDs = appIDs.filter { $0 != targetID }
        allIDs.insert(targetID, at: 0)
        guard let folder = createFolder(with: allIDs) else { return nil }
        guard preserveFreePlacement else { return folder }
        for id in allIDs {
            freePlacementSlots.removeValue(forKey: id)
        }
        freePlacementSlots[folder.id] = targetSlot
        reconcileFreePlacementSlots()
        freePlacementRevision &+= 1
        persistFreePlacementSlots()
        syncOrganizedOrder()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return folder
    }

    func organizeMoveAppIntoFolder(appID: String, folderID: String) {
        guard usesFreePlacement else {
            _ = moveAppToFolder(appID: appID, folderID: folderID)
            return
        }
        enableFreePlacementForOrganizing()
        freePlacementSlots.removeValue(forKey: appID)
        _ = moveAppToFolder(appID: appID, folderID: folderID)
        reconcileFreePlacementSlots()
        freePlacementRevision &+= 1
        persistFreePlacementSlots()
        syncOrganizedOrder()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    @discardableResult
    func organizeDissolveFolder(_ folderID: String) -> [String]? {
        guard usesFreePlacement else { return dissolveFolder(folderID) }
        enableFreePlacementForOrganizing()
        let folderSlot = launchpadItems.firstIndex(where: { $0.id == folderID }).map {
            slot(for: launchpadItems[$0], fallback: $0)
        }
        freePlacementSlots.removeValue(forKey: folderID)
        guard let members = dissolveFolder(folderID) else { return nil }
        if let folderSlot, let first = members.first {
            freePlacementSlots[first] = folderSlot
        }
        reconcileFreePlacementSlots()
        freePlacementRevision &+= 1
        persistFreePlacementSlots()
        syncOrganizedOrder()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return members
    }

    @discardableResult
    func organizeRemoveAppFromFolder(appID: String, folderID: String) -> Bool {
        guard usesFreePlacement else {
            return removeAppFromFolder(appID: appID, folderID: folderID)
        }
        enableFreePlacementForOrganizing()
        guard removeAppFromFolder(appID: appID, folderID: folderID) else { return false }
        reconcileFreePlacementSlots()
        freePlacementRevision &+= 1
        persistFreePlacementSlots()
        syncOrganizedOrder()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return true
    }

    func organizeHideItems(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        if usesFreePlacement {
            enableFreePlacementForOrganizing()
        }
        var appIDsToHide = Set<String>()
        var folderIDsToRemove = [String]()

        for id in ids {
            if let item = launchpadItems.first(where: { $0.id == id }) {
                switch item {
                case .app(let app):
                    appIDsToHide.insert(app.id)
                case .folder(let folder):
                    appIDsToHide.formUnion(folder.appIDs)
                    folderIDsToRemove.append(folder.id)
                }
            } else if let app = appsByID[id] {
                appIDsToHide.insert(app.id)
            }
        }

        for folderID in folderIDsToRemove {
            _ = dissolveFolder(folderID)
        }

        var changed = false
        for appID in appIDsToHide {
            if hiddenAppIDs.insert(appID).inserted {
                if !hiddenAppOrderIDs.contains(appID) {
                    hiddenAppOrderIDs.append(appID)
                }
                changed = true
            }
            freePlacementSlots.removeValue(forKey: appID)
        }

        if changed || !folderIDsToRemove.isEmpty {
            invalidateAllAutoLayouts()
            persistHiddenApps()
            reconcileFreePlacementSlots()
            freePlacementRevision &+= 1
            persistFreePlacementSlots()
            reconcileLaunchpadItems()
            syncOrganizedOrder()
            refreshFilteredApps(resetPage: false)
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        }
    }

    func organizeUnhideItems(_ ids: [String], toSlot destination: Int? = nil, isInsertion: Bool = false) {
        guard !ids.isEmpty else { return }
        var changed = false
        for id in ids {
            if hiddenAppIDs.remove(id) != nil {
                changed = true
            }
            if let idx = hiddenAppOrderIDs.firstIndex(of: id) {
                hiddenAppOrderIDs.remove(at: idx)
            }
        }
        guard changed else { return }

        if destination != nil && !GridLayoutPreset.current.isInfiniteCanvas {
            enableFreePlacementForOrganizing()
        }

        invalidateAllAutoLayouts()
        persistHiddenApps()
        reconcileLaunchpadItems(persist: false)

        if let destination {
            if GridLayoutPreset.current.isInfiniteCanvas {
                let existingIDs = itemOrderIDs.filter { !ids.contains($0) }
                let insertPos = min(max(destination, 0), existingIDs.count)
                var newOrder = existingIDs
                newOrder.insert(contentsOf: ids, at: insertPos)
                itemOrderIDs = newOrder
                persistItemOrder()
                reconcileLaunchpadItems()
            } else if usesFreePlacement {
                let capacity = max(pageCapacity, 1)
                let destPage = destination / capacity
                let existingItems = launchpadItems.filter { !ids.contains($0.id) }
                let indexed = existingItems.enumerated().map {
                    (item: $0.element, slot: slot(for: $0.element, fallback: $0.offset))
                }.sorted { $0.slot < $1.slot }

                let destPageItems = indexed.filter { $0.slot / capacity == destPage }
                let hasOccupantAtDestination = destPageItems.contains(where: { $0.slot == destination })

                if isInsertion || hasOccupantAtDestination {
                    let insertionIndex = destPageItems.firstIndex(where: { $0.slot >= destination }) ?? destPageItems.count
                    let remainingOccupantSlots = Set(indexed.compactMap { entry -> Int? in
                        if entry.slot / capacity == destPage && entry.slot >= destination {
                            return nil
                        }
                        return entry.slot
                    })

                    var occupied = remainingOccupantSlots
                    var curSlot = max(destPage * capacity, destination)
                    for id in ids {
                        while occupied.contains(curSlot) { curSlot += 1 }
                        freePlacementSlots[id] = curSlot
                        occupied.insert(curSlot)
                        curSlot += 1
                    }

                    for entry in destPageItems.dropFirst(insertionIndex) {
                        while occupied.contains(curSlot) { curSlot += 1 }
                        freePlacementSlots[entry.item.id] = curSlot
                        occupied.insert(curSlot)
                        curSlot += 1
                    }
                } else {
                    var occupied = Set(indexed.map(\.slot))
                    var curSlot = destination
                    for id in ids {
                        while occupied.contains(curSlot) { curSlot += 1 }
                        freePlacementSlots[id] = curSlot
                        occupied.insert(curSlot)
                        curSlot += 1
                    }
                }

                reconcileFreePlacementSlots()
                freePlacementRevision &+= 1
                persistFreePlacementSlots()
            } else {
                if let firstID = ids.first {
                    organizeMoveItems(Set(ids), anchorID: firstID, toSlot: destination)
                }
            }
        } else {
            if usesFreePlacement {
                reconcileFreePlacementSlots()
                freePlacementRevision &+= 1
                persistFreePlacementSlots()
            }
        }

        syncOrganizedOrder()
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func organizeUnhideItemsIntoFolder(_ ids: [String], folderID: String) {
        guard !ids.isEmpty else { return }
        for id in ids {
            hiddenAppIDs.remove(id)
            if let idx = hiddenAppOrderIDs.firstIndex(of: id) {
                hiddenAppOrderIDs.remove(at: idx)
            }
        }
        invalidateAllAutoLayouts()
        persistHiddenApps()
        reconcileLaunchpadItems(persist: false)
        for id in ids {
            organizeMoveAppIntoFolder(appID: id, folderID: folderID)
        }
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func organizeUnhideItemsCreatingFolder(_ ids: [String], targetAppID: String) {
        guard !ids.isEmpty else { return }
        for id in ids {
            hiddenAppIDs.remove(id)
            if let idx = hiddenAppOrderIDs.firstIndex(of: id) {
                hiddenAppOrderIDs.remove(at: idx)
            }
        }
        invalidateAllAutoLayouts()
        persistHiddenApps()
        reconcileLaunchpadItems(persist: false)
        organizeCreateFolder(with: ids, targetID: targetAppID)
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func organizeUnhideItems(_ ids: Set<String>, toSlot destination: Int? = nil, isInsertion: Bool = false) {
        organizeUnhideItems(Array(ids), toSlot: destination, isInsertion: isInsertion)
    }

    func reorderHiddenApps(_ newOrder: [String]) {
        hiddenAppOrderIDs = newOrder
        persistHiddenApps()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    var orderedHiddenApps: [AppInfo] {
        var result: [AppInfo] = []
        var seen = Set<String>()
        for id in hiddenAppOrderIDs where hiddenAppIDs.contains(id) {
            if let app = appsByID[id] {
                result.append(app)
                seen.insert(id)
            }
        }
        for id in hiddenAppIDs where !seen.contains(id) {
            if let app = appsByID[id] {
                result.append(app)
                seen.insert(id)
            }
        }
        return result
    }

    private func syncOrganizedOrder(useStoredSlots: Bool = false) {
        let useSlots = useStoredSlots || usesFreePlacement
        func position(of entry: (offset: Int, element: LaunchpadItem)) -> Int {
            useSlots ? (freePlacementSlots[entry.element.id] ?? entry.offset) : entry.offset
        }
        let sorted = launchpadItems.enumerated().sorted {
            position(of: $0) < position(of: $1)
        }.map { $0.element.id }
        guard sorted != itemOrderIDs else { return }
        itemOrderIDs = sorted
        rebuildLaunchpadItems()
        persistItemOrder()
    }

    func setFreePlacementEnabled(_ enabled: Bool) {
        guard enabled != UserDefaults.standard.bool(forKey: Self.freePlacementEnabledKey) else { return }
        if !enabled, !GridLayoutPreset.current.isInfiniteCanvas {
            syncOrganizedOrder(useStoredSlots: true)
        }
        UserDefaults.standard.set(enabled, forKey: Self.freePlacementEnabledKey)
        if enabled {
            enableFreePlacementForOrganizing()
        } else {
            NotificationCenter.default.post(name: .qlaunchpadGridLayoutChanged, object: nil)
        }
    }

    func enableFreePlacementForOrganizing() {
        guard UserDefaults.standard.bool(forKey: Self.freePlacementEnabledKey) else { return }
        if freePlacementSlots.isEmpty {
            let saved = defaultsFreePlacementSlots(for: activeLayoutProfileID)
            if !saved.isEmpty {
                freePlacementSlots = saved
            } else {
                freePlacementSlots = Dictionary(uniqueKeysWithValues: launchpadItems.enumerated().map {
                    ($0.element.id, $0.offset)
                })
            }
        }
        reconcileFreePlacementSlots()
        freePlacementRevision &+= 1
        persistFreePlacementSlots()
        NotificationCenter.default.post(name: .qlaunchpadGridLayoutChanged, object: nil)
    }

    private func reconcileFreePlacementSlots() {
        let ids = Set(launchpadItems.map(\.id))
        freePlacementSlots = freePlacementSlots.filter { ids.contains($0.key) && $0.value >= 0 }
        var occupied = Set<Int>()
        for item in launchpadItems {
            if let slot = freePlacementSlots[item.id], occupied.insert(slot).inserted { continue }
            freePlacementSlots.removeValue(forKey: item.id)
        }
        var next = 0
        for item in launchpadItems where freePlacementSlots[item.id] == nil {
            while occupied.contains(next) { next += 1 }
            freePlacementSlots[item.id] = next
            occupied.insert(next)
        }
        persistFreePlacementSlots()
    }

    private func persistFreePlacementSlots() {
        UserDefaults.standard.set(freePlacementSlots, forKey: freePlacementStorageKey)
    }

    private func defaultsFreePlacementSlots(for profileID: String) -> [String: Int] {
        UserDefaults.standard.dictionary(forKey: "\(Self.freePlacementKey).\(profileID)") as? [String: Int] ?? [:]
    }

    func setFreePlacementDragActive(_ active: Bool) {
        guard freePlacementDragActive != active else { return }
        freePlacementDragActive = active
        if !active {
            let lastPage = Double(max(pageCount - 1, 0))
            pageOffset = min(pageOffset, lastPage)
            targetPage = min(targetPage, lastPage)
        }
        objectWillChange.send()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }
    private var recentLaunchDates: [String: Date]
    private var iconColorByAppID: [String: LaunchpadIconColor] = [:]
    private var iconColorTask: Task<Void, Never>?
    /// Fully materialized automatic layouts. Getters and render paths only read
    /// this dictionary; filtering and sorting are performed by detached tasks.
    private var autoLayoutItemsByKind: [LaunchpadAutoLayoutKind: [LaunchpadItem]] = [:]
    private var autoLayoutFallbackItems: [LaunchpadItem] = []
    private var autoLayoutGeneration: [LaunchpadAutoLayoutKind: UInt64] = [:]
    private var autoLayoutTasks: [LaunchpadAutoLayoutKind: Task<Void, Never>] = [:]
    /// Layouts whose last complete value remains readable until it can be
    /// refreshed outside a presentation animation (currently recent launches).
    private var deferredAutoLayoutKinds = Set<LaunchpadAutoLayoutKind>()

    private static var preferenceDomain: String {
        Bundle.main.bundleIdentifier ?? (kCFPreferencesCurrentApplication as String)
    }

    init() {
        let layout = LaunchpadPreferenceStore.readLayout(domain: Self.preferenceDomain)
        LaunchpadPreferenceStore.writeThroughToStandardDefaults(layout)
        hiddenAppIDs = Set(layout.hiddenIDs)
        hiddenAppOrderIDs = layout.hiddenIDs
        itemOrderIDs = layout.itemOrder
        folders = (try? LaunchpadPreferenceStore.decodeFolders(layout.foldersData)) ?? []
        let profileIndex = LaunchpadLayoutProfileStore.loadIndex(domain: Self.preferenceDomain)
        layoutProfiles = profileIndex.profiles
        activeLayoutProfileID = profileIndex.activeID
        freePlacementSlots = UserDefaults.standard.dictionary(
            forKey: "freePlacementSlots.\(profileIndex.activeID)"
        ) as? [String: Int] ?? [:]

        let defaults = UserDefaults.standard
        appNotes = defaults.dictionary(forKey: LaunchpadPersistence.appNotesKey) as? [String: String] ?? [:]
        appCustomNames = defaults.dictionary(forKey: LaunchpadPersistence.appNamesKey) as? [String: String] ?? [:]
        customApplicationSourcePaths = defaults.stringArray(forKey: LaunchpadPersistence.customSourcesKey) ?? []
        showHiddenAppsInSearch = defaults.bool(forKey: LaunchpadPersistence.showHiddenAppsKey)
        layoutMode = LaunchpadLayoutMode(
            storageValue: defaults.string(forKey: LaunchpadPersistence.layoutModeKey)
        )
        if let rawDates = defaults.dictionary(forKey: LaunchpadPersistence.recentLaunchDatesKey) as? [String: Double] {
            recentLaunchDates = rawDates.mapValues { Date(timeIntervalSince1970: $0) }
        } else {
            recentLaunchDates = [:]
        }
        rebuildLaunchpadItems()
    }

    deinit {
        scanTask?.cancel()
        catalogCheckTask?.cancel()
        iconColorTask?.cancel()
        autoLayoutTasks.values.forEach { $0.cancel() }
    }

    var pageCount: Int {
        if usesFreePlacement {
            return freePlacementPageCount
        }
        return max(1, Int(ceil(Double(max(activeDisplayItems.count, 1)) / Double(pageCapacity))))
    }

    var freePlacementPageCount: Int {
        max(1, (freePlacementSlots.values.max() ?? 0) / max(pageCapacity, 1) + 1)
            + (freePlacementDragActive ? 1 : 0)
    }

    var currentPage: Int {
        min(max(Int(pageOffset.rounded()), 0), max(pageCount - 1, 0))
    }

    var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isPresented: Bool {
        presentation == .visible || presentation == .presenting
    }

    var focusedItem: LaunchpadItem? {
        guard let keyboardFocusID else { return nil }
        return activeDisplayItems.first { $0.id == keyboardFocusID }
    }

    var focusedApp: AppInfo? {
        guard case .app(let app) = focusedItem else { return nil }
        return app
    }

    var hiddenApps: [AppInfo] {
        apps.filter { hiddenAppIDs.contains($0.id) }
    }

    var canDeleteActiveLayoutProfile: Bool {
        layoutMode.isUser && LaunchpadLayoutProfileStore.canDelete(activeLayoutProfileID)
    }

    var activeLayoutProfileName: String {
        layoutProfiles.first { $0.id == activeLayoutProfileID }?.name
            ?? LaunchpadLayoutProfileStore.defaultProfileName
    }

    var allowsUserLayoutEditing: Bool {
        layoutMode.isUser && !isSearching
    }

    var layoutSelectorID: String {
        switch layoutMode {
        case .user:
            return LaunchpadLayoutSelectorID.user(activeLayoutProfileID)
        case .auto(let kind):
            return LaunchpadLayoutSelectorID.auto(kind)
        }
    }

    /// Top-level items shown by Launchpad. Search intentionally remains a flat
    /// app list so a result can always be launched without opening a folder.
    var displayItems: [LaunchpadItem] {
        if isSearching {
            return searchResults
        }
        switch layoutMode {
        case .user:
            return launchpadItems
        case .auto(let kind):
            // Never sort from a getter. While a new materialization is pending,
            // preserve a complete deterministic list using scanner order.
            return autoLayoutItemsByKind[kind] ?? autoLayoutFallbackItems
        }
    }

    /// Items shown by the current Launchpad view. A folder is a page whose
    /// contents use the same grid as the root view; it is not a separate panel.
    var activeDisplayItems: [LaunchpadItem] {
        guard let openedFolderID,
              let folder = folder(withID: openedFolderID) else {
            return displayItems
        }
        return folder.appIDs.compactMap { app(withID: $0).map(LaunchpadItem.app) }
    }

    var openedFolder: AppFolder? {
        guard let openedFolderID else { return nil }
        return folder(withID: openedFolderID)
    }

    /// Folder order as it appears in the root grid, used by context-menu
    /// submenus so their order always matches the visible pages.
    var orderedFolders: [AppFolder] {
        launchpadItems.compactMap { item in
            if case .folder(let folder) = item { return folder }
            return nil
        }
    }

    func app(withID id: String) -> AppInfo? {
        appsByID[id]
    }

    func folder(withID id: String) -> AppFolder? {
        folders.first { $0.id == id }
    }

    func folderContaining(appID: String) -> AppFolder? {
        folders.first { $0.appIDs.contains(appID) }
    }

    func setFolderDragState(isDragging: Bool, removalTargeted: Bool = false) {
        let targeted = isDragging && removalTargeted
        guard isDraggingFolderApp != isDragging
                || isFolderRemovalTargeted != targeted else { return }
        isDraggingFolderApp = isDragging
        isFolderRemovalTargeted = targeted
    }

    func reloadCatalogIfChanged() {
        guard scanTask == nil, catalogCheckTask == nil else { return }
        // Usage metadata and in-place writes inside app bundles may not
        // change a scanned directory. Refresh them on a later presentation.
        guard let snapshot = catalogSnapshot,
              snapshot.capturedAt.duration(to: .now) < .seconds(30) else {
            load()
            return
        }
        catalogCheckTask = Task { @MainActor [weak self] in
            let unchanged = await Task.detached(priority: .userInitiated) {
                snapshot.matchesDisk()
            }.value
            guard let self else { return }
            catalogCheckTask = nil
            guard !unchanged, catalogSnapshot?.capturedAt == snapshot.capturedAt else { return }
            load()
        }
    }

    func load() {
        // A detached scan cannot be stopped reliably once it has started.
        // Ignore duplicate requests instead of allowing two filesystem scans
        // to run at the same time. Import / external reload must not cancel
        // or nil this task — they only bump `layoutGeneration`.
        guard scanTask == nil else { return }

        isLoading = true
        catalogSnapshot = nil
        let generationAtStart = layoutGeneration
        let sourcePaths = customApplicationSourcePaths
        let additionalRoots = sourcePaths.map { URL(fileURLWithPath: $0) }
        scanTask = Task { @MainActor [weak self] in
            let (scanned, snapshot) = await Task.detached(priority: .userInitiated) {
                var snapshot = ApplicationCatalogSnapshot()
                let apps = AppScanner.scan(additionalRoots: additionalRoots) { snapshot.record($0) }
                return (apps, snapshot)
            }.value
            guard let self else { return }
            guard sourcePaths == customApplicationSourcePaths else {
                // Drop a result from obsolete sources and keep first-page
                // waiters waiting until the replacement scan has finished.
                scanTask = nil
                load()
                await scanTask?.value
                return
            }
            catalogSnapshot = snapshot
            // Apply the latest names after scanning, including edits made while it ran.
            let result = scanned.map { app in
                guard let name = self.appCustomNames[app.id] else { return app }
                return app.withCustomName(name)
            }
            let catalogChanged = apps != result
            let affectedAutoLayouts: Set<LaunchpadAutoLayoutKind> = catalogChanged
                ? autoLayoutsAffectedByCatalogChange(from: apps, to: result)
                : []
            let persistedLayoutChanged = layoutGeneration != generationAtStart
            let hiddenBeforeReload = hiddenAppIDs
            if catalogChanged {
                apps = result
                appsByID = result.reduce(into: [:]) { index, app in
                    index[app.id] = app
                }
                rebindAutoLayoutItemsToCurrentCatalog()
                rebuildAutoLayoutFallbackItems()
            }
            if persistedLayoutChanged {
                layoutLogger.debug("layout.scan.generationAdvanced readLayout=true")
                adoptPersistedLayout()
            }
            if case .auto(.iconColor) = layoutMode {
                ensureIconColors()
            }
            if catalogChanged || persistedLayoutChanged {
                reconcileLaunchpadItems()
                if hiddenAppIDs != hiddenBeforeReload {
                    invalidateAllAutoLayouts()
                } else if !affectedAutoLayouts.isEmpty {
                    invalidateAutoLayouts(affectedAutoLayouts)
                }
                // A scan also runs when the Launchpad is shown again. Keep the
                // current page while refreshing the catalog; the non-reset path
                // still clamps it if the refreshed catalog has fewer pages.
                refreshFilteredApps(resetPage: false)
            }
            isLoading = false
            scanTask = nil
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        }
    }

    /// Wait for the first catalog. A later rescan does not block presentation.
    func waitUntilLoaded() async {
        if !apps.isEmpty { return }
        if let scanTask {
            await scanTask.value
            return
        }
        if !isLoading { return }
        load()
        await scanTask?.value
    }

    func exportLayout(includeCatalog: Bool = true, includePaths: Bool = true) -> LaunchpadLayoutDocument {
        let folderByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        var seen = Set<String>()
        var items: [LaunchpadLayoutItem] = []
        for id in itemOrderIDs {
            guard seen.insert(id).inserted else { continue }
            if let folder = folderByID[id] {
                items.append(.folder(id: folder.id, name: folder.name, apps: folder.appIDs))
            } else {
                items.append(.app(id: id))
            }
        }
        for folder in folders where seen.insert(folder.id).inserted {
            items.append(.folder(id: folder.id, name: folder.name, apps: folder.appIDs))
        }
        let catalog: [LaunchpadLayoutCatalogEntry]? = includeCatalog
            ? apps.map { app in
                LaunchpadLayoutCatalogEntry(
                    id: app.id,
                    bundleIdentifier: app.bundleIdentifier,
                    name: app.name,
                    path: includePaths ? app.url.standardizedFileURL.path : nil
                )
            }
            : nil
        let preset = GridLayoutPreset.current
        let exportedRows = preset.exportedRows(itemCount: items.count)
        return LaunchpadLayoutDocument(
            exportedAt: Date(),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            grid: LaunchpadLayoutGrid(
                preset: preset.rawValue,
                columns: preset.columns,
                rows: exportedRows,
                pageCapacity: preset.columns * exportedRows
            ),
            items: items,
            hidden: hiddenAppIDs.sorted(),
            catalog: catalog
        )
    }

    func applyLayout(
        _ document: LaunchpadLayoutDocument,
        mode: LaunchpadLayoutImportMode,
        writeBackup: Bool = true,
        fromMacOSBackup: Bool = false
    ) throws -> LaunchpadLayoutReport {
        guard !isLoading, !apps.isEmpty else {
            throw LaunchpadLayoutError.malformed("application catalog is empty")
        }
        let (applied, report) = try LaunchpadLayoutImporter.apply(
            document: document,
            mode: mode,
            strict: false,
            scanned: knownApps(),
            currentHidden: hiddenAppIDs
        )
        if fromMacOSBackup && report.resolvedApps == 0 {
            throw LaunchpadLayoutError.malformed("no matching installed apps")
        }
        if writeBackup {
            do {
                try LaunchpadPreferenceStore.writeLayoutBackup(domain: Self.preferenceDomain, document: exportLayout())
            } catch {
                if fromMacOSBackup { throw error }
                layoutLogger.warning("layout.backup.failed \(error.localizedDescription, privacy: .public)")
            }
        }
        let hiddenBeforeImport = hiddenAppIDs
        let foldersData = try LaunchpadPreferenceStore.encodeFolders(applied.folders)
        LaunchpadPreferenceStore.writeLayout(
            domain: Self.preferenceDomain,
            LaunchpadPersistedLayout(
                itemOrder: applied.order,
                foldersData: foldersData,
                hiddenIDs: Array(applied.hidden)
            )
        )
        folders = applied.folders
        itemOrderIDs = applied.order
        freePlacementSlots = [:]
        freePlacementRevision &+= 1
        hiddenAppIDs = applied.hidden
        layoutMode = .user
        if hiddenAppIDs != hiddenBeforeImport {
            invalidateAllAutoLayouts()
        }
        persistLayoutMode()
        rebuildLaunchpadItems()
        cancelActiveDrag()
        layoutGeneration += 1
        if let openedFolderID, folder(withID: openedFolderID) == nil {
            exitFolder()
        }
        refreshFilteredApps(resetPage: false)
        layoutLogger.info(
            "layout.import imported=\(report.importedRootItems) folders=\(report.importedFolders) skipped=\(report.skippedUnknown.count)"
        )
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return report
    }

    func selectLayoutProfile(_ id: String) throws {
        guard layoutProfiles.contains(where: { $0.id == id }) else {
            throw LaunchpadLayoutProfileError.profileNotFound(id)
        }
        if id == activeLayoutProfileID {
            if !layoutMode.isUser {
                setLayoutMode(.user)
            }
            return
        }
        try snapshotActiveLayoutProfile()
        let document = try LaunchpadLayoutProfileStore.readDocument(
            in: layoutProfilesDirectory,
            profileID: id
        )
        let priorSlots = freePlacementSlots
        _ = try applyLayout(document, mode: .merge, writeBackup: false)
        freePlacementSlots = priorSlots
        persistFreePlacementSlots()
        activeLayoutProfileID = id
        freePlacementSlots = defaultsFreePlacementSlots(for: id)
        reconcileFreePlacementSlots()
        freePlacementRevision &+= 1
        try persistLayoutProfileIndex()
    }

    func selectLayoutSelector(_ id: String) throws {
        let parsed = LaunchpadLayoutSelectorID.parse(id)
        if let profileID = parsed.profileID {
            try selectLayoutProfile(profileID)
            return
        }
        if let kind = parsed.autoKind {
            setLayoutMode(.auto(kind))
            return
        }
        throw LaunchpadLayoutProfileError.invalidProfileID(id)
    }

    func setLayoutMode(_ mode: LaunchpadLayoutMode) {
        guard mode != layoutMode else { return }
        if case .auto(let kind) = mode,
           autoLayoutItemsByKind[kind] == nil {
            // Switching between automatic orders must keep the last complete
            // flat list on screen until the detached sort publishes its result.
            // Falling back to scanner order here caused a visible intermediate
            // reorder (and could expose icons whose lazy textures were not ready).
            let currentItems = displayItems
            let currentAppIDs = currentItems.compactMap { item -> String? in
                guard case .app(let app) = item else { return nil }
                return app.id
            }
            let visibleAppIDs = Set(
                apps.lazy
                    .filter { !self.hiddenAppIDs.contains($0.id) }
                    .map(\.id)
            )
            if currentAppIDs.count == currentItems.count,
               currentAppIDs.count == visibleAppIDs.count,
               Set(currentAppIDs) == visibleAppIDs {
                autoLayoutFallbackItems = currentItems
            }
        }
        if !mode.isUser {
            leaveOpenedFolder()
        }
        layoutMode = mode
        persistLayoutMode()
        if case .auto(.iconColor) = mode {
            ensureIconColors()
        }
        if case .auto(let kind) = mode {
            scheduleAutoLayoutIfNeeded(kind)
        }
        autoLayoutReorderHintAttempts = 0
        cancelActiveDrag()
        layoutGeneration += 1
        refreshFilteredApps(resetPage: true)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// First blocked drag stays silent. The second returns the hint copy.
    func noteBlockedAutoLayoutReorder() -> String? {
        guard case .auto(let kind) = layoutMode, !isSearching else { return nil }
        autoLayoutReorderHintAttempts += 1
        guard autoLayoutReorderHintAttempts == 2 else { return nil }
        return kind.localizedDragHintMessage
    }

    func recordAppLaunch(_ app: AppInfo) {
        recentLaunchDates[app.id] = Date()
        // Keep the current order stable throughout dismissal. The refreshed
        // recent layout is materialized after the window has become hidden.
        invalidateAutoLayouts(
            [.recentlyUsed],
            keepStaleCache: true,
            scheduleCurrent: false
        )
        persistRecentLaunches()
    }

    func createLayoutProfile(named name: String) throws {
        guard let name = LaunchpadLayoutProfileStore.normalizedName(name) else {
            throw LaunchpadLayoutProfileError.emptyName
        }
        try snapshotActiveLayoutProfile()
        let profile = LaunchpadLayoutProfile(id: UUID().uuidString, name: name)
        try LaunchpadLayoutProfileStore.writeDocument(
            exportLayout(),
            in: layoutProfilesDirectory,
            profileID: profile.id
        )
        layoutProfiles.append(profile)
        activeLayoutProfileID = profile.id
        persistFreePlacementSlots()
        layoutMode = .user
        persistLayoutMode()
        try persistLayoutProfileIndex()
    }

    func deleteLayoutProfile(_ id: String) throws {
        guard LaunchpadLayoutProfileStore.canDelete(id) else {
            throw LaunchpadLayoutProfileError.defaultProfileProtected
        }
        guard layoutProfiles.contains(where: { $0.id == id }) else {
            throw LaunchpadLayoutProfileError.profileNotFound(id)
        }
        if activeLayoutProfileID == id {
            try selectLayoutProfile(LaunchpadLayoutProfileStore.defaultProfileID)
        }
        try LaunchpadLayoutProfileStore.removeDocument(
            in: layoutProfilesDirectory,
            profileID: id
        )
        layoutProfiles.removeAll { $0.id == id }
        UserDefaults.standard.removeObject(forKey: "\(Self.freePlacementKey).\(id)")
        try persistLayoutProfileIndex()
    }

    func reloadPersistedLayout() {
        layoutGeneration += 1
        let hiddenBeforeReload = hiddenAppIDs
        adoptPersistedLayout()
        if apps.isEmpty {
            rebuildLaunchpadItems()
        } else {
            reconcileLaunchpadItems(persist: false)
        }
        cancelActiveDrag()
        if let openedFolderID, folder(withID: openedFolderID) == nil {
            exitFolder()
        }
        if hiddenAppIDs != hiddenBeforeReload {
            invalidateAllAutoLayouts()
        }
        refreshFilteredApps(resetPage: false)
        layoutLogger.info("layout.reload from distributed notification")
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func note(for appID: String) -> String {
        appNotes[appID] ?? ""
    }

    func setCustomName(_ name: String, for appID: String) {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return }
        let renamed = apps[index].withCustomName(name)
        guard renamed != apps[index] else { return }
        appCustomNames[appID] = renamed.appName.custom
        UserDefaults.standard.set(appCustomNames, forKey: LaunchpadPersistence.appNamesKey)
        apps[index] = renamed
        appsByID[appID] = renamed
        rebuildLaunchpadItems()
        invalidateAllAutoLayouts()
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func setNote(_ note: String, for appID: String) {
        let value = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != self.note(for: appID) else { return }
        appNotes[appID] = value.isEmpty ? nil : value
        UserDefaults.standard.set(appNotes, forKey: LaunchpadPersistence.appNotesKey)
        refreshFilteredApps(resetPage: false)
    }

    func updateSearch(_ text: String) {
        let willSearch = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Capture before `searchText` changes — `currentPage` is then clamped
        // to the result list, which starts at page 0.
        if !isSearching && willSearch {
            pageBeforeSearch = Double(currentPage)
        }
        searchText = text
        isKeyboardNavigationActive = false
        if !willSearch, pageBeforeSearch != nil {
            refreshFilteredApps(resetPage: false)
            restorePageAfterSearch()
        } else {
            refreshFilteredApps(resetPage: true)
        }
    }

    private func restorePageAfterSearch() {
        let saved = pageBeforeSearch
        pageBeforeSearch = nil
        pageVelocity = 0
        resetPageScrollGesture()
        let lastPage = Double(max(pageCount - 1, 0))
        let page = min(max(saved ?? 0, 0), lastPage)
        pageOffset = page
        targetPage = page
        ensureKeyboardFocus(onPage: currentPage)
    }

    func enterFolder(_ folderID: String) {
        guard layoutMode.isUser, folder(withID: folderID) != nil else { return }
        // Capture before `openedFolderID` changes — `currentPage` is clamped
        // to the folder's page count once the folder is open.
        if openedFolderID == nil {
            pageBeforeFolder = Double(currentPage)
        }
        openedFolderID = folderID
        pageBeforeSearch = nil
        searchText = ""
        refreshFilteredApps(resetPage: true)
        pageOffset = 0
        targetPage = 0
        pageVelocity = 0
        resetPageScrollGesture()
        keyboardFocusID = activeDisplayItems.compactMap { item in
            if case .app(let app) = item { return app }
            return nil
        }.first?.id
        isKeyboardNavigationActive = false
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func renameFolder(_ folderID: String, to name: String) {
        guard let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedName = trimmedName.isEmpty ? L10n.tr("launchpad.folder") : trimmedName
        guard folders[index].name != normalizedName else { return }

        folders[index].name = normalizedName
        persistFolders()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func exitFolder() {
        guard leaveOpenedFolder() != nil else { return }
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Close the open folder and put the root grid back on the page it left.
    @discardableResult
    private func leaveOpenedFolder() -> String? {
        guard let folderID = openedFolderID else { return nil }
        openedFolderID = nil
        isDraggingFolderApp = false
        isFolderRemovalTargeted = false
        restoreRootPageAfterFolder()
        resetPageScrollGesture()
        ensureKeyboardFocus(onPage: currentPage)
        isKeyboardNavigationActive = false
        return folderID
    }

    private func restoreRootPageAfterFolder() {
        let saved = pageBeforeFolder
        pageBeforeFolder = nil
        pageVelocity = 0
        let lastPage = Double(max(pageCount - 1, 0))
        let page = min(max(saved ?? 0, 0), lastPage)
        pageOffset = page
        targetPage = page
    }

    func applyGridLayoutChange() {
        cancelActiveDrag()
        freePlacementDragActive = false
        pageOffset = 0
        targetPage = 0
        pageVelocity = 0
        resetPageScrollGesture()
        keyboardFocusID = nil
        isKeyboardNavigationActive = false
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func hide(_ app: AppInfo) {
        guard hiddenAppIDs.insert(app.id).inserted else { return }
        invalidateAllAutoLayouts()
        persistHiddenApps()
        reconcileLaunchpadItems()
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func unhide(_ app: AppInfo) {
        guard hiddenAppIDs.remove(app.id) != nil else { return }
        invalidateAllAutoLayouts()
        persistHiddenApps()
        reconcileLaunchpadItems()
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func addApplicationSource(_ url: URL) {
        let path = url.standardizedFileURL.path
        let defaultPaths = Set(AppScanner.defaultRoots.map(\.standardizedFileURL.path))
        guard !defaultPaths.contains(path) else { return }
        guard !customApplicationSourcePaths.contains(path) else { return }
        customApplicationSourcePaths.append(path)
        persistApplicationSources()
        load()
    }

    func removeApplicationSource(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) where customApplicationSourcePaths.indices.contains(index) {
            customApplicationSourcePaths.remove(at: index)
        }
        persistApplicationSources()
        load()
    }

    // MARK: Keyboard focus

    func setInfiniteCanvasNavigationMetrics(_ metrics: InfiniteCanvasMetrics?) {
        infiniteCanvasNavigationMetrics = metrics
    }

    func focusApp(id: String) {
        guard activeDisplayItems.contains(where: { $0.id == id }) else { return }
        keyboardFocusID = id
        isKeyboardNavigationActive = false
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func focusFirstAppOnCurrentPage() {
        let items = activeDisplayItems
        guard !items.isEmpty else {
            keyboardFocusID = nil
            return
        }
        if usesFreePlacement {
            keyboardFocusID = items.enumerated()
                .filter { slot(for: $0.element, fallback: $0.offset) / pageCapacity == currentPage }
                .min { slot(for: $0.element, fallback: $0.offset)
                    < slot(for: $1.element, fallback: $1.offset) }?.element.id
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            return
        }
        let start = min(currentPage * pageCapacity, items.count - 1)
        keyboardFocusID = items[start].id
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func moveKeyboardFocus(_ direction: GridNavigationDirection) {
        let items = activeDisplayItems
        guard !items.isEmpty else {
            keyboardFocusID = nil
            isKeyboardNavigationActive = false
            return
        }
        if usesFreePlacement {
            let indexed = items.enumerated().map { (slot: slot(for: $0.element, fallback: $0.offset), id: $0.element.id) }
            let current = indexed.first { $0.id == keyboardFocusID && $0.slot / pageCapacity == currentPage }
                ?? indexed.filter { $0.slot / pageCapacity == currentPage }.min { $0.slot < $1.slot }
            guard let current else { return }
            if !isKeyboardNavigationActive {
                isKeyboardNavigationActive = true
                keyboardFocusID = current.id
                NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
                return
            }
            let columns = GridMetrics.columns
            let candidates = indexed.filter { item in
                switch direction {
                case .left: item.slot < current.slot
                case .right: item.slot > current.slot
                case .up: item.slot / columns < current.slot / columns
                case .down: item.slot / columns > current.slot / columns
                }
            }
            let next = candidates.min { a, b in
                let aDistance = abs(a.slot / columns - current.slot / columns) * 2
                    + abs(a.slot % columns - current.slot % columns)
                let bDistance = abs(b.slot / columns - current.slot / columns) * 2
                    + abs(b.slot % columns - current.slot % columns)
                return aDistance == bDistance ? a.slot < b.slot : aDistance < bDistance
            }
            if let next {
                keyboardFocusID = next.id
                if next.slot / pageCapacity != currentPage {
                    goToPage(next.slot / pageCapacity)
                } else {
                    NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
                }
            }
            return
        }

        // A page gesture can finish visually before the page-settle callback
        // updates the focus item. Do not let an arrow key move that stale item
        // on the previous page; switch the focus to the page now on screen
        // first, and consume this key press.
        let displayedPage = currentPage
        let focusIsOnDisplayedPage = keyboardFocusID.flatMap { id in
            items.firstIndex { $0.id == id }
        }.map { $0 / pageCapacity == displayedPage } ?? false
        if isKeyboardNavigationActive && !focusIsOnDisplayedPage {
            let start = min(displayedPage * pageCapacity, items.count - 1)
            keyboardFocusID = items[start].id
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            return
        }

        // The first arrow key reveals the current-page focus without moving it.
        // Until then the implicit candidate remains invisible.
        if !isKeyboardNavigationActive {
            isKeyboardNavigationActive = true
            let start = min(currentPage * pageCapacity, items.count - 1)
            keyboardFocusID = items[start].id
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            return
        }

        // Always navigate from the page currently shown on screen. A page can
        // be changed by a trackpad/mouse gesture while the old keyboard focus
        // is still settling; using the focus item's page here would make the
        // next arrow key operate on the page that is no longer visible.
        let page = currentPage
        let pageStart = page * pageCapacity
        let fallback = min(pageStart, items.count - 1)
        let current = keyboardFocusID.flatMap { id in
            items.firstIndex { $0.id == id }
        }.flatMap { index in
            index / pageCapacity == page ? index : nil
        } ?? fallback
        let pageEnd = min(pageStart + pageCapacity, items.count)
        let local = current - pageStart
        let isInfiniteCanvas = GridLayoutPreset.current.isInfiniteCanvas
        if isInfiniteCanvas, let metrics = infiniteCanvasNavigationMetrics,
           metrics.arrangement == .starRing, metrics.itemCount == items.count {
            let vector: CGVector
            switch direction {
            case .left: vector = CGVector(dx: -1, dy: 0)
            case .right: vector = CGVector(dx: 1, dy: 0)
            case .up: vector = CGVector(dx: 0, dy: -1)
            case .down: vector = CGVector(dx: 0, dy: 1)
            }
            if let next = metrics.starRingNeighbor(from: current, direction: vector) {
                keyboardFocusID = items[next].id
                NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            }
            return
        }
        let navigationColumns = isInfiniteCanvas
            ? infiniteCanvasNavigationMetrics?.columnCount ?? InfiniteCanvasMetrics.maximumColumns : GridMetrics.columns
        let row = local / navigationColumns
        let column = local % navigationColumns
        var destination = current

        switch direction {
        case .left:
            if column > 0 {
                destination = current - 1
            } else if page > 0 {
                let previousStart = (page - 1) * pageCapacity
                let previousEnd = min(previousStart + pageCapacity, items.count)
                destination = min(previousStart + row * navigationColumns + navigationColumns - 1,
                                  previousEnd - 1)
            }
        case .right:
            if column + 1 < navigationColumns, current + 1 < pageEnd {
                destination = current + 1
            } else if page + 1 < pageCount {
                let nextStart = (page + 1) * pageCapacity
                destination = min(nextStart + row * navigationColumns, items.count - 1)
            }
        case .up, .down:
            let rowOffset = direction == .up ? -1 : 1
            if isInfiniteCanvas {
                destination = InfiniteCanvasMetrics.verticalNeighbor(
                    from: current, rowOffset: rowOffset, itemCount: items.count, columns: navigationColumns
                ) ?? current
            } else {
                let next = current + rowOffset * navigationColumns
                if (pageStart..<pageEnd).contains(next) {
                    destination = next
                }
            }
        }

        keyboardFocusID = items[destination].id
        let destinationPage = destination / pageCapacity
        if destinationPage != currentPage {
            goToPage(destinationPage)
        } else {
            NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        }
    }

    // MARK: Paging

    /// Discrete page step (keyboard / indicator).
    /// Logical offset updates immediately; Metal animates the visual position.
    func goToPage(_ page: Int, animated: Bool = true) {
        let clamped = min(max(page, 0), pageCount - 1)
        pageVelocity = 0
        resetPageScrollGesture()
        pageOffset = Double(clamped)
        targetPage = pageOffset
        ensureKeyboardFocus(onPage: clamped)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Pick a page from a click or scrub in view coordinates.
    @discardableResult
    func selectPage(
        at point: NSPoint,
        in bounds: NSRect,
        scrubbing: Bool = false,
        flipped: Bool = false
    ) -> Bool {
        guard LaunchpadPageIndicatorHitArea.isEnabled(
            pageCount: pageCount,
            isSearching: isSearching
        ) else { return false }
        guard let page = LaunchpadPageIndicatorHitArea.pageIndex(
            at: point,
            in: bounds,
            pageCount: pageCount,
            currentPage: currentPage,
            requireHitPad: !scrubbing,
            flipped: flipped
        ) else { return false }
        if page == currentPage { return true }
        goToPage(page)
        return true
    }

    func movePage(byPages delta: Int) {
        goToPage(currentPage + delta)
    }

    // MARK: Mouse drag pan (empty area)

    /// Begin a click-drag page pan on empty background.
    func beginPagePan(from displayedOffset: Double) {
        isKeyboardNavigationActive = false
        ignoreScrollMomentum = false
        pageOffset = displayedOffset
        isPageGestureActive = true
        pageVelocity = 0
        lastScrollTime = CACurrentMediaTime()
        scrollAccumulated = 0
        scrollAxis = .undecided
        scrollAxisAccumX = 0
        scrollAxisAccumY = 0
        pagePanOrigin = pageOffset
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Map a 1:1 pointer translation onto the page (same rubber-band as scroll).
    /// `translationPages` is `(startX - currentX) / width`; positive → next page.
    func updatePagePan(translationPages: Double) {
        let now = CACurrentMediaTime()
        let dt = now - lastScrollTime
        let proposed = pagePanOrigin + translationPages
        let previousPage = pageOffset.rounded()
        let newOffset = clampedPageOffset(proposed)
        let moved = newOffset - pageOffset
        pageOffset = newOffset
        if !isPageGestureActive { isPageGestureActive = true }
        scrollAccumulated = translationPages

        // Skip velocity on duplicate same-frame samples (mouse event + display link).
        if dt >= 1.0 / 240.0 {
            lastScrollTime = now
            let clampedDt = min(dt, 1.0 / 20.0)
            let instant = moved / clampedDt
            pageVelocity = pageVelocity * 0.25 + instant * 0.75
        }

        if pageOffset.rounded() != previousPage {
            objectWillChange.send()
        }
    }

    /// End pan and snap to a page (velocity-biased, mouse-drag thresholds).
    func endPagePan() {
        settleMousePagePan(withVelocity: pageVelocity)
    }

    /// Continuous trackpad / mouse-wheel paging with phase awareness.
    func handleScroll(
        deltaX: CGFloat,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        isPrecise: Bool,
        displayedOffset: Double
    ) {
        if isKeyboardNavigationActive {
            isKeyboardNavigationActive = false
        }

        let began = phase.contains(.began)
        let ended = phase.contains(.ended) || phase.contains(.cancelled)
        let inMomentum = momentumPhase.contains(.began) || momentumPhase.contains(.changed)
        let momentumEnded = momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled)

        let isDiscreteWheel = LaunchpadPageSnap.isDiscreteWheel(
            isPrecise: isPrecise,
            phaseIsEmpty: phase.isEmpty,
            momentumPhaseIsEmpty: momentumPhase.isEmpty
        )
        if isDiscreteWheel {
            guard let pageDelta = LaunchpadPageSnap.mouseWheelPageDelta(
                deltaX: Double(deltaX),
                deltaY: Double(deltaY)
            ) else { return }

            if isPrecise {
                let now = CACurrentMediaTime()
                guard LaunchpadPageSnap.acceptsDiscreteWheel(
                    now: now,
                    lastAcceptedAt: lastDiscreteWheelAcceptedAt,
                    cooldown: discreteWheelCooldown
                ) else {
                    return
                }
                lastDiscreteWheelAcceptedAt = now
            } else {
                lastDiscreteWheelAcceptedAt = -.infinity
            }

            resetPageScrollGesture()
            settlePage(withVelocity: pageDelta > 0 ? 1.2 : -1.2)
            return
        }

        if began {
            lastDiscreteWheelAcceptedAt = -.infinity
            ignoreScrollMomentum = false
            pageOffset = displayedOffset
            isPageGestureActive = true
            scrollAccumulated = 0
            pageVelocity = 0
            scrollAxis = .undecided
            scrollAxisAccumX = 0
            scrollAxisAccumY = 0
            lastScrollTime = CACurrentMediaTime()
        }

        // Finger-up already snapped. AppKit still sends a decaying momentum
        // stream — applying it starts another flip from between two pages.
        if ignoreScrollMomentum && !began {
            return
        }

        // Lock axis once, then ignore the other axis for the rest of the gesture.
        // Per-event "whichever is larger" lets vertical noise reverse paging.
        let axisBefore = scrollAxis
        scrollAxisAccumX += Double(deltaX)
        scrollAxisAccumY += Double(deltaY)
        if scrollAxis == .undecided {
            let absX = abs(scrollAxisAccumX)
            let absY = abs(scrollAxisAccumY)
            if absX >= scrollAxisLockPoints || absY >= scrollAxisLockPoints {
                if absX >= absY * 1.2 {
                    scrollAxis = .horizontal
                } else if absY >= absX * 1.2 {
                    scrollAxis = .vertical
                }
            }
        }

        let justLocked = axisBefore == .undecided && scrollAxis != .undecided
        let trackedDelta: Double
        switch scrollAxis {
        case .undecided:
            trackedDelta = 0
        case .horizontal:
            trackedDelta = justLocked ? scrollAxisAccumX : Double(deltaX)
        case .vertical:
            trackedDelta = justLocked ? scrollAxisAccumY : Double(deltaY)
        }

        let now = CACurrentMediaTime()
        let dt = max(1.0 / 240.0, min(now - lastScrollTime, 1.0 / 20.0))
        if began && abs(trackedDelta) <= 0.01 {
            lastScrollTime = now
        }

        if isPageGestureActive, abs(trackedDelta) > 0.01 {
            lastScrollTime = now
            let pageDelta = -trackedDelta / pageScrollUnit
            applyLivePageDelta(pageDelta)
            let instant = pageDelta / dt
            pageVelocity = pageVelocity * 0.55 + instant * 0.45
        }

        // Snap as soon as the finger lifts. Waiting for momentum parks the
        // grid between pages, then the inertia burst flips through them.
        if ended && !inMomentum {
            ignoreScrollMomentum = true
            settlePage(withVelocity: pageVelocity)
            return
        }

        if momentumEnded {
            ignoreScrollMomentum = true
            settlePage(withVelocity: pageVelocity)
        }
    }

    private func applyLivePageDelta(_ pageDelta: Double) {
        let previousPage = pageOffset.rounded()
        pageOffset = clampedPageOffset(pageOffset + pageDelta)
        scrollAccumulated += pageDelta
        if pageOffset.rounded() != previousPage {
            objectWillChange.send()
        }
    }

    private func resetPageScrollGesture() {
        pageSettlementVelocity = nil
        if isPageGestureActive {
            isPageGestureActive = false
        }
        scrollAccumulated = 0
        scrollAxis = .undecided
        scrollAxisAccumX = 0
        scrollAxisAccumY = 0
    }

    /// Snap to nearest page, biased by flick velocity (Launchpad-style).
    /// Logical `pageOffset` jumps to the target while Metal settles visually.
    func settlePage(withVelocity velocity: Double = 0) {
        let minPage = 0.0
        let maxPage = Double(max(pageCount - 1, 0))
        var page = pageOffset

        // Flick threshold ≈ 0.85 pages/sec.
        if velocity > LaunchpadPageSnap.trackpadFlickThreshold {
            page = floor(pageOffset + 0.08) + 1
        } else if velocity < -LaunchpadPageSnap.trackpadFlickThreshold {
            page = ceil(pageOffset - 0.08) - 1
        } else {
            page = pageOffset.rounded()
        }

        let animationVelocity = isPageGestureActive ? velocity : nil
        applySettledPage(min(max(page, minPage), maxPage), incomingVelocity: animationVelocity)
    }

    /// Mouse empty-area pan: lower commit / flick thresholds than trackpad.
    private func settleMousePagePan(withVelocity velocity: Double) {
        applySettledPage(
            LaunchpadPageSnap.settledPage(
                offset: pageOffset,
                origin: pagePanOrigin,
                velocity: velocity,
                pageCount: pageCount,
                flickThreshold: LaunchpadPageSnap.mouseFlickThreshold,
                commitThreshold: LaunchpadPageSnap.mouseCommitThreshold
            ),
            incomingVelocity: velocity
        )
    }

    private func applySettledPage(_ page: Double, incomingVelocity: Double?) {
        pageOffset = page
        pageVelocity = 0
        resetPageScrollGesture()
        pageSettlementVelocity = incomingVelocity
        if targetPage != page {
            targetPage = page
        }
        ensureKeyboardFocus(onPage: Int(targetPage))
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Legacy helper used by metal settle timer fallback.
    func settlePage() {
        settlePage(withVelocity: pageVelocity)
    }

    func movePage(by delta: Double) {
        let minPage = 0.0
        let maxPage = Double(max(pageCount - 1, 0))
        pageOffset = min(max(pageOffset + delta, minPage - 0.15), maxPage + 0.15)
        targetPage = pageOffset
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    private func rubberBand(_ overflow: Double) -> Double {
        // Classic rubber-band: diminishing return past the edge.
        let c = 0.55
        return (1 - 1 / (overflow * c + 1)) * 0.35
    }

    private func clampedPageOffset(_ proposed: Double) -> Double {
        let minPage = 0.0
        let maxPage = Double(max(pageCount - 1, 0))
        if proposed < minPage {
            return minPage - rubberBand(minPage - proposed)
        }
        if proposed > maxPage {
            return maxPage + rubberBand(proposed - maxPage)
        }
        return proposed
    }

    private func ensureKeyboardFocus(onPage page: Int) {
        let items = activeDisplayItems
        guard !items.isEmpty else {
            keyboardFocusID = nil
            return
        }
        if usesFreePlacement {
            let onPage = items.enumerated().filter {
                slot(for: $0.element, fallback: $0.offset) / pageCapacity == page
            }
            keyboardFocusID = onPage.min {
                slot(for: $0.element, fallback: $0.offset)
                    < slot(for: $1.element, fallback: $1.offset)
            }?.element.id
            return
        }
        if let id = keyboardFocusID,
           let index = items.firstIndex(where: { $0.id == id }),
           index / pageCapacity == page {
            return
        }
        let start = min(page * pageCapacity, items.count - 1)
        keyboardFocusID = items[start].id
    }

    // MARK: Reorder

    /// Move a selection as one ordered block. The destination is an index in
    /// the current list, including the selected items.
    func moveItems(_ selectedIDs: Set<String>, to destination: Int, folderID: String?) {
        guard allowsUserLayoutEditing, !selectedIDs.isEmpty else { return }
        if let folderID {
            guard let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
            guard let order = LaunchpadGridReorder.inserting(
                selectedIDs, in: folders[index].appIDs, at: destination
            ) else { return }
            folders[index].appIDs = order
            persistFolders()
        } else {
            guard let order = LaunchpadGridReorder.inserting(
                selectedIDs, in: launchpadItems.map(\.id), at: destination
            ) else { return }
            itemOrderIDs = order
            if !usesFreePlacement {
                freePlacementSlots = Dictionary(uniqueKeysWithValues: order.enumerated().map {
                    ($0.element, $0.offset)
                })
                persistFreePlacementSlots()
            }
            persistItemOrder()
        }
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    func moveApps(_ appIDs: [String], toFolder targetID: String) {
        guard allowsUserLayoutEditing,
              let target = folders.first(where: { $0.id == targetID }) else { return }
        let moving = appIDs.filter { app(withID: $0) != nil && !target.appIDs.contains($0) }
        guard !moving.isEmpty else { return }
        let movingSet = Set(moving)
        for index in folders.indices {
            folders[index].appIDs.removeAll { movingSet.contains($0) }
        }
        let emptied = Set(folders.filter(\.appIDs.isEmpty).map(\.id))
        folders.removeAll { emptied.contains($0.id) }
        itemOrderIDs.removeAll { movingSet.contains($0) || emptied.contains($0) }
        guard let targetIndex = folders.firstIndex(where: { $0.id == targetID }) else { return }
        folders[targetIndex].appIDs.append(contentsOf: moving)
        if let openedFolderID, emptied.contains(openedFolderID) { leaveOpenedFolder() }
        persistFolders()
        persistItemOrder()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    @discardableResult
    func createFolder(with selectedAppIDs: [String]) -> AppFolder? {
        guard allowsUserLayoutEditing, !isSearching, openedFolderID == nil,
              selectedAppIDs.count >= 2 else { return nil }
        let selected = Set(selectedAppIDs)
        let ordered = launchpadItems.compactMap { item -> String? in
            if case .app = item, selected.contains(item.id) { return item.id }
            return nil
        }
        guard ordered.count >= 2, ordered.count == selected.count else { return nil }
        let firstIndex = launchpadItems.firstIndex(where: { selected.contains($0.id) }) ?? 0
        let folder = AppFolder(name: L10n.tr("launchpad.folder"), appIDs: ordered)
        folders.append(folder)
        itemOrderIDs = launchpadItems.map(\.id).filter { !selected.contains($0) }
        itemOrderIDs.insert(folder.id, at: min(firstIndex, itemOrderIDs.count))
        persistFolders()
        persistItemOrder()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return folder
    }

    func moveAppInsideFolder(folderID: String, from source: Int, to destination: Int) {
        guard allowsUserLayoutEditing,
              let folderIndex = folders.firstIndex(where: { $0.id == folderID }),
              folders[folderIndex].appIDs.indices.contains(source),
              folders[folderIndex].appIDs.indices.contains(destination),
              source != destination else { return }

        let appID = folders[folderIndex].appIDs.remove(at: source)
        folders[folderIndex].appIDs.insert(appID, at: destination)
        persistFolders()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    /// Merge the source folder into the target. The target remains the owning
    /// folder and keeps its root-grid position and name.
    @discardableResult
    func mergeFolder(sourceID: String, into targetID: String) -> Bool {
        guard allowsUserLayoutEditing,
              sourceID != targetID,
              let source = folders.first(where: { $0.id == sourceID }),
              let targetIndex = folders.firstIndex(where: { $0.id == targetID }) else {
            return false
        }

        var existing = Set(folders[targetIndex].appIDs)
        folders[targetIndex].appIDs.append(contentsOf: source.appIDs.filter { existing.insert($0).inserted })
        folders.removeAll { $0.id == sourceID }
        itemOrderIDs.removeAll { $0 == sourceID }
        if openedFolderID == sourceID { leaveOpenedFolder() }
        persistFolders()
        persistItemOrder()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return true
    }

    /// Replace a folder at its current root position with its member apps.
    @discardableResult
    func dissolveFolder(_ folderID: String) -> [String]? {
        guard allowsUserLayoutEditing,
              let folderIndex = folders.firstIndex(where: { $0.id == folderID }) else { return nil }
        let members = folders[folderIndex].appIDs
        let rootIndex = itemOrderIDs.firstIndex(of: folderID)
            ?? launchpadItems.firstIndex(where: { $0.id == folderID })
            ?? itemOrderIDs.endIndex
        folders.remove(at: folderIndex)
        itemOrderIDs.removeAll { $0 == folderID || members.contains($0) }
        itemOrderIDs.insert(contentsOf: members, at: min(rootIndex, itemOrderIDs.endIndex))
        if openedFolderID == folderID { leaveOpenedFolder() }
        persistFolders()
        persistItemOrder()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return members
    }

    /// Move an app from its current location into a folder. This supports both
    /// root apps and apps currently residing in another folder.
    @discardableResult
    func moveAppToFolder(appID: String, folderID: String) -> Bool {
        guard allowsUserLayoutEditing,
              let targetIndex = folders.firstIndex(where: { $0.id == folderID }),
              !folders[targetIndex].appIDs.contains(appID),
              app(withID: appID) != nil else { return false }

        if let sourceIndex = folders.firstIndex(where: { $0.appIDs.contains(appID) }) {
            folders[sourceIndex].appIDs.removeAll { $0 == appID }
        } else {
            itemOrderIDs.removeAll { $0 == appID }
        }

        // Removing an empty source folder may shift the target's array index, so
        // resolve it again before appending.
        let emptyFolderIDs = Set(folders.filter(\.appIDs.isEmpty).map(\.id))
        folders.removeAll { emptyFolderIDs.contains($0.id) }
        itemOrderIDs.removeAll { emptyFolderIDs.contains($0) }
        guard let refreshedTarget = folders.firstIndex(where: { $0.id == folderID }) else {
            return false
        }
        folders[refreshedTarget].appIDs.append(appID)
        if let openedFolderID, emptyFolderIDs.contains(openedFolderID) {
            leaveOpenedFolder()
        }
        persistFolders()
        persistItemOrder()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return true
    }

    /// Remove an app to the root, immediately after its former folder.
    @discardableResult
    func removeAppFromFolder(appID: String, folderID: String) -> Bool {
        guard allowsUserLayoutEditing,
              let folderIndex = folders.firstIndex(where: { $0.id == folderID }),
              folders[folderIndex].appIDs.contains(appID) else { return false }

        let rootFolderIndex = itemOrderIDs.firstIndex(of: folderID)
            ?? launchpadItems.firstIndex(where: { $0.id == folderID })
            ?? itemOrderIDs.endIndex
        folders[folderIndex].appIDs.removeAll { $0 == appID }
        itemOrderIDs.removeAll { $0 == appID }

        if folders[folderIndex].appIDs.isEmpty {
            folders.remove(at: folderIndex)
            itemOrderIDs.removeAll { $0 == folderID }
            itemOrderIDs.insert(appID, at: min(rootFolderIndex, itemOrderIDs.endIndex))
            if openedFolderID == folderID { leaveOpenedFolder() }
        } else {
            let currentFolderOrder = itemOrderIDs.firstIndex(of: folderID)
                ?? min(rootFolderIndex, itemOrderIDs.endIndex)
            itemOrderIDs.insert(appID, at: min(currentFolderOrder + 1, itemOrderIDs.endIndex))
        }

        persistFolders()
        persistItemOrder()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return true
    }

    /// Place selected members beside their folder on the root grid, preserving
    /// the order they had inside the folder.
    @discardableResult
    func removeAppsFromFolder(_ appIDs: [String], folderID: String) -> Bool {
        guard allowsUserLayoutEditing,
              let folderIndex = folders.firstIndex(where: { $0.id == folderID }) else { return false }
        let selected = Set(appIDs)
        let removed = folders[folderIndex].appIDs.filter { selected.contains($0) }
        guard !removed.isEmpty else { return false }
        let removedSet = Set(removed)

        let folderRootIndex = itemOrderIDs.firstIndex(of: folderID)
            ?? launchpadItems.firstIndex(where: { $0.id == folderID })
            ?? itemOrderIDs.endIndex
        folders[folderIndex].appIDs.removeAll { removedSet.contains($0) }
        itemOrderIDs.removeAll { removedSet.contains($0) }
        if folders[folderIndex].appIDs.isEmpty {
            folders.remove(at: folderIndex)
            itemOrderIDs.removeAll { $0 == folderID }
            itemOrderIDs.insert(contentsOf: removed, at: min(folderRootIndex, itemOrderIDs.endIndex))
            if openedFolderID == folderID { leaveOpenedFolder() }
        } else {
            let currentFolderIndex = itemOrderIDs.firstIndex(of: folderID)
                ?? min(folderRootIndex, itemOrderIDs.endIndex)
            itemOrderIDs.insert(contentsOf: removed, at: min(currentFolderIndex + 1, itemOrderIDs.endIndex))
        }

        persistFolders()
        persistItemOrder()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return true
    }

    /// Combine two top-level app items into one folder. The target app stays
    /// first, matching the usual Launchpad/iOS folder creation behavior.
    @discardableResult
    func createFolder(draggedAppID: String, targetAppID: String) -> AppFolder? {
        guard allowsUserLayoutEditing,
              draggedAppID != targetAppID,
              launchpadItems.contains(where: { $0.id == draggedAppID && isApp($0) }),
              let targetSlotIndex = launchpadItems.firstIndex(where: { $0.id == targetAppID && isApp($0) }) else {
            return nil
        }

        let folder = AppFolder(name: L10n.tr("launchpad.folder"), appIDs: [targetAppID, draggedAppID])
        if usesFreePlacement {
            let targetSlot = slot(for: launchpadItems[targetSlotIndex], fallback: targetSlotIndex)
            freePlacementSlots.removeValue(forKey: draggedAppID)
            freePlacementSlots.removeValue(forKey: targetAppID)
            freePlacementSlots[folder.id] = targetSlot
        }
        folders.append(folder)
        let targetIndex = itemOrderIDs.firstIndex(of: targetAppID)
            ?? targetSlotIndex
        let draggedIndex = itemOrderIDs.firstIndex(of: draggedAppID)
        let insertionIndex = targetIndex - ((draggedIndex ?? targetIndex) < targetIndex ? 1 : 0)
        itemOrderIDs.removeAll { $0 == draggedAppID || $0 == targetAppID }
        itemOrderIDs.insert(folder.id, at: min(max(insertionIndex, 0), itemOrderIDs.endIndex))
        persistFolders()
        persistItemOrder()
        reconcileLaunchpadItems()
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
        return folder
    }

    func moveApp(from source: Int, to destination: Int) {
        guard !isSearching else { return }
        let visibleApps = apps.filter { !hiddenAppIDs.contains($0.id) }
        guard visibleApps.indices.contains(source), visibleApps.indices.contains(destination),
              source != destination,
              let sourceIndex = apps.firstIndex(of: visibleApps[source]),
              let destinationIndex = apps.firstIndex(of: visibleApps[destination]) else {
            return
        }
        let item = apps.remove(at: sourceIndex)
        apps.insert(item, at: min(destinationIndex, apps.endIndex))
        refreshFilteredApps(resetPage: false)
        NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
    }

    // MARK: Presentation

    func beginPresenting() {
        presentation = .presenting
        presentationProgress = 0
        isKeyboardNavigationActive = false
        focusFirstAppOnCurrentPage()
    }

    func markVisible() {
        presentation = .visible
        presentationProgress = 1
    }

    func beginDismissing() {
        presentation = .dismissing
    }

    func markHidden() {
        presentation = .hidden
        presentationProgress = 0
        isKeyboardNavigationActive = false
        leaveOpenedFolder()
        isDraggingFolderApp = false
        isFolderRemovalTargeted = false
        // Clear search when closed so next open shows full grid.
        if !searchText.isEmpty {
            updateSearch("")
        }
        // Work deliberately deferred by an app launch starts only after the
        // dismissal animation has completed.
        for kind in deferredAutoLayoutKinds {
            scheduleAutoLayoutIfNeeded(kind)
        }
    }

    private func refreshFilteredApps(resetPage: Bool) {
        let matcher = AppSearchMatcher(query: searchText)
        if matcher.isEmpty {
            if !searchResults.isEmpty { searchResults = [] }
        } else {
            // Appending by rank preserves catalog order within each rank.
            var matchesByRank = Array(repeating: [LaunchpadItem](), count: AppSearchMatchRank.allCases.count)
            for app in apps where showHiddenAppsInSearch || !hiddenAppIDs.contains(app.id) {
                if let rank = matcher.rank(
                    name: app.name,
                    bundleIdentifier: app.bundleIdentifier,
                    pinyin: app.pinyin,
                    note: note(for: app.id),
                    alternateName: app.appName.custom == nil ? nil : app.appName.original,
                    alternatePinyin: app.appName.custom == nil ? .empty : app.appName.originalPinyin
                ) {
                    matchesByRank[rank.rawValue].append(.app(app))
                }
            }
            searchResults = matchesByRank.flatMap { $0 }
        }

        if resetPage {
            pageOffset = 0
            targetPage = 0
            pageVelocity = 0
        } else {
            let lastPage = Double(max(pageCount - 1, 0))
            pageOffset = min(pageOffset, lastPage)
            targetPage = min(targetPage, lastPage)
        }
        keyboardFocusID = activeDisplayItems.first?.id
    }

    private func persistHiddenApps() {
        persistLayout()
    }

    private func persistApplicationSources() {
        UserDefaults.standard.set(customApplicationSourcePaths, forKey: LaunchpadPersistence.customSourcesKey)
    }

    private func isApp(_ item: LaunchpadItem) -> Bool {
        if case .app = item { return true }
        return false
    }

    private func knownApps() -> [LaunchpadKnownApp] {
        apps.map {
            LaunchpadKnownApp(
                id: $0.id,
                bundleIdentifier: $0.bundleIdentifier,
                name: $0.name,
                path: $0.url.standardizedFileURL.path
            )
        }
    }

    private func adoptPersistedLayout() {
        let layout = LaunchpadPreferenceStore.readLayout(domain: Self.preferenceDomain)
        LaunchpadPreferenceStore.writeThroughToStandardDefaults(layout)
        itemOrderIDs = layout.itemOrder
        freePlacementSlots = defaultsFreePlacementSlots(for: activeLayoutProfileID)
        freePlacementRevision &+= 1
        hiddenAppIDs = Set(layout.hiddenIDs)
        hiddenAppOrderIDs = layout.hiddenIDs
        folders = (try? LaunchpadPreferenceStore.decodeFolders(layout.foldersData)) ?? []
    }

    private func cancelActiveDrag() {
        isDraggingFolderApp = false
        isFolderRemovalTargeted = false
        dragGeneration += 1
    }

    private func reconcileLaunchpadItems(persist: Bool = true) {
        let result = LaunchpadLayoutReconciler.reconcile(
            apps: knownApps(),
            folders: folders,
            order: itemOrderIDs,
            hidden: hiddenAppIDs
        )
        folders = result.folders
        itemOrderIDs = result.order
        if persist {
            persistLayout()
        }
        rebuildLaunchpadItems()
    }

    private func rebuildLaunchpadItems() {
        let folderByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        launchpadItems = itemOrderIDs.compactMap { id in
            if let folder = folderByID[id] { return .folder(folder) }
            guard let app = appsByID[id] else { return nil }
            return .app(app)
        }
        if !apps.isEmpty { reconcileFreePlacementSlots() }
    }

    private func persistLayout() {
        // An empty catalog is the first-scan window, not a real layout. Persisting
        // a reconcile of `apps = []` would write an empty grid over a live import.
        guard !apps.isEmpty else { return }
        guard let foldersData = try? LaunchpadPreferenceStore.encodeFolders(folders) else { return }
        let orderedHidden = hiddenAppOrderIDs.filter { hiddenAppIDs.contains($0) }
        let remainingHidden = hiddenAppIDs.subtracting(orderedHidden).sorted()
        let finalHidden = orderedHidden + remainingHidden
        LaunchpadPreferenceStore.writeLayout(
            domain: Self.preferenceDomain,
            LaunchpadPersistedLayout(
                itemOrder: itemOrderIDs,
                foldersData: foldersData,
                hiddenIDs: finalHidden
            )
        )
    }

    private func persistFolders() {
        persistLayout()
    }

    private func persistItemOrder() {
        persistLayout()
    }

    /// Materialize one automatic layout away from the main actor. The generation
    /// check makes cancellation race-safe when catalog metadata changes while a
    /// localized comparison sort is still running.
    private func scheduleAutoLayoutIfNeeded(_ kind: LaunchpadAutoLayoutKind) {
        guard autoLayoutItemsByKind[kind] == nil || deferredAutoLayoutKinds.contains(kind),
              autoLayoutTasks[kind] == nil,
              !apps.isEmpty else { return }
        if kind == .iconColor,
           apps.contains(where: { !hiddenAppIDs.contains($0.id) && iconColorByAppID[$0.id] == nil }) {
            ensureIconColors()
            return
        }

        let generation = autoLayoutGeneration[kind, default: 0]
        let catalog = apps
        let hidden = hiddenAppIDs
        let launchDates = recentLaunchDates
        let colors = iconColorByAppID
        autoLayoutTasks[kind] = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () -> [String]? in
                guard !Task.isCancelled else { return nil }
                let visible = catalog.filter { !hidden.contains($0.id) }
                guard !Task.isCancelled else { return nil }
                let sortable = visible.map { app in
                    let lastUsedAt: Date?
                    switch (launchDates[app.id], app.lastUsedAt) {
                    case let (recorded?, spotlight?): lastUsedAt = max(recorded, spotlight)
                    case let (recorded?, nil): lastUsedAt = recorded
                    case let (nil, spotlight?): lastUsedAt = spotlight
                    case (nil, nil): lastUsedAt = nil
                    }
                    return LaunchpadAutoLayoutApp(
                        id: app.id,
                        name: app.name,
                        path: app.url.path,
                        lastUsedAt: lastUsedAt,
                        installedAt: app.installedAt,
                        color: colors[app.id]
                    )
                }
                guard !Task.isCancelled else { return nil }
                let ids = LaunchpadAutoLayoutSorter.sortedIDs(
                    sortable,
                    kind: kind,
                    cancellationCheck: { Task.isCancelled }
                )
                return Task.isCancelled ? nil : ids
            }
            let sortedIDs = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, !Task.isCancelled, let sortedIDs else { return }
            guard self.autoLayoutGeneration[kind, default: 0] == generation else { return }
            self.autoLayoutTasks[kind] = nil
            self.deferredAutoLayoutKinds.remove(kind)
            let currentByID = Dictionary(uniqueKeysWithValues: self.apps.map { ($0.id, $0) })
            self.autoLayoutItemsByKind[kind] = sortedIDs.compactMap { id in
                currentByID[id].map(LaunchpadItem.app)
            }
            if self.layoutMode == .auto(kind), self.isPresented {
                // The cache itself is intentionally not @Published: send one
                // invalidation only when the complete replacement is ready.
                self.objectWillChange.send()
                // The grid is rendered by MTKView rather than SwiftUI. Wake it
                // at the same time so the newly sorted order is visible now,
                // without waiting for an unrelated input or display event.
                NotificationCenter.default.post(name: .qlaunchpadStoreChanged, object: nil)
            }
        }
    }

    private func invalidateAutoLayouts(
        _ kinds: Set<LaunchpadAutoLayoutKind>,
        keepStaleCache: Bool = false,
        scheduleCurrent: Bool = true
    ) {
        for kind in kinds {
            autoLayoutGeneration[kind, default: 0] &+= 1
            autoLayoutTasks.removeValue(forKey: kind)?.cancel()
            if keepStaleCache {
                deferredAutoLayoutKinds.insert(kind)
            } else {
                autoLayoutItemsByKind.removeValue(forKey: kind)
                deferredAutoLayoutKinds.remove(kind)
            }
        }
        if scheduleCurrent,
           case .auto(let currentKind) = layoutMode,
           kinds.contains(currentKind) {
            scheduleAutoLayoutIfNeeded(currentKind)
        }
    }

    /// Determine which ordering keys changed. Metadata that only affects search
    /// still refreshes cached AppInfo payloads but performs no automatic sort.
    private func autoLayoutsAffectedByCatalogChange(
        from previous: [AppInfo],
        to current: [AppInfo]
    ) -> Set<LaunchpadAutoLayoutKind> {
        let previousByID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        let currentByID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        guard Set(previousByID.keys) == Set(currentByID.keys) else {
            return Set(LaunchpadAutoLayoutKind.allCases)
        }

        var affected: Set<LaunchpadAutoLayoutKind> = []
        for (id, app) in currentByID {
            guard let old = previousByID[id] else {
                return Set(LaunchpadAutoLayoutKind.allCases)
            }
            // Every mode falls back to name/path for deterministic ties.
            if old.name != app.name || old.url.path != app.url.path {
                return Set(LaunchpadAutoLayoutKind.allCases)
            }
            if old.lastUsedAt != app.lastUsedAt {
                affected.insert(.recentlyUsed)
            }
            if old.installedAt != app.installedAt {
                affected.formUnion([.installDateAscending, .installDateDescending])
            }
        }
        return affected
    }

    /// Preserve every cached order while replacing its AppInfo payload with the
    /// newest scan result. This is O(n) and performs no comparisons or sorting.
    private func rebindAutoLayoutItemsToCurrentCatalog() {
        var reboundByKind: [LaunchpadAutoLayoutKind: [LaunchpadItem]] = [:]
        reboundByKind.reserveCapacity(autoLayoutItemsByKind.count)
        for (kind, items) in autoLayoutItemsByKind {
            let rebound = items.compactMap { item -> LaunchpadItem? in
                guard let app = appsByID[item.id] else { return nil }
                return .app(app)
            }
            reboundByKind[kind] = rebound
        }
        autoLayoutItemsByKind = reboundByKind
    }

    private func rebuildAutoLayoutFallbackItems() {
        autoLayoutFallbackItems = apps
            .filter { !hiddenAppIDs.contains($0.id) }
            .map(LaunchpadItem.app)
    }

    private func invalidateAllAutoLayouts() {
        // Materialize the unsorted placeholder once as part of the mutation;
        // getters remain allocation-free while the detached sort is pending.
        rebuildAutoLayoutFallbackItems()
        invalidateAutoLayouts(Set(LaunchpadAutoLayoutKind.allCases))
    }

    private func persistLayoutMode() {
        UserDefaults.standard.set(layoutMode.storageValue, forKey: LaunchpadPersistence.layoutModeKey)
    }

    private func persistRecentLaunches() {
        let payload = recentLaunchDates.mapValues(\.timeIntervalSince1970)
        UserDefaults.standard.set(payload, forKey: LaunchpadPersistence.recentLaunchDatesKey)
    }

    private func ensureIconColors() {
        guard iconColorTask == nil else { return }
        let missing = apps.filter { !hiddenAppIDs.contains($0.id) && iconColorByAppID[$0.id] == nil }
        guard !missing.isEmpty else { return }
        let snapshot = missing.map { (id: $0.id, url: $0.url) }
        iconColorTask = Task { [weak self] in
            let samples = await Task.detached(priority: .userInitiated) {
                snapshot.map { item in
                    (item.id, IconColorAnalyzer.sample(url: item.url))
                }
            }.value
            guard let self else { return }
            self.iconColorTask = nil
            for (id, color) in samples {
                self.iconColorByAppID[id] = color
            }
            self.invalidateAutoLayouts([.iconColor])
        }
    }

    private var layoutProfilesDirectory: URL {
        LaunchpadLayoutProfileStore.layoutsDirectory(domain: Self.preferenceDomain)
    }

    private func snapshotActiveLayoutProfile() throws {
        try LaunchpadLayoutProfileStore.writeDocument(
            exportLayout(),
            in: layoutProfilesDirectory,
            profileID: activeLayoutProfileID
        )
    }

    private func persistLayoutProfileIndex() throws {
        try LaunchpadLayoutProfileStore.saveIndex(
            LaunchpadLayoutProfileIndex(
                activeID: activeLayoutProfileID,
                profiles: layoutProfiles
            ),
            in: layoutProfilesDirectory
        )
    }

}
