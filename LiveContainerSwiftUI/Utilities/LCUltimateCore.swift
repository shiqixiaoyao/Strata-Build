//
//  LCUltimateCore.swift
//  LiveContainerSwiftUI
//
//  Core infrastructure for LiveContainer 3.8.14 Ultimate:
//  - Edition feature flags (Performance / Ultimate / Ultimate-Debug)
//  - Pairing file management & structural validation (zero secret logging)
//  - Real host diagnostics & sanitized report exporter
//  - Safe pre-launch launcher resource cleanup (never alters game quality/FPS)
//  - Event-driven LocalDevVPN detection & instant resume coordinator (zero fixed waits)
//

import Darwin
import Foundation
import SwiftUI
import UIKit

// MARK: - Built-in Theme & ModHub Modules Manager (Zero-Flash Frame-0 Native Host)

enum LCBuiltInModulesManager {
    static let hostManagedKey = "LCUltimateBuiltInHostManaged"
    static let animeThemeEnabledKey = "LCUltimateBuiltInAnimeThemeEnabled"
    static let modHubEnabledKey = "LCUltimateBuiltInModHubEnabled"
    static let themeModeDidChangeNotification = Notification.Name("LCUltimateBuiltInThemeModeDidChange")
    static let modHubDidChangeNotification = Notification.Name("LCUltimateBuiltInModHubDidChange")

    static var animeThemeDylibURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Frameworks/LCAnimeTheme.dylib")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static var modHubDylibURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Frameworks/LCModHub.dylib")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static var isAnimeThemeBundled: Bool { animeThemeDylibURL != nil }
    static var isModHubBundled: Bool { modHubDylibURL != nil }
    static var hasAnyBuiltInModule: Bool { isAnimeThemeBundled || isModHubBundled }

    static var isAnimeThemeLoaded: Bool {
        NSClassFromString("LCATLauncherViewController") != nil
    }

    static var isModHubLoaded: Bool {
        NSClassFromString("LCMHHubViewController") != nil
    }

    static var isAnimeThemeEnabled: Bool {
        get {
            guard isAnimeThemeBundled else { return false }
            let ud = UserDefaults.standard
            if ud.object(forKey: animeThemeEnabledKey) == nil { return true }
            return ud.bool(forKey: animeThemeEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: animeThemeEnabledKey)
            if newValue {
                loadAnimeThemeIfNeeded()
            }
            NotificationCenter.default.post(name: Notification.Name("com.lcanimetheme.settingsDidChange"), object: nil)
            NotificationCenter.default.post(name: themeModeDidChangeNotification, object: nil)
        }
    }

    static var isModHubEnabled: Bool {
        get {
            guard isModHubBundled else { return false }
            let ud = UserDefaults.standard
            if ud.object(forKey: modHubEnabledKey) == nil { return true }
            return ud.bool(forKey: modHubEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: modHubEnabledKey)
            if newValue {
                loadModHubIfNeeded()
            }
            NotificationCenter.default.post(name: modHubDidChangeNotification, object: nil)
        }
    }

    /// Synchronously loads bundled modules inside LiveContainerSwiftUIApp.init() BEFORE Frame 0 is rendered.
    static func bootstrapIfBundled() {
        guard hasAnyBuiltInModule else { return }
        let ud = UserDefaults.standard
        if isAnimeThemeBundled {
            ud.set(true, forKey: hostManagedKey)
            if ud.object(forKey: animeThemeEnabledKey) == nil {
                ud.set(true, forKey: animeThemeEnabledKey)
            }
            if isAnimeThemeEnabled {
                loadAnimeThemeIfNeeded()
            }
        }
        if isModHubBundled {
            if ud.object(forKey: modHubEnabledKey) == nil {
                ud.set(true, forKey: modHubEnabledKey)
            }
            if isModHubEnabled {
                loadModHubIfNeeded()
            }
        }
    }

    @discardableResult
    static func loadAnimeThemeIfNeeded() -> Bool {
        if isAnimeThemeLoaded { return true }
        guard let url = animeThemeDylibURL else { return false }
        let handle = dlopen(url.path, RTLD_NOW | RTLD_GLOBAL)
        if handle == nil, let err = dlerror() {
            NSLog("[LCUltimate] Failed to dlopen LCAnimeTheme.dylib: %s", err)
            return false
        }
        return isAnimeThemeLoaded
    }

    @discardableResult
    static func loadModHubIfNeeded() -> Bool {
        if isModHubLoaded { return true }
        guard let url = modHubDylibURL else { return false }
        let handle = dlopen(url.path, RTLD_NOW | RTLD_GLOBAL)
        if handle == nil, let err = dlerror() {
            NSLog("[LCUltimate] Failed to dlopen LCModHub.dylib: %s", err)
            return false
        }
        return isModHubLoaded
    }
}

