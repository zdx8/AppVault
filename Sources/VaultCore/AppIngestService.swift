import Foundation
import AppKit

public struct DiscoveredDataCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let hostRelativePath: String
    public let vaultRelativePath: String
    public let sizeBytes: Int64
    public var selected: Bool

    public init(
        id: String = UUID().uuidString,
        label: String,
        hostRelativePath: String,
        vaultRelativePath: String,
        sizeBytes: Int64,
        selected: Bool = true
    ) {
        self.id = id
        self.label = label
        self.hostRelativePath = hostRelativePath
        self.vaultRelativePath = vaultRelativePath
        self.sizeBytes = sizeBytes
        self.selected = selected
    }
}

public struct AppInspectionResult: Equatable, Sendable {
    public let appURL: URL
    public let displayName: String
    public let bundleId: String
    public let version: String
    public let appSizeBytes: Int64
    public let isSystemProtected: Bool
    public let isSandboxed: Bool
    public let hasAppGroups: Bool
    public let supportsNativeDataDirFlag: Bool
    public let candidates: [DiscoveredDataCandidate]

    public var isEligibleForMove: Bool {
        !isSystemProtected && !isSandboxed
    }

    public var isEligibleForClone: Bool {
        !isSystemProtected
    }

    /// macOS 沙盒或 App Group 容器由内核按原签名固定映射到 ~/Library/Containers 或 Group Containers，会忽略 HOME 环境变量。
    public var hasSystemLockedContainer: Bool {
        (isSandboxed || hasAppGroups) && !supportsNativeDataDirFlag
    }
}

public enum AppIngestError: LocalizedError {
    case invalidAppBundle(String)
    case systemAppNotAllowed
    case sandboxedAppBlocked(String)
    case appCurrentlyRunning(String)
    case moveFailed(String)
    case unsafeAppIdentity(String)
    case pathOutsideAllowedRoot(String)
    case adminPathNotWhitelisted(String)
    case bundleIdentityMismatch(String)
    case restoreTargetOccupied(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAppBundle(let path):
            return "无效的 macOS .app 应用包：\(path)"
        case .systemAppNotAllowed:
            return "受 SIP 保护的系统内置应用不可移入保险箱。"
        case .sandboxedAppBlocked(let name):
            return "\(name) 为 Mac App Store 沙盒应用（com.apple.security.app-sandbox），MVP 阶段已阻止跨卷软链迁移以防数据异常。"
        case .appCurrentlyRunning(let name):
            return "\(name) 正在运行，请先完全退出后再执行移入或还原操作。"
        case .moveFailed(let reason):
            return "文件迁移失败：\(reason)"
        case .unsafeAppIdentity(let detail):
            return "应用标识不安全，已拒绝导入：\(detail)"
        case .pathOutsideAllowedRoot(let detail):
            return "路径安全校验失败：\(detail)"
        case .adminPathNotWhitelisted(let path):
            return "提权操作仅允许 /Applications 或 ~/Applications 下的真实 .app：\(path)"
        case .bundleIdentityMismatch(let detail):
            return "应用身份校验失败，已拒绝还原：\(detail)"
        case .restoreTargetOccupied(let detail):
            return "还原目标已被其他应用占用，已拒绝覆盖：\(detail)"
        }
    }
}

