import Foundation
import VaultCore

struct CheckError: Error, CustomStringConvertible {
    let description: String
}

func assertTrue(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckError(description: "断言失败：\(message)") }
}

func makeTempRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AppVaultSelfTest_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

func runCase(_ name: String, _ block: () throws -> Void) -> Bool {
    do {
        try block()
        print("  [PASS] \(name)")
        return true
    } catch {
        print("  [FAIL] \(name) -> \(error)")
        return false
    }
}

print("=== AppVault VaultCore 自动化验证 ===")
var allPassed = true

allPassed = runCase("1. 宿主机配置 0600 权限与加密卷内清单读写") {
    let tempRoot = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let store = VaultStorageStore(baseDirectory: tempRoot.appendingPathComponent("support"))
    let cfg = HostVaultConfig(containerPath: "/tmp/test.sparsebundle", maxSizeMB: 4096)
    try store.saveHostConfig(cfg)

    let loaded = try store.loadHostConfig()
    try assertTrue(loaded == cfg, "宿主机配置回读不一致")

    let attrs = try FileManager.default.attributesOfItem(atPath: store.configFileURL.path)
    let perms = attrs[.posixPermissions] as? Int
    try assertTrue(perms == 0o600, "config.json 权限应为 0600，实测 \(String(describing: perms))")

    let fakeMount = tempRoot.appendingPathComponent("mount", isDirectory: true)
    try FileManager.default.createDirectory(at: fakeMount, withIntermediateDirectories: true)
    let record = VaultAppRecord(
        displayName: "DemoApp",
        bundleId: "com.example.demo",
        version: "1.2.3",
        originalAppPath: "/Applications/DemoApp.app",
        vaultAppRelativePath: "apps/DemoApp.app",
        appSizeBytes: 1024
    )
    try store.saveManifest(EncryptedVaultManifest(apps: [record]), in: fakeMount)
    let loadedManifest = try store.loadManifest(in: fakeMount)
    try assertTrue(loadedManifest.apps.count == 1 && loadedManifest.apps.first?.bundleId == "com.example.demo", "卷内清单回读异常")
} && allPassed

allPassed = runCase("2. 软链桥接建立、安全撤除与真实目录冲突保护") {
    let tempRoot = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
    let fakeMount = tempRoot.appendingPathComponent("mount", isDirectory: true)
    let bridge = SymlinkBridge(homeDirectory: fakeHome)

    let vaultData = fakeMount.appendingPathComponent("data/com.demo/AppSupport", isDirectory: true)
    try FileManager.default.createDirectory(at: vaultData, withIntermediateDirectories: true)
    try Data("secret".utf8).write(to: vaultData.appendingPathComponent("db.sqlite"))

    let mapping = DataMapping(
        label: "App Support",
        hostRelativePath: "Library/Application Support/Demo",
        vaultRelativePath: "data/com.demo/AppSupport"
    )

    try bridge.activateMappings([mapping], mountPoint: fakeMount)
    let hostURL = mapping.resolvedHostURL(homeDirectory: fakeHome)
    let dest = try FileManager.default.destinationOfSymbolicLink(atPath: hostURL.path)
    try assertTrue(dest == vaultData.path, "软链目标不匹配")

    bridge.deactivateMappings([mapping], mountPoint: fakeMount)
    try assertTrue(!FileManager.default.fileExists(atPath: hostURL.path), "撤除软链后宿主路径仍存在")

    try FileManager.default.createDirectory(at: hostURL, withIntermediateDirectories: true)
    var rejected = false
    do {
        try bridge.activateMappings([mapping], mountPoint: fakeMount)
    } catch {
        rejected = true
    }
    try assertTrue(rejected, "宿主存在真实目录时未拒绝覆盖")

    try FileManager.default.removeItem(at: hostURL)
    let foreignTarget = fakeHome.appendingPathComponent("elsewhere", isDirectory: true)
    try FileManager.default.createDirectory(at: foreignTarget, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: hostURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: hostURL, withDestinationURL: foreignTarget)
    var foreignRejected = false
    do {
        try bridge.activateMappings([mapping], mountPoint: fakeMount)
    } catch SymlinkBridgeError.hostPathOccupiedByForeignSymlink {
        foreignRejected = true
    } catch {
        foreignRejected = true
    }
    try assertTrue(foreignRejected, "宿主存在异目标软链时未拒绝覆盖")
    try assertTrue(
        (try? FileManager.default.destinationOfSymbolicLink(atPath: hostURL.path)) == foreignTarget.path,
        "拒绝后异目标软链应保留"
    )
} && allPassed