enum LCEditionInfo {
#if LC_ENABLE_BUILTIN_STIKJIT
    static let hasBuiltInStikJIT = true
    static let stikJITVersion = "2.0.1"
#else
    static let hasBuiltInStikJIT = false
    static let stikJITVersion = "not bundled"
#endif

#if LC_ULTIMATE_DEBUG
    static let isDebugEdition = true
    static let editionName = "3.10.9 Debug"
#elseif LC_ENABLE_BUILTIN_STIKJIT
    static let isDebugEdition = false
    static let editionName = "3.10.9"
#else
    static let isDebugEdition = false
    static let editionName = "3.10.9"
#endif

    static var defaultJITEnabler: JITEnablerType {
        .StikJITHeadless
    }

    static func ensureDefaultJITEnablerConfigured() {
        let defaults = LCUtils.appGroupUserDefault
        if defaults.object(forKey: "LCJITEnablerType") == nil {
            defaults.set(defaultJITEnabler.rawValue, forKey: "LCJITEnablerType")
        }
        // The embedded StikDebug app is gone; fold its stored selection back onto the
        // built-in engine so existing installs keep working.
        let cur = defaults.integer(forKey: "LCJITEnablerType")
        if cur == JITEnablerType.StikDebugBuiltIn.rawValue {
            defaults.set(JITEnablerType.StikJITHeadless.rawValue, forKey: "LCJITEnablerType")
        }
    }
}

// MARK: - Pairing File Management (Local Only, Zero Credential Logging)

enum LCPairingFileKind: String {
    case remotePairing = "RemotePairing"
    case dual = "Dual (RemotePairing + Lockdown)"
    case lockdown = "Lockdown (legacy)"
    case unknown = "Unknown"
}

struct LCPairingFileStatus {
    let exists: Bool
    let isValidPlist: Bool
    let hasExpectedKeys: Bool
    let kind: LCPairingFileKind
    let sourceLabel: String
    let activeURL: URL?
    let sideStorePairingExists: Bool
    let sideStorePreferredURL: URL?

    var isReadyForBuiltInStikJIT: Bool {
        exists && isValidPlist && (kind == .remotePairing || kind == .dual)
    }

    var summaryText: String {
        guard exists else { return "No pairing file" }
        if !isValidPlist { return "Corrupted (not a valid plist)" }
        switch kind {
        case .remotePairing:
            return "Ready · RemotePairing (\(sourceLabel))"
        case .dual:
            return "Ready · Dual format (\(sourceLabel))"
        case .lockdown:
            return "Legacy Lockdown file (the built-in engine needs RemotePairing)"
        case .unknown:
            return "Unexpected format (missing RemotePairing or certificate keys)"
        }
    }
}

enum LCPairingFileManager {
    static var stikJITDir: URL {
        LCPath.docPath.appendingPathComponent("StikJIT", isDirectory: true)
    }

    static var stikJITPairingURL: URL {
        stikJITDir.appendingPathComponent("pairingFile.plist")
    }

    static var sideStoreDocsDir: URL {
        LCPath.docPath.appendingPathComponent("SideStore/Documents", isDirectory: true)
    }

    static var sideStoreRemoteRPURL: URL {
        sideStoreDocsDir.appendingPathComponent("PairingFile_RemoteRP.plist")
    }

    static var sideStorePairingURL: URL {
        sideStoreDocsDir.appendingPathComponent("ALTPairingFile.mobiledevicepairing")
    }

    static var sideStoreLockdownURL: URL {
        sideStoreDocsDir.appendingPathComponent("PairingFile_Lockdown.plist")
    }