/// 负责解析目标 .app、检测 SIP 与沙盒权限、扫描 ~/Library 数据、迁入加密卷并注销 LaunchServices，以及一键还原。
public final class AppIngestService {
    private let engine: SparseBundleEngine
    private let homeDirectory: URL
    private let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    public init(
        engine: SparseBundleEngine = SparseBundleEngine(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.engine = engine
        self.homeDirectory = homeDirectory
    }

    /// 扫描目标 .app 信息、沙盒状态与 ~/Library 关联数据候选列表。
    public func inspectApp(at appURL: URL) throws -> AppInspectionResult {
        let normalizedURL = appURL.resolvingSymlinksInPath().standardizedFileURL
        guard normalizedURL.pathExtension.lowercased() == "app",
              let bundle = Bundle(url: normalizedURL),
              let rawBundleId = bundle.bundleIdentifier,
              !rawBundleId.isEmpty else {
            throw AppIngestError.invalidAppBundle(normalizedURL.path)
        }

        let rawDisplayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? normalizedURL.deletingPathExtension().lastPathComponent
        let displayName: String
        let bundleId: String
        do {
            displayName = try PathSafety.sanitizePathComponent(rawDisplayName, field: "displayName")
            bundleId = try PathSafety.sanitizeBundleId(rawBundleId)
        } catch {
            throw AppIngestError.unsafeAppIdentity(error.localizedDescription)
        }
        let version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"
        let isSystem = normalizedURL.path.hasPrefix("/System/")
        let entitlements = detectEntitlementFlags(at: normalizedURL)
        let nativeFlag = Self.supportsNativeDataDirIsolation(bundleId: bundleId, appURL: normalizedURL)
        let appSize = SparseBundleEngine.directorySize(at: normalizedURL)
        let candidates = discoverLibraryData(displayName: displayName, bundleId: bundleId)

        return AppInspectionResult(
            appURL: normalizedURL,
            displayName: displayName,
            bundleId: bundleId,
            version: version,
            appSizeBytes: appSize,
            isSystemProtected: isSystem,
            isSandboxed: entitlements.isSandboxed,
            hasAppGroups: entitlements.hasAppGroups,
            supportsNativeDataDirFlag: nativeFlag,
            candidates: candidates
        )
    }

    /// 判断应用是否支持原生命令行数据目录隔离（Telegram Desktop -workdir 或 Electron/Chromium --user-data-dir）。
    public static func supportsNativeDataDirIsolation(bundleId: String, appURL: URL) -> Bool {
        let lower = bundleId.lowercased()
        if lower == "org.telegram.desktop" || lower == "com.tdesktop.telegram" {
            return true
        }
        let chromiumBundlePrefixes = [
            "com.google.chrome",
            "com.microsoft.edgemac",
            "com.brave.browser",
            "com.vivaldi.vivaldi",
            "com.operasoftware.opera"
        ]
        if chromiumBundlePrefixes.contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        let frameworks = appURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        let fm = FileManager.default
        return fm.fileExists(atPath: frameworks.appendingPathComponent("Electron Framework.framework").path)
            || fm.fileExists(atPath: frameworks.appendingPathComponent("Chromium Embedded Framework.framework").path)
    }

    /// 通过 codesign 检测 com.apple.security.app-sandbox 与 com.apple.security.application-groups 权限标记。
    public func detectEntitlementFlags(at appURL: URL) -> (isSandboxed: Bool, hasAppGroups: Bool) {
        guard let result = try? engine.runProcess(
            "/usr/bin/codesign",
            arguments: ["-d", "--entitlements", ":-", appURL.path]
        ) else {
            return (false, false)
        }
        let combined = result.stdout + "\n" + result.stderr
        var sandboxed = false
        if let range = combined.range(of: "com.apple.security.app-sandbox") {
            let tail = combined[range.upperBound...].prefix(60)
            sandboxed = tail.contains("<true/>")
        }
        let hasGroups = combined.contains("com.apple.security.application-groups")
        return (sandboxed, hasGroups)
    }

    public func detectAppSandbox(at appURL: URL) -> Bool {
        detectEntitlementFlags(at: appURL).isSandboxed
    }

    /// 扫描 ~/Library 下与目标应用匹配的 Application Support / Preferences / Caches 目录。
    public func discoverLibraryData(displayName: String, bundleId: String) -> [DiscoveredDataCandidate] {
        let fm = FileManager.default
        let libraryRoot = homeDirectory.appendingPathComponent("Library", isDirectory: true)
        let safeBundle = bundleId.replacingOccurrences(of: "/", with: "_")
        var results: [DiscoveredDataCandidate] = []
        var seenHostPaths = Set<String>()

        let probeList: [(label: String, relPath: String, vaultSub: String)] = [
            ("App Support", "Library/Application Support/\(displayName)", "data/\(safeBundle)/AppSupport"),
            ("App Support", "Library/Application Support/\(bundleId)", "data/\(safeBundle)/AppSupportBundleId"),
            ("App Support", "Library/Application Support/\(displayName.lowercased())", "data/\(safeBundle)/AppSupportLower"),
            ("Preferences", "Library/Preferences/\(bundleId).plist", "data/\(safeBundle)/Preferences.plist"),
            ("Caches", "Library/Caches/\(bundleId)", "data/\(safeBundle)/Caches")
        ]

        for probe in probeList {
            let hostURL = homeDirectory.appendingPathComponent(probe.relPath)
            guard PathSafety.isStrictlyContained(hostURL, within: libraryRoot) else { continue }
            let canonical = hostURL.resolvingSymlinksInPath().standardizedFileURL.path
            let dedupKey = canonical.lowercased()
            guard !seenHostPaths.contains(dedupKey) else { continue }
            guard fm.fileExists(atPath: hostURL.path) else { continue }
            if let attrs = try? fm.attributesOfItem(atPath: hostURL.path),
               (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                continue
            }
            seenHostPaths.insert(dedupKey)
            let size = SparseBundleEngine.directorySize(at: hostURL)
            results.append(DiscoveredDataCandidate(
                label: probe.label,
                hostRelativePath: probe.relPath,
                vaultRelativePath: probe.vaultSub,
                sizeBytes: size,
                selected: true
            ))
        }
        return results
    }

    /// 宿主路径须在 ~/Library，卷内路径须在 mountPoint。
    private func assertLibraryAndVaultPaths(hostURL: URL, vaultURL: URL, mountPoint: URL) throws {
        let libraryRoot = homeDirectory.appendingPathComponent("Library", isDirectory: true)
        guard PathSafety.isStrictlyContained(hostURL, within: libraryRoot) else {
            throw AppIngestError.pathOutsideAllowedRoot("宿主 \(hostURL.path) 不在 ~/Library 内")
        }
        guard PathSafety.isStrictlyContained(vaultURL, within: mountPoint) else {
            throw AppIngestError.pathOutsideAllowedRoot("卷内 \(vaultURL.path) 不在挂载点内")
        }
    }

    /// 由卷内 manifest 提供的相对路径解析为绝对 URL，并强制 containment 校验。
    /// manifest 位于解锁后的加密卷内、可被受管应用改写，因此其中的相对路径一律视为不可信输入：
    /// 拒绝绝对路径、NUL 与父目录穿越，解析软链后必须严格位于 mountPoint 内。
    public func containedVaultURL(
        relativePath: String,
        mountPoint: URL,
        isDirectory: Bool = false
    ) throws -> URL {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\0") else {
            throw AppIngestError.pathOutsideAllowedRoot("卷内相对路径非法：\(relativePath)")
        }
        let standardized = mountPoint.appendingPathComponent(relativePath, isDirectory: isDirectory).standardizedFileURL
        guard !standardized.pathComponents.contains("..") else {
            throw AppIngestError.pathOutsideAllowedRoot("卷内相对路径包含父目录穿越：\(relativePath)")
        }
        let resolved = standardized.resolvingSymlinksInPath()
        guard PathSafety.isStrictlyContained(resolved, within: mountPoint) else {
            throw AppIngestError.pathOutsideAllowedRoot("卷内路径 \(relativePath) 越出挂载点")
        }
        return resolved
    }

