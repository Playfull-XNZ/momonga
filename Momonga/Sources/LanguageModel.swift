import CoreML
import Darwin
import Foundation

/// 长句增强: Nova's GPT-2 (GPL-3.0), which the input method's lm_rerank plugin runs on 万象's whole
/// sentences. It comes in two forms, and a Mac keeps one of them: Core ML's, which runs on the
/// Neural Engine, or the gguf, which ggml runs on the CPU. A Mac with a Neural Engine downloads Core
/// ML's; one without, such as a virtual machine, the gguf. The gguf comes to a Mac with a Neural
/// Engine only after the plugin reported that Core ML's form can't run there and the person asked
/// for it. Both forms stay memory-mapped while in use, so their files are only ever replaced by
/// renaming checked copies over them, and removed with unlink.
enum LanguageModel {
  /// Whether this Mac can have 长句增强 at all. The plugin is only built for Apple silicon. This is
  /// the one place that decides it; where it is false, the row says why and can't be turned on.
  static var available: Bool {
    #if MOMONGA_TESTS
    if let testAvailable { return testAvailable }
    #endif
    #if arch(arm64)
    return true
    #else
    return false
    #endif
  }

  #if MOMONGA_TESTS
  /// Renders show the row of a Mac it isn't available on.
  nonisolated(unsafe) static var testAvailable: Bool?
  #endif

  enum Form: String, Codable, Sendable, CaseIterable {
    /// Core ML on the Neural Engine: `gpt2_ane.mlmodelc` and `gpt2_ane_aux.bin`.
    case neuralEngine = "neural-engine"
    /// `gpt2.gguf`, run by ggml on the CPU.
    case cpu
  }

  /// A file of the model, by its path in the Rime folder.
  struct File: Equatable, Sendable {
    let path: String
    let size: Int64
    let digest: String
  }

  /// The folder in the Rime folder that holds either form, and the plugin's status.
  static let folder = "lm_rerank"
  /// What 万象's patch names as `lm_rerank/model`. The plugin looks for either form next to it.
  static let configPath = "lm_rerank/gpt2.gguf"
  /// Where the plugin says what it loaded, or why it couldn't (`Status`).
  static let statusPath = "lm_rerank/status"

  /// The CPU form, from nova-model's release v1. Mirror.pinned has it, so ModelScope's copy is
  /// asked first.
  static let gguf = File(path: "lm_rerank/gpt2.gguf", size: 116_198_144,
                         digest: "sha256:b72e0c8728e05454677373c700aba7860c8595c589d73b39683e3de2671708e3")
  static let ggufURL = URL(string: "https://github.com/nova-ime/nova-model/releases/download/v1/gpt2.gguf")!

  /// The Neural Engine form: the same model converted by tools/gguf_to_coreml.py of the plugin and
  /// compiled by Core ML, and the tables the plugin reads itself.
  static let neuralEngineFiles = [
    File(path: "lm_rerank/gpt2_ane.mlmodelc/analytics/coremldata.bin", size: 243,
         digest: "sha256:820f89a251bb654ac84d1447b2d73d81f1c86cc368257cb4fc70231db7e0cd21"),
    File(path: "lm_rerank/gpt2_ane.mlmodelc/coremldata.bin", size: 632,
         digest: "sha256:ff2407070975a5403bc363f0e0b5dca9994d52c868d25fde740a4e55433cf748"),
    File(path: "lm_rerank/gpt2_ane.mlmodelc/model.mil", size: 413_102,
         digest: "sha256:20806682d9f925f550b6ebae13ac7f157e7da1fb4db98121278a1610d2bbed46"),
    File(path: "lm_rerank/gpt2_ane.mlmodelc/weights/weight.bin", size: 118_681_744,
         digest: "sha256:24ad2d028fac78cb4b7b3112935d58479a7a9c03d67db800a36d5e52858560b1"),
    File(path: "lm_rerank/gpt2_ane_aux.bin", size: 37_315_264,
         digest: "sha256:a221231284976f175725a9f4919daf06f2a5ad17bbc0f244406b8a298dbdab16"),
  ]
  /// They come in one zip with LZMA entries, made by scripts/pack-language-model.py, which the
  /// libarchive in macOS unpacks. Not uploaded yet: this address is a placeholder to fill in.
  static let archiveURL = Mirror.copy(digest: archiveDigest, name: "gpt2-ane-v1.zip")
  static let archiveSize: Int64 = 132_437_208
  static let archiveDigest = "sha256:adcb84230a1ce95044736e81cea7538299389ad7eb7cfd255adca4bf30f108af"

  static func files(_ form: Form) -> [File] { form == .cpu ? [gguf] : neuralEngineFiles }

  /// What downloading a form costs.
  static func downloadSize(_ form: Form) -> Int64 { form == .cpu ? gguf.size : archiveSize }