    static var ddiCacheDir: URL {
        sideStoreDocsDir.appendingPathComponent("DMG", isDirectory: true)
    }

    private static func classify(plistDict dict: [String: Any]) -> (kind: LCPairingFileKind, validKeys: Bool) {
        let keys = Set(dict.keys)
        let isRP = keys.contains("private_key") && keys.contains("public_key") && keys.contains("identifier")
        let hasLockdownCerts = keys.contains("HostCertificate") || keys.contains("DeviceCertificate") || keys.contains("RootCertificate")
        let hasLockdownID = keys.contains("HostID") || keys.contains("UDID") || keys.contains("SystemBUID")
        let isLockdown = hasLockdownCerts && hasLockdownID

        if isRP && isLockdown {
            return (.dual, true)
        }
        if isRP {
            return (.remotePairing, true)
        }
        if isLockdown {
            return (.lockdown, true)
        }
        return (.unknown, false)
    }

    private static func allSideStoreCandidates() -> [(url: URL, label: String)] {
        let fm = FileManager.default
        var list: [(URL, String)] = [
            (sideStoreRemoteRPURL, "SideStore (RemoteRP)"),
            (sideStorePairingURL, "SideStore (ALTPairingFile)"),
            (sideStoreLockdownURL, "SideStore (Lockdown)"),
        ]
        if let items = try? fm.contentsOfDirectory(atPath: sideStoreDocsDir.path) {
            for name in items.sorted() {
                if name.hasSuffix("_RPPairing.plist") || name.hasSuffix(".mobiledevicepairing") {
                    let url = sideStoreDocsDir.appendingPathComponent(name)
                    if !list.contains(where: { $0.0.path == url.path }) {
                        list.append((url, "SideStore (\(name))"))
                    }
                }
            }
        }
        return list.filter { fm.fileExists(atPath: $0.0.path) }
    }

    private static func inspectSingle(url: URL, label: String) -> (isValidPlist: Bool, kind: LCPairingFileKind, validKeys: Bool) {
        guard let data = try? Data(contentsOf: url), !data.isEmpty,
              let plistObj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plistObj as? [String: Any] else {
            return (false, .unknown, false)
        }
        let classified = classify(plistDict: dict)
        return (true, classified.kind, classified.validKeys)
    }

    static func inspectStatus() -> LCPairingFileStatus {
        let fm = FileManager.default
        let ssCandidates = allSideStoreCandidates()

        // Pick best SideStore candidate (preferring RemotePairing over Lockdown)
        var bestSS: (url: URL, label: String, validPlist: Bool, kind: LCPairingFileKind, validKeys: Bool)? = nil
        for item in ssCandidates {
            let res = inspectSingle(url: item.url, label: item.label)
            if res.kind == .remotePairing || res.kind == .dual {
                bestSS = (item.url, item.label, res.isValidPlist, res.kind, res.validKeys)
                break
            }
            if bestSS == nil {
                bestSS = (item.url, item.label, res.isValidPlist, res.kind, res.validKeys)
            }
        }

        var orderedCandidates: [(url: URL, label: String)] = []
        if fm.fileExists(atPath: stikJITPairingURL.path) {
            orderedCandidates.append((stikJITPairingURL, "Documents/StikJIT/pairingFile.plist"))
        }
        orderedCandidates.append(contentsOf: ssCandidates)

        guard !orderedCandidates.isEmpty else {
            return LCPairingFileStatus(
                exists: false,
                isValidPlist: false,
                hasExpectedKeys: false,
                kind: .unknown,
                sourceLabel: "none",
                activeURL: nil,
                sideStorePairingExists: bestSS != nil,
                sideStorePreferredURL: bestSS?.url
            )
        }

        // Strongly prefer any valid RemotePairing / dual file across StikJIT & SideStore locations
        var fallback: (url: URL, label: String, validPlist: Bool, kind: LCPairingFileKind, validKeys: Bool)? = nil
        for item in orderedCandidates {
            let res = inspectSingle(url: item.url, label: item.label)
            if res.isValidPlist && (res.kind == .remotePairing || res.kind == .dual) {
                return LCPairingFileStatus(
                    exists: true,
                    isValidPlist: true,
                    hasExpectedKeys: true,
                    kind: res.kind,
                    sourceLabel: item.label,
                    activeURL: item.url,
                    sideStorePairingExists: bestSS != nil,
                    sideStorePreferredURL: bestSS?.url
                )
            }
            if fallback == nil {
                fallback = (item.url, item.label, res.isValidPlist, res.kind, res.validKeys)
            }
        }

        let chosen = fallback!
        return LCPairingFileStatus(
            exists: true,
            isValidPlist: chosen.validPlist,
            hasExpectedKeys: chosen.validKeys,
            kind: chosen.kind,
            sourceLabel: chosen.label,
            activeURL: chosen.url,
            sideStorePairingExists: bestSS != nil,
            sideStorePreferredURL: bestSS?.url
        )
    }