    /// 读取 .app 的 CFBundleIdentifier（直接解析 Info.plist，避免 Bundle 缓存与签名依赖）。
    public func bundleIdentifier(atAppURL appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return plist["CFBundleIdentifier"] as? String
    }

    /// 还原前的身份绑定校验（FIX-11）：
    /// 1) 卷内源包 bundleId 必须与记录一致——manifest 可被受管应用改写，不能只信 originalAppPath；
    /// 2) 目标位置若已存在其他应用，拒绝覆盖；
    /// 3) 目标路径必须通过提权白名单预校验。
    private func assertRestoreIdentity(record: VaultAppRecord, vaultAppURL: URL, originalURL: URL) throws {
        guard let srcBundleId = bundleIdentifier(atAppURL: vaultAppURL) else {
            throw AppIngestError.bundleIdentityMismatch("卷内应用缺少可解析的 CFBundleIdentifier")
        }
        guard srcBundleId == record.bundleId else {
            throw AppIngestError.bundleIdentityMismatch("卷内应用 \(srcBundleId) 与记录 \(record.bundleId) 不一致")
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: originalURL.path) {
            guard let dstBundleId = bundleIdentifier(atAppURL: originalURL) else {
                throw AppIngestError.restoreTargetOccupied("\(originalURL.path) 已存在但不是可识别的应用包")
            }
            guard dstBundleId == record.bundleId else {
                throw AppIngestError.restoreTargetOccupied("\(originalURL.path) 已被 \(dstBundleId) 占用")
            }
        }
        _ = try validateAppBundlePathForAdminOp(originalURL, requireExistingBundle: false)
    }