allPassed = runCase("3. 目标 .app 解析、非沙盒检测与 ~/Library 数据扫描") {
    let tempRoot = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
    let fakeApp = tempRoot.appendingPathComponent("SampleTool.app", isDirectory: true)
    let contentsDir = fakeApp.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)

    let plist: [String: Any] = [
        "CFBundleIdentifier": "com.example.sampletool",
        "CFBundleDisplayName": "SampleTool",
        "CFBundleShortVersionString": "2.0.1"
    ]
    let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))

    let appSupport = fakeHome.appendingPathComponent("Library/Application Support/SampleTool", isDirectory: true)
    try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
    try Data("hello".utf8).write(to: appSupport.appendingPathComponent("state.json"))

    let service = AppIngestService(homeDirectory: fakeHome)
    let inspection = try service.inspectApp(at: fakeApp)
    try assertTrue(inspection.bundleId == "com.example.sampletool", "Bundle ID 解析错误")
    try assertTrue(inspection.displayName == "SampleTool", "名称解析错误")
    try assertTrue(!inspection.isSystemProtected && !inspection.isSandboxed, "误判为系统或沙盒应用")
    try assertTrue(inspection.candidates.count == 1, "未扫描到 ~/Library/Application Support 数据目录")
} && allPassed

allPassed = runCase("3b. 恶意显示名路径穿越拒绝 + 提权白名单") {
    let tempRoot = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
    let evilApp = tempRoot.appendingPathComponent("Evil.app", isDirectory: true)
    let contentsDir = evilApp.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
    let plist: [String: Any] = [
        "CFBundleIdentifier": "com.example.evil",
        "CFBundleDisplayName": "../../Documents",
        "CFBundleShortVersionString": "1.0"
    ]
    let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))

    let service = AppIngestService(homeDirectory: fakeHome)
    var rejected = false
    do {
        _ = try service.inspectApp(at: evilApp)
    } catch {
        rejected = true
    }
    try assertTrue(rejected, "恶意 CFBundleDisplayName=../../Documents 应被拒绝")

    let docsEvil = fakeHome.appendingPathComponent("Documents/evil.app", isDirectory: true)
    try FileManager.default.createDirectory(
        at: docsEvil.appendingPathComponent("Contents", isDirectory: true),
        withIntermediateDirectories: true
    )
    try plistData.write(to: docsEvil.appendingPathComponent("Contents/Info.plist"))
    var adminRejected = false
    do {
        _ = try service.validatePathForElevatedAppOperation(docsEvil)
    } catch {
        adminRejected = true
    }
    try assertTrue(adminRejected, "~/Documents/evil.app 不得通过提权白名单")

    // 还原场景：~/Applications 下尚不存在的目标 .app 应允许写回，但删除校验仍应拒绝
    let fakeUserApps = fakeHome.appendingPathComponent("Applications", isDirectory: true)
    try FileManager.default.createDirectory(at: fakeUserApps, withIntermediateDirectories: true)
    let restoreTarget = fakeUserApps.appendingPathComponent("RestoredDemo.app", isDirectory: true)
    let validatedRestore = try service.validatePathForElevatedAppOperation(restoreTarget, requireExistingBundle: false)
    try assertTrue(validatedRestore.hasSuffix("/RestoredDemo.app"), "还原目标路径应通过白名单校验")

    var missingDeleteRejected = false
    do {
        _ = try service.validatePathForElevatedAppOperation(restoreTarget, requireExistingBundle: true)
    } catch {
        missingDeleteRejected = true
    }
    try assertTrue(missingDeleteRejected, "删除校验应拒绝尚不存在的目标 .app")

    // 若目标路径已存在但不是真实 .app（无 Contents/Info.plist），还原覆盖也必须拒绝
    let fakeNonBundle = fakeUserApps.appendingPathComponent("NotReal.app", isDirectory: true)
    try FileManager.default.createDirectory(at: fakeNonBundle, withIntermediateDirectories: true)
    var fakeOverwriteRejected = false
    do {
        _ = try service.validatePathForElevatedAppOperation(fakeNonBundle, requireExistingBundle: false)
    } catch {
        fakeOverwriteRejected = true
    }
    try assertTrue(fakeOverwriteRejected, "已存在但缺少 Info.plist 的伪 .app 目录不得通过覆盖校验")

    try assertTrue(
        PathSafety.isAppVaultMountOrphanDestination("/tmp/example/Library/Caches/.av_abcdef012345/apps"),
        "应识别标准 .av_ 挂载断链"
    )
    try assertTrue(
        !PathSafety.isAppVaultMountOrphanDestination("/tmp/example/Library/Caches/.av_backup/old"),
        "非 12 位 hex 的 .av_ 路径不得匹配"
    )
} && allPassed

