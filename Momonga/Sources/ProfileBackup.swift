import Darwin
import Foundation
import os

// Backups the user exports, previews and imports, plus the safety copy taken
// before settings are replaced.
extension RimeConfigManager {
  private static let backupRimeFilenames: [String] = [
    "squirrel.custom.yaml",
    "default.custom.yaml",
    "wanxiang.custom.yaml",
    "momonga_ice.custom.yaml",
    "luna_pinyin_simp.custom.yaml",
    "personal.dict.yaml",
  ]

  private static let appearancePath = "app/CandidateAppearance.json"

  func exportBackup(to destinationZipURL: URL) -> Result<Int, Error> {
    writeBackup(to: destinationZipURL, safety: false)
  }

  // Open the allowlisted path once. A link at any level must never expand the
  // backup's scope, even if the directory changes while the export is running.
  private func openBackupItem(_ url: URL, directory: Bool = false) throws -> Int32? {
    let prefix = home.path + "/"
    guard url.path.hasPrefix(prefix) else { throw CocoaError(.fileReadNoPermission) }
    let root = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard root >= 0 else { throw CocoaError(.fileReadNoPermission) }
    defer { close(root) }
    let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY | (directory ? O_DIRECTORY : 0)
    let fd = openat(root, String(url.path.dropFirst(prefix.count)), flags)
    if fd < 0, errno == ENOENT { return nil }
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    return fd
  }

  private func backupData(_ url: URL) throws -> Data? {
    guard let fd = try openBackupItem(url) else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_nlink == 1, info.st_size <= 64 * 1024 * 1024 else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let bytes = try file.read(upToCount: Int(info.st_size) + 1) ?? Data()
    guard bytes.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
    return bytes
  }