    /// 将目标 .app 及选中的关联数据迁入已挂载的加密卷，并注销原路径的 LaunchServices 缓存。
    public func ingestApp(
        inspection: AppInspectionResult,
        selectedCandidates: [DiscoveredDataCandidate],
        mountPoint: URL
    ) throws -> VaultAppRecord {
        if inspection.isSystemProtected {
            throw AppIngestError.systemAppNotAllowed
        }
        if inspection.isSandboxed {
            throw AppIngestError.sandboxedAppBlocked(inspection.displayName)
        }
        if isAppRunning(bundleId: inspection.bundleId) {
            throw AppIngestError.appCurrentlyRunning(inspection.displayName)
        }

        let fm = FileManager.default
        let appsDir = mountPoint.appendingPathComponent("apps", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)

        let appFileName = inspection.appURL.lastPathComponent
        let destAppURL = appsDir.appendingPathComponent(appFileName)

        // 1. 先复制到加密卷
        if fm.fileExists(atPath: destAppURL.path) {
            try fm.removeItem(at: destAppURL)
        }
        do {
            try fm.copyItem(at: inspection.appURL, to: destAppURL)
        } catch {
            throw AppIngestError.moveFailed("复制应用包到加密卷失败：\(error.localizedDescription)")
        }

        // 2. 先移除原 .app（若 /Applications 需管理员权限，自动触发 macOS 原生提权弹窗）；若取消则清理卷内副本且不动 ~/Library
        do {
            try removeItemWithAdminFallback(at: inspection.appURL)
        } catch {
            try? fm.removeItem(at: destAppURL)
            throw AppIngestError.moveFailed("移除原路径 \(inspection.appURL.path) 失败（如取消了管理员授权请重试）：\(error.localizedDescription)")
        }
        unregisterFromLaunchServices(path: inspection.appURL.path)

        // 3. 迁移选中的 ~/Library 关联数据
        var migratedMappings: [DataMapping] = []
        var mappedVaultPaths = Set<String>()
        for candidate in selectedCandidates where candidate.selected {
            let srcURL = homeDirectory.appendingPathComponent(candidate.hostRelativePath)
            let dstURL = mountPoint.appendingPathComponent(candidate.vaultRelativePath)
            try assertLibraryAndVaultPaths(hostURL: srcURL, vaultURL: dstURL, mountPoint: mountPoint)
            guard fm.fileExists(atPath: srcURL.path) else { continue }
            try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dstURL.path) {
                try fm.removeItem(at: dstURL)
            }
            try fm.copyItem(at: srcURL, to: dstURL)
            try fm.removeItem(at: srcURL)

            migratedMappings.append(DataMapping(
                label: candidate.label,
                hostRelativePath: candidate.hostRelativePath,
                vaultRelativePath: candidate.vaultRelativePath,
                sizeBytes: candidate.sizeBytes
            ))
            mappedVaultPaths.insert(candidate.vaultRelativePath)
        }

        // 4. 兼容上次中断重试：若卷内已存在该应用的已迁移数据目录，自动接续映射，避免数据孤立
        let safeBundle = inspection.bundleId.replacingOccurrences(of: "/", with: "_")
        let recoveryProbes: [(label: String, hostRel: String, vaultRel: String)] = [
            ("App Support", "Library/Application Support/\(inspection.displayName)", "data/\(safeBundle)/AppSupport"),
            ("App Support", "Library/Application Support/\(inspection.bundleId)", "data/\(safeBundle)/AppSupportBundleId"),
            ("App Support", "Library/Application Support/\(inspection.displayName.lowercased())", "data/\(safeBundle)/AppSupportLower"),
            ("Preferences", "Library/Preferences/\(inspection.bundleId).plist", "data/\(safeBundle)/Preferences.plist"),
            ("Caches", "Library/Caches/\(inspection.bundleId)", "data/\(safeBundle)/Caches")
        ]
        for probe in recoveryProbes where !mappedVaultPaths.contains(probe.vaultRel) {
            let existingVaultURL = mountPoint.appendingPathComponent(probe.vaultRel)
            let hostURL = homeDirectory.appendingPathComponent(probe.hostRel)
            if fm.fileExists(atPath: existingVaultURL.path) && !fm.fileExists(atPath: hostURL.path) {
                migratedMappings.append(DataMapping(
                    label: probe.label,
                    hostRelativePath: probe.hostRel,
                    vaultRelativePath: probe.vaultRel,
                    sizeBytes: SparseBundleEngine.directorySize(at: existingVaultURL)
                ))
                mappedVaultPaths.insert(probe.vaultRel)
            }
        }