allPassed = runCase("3c. 卷内相对路径 containment 与还原身份绑定") {
    let tempRoot = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
    let mount = tempRoot.appendingPathComponent("mount", isDirectory: true)
    try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
    let service = AppIngestService(homeDirectory: fakeHome)

    // 1. 绝对路径与父目录穿越必须被拒绝
    for bad in ["../../Applications/Evil.app", "/Applications/Evil.app", "apps/../../evil.app"] {
        var rejected = false
        do {
            _ = try service.containedVaultURL(relativePath: bad, mountPoint: mount, isDirectory: true)
        } catch {
            rejected = true
        }
        try assertTrue(rejected, "卷内相对路径 \(bad) 应被拒绝")
    }
    // 2. 合法相对路径通过且严格落在挂载点内
    let okURL = try service.containedVaultURL(relativePath: "apps/Demo.app", mountPoint: mount, isDirectory: true)
    try assertTrue(PathSafety.isStrictlyContained(okURL, within: mount), "合法相对路径应位于挂载点内")

    // 3. 构造卷内应用与宿主目标
    let vaultApp = mount.appendingPathComponent("apps/Demo.app", isDirectory: true)
    try FileManager.default.createDirectory(at: vaultApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    let plistData = try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": "com.demo.app"],
        format: .xml,
        options: 0
    )
    try plistData.write(to: vaultApp.appendingPathComponent("Contents/Info.plist"))
    try FileManager.default.createDirectory(
        at: fakeHome.appendingPathComponent("Applications", isDirectory: true),
        withIntermediateDirectories: true
    )
    let bridge = SymlinkBridge(homeDirectory: fakeHome)
    let goodRecord = VaultAppRecord(
        displayName: "Demo",
        bundleId: "com.demo.app",
        version: "1.0",
        originalAppPath: fakeHome.appendingPathComponent("Applications/Demo.app").path,
        vaultAppRelativePath: "apps/Demo.app"
    )

    // 3a. 记录 bundleId 被篡改时应拒绝还原，且不得删除卷内应用
    var tampered = goodRecord
    tampered.bundleId = "com.evil.app"
    var mismatchRejected = false
    do {
        try service.restoreApp(record: tampered, mountPoint: mount, symlinkBridge: bridge)
    } catch {
        mismatchRejected = true
    }
    try assertTrue(mismatchRejected, "卷内应用 bundleId 与记录不一致时应拒绝还原")
    try assertTrue(
        FileManager.default.fileExists(atPath: vaultApp.path),
        "身份校验失败后不得删除卷内应用"
    )

    // 3b. 合法记录应成功还原
    try service.restoreApp(record: goodRecord, mountPoint: mount, symlinkBridge: bridge)
    let restored = fakeHome.appendingPathComponent("Applications/Demo.app")
    try assertTrue(
        FileManager.default.fileExists(atPath: restored.appendingPathComponent("Contents/Info.plist").path),
        "合法记录应成功还原到 ~/Applications"
    )

    // 4. 目标本身是（悬空）符号链接时必须拒绝提权操作
    let linkTarget = fakeHome.appendingPathComponent("Applications/Link.app")
    try FileManager.default.createSymbolicLink(
        at: linkTarget,
        withDestinationURL: tempRoot.appendingPathComponent("Nowhere.app")
    )
    var symlinkRejected = false
    do {
        _ = try service.validatePathForElevatedAppOperation(linkTarget, requireExistingBundle: false)
    } catch {
        symlinkRejected = true
    }
    try assertTrue(symlinkRejected, "目标为悬空符号链接时应拒绝提权操作")
} && allPassed