    @discardableResult
    static func savePairingData(_ data: Data, alsoSyncToSideStore: Bool = false) throws -> LCPairingFileKind {
        guard !data.isEmpty,
              let plistObj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plistObj as? [String: Any] else {
            throw NSError(
                domain: "LCPairingFileManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The selected file is not a valid pairing plist (.plist / .mobiledevicepairing)."]
            )
        }
        let classified = classify(plistDict: dict)
        guard classified.validKeys else {
            throw NSError(
                domain: "LCPairingFileManager",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "The pairing file is missing required fields (RemotePairing private_key/public_key/identifier, or Lockdown certificate fields)."]
            )
        }
        let fm = FileManager.default
        try fm.createDirectory(at: stikJITDir, withIntermediateDirectories: true)
        try data.write(to: stikJITPairingURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

        if alsoSyncToSideStore && (classified.kind == .remotePairing || classified.kind == .dual) {
            try fm.createDirectory(at: sideStoreDocsDir, withIntermediateDirectories: true)
            try data.write(to: sideStoreRemoteRPURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        invalidateReadinessCache()
        return classified.kind
    }

    @discardableResult
    static func importPairingFile(from pickedURL: URL) throws -> LCPairingFileKind {
        let accessed = pickedURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { pickedURL.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: pickedURL)
        return try savePairingData(data, alsoSyncToSideStore: false)
    }

    @discardableResult
    static func copyFromBuiltInSideStore() throws -> LCPairingFileKind {
        let status = inspectStatus()
        guard let srcURL = status.sideStorePreferredURL,
              FileManager.default.fileExists(atPath: srcURL.path) else {
            throw NSError(
                domain: "LCPairingFileManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "No SideStore pairing file found. Place a RemotePairing file in Documents/StikJIT first."]
            )
        }
        let data = try Data(contentsOf: srcURL)
        return try savePairingData(data, alsoSyncToSideStore: false)
    }

    static func removeStikJITPairingFile() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: stikJITPairingURL.path) {
            try fm.removeItem(at: stikJITPairingURL)
        }
        invalidateReadinessCache()
    }

    static func invalidateReadinessCache() {
        LCUtils.appGroupUserDefault.removeObject(forKey: "LCUltimateLastJITDiagnostic")
    }
}

// MARK: - Safe Launcher Resource Optimizer (Never Alters Guest Quality / Resolution / FPS)

enum LCPerformanceOptimizer {
    private static let autoReleaseKey = "LCUltimateAutoReleaseBeforeLaunch"

    static var isAutoReleaseBeforeLaunchEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoReleaseKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: autoReleaseKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoReleaseKey)
        }
    }

    /// Safely releases launcher-only in-memory caches immediately before handing off to a guest app.
    /// Does not modify guest game rendering, resolution, textures, FPS, or user-enabled tweaks.
    @discardableResult
    static func releaseLauncherResources(clearTemporaryFiles: Bool = false) -> (beforeBytes: UInt64, afterBytes: UInt64) {
        let before = currentFootprintBytes()

        // 1. Release shared in-memory URLCache responses (keeps persistent containers intact)
        URLCache.shared.memoryCapacity = 0
        URLCache.shared.removeAllCachedResponses()
        URLCache.shared.memoryCapacity = 4 * 1024 * 1024

        // 2. Release decoded UIImage icon bitmaps cached by launcher app list models
        // Hot pre-launch path only frees RAM bitmaps (zero disk I/O); manual cleanup also purges disk icon caches.
        let model = DataManager.shared.model
        for app in model.apps {
            if clearTemporaryFiles {
                app.appInfo.clearIconCache()
            } else {
                app.appInfo.cachedIcon = nil
                app.appInfo.cachedIconDark = nil
            }
        }
        for app in model.hiddenApps {
            if clearTemporaryFiles {
                app.appInfo.clearIconCache()
            } else {
                app.appInfo.cachedIcon = nil
                app.appInfo.cachedIconDark = nil
            }
        }

        // 3. Optionally clear orphaned files inside launcher tmp/ (never touches Documents/Applications/Data/Tweaks/SideStore/StikJIT)
        if clearTemporaryFiles {
            let fm = FileManager.default
            let tmpDir = fm.temporaryDirectory
            if let items = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
                for url in items {
                    // Preserve Inbox symlinks and active lock files
                    if url.lastPathComponent.hasSuffix("-Inbox") { continue }
                    try? fm.removeItem(at: url)
                }
            }
        }

        let after = currentFootprintBytes()
