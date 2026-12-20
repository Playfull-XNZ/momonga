import Foundation

/// The stable archive contains several front ends and executable Lua extensions.
/// Install only the full-pinyin data under names owned by Momonga.
enum IcePinyin {
  static let version = "2026.06.30"
  static let url = URL(string: "https://github.com/iDvel/rime-ice/releases/download/2026.06.30/full.zip")!
  static let size: Int64 = 16_050_491
  static let digest = "sha256:675d23b070be00e1b800f9a6db033ef98f4493cd5b568ed8aa3b3541769c46ac"

  private static let manifest = [
    "LICENSE": "momonga_ice/LICENSE",
    "rime_ice.schema.yaml": "momonga_ice.schema.yaml",
    "rime_ice.dict.yaml": "momonga_ice.dict.yaml",
    "default.yaml": "momonga_ice_defaults.yaml",
    "symbols_v.yaml": "momonga_ice_symbols.yaml",
    "melt_eng.schema.yaml": "momonga_ice_en.schema.yaml",
    "melt_eng.dict.yaml": "momonga_ice_en.dict.yaml",
    "cn_dicts/8105.dict.yaml": "momonga_ice/cn_dicts/8105.dict.yaml",
    "cn_dicts/base.dict.yaml": "momonga_ice/cn_dicts/base.dict.yaml",
    "cn_dicts/ext.dict.yaml": "momonga_ice/cn_dicts/ext.dict.yaml",
    "cn_dicts/tencent.dict.yaml": "momonga_ice/cn_dicts/tencent.dict.yaml",
    "cn_dicts/others.dict.yaml": "momonga_ice/cn_dicts/others.dict.yaml",
    "en_dicts/en.dict.yaml": "momonga_ice/en_dicts/en.dict.yaml",
    "en_dicts/en_ext.dict.yaml": "momonga_ice/en_dicts/en_ext.dict.yaml",
    "en_dicts/cn_en.txt": "momonga_ice/en_dicts/cn_en.txt",
    "opencc/emoji.json": "opencc/momonga_ice_emoji.json",
    "opencc/emoji.txt": "opencc/momonga_ice_emoji.txt",
    "opencc/others.txt": "opencc/momonga_ice_others.txt",
  ]

  static var ownedPaths: [String] { Array(manifest.values) }

  static func isInstalled(at root: URL) -> Bool {
    (Array(manifest.values) + ["personal.dict.yaml"]).allSatisfy { path in
      guard let values = try? root.appendingPathComponent(path).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
      return values.isRegularFile == true && values.isSymbolicLink == false
    }
  }

  static func prepare(archive: URL, at dir: URL) throws -> [String: URL] {
    try UpdateArchive.verify(archive, size: size, digest: digest)
    let paths = try UpdateArchive.extract(archive, to: dir, maxBytes: 64 << 20, maxEntries: 96) {
      manifest[$0] != nil
    }
    let invalid = UpdateArchive.error(L("雾凇拼音安装包有误，请重新下载。", "Invalid Wusong Pinyin package. Download it again."))
    guard Set(paths) == Set(manifest.keys) else { throw invalid }

    var files: [String: URL] = [:]
    for (path, target) in manifest {
      try Task.checkCancellation()
      let file = dir.appendingPathComponent(path)
      files[target] = file
      func read() throws -> String { try String(contentsOf: file, encoding: .utf8) }
      let content: String
      switch path {
      case "rime_ice.schema.yaml":
        // Reuse the upstream spelling algebra, including typo correction. The
        // engine below lists only native librime components.
        let source = try read()
        guard let start = source.range(of: "\nspeller:\n") else { throw invalid }
        content = schema + source[start.lowerBound...]
      case "default.yaml":
        // Wanxiang's default.yaml lacks the punctuation preset used by both
        // Ice translators. Keep only the local punctuation, recognizer and keys.
        let source = try read()
        guard let start = source.range(of: "\npunctuator:\n") else { throw invalid }
        content = credit + source[start.lowerBound...]
      case "rime_ice.dict.yaml":
        content = credit + (try read())
          .replacingOccurrences(of: "name: rime_ice", with: "name: momonga_ice")
          .replacingOccurrences(of: "import_tables:\n", with: "import_tables:\n  - personal\n")
          .replacingOccurrences(of: "cn_dicts/", with: "momonga_ice/cn_dicts/")
      case "melt_eng.dict.yaml", "melt_eng.schema.yaml":
        content = credit + (try read())
          .replacingOccurrences(of: "melt_eng", with: "momonga_ice_en")
          .replacingOccurrences(of: "en_dicts/", with: "momonga_ice/en_dicts/")
          .replacingOccurrences(of: "import_preset: default", with: "import_preset: momonga_ice_defaults")
      case "opencc/emoji.json":
        content = try read()
          .replacingOccurrences(of: "emoji.txt", with: "momonga_ice_emoji.txt")
          .replacingOccurrences(of: "others.txt", with: "momonga_ice_others.txt")
      default:
        continue
      }
      try content.write(to: file, atomically: true, encoding: .utf8)
    }
    return files
  }

  private static let credit = """
    # https://github.com/iDvel/rime-ice/tree/2026.06.30 · GPL-3.0-only
    # Momonga (2026-12-18): isolated full-pinyin configuration without Lua.

    """

  private static let schema = credit + #"""
    schema:
      schema_id: momonga_ice
      name: 雾凇拼音
      version: "2026.06.30"
      author: [Dvel, Momonga]
      dependencies: [momonga_ice_en]
    switches:
      - { name: ascii_mode, states: [中, Ａ] }
      - { name: ascii_punct, states: [¥, $] }
      - { name: traditionalization, states: [简, 繁] }
      - { name: emoji, states: [关, 开], reset: 1 }
      - { name: full_shape, states: [半角, 全角] }
    engine:
      processors: [ascii_composer, recognizer, key_binder, speller, punctuator, selector, navigator, express_editor]
      segmentors: [ascii_segmentor, matcher, abc_segmentor, punct_segmentor, fallback_segmentor]
      translators: [punct_translator, script_translator, table_translator@english, table_translator@cn_en]
      filters: [simplifier@emoji, simplifier@traditionalize, uniquifier]
    translator:
      dictionary: momonga_ice
      user_dict: momonga_ice
      enable_word_completion: true
      spelling_hints: 0
      initial_quality: 1.2
      preedit_format:
        - xform/([jqxy])v/$1u/
        - xform/([nl])ue/$1ve/
        - xform/(?<=[A-Z])\s(?=[A-Z])//
    english:
      dictionary: momonga_ice_en
      enable_sentence: false
      enable_user_dict: false
      initial_quality: 1.1
      comment_format: [xform/.*//]
    cn_en:
      dictionary: ""
      user_dict: momonga_ice/en_dicts/cn_en
      db_class: stabledb
      enable_completion: true
      enable_sentence: false
      initial_quality: 0.5
      comment_format: [xform/.*//]
    emoji:
      option_name: emoji
      opencc_config: momonga_ice_emoji.json
      inherit_comment: false
    traditionalize:
      option_name: traditionalization
      opencc_config: s2t.json
      tips: none
    punctuator:
      __include: momonga_ice_defaults:/punctuator
      symbols:
        __include: momonga_ice_symbols:/symbols
    recognizer:
      import_preset: momonga_ice_defaults
      patterns:
        punct: "^v([0-9]|10|[A-Za-z]+)$"
    key_binder:
      import_preset: momonga_ice_defaults
    """#
}