if CommandLine.arguments.contains("--skip-disk-e2e") {
    print("  [SKIP] 4. AES-256 APFS 稀疏加密卷端到端（当前沙盒无 DiskArbitration，请在终端不带参数运行验证）")
} else {
    allPassed = runCase("4. AES-256 APFS 稀疏加密卷端到端：创建、错密拒绝、隐藏挂载、读写、安全卸载") {
        let tempRoot = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let engine = SparseBundleEngine()
        let imageURL = tempRoot.appendingPathComponent("e2e.sparsebundle", isDirectory: true)
        let mountPoint = tempRoot.appendingPathComponent(".av_e2e_mnt", isDirectory: true)
        let e2eSecret = "e2e-\(UUID().uuidString)"

        try engine.createVault(at: imageURL, volumeName: "AppVaultE2E", maxSizeMB: 120, passphrase: e2eSecret)
        try assertTrue(FileManager.default.fileExists(atPath: imageURL.path), "加密容器未生成")

        var wrongRejected = false
        do {
            try engine.mountVault(imageURL: imageURL, mountPoint: mountPoint, passphrase: "wrong-\(UUID().uuidString)")
        } catch {
            wrongRejected = true
        }
        try assertTrue(wrongRejected, "错误密码未被拒绝")

        try engine.mountVault(imageURL: imageURL, mountPoint: mountPoint, passphrase: e2eSecret)
        defer {
            if engine.isMounted(mountPoint: mountPoint) {
                try? engine.unmountVault(mountPoint: mountPoint, force: true)
            }
        }
        try assertTrue(
            engine.isMounted(mountPoint: mountPoint),
            "挂载表未检测到私有挂载点（expected=\(engine.canonicalPath(for: mountPoint)), actual=\(engine.kernelMountPoint(for: mountPoint) ?? "nil")）"
        )
        try assertTrue(FileManager.default.fileExists(atPath: mountPoint.appendingPathComponent(".metadata_never_index").path), "缺少 .metadata_never_index")

        let probeFile = mountPoint.appendingPathComponent("apps/probe.txt")
        try Data("encrypted-ok".utf8).write(to: probeFile)
        try assertTrue(try String(contentsOf: probeFile) == "encrypted-ok", "加密卷文件读写校验失败")

        try engine.unmountVault(mountPoint: mountPoint)
        try assertTrue(!engine.isMounted(mountPoint: mountPoint), "卸载后挂载点仍在挂载表")
        try assertTrue(!FileManager.default.fileExists(atPath: mountPoint.path), "卸载后未清理空挂载目录")
    } && allPassed
}

if allPassed {
    print("=== 验证完成：所有已执行项均通过 ===")
    exit(0)
} else {
    print("=== 存在失败项 ===")
    exit(1)
}