#if LC_ULTIMATE_DEBUG
        NSLog("[LCUltimate] releaseLauncherResources footprint: %llu -> %llu bytes", before, after)
#endif
        return (before, after)
    }

    static func prepareForGuestLaunchIfEnabled() {
        guard isAutoReleaseBeforeLaunchEnabled else { return }
        releaseLauncherResources(clearTemporaryFiles: false)
    }

    static func currentFootprintBytes() -> UInt64 {
        let dict = NSExtension.inspectHostEntitlementsAndMemory() as? [String: Any]
        return (dict?["footprintBytes"] as? NSNumber)?.uint64Value ?? 0
    }

    /// Normalizes a per-game JIT script setting into Base64 script data suitable for external
    /// StikDebug / StosDebug URL schemes, while letting Built-in StikJIT/StikDebug use native script paths.
    static func externalJITScriptData(from raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty, trimmed != "auto" else {
            return nil
        }
        if trimmed == "/Frameworks/StikJIT.framework/universal.js" || trimmed == "universal.js" || trimmed == "universal" {
            return LCUtils.base64EncodedUniversalJITScript()
        }
        let bundledMap: [String: String] = [
            "/Frameworks/StikJIT.framework/legacy.js": "Frameworks/StikJIT.framework/legacy.js",
            "legacy.js": "Frameworks/StikJIT.framework/legacy.js",
            "legacy": "Frameworks/StikJIT.framework/legacy.js",
            "/Geode.js": "Geode.js",
            "Geode.js": "Geode.js",
            "Geode": "Geode.js",
            "/maciOS.js": "maciOS.js",
            "maciOS.js": "maciOS.js",
            "maciOS": "maciOS.js",
        ]
        if let relPath = bundledMap[trimmed] {
            let fileURL = Bundle.main.bundleURL.appendingPathComponent(relPath)
            if let data = try? Data(contentsOf: fileURL), !data.isEmpty {
                return data.base64EncodedString()
            }
            return nil
        }
        return trimmed
    }
}

// MARK: - Loopback-First Policy & Event-Driven LocalDevVPN Fallback Coordinator (Zero Fixed Delays)

enum LCLoopbackPolicy: Int, CaseIterable, Identifiable {
    case autoLoopbackFirst = 0
    case proxyLoopbackOnly = 1
    case localDevVPNOnly = 2

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .autoLoopbackFirst:
            return "Automatic: loopback first, LocalDevVPN fallback (recommended)"
        case .proxyLoopbackOnly:
            return "Proxy loopback only (never switches LocalDevVPN)"
        case .localDevVPNOnly:
            return "LocalDevVPN only (classic mode)"
        }
    }

    var shortName: String {
        switch self {
        case .autoLoopbackFirst: return "loopback first + LocalDevVPN fallback"
        case .proxyLoopbackOnly: return "proxy loopback only"
        case .localDevVPNOnly: return "LocalDevVPN only"
        }
    }

    static let storageKey = "LCUltimateLoopbackPolicy"
    static let sideStoreAutoCheckKey = "LCUltimateSideStoreAutoCheckLoopback"

    static var current: LCLoopbackPolicy {
        get {
            let defaults = LCUtils.appGroupUserDefault
            guard defaults.object(forKey: storageKey) != nil else {
                return .autoLoopbackFirst
            }
            return LCLoopbackPolicy(rawValue: defaults.integer(forKey: storageKey)) ?? .autoLoopbackFirst
        }
        set {
            LCUtils.appGroupUserDefault.set(newValue.rawValue, forKey: storageKey)
        }
    }

    static var isSideStoreAutoCheckEnabled: Bool {
        get {
            let defaults = LCUtils.appGroupUserDefault
            if defaults.object(forKey: sideStoreAutoCheckKey) == nil {
                return true
            }
            return defaults.bool(forKey: sideStoreAutoCheckKey)
        }
        set {
            LCUtils.appGroupUserDefault.set(newValue, forKey: sideStoreAutoCheckKey)
        }
    }
}