  /// Whether Core ML can use a Neural Engine on this Mac. A virtual machine has none.
  static let hasNeuralEngine: Bool = {
    guard available else { return false }
    return MLModel.availableComputeDevices.contains {
      if case .neuralEngine = $0 { return true }
      return false
    }
  }()

  /// The form 长句增强 downloads: Core ML's where there is a Neural Engine, unless the person chose the
  /// CPU's after the plugin said Core ML's can't run here. nil where 长句增强 isn't available.
  static func wanted(neuralEngine: Bool, cpuChosen: Bool) -> Form? {
    guard available else { return nil }
    return neuralEngine && !cpuChosen ? .neuralEngine : .cpu
  }

  /// The forms whose files are all in place as regular files of their sizes. Their digests are
  /// the plugin's check, which it reports in `Status`.
  static func installed(at root: URL) -> [Form] {
    Form.allCases.filter { form in files(form).allSatisfy { regular(root.appendingPathComponent($0.path), size: $0.size) } }
  }

  private static func regular(_ url: URL, size: Int64) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && Int64(info.st_size) == size
  }

  /// What the plugin last said about the model, in `lm_rerank/status`. Its first line is one of
  ///
  ///     running neural-engine
  ///     running cpu
  ///     failed neural-engine unsupported   Core ML lists no Neural Engine, or can't load the model on it
  ///     failed neural-engine damaged       a file is missing, or has another size or SHA-256
  ///     failed cpu damaged
  ///     failed none missing                neither form is there
  ///
  /// and a second line may give the cause in the plugin's words. Anything else is no status.
  struct Status: Equatable, Sendable {
    enum Reason: String, Sendable { case unsupported, damaged, missing }
    /// The form that runs or failed; nil when neither is there.
    let form: Form?
    /// nil while the model runs.
    let reason: Reason?
    let detail: String

    var running: Bool { reason == nil }

    static func parse(_ text: String) -> Status? {
      let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
      let words = (lines.first ?? "").split(separator: " ").map(String.init)
      let detail = lines.count > 1 ? lines[1].split(separator: "\n").first.map(String.init) ?? "" : ""
      switch (words.first, words.count) {
      case ("running", 2):
        guard let form = Form(rawValue: words[1]) else { return nil }
        return Status(form: form, reason: nil, detail: detail)
      case ("failed", 3):
        guard let reason = Reason(rawValue: words[2]) else { return nil }
        if words[1] == "none" { return reason == .missing ? Status(form: nil, reason: reason, detail: detail) : nil }
        guard let form = Form(rawValue: words[1]), reason != .missing, reason != .unsupported || form == .neuralEngine
        else { return nil }
        return Status(form: form, reason: reason, detail: detail)
      default: return nil
      }
    }
  }

  /// The status, if the plugin wrote one: a small regular file, never followed through a link.
  static func status(at root: URL) -> Status? {
    let url = root.appendingPathComponent(statusPath)
    var info = stat()
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096,
          let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    return Status.parse(text)
  }

  /// Unpacks the Neural Engine form from its archive into `directory`, a new private folder, and
  /// checks every file: exactly `expected` and nothing else, each of its size and SHA-256. Returns
  /// each file by its path in the Rime folder.
  static func unpack(_ archive: URL, into directory: URL, expected: [File] = neuralEngineFiles) throws -> [String: URL] {
    let prefix = folder + "/"
    let names = Dictionary(uniqueKeysWithValues: expected.map { (String($0.path.dropFirst(prefix.count)), $0) })
    var unexpected: String?
    // Room for a small stray file, so the error can name it rather than only the archive's limit.
    let paths = try UpdateArchive.extract(archive, to: directory, maxBytes: expected.reduce(0) { $0 + $1.size } + (1 << 20),
                                          maxEntries: expected.count + 8) { path in
      guard names[path] != nil else {
        if unexpected == nil { unexpected = path }
        return false
      }
      return true
    }
    if let unexpected {
      throw UpdateArchive.error(L("语言模型的压缩包里有预期之外的文件：\(unexpected)。请稍后再试。",
                                  "The language model archive contains an unexpected file: \(unexpected). Try again later."))
    }
    var result = [String: URL]()
    for (name, file) in names.sorted(by: { $0.key < $1.key }) {
      let url = directory.appendingPathComponent(name)
      guard paths.contains(name) else {
        throw UpdateArchive.error(L("语言模型的压缩包里缺少 \(name)。请稍后再试。",
                                    "The language model archive is missing \(name). Try again later."))
      }
      do { try UpdateArchive.verify(url, size: file.size, digest: file.digest) } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw UpdateArchive.error(L("语言模型的 \(name) 和预期不一致。请稍后再试。",
                                    "The language model’s \(name) isn’t what Momonga expects. Try again later."))
      }
      result[file.path] = url
    }
    return result
  }
}