  private func writeBackup(to destinationZipURL: URL, safety: Bool) -> Result<Int, Error> {
    let fm = FileManager.default
    let stage = fm.temporaryDirectory.appendingPathComponent("momonga-backup-\(UUID().uuidString)", isDirectory: true)
    let rimeStage = stage.appendingPathComponent("rime", isDirectory: true)
    let appStage = stage.appendingPathComponent("app", isDirectory: true)
    defer { try? fm.removeItem(at: stage) }

    do {
      try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      try fm.createDirectory(at: rimeStage, withIntermediateDirectories: true)
      try fm.createDirectory(at: appStage, withIntermediateDirectories: true)

      func copyRegularFile(from src: URL, to dst: URL) throws -> Bool {
        guard let bytes = try backupData(src) else { return false }
        try bytes.write(to: dst, options: .atomic)
        return true
      }

      var count = 0
      func collectFiles() throws {
        for name in Self.backupRimeFilenames {
          let src = rimeDir.appendingPathComponent(name)
          if try copyRegularFile(from: src, to: rimeStage.appendingPathComponent(name)) {
            count += 1
          }
        }
        if try copyRegularFile(from: settingsFile, to: appStage.appendingPathComponent("settings.json")) {
          count += 1
        }
        let hasFiles = count > 0
        let appearance = try Self.restoring.withLock { busy in
          guard !busy || safety else { throw CocoaError(.fileWriteNoPermission) }
          if let data = try backupData(appearanceFile) {
            guard data.count <= 16_384 else { throw CocoaError(.fileReadCorruptFile) }
            return try CandidateAppearance.decode(data)
          }
          guard hasFiles else { throw CocoaError(.fileNoSuchFile) }
          return CandidateAppearance()
        }
        // Always include defaults so a new archive never reactivates dormant YAML.
        let data = try JSONEncoder().encode(appearance)
        try data.write(to: stage.appendingPathComponent(Self.appearancePath), options: .atomic)
        count += 1
      }
      if let fd = try openBackupItem(rimeDir, directory: true) {
        close(fd)
        try withRimeDirectoryLock { try collectFiles() }
      } else {
        try collectFiles()
      }

      let temp = destinationZipURL.deletingLastPathComponent().appendingPathComponent(".momonga-" + UUID().uuidString + ".zip")
      defer { try? fm.removeItem(at: temp) }
      let zipProc = Process()
      zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
      zipProc.arguments = ["-c", "-k", "--sequesterRsrc", stage.path, temp.path]
      try zipProc.run()
      zipProc.waitUntilExit()
      guard zipProc.terminationStatus == 0 else {
        return .failure(NSError(domain: "MomongaBackup", code: -1, userInfo: [NSLocalizedDescriptionKey: L("无法生成备份压缩包", "Failed to create backup archive")]))
      }
      let check = stage.appendingPathComponent("verify")
      try UpdateArchive.extractBackup(temp, to: check, allowedPaths: Self.backupPaths)
      for path in Self.backupPaths where fm.fileExists(atPath: stage.appendingPathComponent(path).path) {
        guard fm.contentsEqual(atPath: stage.appendingPathComponent(path).path, andPath: check.appendingPathComponent(path).path) else { throw CocoaError(.fileReadCorruptFile) }
      }
      try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
      guard rename(temp.path, destinationZipURL.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
      return .success(count)
    } catch {
      return .failure(error)
    }
  }

  static let backupPaths = Set(backupRimeFilenames.map { "rime/" + $0 } + ["app/settings.json", appearancePath, "rime/installation.yaml"])

  func createSafetyBackup() -> Bool {
    let dir = settingsFile.deletingLastPathComponent().appendingPathComponent("Backups")
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      guard let fd = try openBackupItem(dir, directory: true) else { return false }
      close(fd)
      if !([settingsFile, appearanceFile] + Self.backupRimeFilenames.map { rimeDir.appendingPathComponent($0) }).contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return true }
      let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
      _ = try writeBackup(to: dir.appendingPathComponent("before-\(stamp)-\(UUID().uuidString).zip"), safety: true).get()
      pruneSafetyBackups(in: dir, keepNewest: 10)
      return true
    } catch { return false }
  }

  private func pruneSafetyBackups(in dir: URL, keepNewest: Int) {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else { return }
    let zips = items.filter { $0.lastPathComponent.hasPrefix("before-") && $0.pathExtension == "zip" }
    guard zips.count > keepNewest else { return }
    let sorted = zips.sorted { a, b in
      let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      return da > db
    }
    for old in sorted.dropFirst(keepNewest) {
      try? fm.removeItem(at: old)
    }
  }

  struct BackupPreview: Sendable {
    let url: URL
    let digest: String
    let details: String
    let hasAppSettings: Bool
  }

  private func isSchemeInstalled(_ scheme: PinyinScheme) -> Bool {
    switch scheme {
    case .wanxiang: return isWanxiangInstalled()
    case .ice: return IcePinyin.isInstalled(at: rimeDir)
    }
  }

  private func profileOrigin(_ profile: PolishModeProfile) -> String? {
    if profile.llmProvider == .asrBuiltIn || profile.llmProvider == .appleIntelligence { return nil }
    if profile.llmProvider == .openai && profile.openAIAuthMode == .chatGPTOAuth { return "https://api.openai.com:443" }
    let trimmed = profile.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    let raw = trimmed.isEmpty ? profile.llmProvider.defaultBaseURL : trimmed
    return ServiceEndpoint(raw)?.origin
  }

  private func sanitizeBackupDefaultCustom(_ text: String) -> String {
    guard let backupScheme = PinyinScheme.selectedInPatch(text),
          !isSchemeInstalled(backupScheme) else {
      return text
    }
    let fallbackScheme = PinyinScheme.deployed(at: rimeDir)
      ?? PinyinScheme.allCases.first(where: isSchemeInstalled)
    if let fallbackScheme,
       let rewritten = try? fallbackScheme.selecting(in: text) {
      return rewritten
    }
    return (try? PinyinScheme.removingSelection(in: text)) ?? text
  }

  private func decodedBackupSettings(at url: URL) throws -> AppSettings {
    let data = try Data(contentsOf: url)
    guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          raw["dictationEnabled"] is Bool else { throw CocoaError(.fileReadCorruptFile) }
    return try JSONDecoder().decode(AppSettings.self, from: data)
  }

  private func backupAppearance(in unpack: URL) throws -> CandidateAppearance? {
    let file = unpack.appendingPathComponent(Self.appearancePath)
    if FileManager.default.fileExists(atPath: file.path) {
      return try CandidateAppearance.read(from: file)
    }
    let legacy = unpack.appendingPathComponent("rime/squirrel.custom.yaml")
    guard FileManager.default.fileExists(atPath: legacy.path) else { return nil }
    return importedAppearance(from: try String(contentsOf: legacy, encoding: .utf8))
  }

  func previewBackup(from url: URL, current: AppSettings) throws -> BackupPreview {
    let fm = FileManager.default
    let unpack = fm.temporaryDirectory.appendingPathComponent("momonga-preview-" + UUID().uuidString)
    defer { try? fm.removeItem(at: unpack) }
    let attributes = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
    guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
          let size = attributes.fileSize, size <= 65 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
    let digest = try UpdateArchive.sha256(url)
    try UpdateArchive.extractBackup(url, to: unpack, allowedPaths: Self.backupPaths)
    guard try UpdateArchive.sha256(url) == digest else { throw CocoaError(.fileReadCorruptFile) }
    let src = unpack.appendingPathComponent("app/settings.json")
    let hasAppSettings = fm.fileExists(atPath: src.path)
    var details = [String]()
    let dictionary = unpack.appendingPathComponent("rime/personal.dict.yaml")
    if fm.fileExists(atPath: dictionary.path) {
      details.append(L("将替换拼音个人词典文件", "Replaces the personal Pinyin dictionary file."))
    }
    if let appearance = try backupAppearance(in: unpack), appearance != CandidateAppearance.load(in: home) {
      details.append(L("将恢复候选栏和状态提示的外观设置", "Restore candidate bar and input status preferences"))
    }
    let defSrc = unpack.appendingPathComponent("rime/default.custom.yaml")
    if let defText = try? String(contentsOf: defSrc, encoding: .utf8),
       let backupScheme = PinyinScheme.selectedInPatch(defText),
       !isSchemeInstalled(backupScheme) {
      details.append(L(
        "备份用的是\(backupScheme.title)，这台 Mac 还没装，导入后仍用现在的词库",
        "The backup uses \(backupScheme.title), which isn’t installed on this Mac. You’ll keep your current dictionary."
      ))
    }
    if hasAppSettings {
      var next = try decodedBackupSettings(at: src)
      if current.personalTerms != next.personalTerms {
        let old = Set(current.personalTerms), new = Set(next.personalTerms)
        let removed = old.subtracting(new).count, added = new.subtracting(old).count
        details.insert(L("将替换个人词条，移除 \(removed) 条，新增 \(added) 条",
                         "Replaces personal vocabulary · \(removed) removed, \(added) added"), at: 0)
      }
      if current.customSystemPrompt != next.customSystemPrompt {
        details.append(L("将替换自定义提示词", "Replaces the custom prompt."))
      }
      next.allowCloudVocabulary = false
      next.allowCloudLearnedWords = false
      next.allowCursorContext = false
      next.normalizeProviders()
      for (label, before, after) in [
        (L("音频", "Audio"), current.audioDestination, next.audioDestination),
        (L("转写文本", "Transcript"), current.transcriptDestination, next.transcriptDestination),
        (L("豆包语音", "Doubao"), current.doubaoService?.origin, next.doubaoService?.origin),
        (L("阿里云百炼", "DashScope"), current.dashscopeService?.origin, next.dashscopeService?.origin),
        (L("OpenAI 兼容识别", "OpenAI-Compatible ASR"), ServiceEndpoint(current.effectiveOpenAIASRBaseURL)?.origin, ServiceEndpoint(next.effectiveOpenAIASRBaseURL)?.origin),
        (L("AI 整理服务", "AI Polish"), ServiceEndpoint(current.effectiveLLMBaseURL)?.origin, ServiceEndpoint(next.effectiveLLMBaseURL)?.origin)
      ] where before != after {
        details.append("\(label)  \(before ?? "—") → \(after ?? "—")")
      }
      for mode in PolishMode.allCases where mode != .raw {
        let beforeP = current.polishModeProfiles[mode.rawValue].flatMap(profileOrigin)
        let afterP = next.polishModeProfiles[mode.rawValue].flatMap(profileOrigin)
        if beforeP != afterP, let afterP {
          details.append("\(mode.title)  \(beforeP ?? "—") → \(afterP)")
        }
      }
    }
    return BackupPreview(url: url, digest: digest, details: details.joined(separator: "\n"), hasAppSettings: hasAppSettings)
  }

  func restoreBackup(_ preview: BackupPreview) async -> Result<(filesRestored: Int, restoredAppSettings: Bool), Error> {
    await RimeMutations.shared.run {
      let fm = FileManager.default
      let work = fm.temporaryDirectory.appendingPathComponent("momonga-restore-" + UUID().uuidString)
      defer { try? fm.removeItem(at: work) }
      do {
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let copy = work.appendingPathComponent("backup.zip")
        let unpack = work.appendingPathComponent("files")
        let info = try preview.url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize,
              size <= 65 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        try fm.copyItem(at: preview.url, to: copy)
        guard try copy.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              try UpdateArchive.sha256(copy) == preview.digest else {
          throw UpdateArchive.error(L("备份已更改，请重新选择", "Backup changed. Select it again."))
        }
        try UpdateArchive.extractBackup(copy, to: unpack, allowedPaths: Self.backupPaths)
        var files = [URL:Data]()
        for name in Self.backupRimeFilenames {
          let src = unpack.appendingPathComponent("rime/" + name)
          if fm.fileExists(atPath: src.path) {
            if name == "default.custom.yaml", let raw = try? String(contentsOf: src, encoding: .utf8) {
              files[self.rimeDir.appendingPathComponent(name)] = Data(self.sanitizeBackupDefaultCustom(raw).utf8)
            } else if name == "wanxiang.custom.yaml", let raw = try? String(contentsOf: src, encoding: .utf8) {
              // No grammar any more; 长句增强's patch follows the model's files on this Mac.
              var reconciled = (try? PinyinScheme.configuringGrammar(in: raw, installed: false)) ?? raw
              let hasModel = LanguageModel.available && !LanguageModel.installed(at: self.rimeDir).isEmpty
              reconciled = (try? PinyinScheme.configuringLanguageModel(in: reconciled, installed: hasModel)) ?? reconciled
              // Spelling rules saved with another 万象 release follow the one installed here.
              reconciled = (try? PinyinSpelling.recomposingWanxiang(reconciled, algebra: self.wanxiangAlgebra())) ?? reconciled
              // A backup from before Momonga's filter lists it; `commit` writes the filter with it.
              reconciled = (try? RimeDefaults.listingFilter(in: reconciled)) ?? reconciled
              files[self.rimeDir.appendingPathComponent(name)] = Data(reconciled.utf8)
            } else if name == PinyinScheme.ice.customFile, let raw = try? String(contentsOf: src, encoding: .utf8) {
              // 长句增强's patch follows the model's files on this Mac, as in 万象's file.
              let hasModel = LanguageModel.available && !LanguageModel.installed(at: self.rimeDir).isEmpty
              let reconciled = (try? PinyinScheme.ice.configuringLanguageModel(in: raw, installed: hasModel)) ?? raw
              files[self.rimeDir.appendingPathComponent(name)] = Data(reconciled.utf8)
            } else if name == "luna_pinyin_simp.custom.yaml", let raw = try? String(contentsOf: src, encoding: .utf8) {
              files[self.rimeDir.appendingPathComponent(name)] = Data(((try? RimeDefaults.listingFilter(in: raw)) ?? raw).utf8)
            } else {
              files[self.rimeDir.appendingPathComponent(name)] = try Data(contentsOf: src)
            }
          }
        }
        // Never import device identity, absolute sync paths, or network consent.
        let src = unpack.appendingPathComponent("app/settings.json")
        if fm.fileExists(atPath: src.path) {
          var imported = try self.decodedBackupSettings(at: src)
          // A 1.x backup is upgraded by what it says itself; a backup holds no keys.
          imported.upgradeFrom1x(hasKey: { _ in false })
          imported.allowCloudVocabulary = false
          imported.allowCloudLearnedWords = false
          imported.allowCursorContext = false
          imported.dictationEnabled = false
          let current = fm.fileExists(atPath: self.settingsFile.path)
            ? try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: self.settingsFile)) : AppSettings()
          imported.hasCompletedOnboarding = current.hasCompletedOnboarding
          imported.onboardingStep = current.onboardingStep
          imported.autoCopyOnFallback = current.autoCopyOnFallback
          imported.keepUnconfirmedTranscript = current.keepUnconfirmedTranscript
          imported.switchBackAfterDictation = current.switchBackAfterDictation
          imported.useDictationPalette = current.useDictationPalette
          imported.autoCheckUpdates = current.autoCheckUpdates
          imported.autoUpdateWanxiangDicts = current.autoUpdateWanxiangDicts
          imported.persistHistoryToDisk = current.persistHistoryToDisk
          imported.maxHistoryCount = current.maxHistoryCount
          imported.normalizeProviders()
          files[self.settingsFile] = try JSONEncoder().encode(imported)
        }
        let appearance = try self.backupAppearance(in: unpack)
        guard !files.isEmpty || appearance != nil else { throw CocoaError(.fileReadCorruptFile) }
        try await self.commitWithSafetyBackup(files, appearance: appearance)
        let count = files.count + (fm.fileExists(atPath: unpack.appendingPathComponent(Self.appearancePath).path) ? 1 : 0)
        return .success((count, files[self.settingsFile] != nil))
      } catch { return .failure(error) }
    }
  }
}