struct LCLoopbackProbeResult {
    let isReachable: Bool
    let udpOK: Bool
    let tcpLockdownOK: Bool
    let source: String // "localdevvpn" | "proxy_loopback" | "other_vpn_no_loopback" | "none"
    let interfaceName: String
    let localIP: String
    let anyUtunActive: Bool

    var isProxyLoopback: Bool {
        isReachable && source == "proxy_loopback"
    }

    var isLocalDevVPN: Bool {
        isReachable && source == "localdevvpn"
    }

    var protocolSummary: String {
        if udpOK && tcpLockdownOK { return "UDP + TCP lockdownd reachable" }
        if tcpLockdownOK { return "TCP lockdownd reachable" }
        if udpOK { return "UDP loopback reachable" }
        return "UDP / TCP unreachable"
    }

    var summaryText: String {
        let ifacePart = interfaceName.isEmpty ? "" : interfaceName
        let ipPart: String
        if !ifacePart.isEmpty && !localIP.isEmpty {
            ipPart = "\(ifacePart) / \(localIP)"
        } else {
            ipPart = !ifacePart.isEmpty ? ifacePart : localIP
        }

        switch source {
        case "proxy_loopback":
            return ipPart.isEmpty ? "proxy loopback up (\(protocolSummary))" : "proxy loopback up (\(ipPart), \(protocolSummary))"
        case "localdevvpn":
            return ipPart.isEmpty ? "LocalDevVPN connected (\(protocolSummary))" : "LocalDevVPN connected (\(ipPart), \(protocolSummary))"
        case "other_vpn_no_loopback":
            return ipPart.isEmpty ? "proxy/VPN present but 10.7.0.1 loopback is down" : "proxy/VPN present (\(ipPart)) but 10.7.0.1 loopback is down"
        default:
            return "no 10.7.0.1 loopback detected"
        }
    }

    static func from(vpnDict: [String: Any]) -> LCLoopbackProbeResult {
        let reachable = (vpnDict["loopbackVerified"] as? Bool) ?? (vpnDict["localDevVPNActive"] as? Bool) ?? false
        let udpOK = (vpnDict["udpLoopbackVerified"] as? Bool) ?? false
        let tcpOK = (vpnDict["tcpLockdownVerified"] as? Bool) ?? false
        let source = (vpnDict["loopbackSource"] as? String) ?? (reachable ? "localdevvpn" : "none")
        let iface = (vpnDict["interfaceName"] as? String) ?? ""
        let routeIP = (vpnDict["routeLocalIP"] as? String) ?? ""
        let matchedIP = (vpnDict["matchedLocalIP"] as? String) ?? ""
        let anyUtun = (vpnDict["anyUtunActive"] as? Bool) ?? false
        return LCLoopbackProbeResult(
            isReachable: reachable,
            udpOK: udpOK,
            tcpLockdownOK: tcpOK,
            source: source,
            interfaceName: iface,
            localIP: routeIP.isEmpty ? matchedIP : routeIP,
            anyUtunActive: anyUtun
        )
    }
}

@MainActor
final class LCLocalDevVPNCoordinator: ObservableObject {
    static let shared = LCLocalDevVPNCoordinator()

    @Published var pendingClassicMode: UInt?
    @Published var pendingSideStoreURL: String?
    @Published var pendingResumeMessage: String?