        return VaultAppRecord(
            displayName: inspection.displayName,
            bundleId: inspection.bundleId,
            version: inspection.version,
            originalAppPath: inspection.appURL.path,
            vaultAppRelativePath: "apps/\(appFileName)",
            appSizeBytes: inspection.appSizeBytes,
            dataMappings: migratedMappings
        )
    }

    /// 一键移出还原：撤除软链后，将 .app 与数据完整迁回原位置并重新注册 LaunchServices。
    public func restoreApp(
        record: VaultAppRecord,
        mountPoint: URL,
        symlinkBridge: SymlinkBridge
    ) throws {
        if isAppRunning(bundleId: record.bundleId) {
            throw AppIngestError.appCurrentlyRunning(record.displayName)
        }

        let fm = FileManager.default
        // FIX-10：来源与目标先全部通过校验，再撤软链，避免校验失败后留下半恢复状态。
        let vaultAppURL = try containedVaultURL(
            relativePath: record.vaultAppRelativePath,
            mountPoint: mountPoint,
            isDirectory: true
        )
        let originalURL = URL(fileURLWithPath: record.originalAppPath)
        let hasVaultApp = fm.fileExists(atPath: vaultAppURL.path)
        if hasVaultApp {
            try assertRestoreIdentity(record: record, vaultAppURL: vaultAppURL, originalURL: originalURL)
        }

        symlinkBridge.deactivateMappings(record.dataMappings, mountPoint: mountPoint)

        // 1. 恢复 .app（若写回 /Applications 需管理员权限，自动触发原生提权弹窗）
        if hasVaultApp {
            try copyAppWithAdminFallback(from: vaultAppURL, to: originalURL)
            try fm.removeItem(at: vaultAppURL)
            registerInLaunchServices(path: originalURL.path)
        }

        // 2. 恢复关联数据目录
        for mapping in record.dataMappings {
            let vaultDataURL = mapping.resolvedVaultURL(mountPoint: mountPoint)
            let hostDataURL = mapping.resolvedHostURL(homeDirectory: homeDirectory)
            try assertLibraryAndVaultPaths(hostURL: hostDataURL, vaultURL: vaultDataURL, mountPoint: mountPoint)
            guard fm.fileExists(atPath: vaultDataURL.path) else { continue }
            if fm.fileExists(atPath: hostDataURL.path) {
                try fm.removeItem(at: hostDataURL)
            }
            try fm.createDirectory(at: hostDataURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: vaultDataURL, to: hostDataURL)
            try fm.removeItem(at: vaultDataURL)
        }
    }

    /// 创建加密容器内的应用分身：使用 ditto 完整保留原版 Apple 签名与 Info.plist（防止改 BundleID/重签名导致 Telegram 等应用启动闪退），
    /// 并通过独立加密 HOME 目录 + createsNewApplicationInstance + 精确 PID 追踪实现双开隔离。
    public func cloneApp(
        inspection: AppInspectionResult,
        customDisplayName: String?,
        mountPoint: URL
    ) throws -> VaultAppRecord {
        if inspection.isSystemProtected {
            throw AppIngestError.systemAppNotAllowed
        }

        let fm = FileManager.default
        let cloneUUID = UUID().uuidString.lowercased()
        // 使用完整 UUID 作目录名，避免 8 位短 ID 碰撞覆盖另一分身（FIX-09）
        let cloneDirRel = "clones/\(cloneUUID)"
        let appFileName = inspection.appURL.lastPathComponent
        let vaultAppRel = "\(cloneDirRel)/\(appFileName)"
        let homeRel = "homes/\(cloneUUID)"

        let destAppURL = mountPoint.appendingPathComponent(vaultAppRel, isDirectory: true)
        let cloneHomeURL = mountPoint.appendingPathComponent(homeRel, isDirectory: true)

        try fm.createDirectory(at: destAppURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destAppURL.path) {
            try fm.removeItem(at: destAppURL)
        }

        // 用 ditto 复制 .app，完整保留原代码签名、符号链接与扩展属性，不破坏应用自校验
        let copyRes = try engine.runProcess("/usr/bin/ditto", arguments: [inspection.appURL.path, destAppURL.path])
        if copyRes.exitCode != 0 {
            try? fm.removeItem(at: destAppURL.deletingLastPathComponent())
            throw AppIngestError.moveFailed("复制分身应用包到加密卷失败：\(copyRes.stderr)")
        }

        let finalDisplayName: String = {
            let trimmed = (customDisplayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "\(inspection.displayName) (分身)" : trimmed
        }()

        // 初始化分身专属加密 HOME 目录树
        let subDirs = [
            "Library/Application Support",
            "Library/Preferences",
            "Library/Caches",
            "Library/Containers",
            "Documents",
            "Downloads",
            "Desktop"
        ]
        for sub in subDirs {
            try fm.createDirectory(at: cloneHomeURL.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }

        return VaultAppRecord(
            id: cloneUUID,
            displayName: finalDisplayName,
            bundleId: inspection.bundleId,
            version: inspection.version,
            originalAppPath: inspection.appURL.path,
            vaultAppRelativePath: vaultAppRel,
            appSizeBytes: SparseBundleEngine.directorySize(at: destAppURL),
            dataMappings: [],
            mode: .clone,
            cloneHomeRelativePath: homeRel
        )
    }

    /// 删除容器内的分身副本及隔离 HOME 目录（绝不影响原位应用）。
    public func deleteClone(record: VaultAppRecord, mountPoint: URL) throws {
        let fm = FileManager.default
        // FIX-10：manifest 中的相对路径不可信，删除前同样做 containment 校验。
        let appURL = try containedVaultURL(
            relativePath: record.vaultAppRelativePath,
            mountPoint: mountPoint,
            isDirectory: true
        )
        let cloneFolder = appURL.deletingLastPathComponent()
        let folderIsSafe = PathSafety.isStrictlyContained(cloneFolder, within: mountPoint)
            && cloneFolder.path != mountPoint.standardizedFileURL.path
            && cloneFolder.lastPathComponent != "apps"
        if folderIsSafe && fm.fileExists(atPath: cloneFolder.path) {
            try fm.removeItem(at: cloneFolder)
        } else if fm.fileExists(atPath: appURL.path) {
            try fm.removeItem(at: appURL)
        }
        if let homeRel = record.cloneHomeRelativePath {
            let homeURL = try containedVaultURL(relativePath: homeRel, mountPoint: mountPoint, isDirectory: true)
            if fm.fileExists(atPath: homeURL.path) {
                try fm.removeItem(at: homeURL)
            }
        }
    }

    /// 提权白名单：仅 /Applications 与 ~/Applications，解析软链后仍须在白名单内。
    /// - Parameter requireExistingBundle: 删除原应用时为 true（目标必须已存在且含 Contents/Info.plist）；
    ///   还原写回时为 false（目标通常已被移走尚不存在；若已存在则仍须为真实 .app 才允许覆盖）。
    private func validateAppBundlePathForAdminOp(_ url: URL, requireExistingBundle: Bool = true) throws -> String {
        let fm = FileManager.default
        let standardized = url.standardizedFileURL
        // 若目标路径本身是符号链接（包括悬空软链），直接拒绝，防止软链指向白名单外目录
        if let attrs = try? fm.attributesOfItem(atPath: standardized.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw AppIngestError.adminPathNotWhitelisted(standardized.path)
        }

        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let path = resolved.path
        let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let userApplications = homeDirectory.appendingPathComponent("Applications", isDirectory: true)
        let userAppsPath = userApplications.resolvingSymlinksInPath().standardizedFileURL.path

        guard !path.contains("\0"),
              path.hasSuffix(".app"),
              path != "/",
              path != "/Applications",
              path != userAppsPath else {
            throw AppIngestError.adminPathNotWhitelisted(path)
        }

        let allowed = PathSafety.isStrictlyContained(resolved, within: applications)
            || PathSafety.isStrictlyContained(resolved, within: userApplications)
        guard allowed else {
            throw AppIngestError.adminPathNotWhitelisted(path)
        }

        let infoPlist = resolved.appendingPathComponent("Contents/Info.plist")
        if requireExistingBundle || fm.fileExists(atPath: path) {
            guard fm.fileExists(atPath: infoPlist.path) else {
                throw AppIngestError.adminPathNotWhitelisted(path)
            }
        }
        return path
    }

    private func removeItemWithAdminFallback(at url: URL) throws {
        let safePath = try validateAppBundlePathForAdminOp(url, requireExistingBundle: true)
        let fm = FileManager.default
        do {
            try fm.removeItem(atPath: safePath)
            return
        } catch {
            let res = try engine.runProcess(
                "/usr/bin/osascript",
                arguments: [
                    "-e", "on run argv",
                    "-e", "do shell script \"/bin/rm -rf \" & quoted form of (item 1 of argv) with administrator privileges",
                    "-e", "end run",
                    "--", safePath
                ]
            )
            guard res.exitCode == 0 else {
                let errText = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw AppIngestError.moveFailed(errText.isEmpty ? error.localizedDescription : errText)
            }
        }
    }

    private func copyAppWithAdminFallback(from srcURL: URL, to dstURL: URL) throws {
        let safeDst = try validateAppBundlePathForAdminOp(dstURL, requireExistingBundle: false)
        let safeSrc = srcURL.standardizedFileURL.path
        let srcInfoPlist = srcURL.standardizedFileURL.appendingPathComponent("Contents/Info.plist").path
        guard !safeSrc.contains("\0"),
              safeSrc.hasSuffix(".app"),
              FileManager.default.fileExists(atPath: srcInfoPlist) else {
            throw AppIngestError.moveFailed("安全校验拒绝还原非 .app 源路径：\(safeSrc)")
        }
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: safeDst) {
                try fm.removeItem(atPath: safeDst)
            }
            try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(atPath: safeSrc, toPath: safeDst)
            return
        } catch {
            let res = try engine.runProcess(
                "/usr/bin/osascript",
                arguments: [
                    "-e", "on run argv",
                    "-e", "do shell script \"/bin/rm -rf \" & quoted form of (item 2 of argv) & \" && /usr/bin/ditto \" & quoted form of (item 1 of argv) & \" \" & quoted form of (item 2 of argv) with administrator privileges",
                    "-e", "end run",
                    "--", safeSrc, safeDst
                ]
            )
            guard res.exitCode == 0 else {
                let errText = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw AppIngestError.moveFailed(errText.isEmpty ? error.localizedDescription : errText)
            }
        }
    }

    public func isAppRunning(bundleId: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleId }
    }

    /// 供自检调用的提权路径白名单入口。
    public func validatePathForElevatedAppOperation(_ url: URL, requireExistingBundle: Bool = true) throws -> String {
        try validateAppBundlePathForAdminOp(url, requireExistingBundle: requireExistingBundle)
    }

    /// 锁定时从 LaunchServices 注销卷内挂载路径的 .app，避免锁定后浏览器 URL Scheme（如 tg://）或「打开方式」仍残留卷内应用记录。
    public func unregisterVaultAppsFromLaunchServices(_ apps: [VaultAppRecord], mountPoint: URL) {
        for app in apps {
            // FIX-10：无法通过 containment 校验的记录直接跳过，绝不以卷外路径调用 lsregister。
            guard let vaultAppURL = try? containedVaultURL(
                relativePath: app.vaultAppRelativePath,
                mountPoint: mountPoint,
                isDirectory: true
            ) else { continue }
            unregisterFromLaunchServices(path: vaultAppURL.path)
        }
    }

    private func unregisterFromLaunchServices(path: String) {
        _ = try? engine.runProcess(lsregisterPath, arguments: ["-u", path])
    }

    private func registerInLaunchServices(path: String) {
        _ = try? engine.runProcess(lsregisterPath, arguments: ["-f", path])
    }
}
