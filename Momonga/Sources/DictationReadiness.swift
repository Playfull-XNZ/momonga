import Foundation

/// Whether a new dictation can start now, and the one step that fixes it when it cannot.
enum DictationReadiness: Equatable {
  enum Area { case recognition, polish }

  /// What is known about the files of the local engine that would run.
  struct Local {
    var supported = true
    var installed = true
    /// Set while those files download, from 0 to 1.
    var progress: Double?
  }

  case ready
  case needsKey(Area)
  case needsSignIn
  /// `size` is the local model's approximate size; Apple's language pack has none.
  case needsDownload(size: String?)
  case downloading(percent: Int)
  case unsupported

  /// The step itself, verb first where there is one, short enough for one line in the sidebar.
  var message: String {
    switch self {
    case .ready: return L("听写已就绪", "Dictation Ready")
    case .needsKey(.recognition): return L("填写语音识别密钥", "Add Speech Key")
    case .needsKey(.polish): return L("填写 AI 整理密钥", "Add Polish Key")
    case .needsSignIn: return L("登录 ChatGPT", "Sign In to ChatGPT")
    case .needsDownload(_?): return L("下载模型", "Download Model")
    case .needsDownload(nil): return L("下载语言包", "Install Language")
    case .downloading(let percent): return L("正在下载 \(percent)%", "Downloading \(percent)%")
    case .unsupported: return L("本机不支持所选引擎", "Engine Unavailable")
    }
  }

  /// Recognition comes first: without it nothing is typed. Polish only matters when it is on.
  static func evaluate(_ settings: AppSettings, engine: ASRProviderKind, local: Local,
                       hasKey: (KeychainAccount) -> Bool, signedIn: Bool) -> DictationReadiness {
    if engine.isLocal && !local.installed {
      if !local.supported { return .unsupported }
      if let progress = local.progress { return .downloading(percent: Int(progress * 100)) }
      return .needsDownload(size: engine == .qwenMLX ? QwenModelOption.option(for: settings.qwenModelID)?.estimatedSize : nil)
    }
    if !engine.isLocal && settings.requiredSpeechAccounts.contains(where: { !hasKey($0) }) { return .needsKey(.recognition) }
    guard settings.polishMode != .raw else { return .ready }
    if settings.llmProvider == .openai && settings.openAIAuthMode == .chatGPTOAuth {
      return signedIn ? .ready : .needsSignIn
    }
    if settings.llmProvider.requiresAPIKey && !hasKey(settings.polishAccount) { return .needsKey(.polish) }
    return .ready
  }
}

extension AppSettings {
  /// The engine dictation runs on now. A chosen local model that is not on this Mac yet is covered
  /// by Apple's speech when that is ready here, so the choice itself never changes.
  func effectiveEngine(modelReady: (String) -> Bool, appleReady: (String) -> Bool) -> ASRProviderKind {
    asrProvider == .qwenMLX && !modelReady(qwenModelID) && appleReady(appleSpeechLocale) ? .appleSpeech : asrProvider
  }
}

extension DictationCoordinator {
  /// The engine a dictation started now would use.
  var effectiveEngine: ASRProviderKind {
    let apple = AppleSpeechModelManager.shared
    return settings.effectiveEngine(modelReady: QwenLocalModelManager.shared.isInstalled,
                                    appleReady: { apple.isOSSupported && apple.isInstalled($0) })
  }

  var readiness: DictationReadiness {
    let engine = effectiveEngine
    let models = QwenLocalModelManager.shared, apple = AppleSpeechModelManager.shared
    var local = DictationReadiness.Local()
    switch engine {
    case .qwenMLX:
      local.installed = models.isInstalled(settings.qwenModelID)
      if models.activeInstallModelID == settings.qwenModelID { local.progress = models.installProgress ?? 0 }
    case .appleSpeech:
      local.supported = apple.isOSSupported
      local.installed = apple.isOSSupported && apple.isInstalled(settings.appleSpeechLocale)
      if let id = apple.activeInstallLocaleID,
         AppleSpeechLocaleOption.matchesLocale(settings.appleSpeechLocale, in: [AppleSpeechLocaleOption.normalizedKey(id)]) {
        local.progress = apple.installProgress ?? 0
      }
    case .doubao, .dashscopeRealtime, .openAICompatible: break
    }
    return .evaluate(settings, engine: engine, local: local, hasKey: { !KeychainStore.get($0).isEmpty },
                     signedIn: OpenAIOAuthManager.shared.isSignedIn)
  }

  /// Starts the download readiness asks for: the chosen local model, or Apple's language for the
  /// language chosen there. The settings page and the guide both start it here.
  func downloadEngine() {
    if effectiveEngine == .qwenMLX {
      QwenLocalModelManager.shared.install(modelID: settings.qwenModelID)
    } else {
      AppleSpeechModelManager.shared.install(localeID: settings.appleSpeechLocale)
    }
  }
}