    var isLocalDevVPNInstalled: Bool {
        guard let url = URL(string: "localdevvpn://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    var isStikDebugInstalled: Bool {
        let candidates = ["stikdebug://", "stikjit://"]
        return candidates.contains { s in
            guard let u = URL(string: s) else { return false }
            return UIApplication.shared.canOpenURL(u)
        }
    }

    nonisolated static func probeLoopbackAsync() async -> LCLoopbackProbeResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let info = NSExtension.inspectHostEntitlementsAndMemory() as? [String: Any]
                let vpn = (info?["vpn"] as? [String: Any]) ?? [:]
                continuation.resume(returning: LCLoopbackProbeResult.from(vpnDict: vpn))
            }
        }
    }

    nonisolated static func checkTunnelActiveAsync() async -> Bool {
        let probe = await probeLoopbackAsync()
        return probe.isReachable
    }

    func isLocalDevVPNTunnelActive() -> Bool {
        let info = NSExtension.inspectHostEntitlementsAndMemory() as? [String: Any]
        let vpn = (info?["vpn"] as? [String: Any]) ?? [:]
        return LCLoopbackProbeResult.from(vpnDict: vpn).isReachable
    }

    func clearPendingLaunch() {
        pendingClassicMode = nil
        pendingSideStoreURL = nil
        pendingResumeMessage = nil
    }

    /// Invokes LocalDevVPN's official URL scheme with callback back to LiveContainer (for JIT game launch).
    /// Does not add any fixed sleep; resumes immediately when iOS returns control to LiveContainer.
    func requestConnectLocalDevVPN(resumeClassicMode: UInt? = nil) -> Bool {
        let scheme = LCUtils.appUrlScheme() ?? "livecontainer"
        guard let url = URL(string: "localdevvpn://enable?scheme=\(scheme)") else {
            return false
        }
        guard UIApplication.shared.canOpenURL(url) else {
            return false
        }
        pendingSideStoreURL = nil
        if let resumeClassicMode {
            pendingClassicMode = resumeClassicMode
            pendingResumeMessage = "Waiting for LocalDevVPN, launching as soon as the tunnel is up..."
        }
        UIApplication.shared.open(url)
        return true
    }

    /// Invokes LocalDevVPN as fallback before launching Built-in SideStore (e.g. one-tap refreshAll).
    /// Immediately opens Built-in SideStore once LocalDevVPN redirects back to LiveContainer.
    func requestConnectLocalDevVPN(resumeSideStoreURL: String) -> Bool {
        let scheme = LCUtils.appUrlScheme() ?? "livecontainer"
        guard let url = URL(string: "localdevvpn://enable?scheme=\(scheme)") else {
            return false
        }
        guard UIApplication.shared.canOpenURL(url) else {
            return false
        }
        pendingClassicMode = nil
        pendingSideStoreURL = resumeSideStoreURL
        pendingResumeMessage = resumeSideStoreURL.isEmpty
            ? "Waiting for LocalDevVPN before opening SideStore..."
            : "Waiting for LocalDevVPN, then SideStore refresh-all..."
        UIApplication.shared.open(url)
        return true
    }

    /// Called immediately on scene activation / callback URL; zero fixed delay.
    func resumePendingLaunchIfReady(requireActiveTunnel: Bool = false) {
        if let sideStoreURL = pendingSideStoreURL {
            if !requireActiveTunnel {
                clearPendingLaunch()
                LCUtils.openSideStore(urlStr: sideStoreURL.isEmpty ? nil : sideStoreURL)
                return
            }
            Task { @MainActor in
                let probe = await Self.probeLoopbackAsync()
                guard probe.isReachable, let url = self.pendingSideStoreURL else { return }
                self.clearPendingLaunch()
                LCUtils.openSideStore(urlStr: url.isEmpty ? nil : url)
            }
            return
        }

        guard let classicMode = pendingClassicMode else { return }
        if !requireActiveTunnel {
            clearPendingLaunch()
            LCPerformanceOptimizer.prepareForGuestLaunchIfEnabled()
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
            return
        }
        Task { @MainActor in
            let probe = await Self.probeLoopbackAsync()
            guard probe.isReachable, let mode = self.pendingClassicMode else { return }
            self.clearPendingLaunch()
            LCPerformanceOptimizer.prepareForGuestLaunchIfEnabled()
            LCSharedUtils.launchToGuestApp(withClassicMode: mode)
        }
    }
}
