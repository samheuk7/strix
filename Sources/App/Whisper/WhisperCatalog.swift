import Foundation

// MARK: - Model & Runtime Catalog

enum WhisperCatalog {
    static var searchDirs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var dirs = [
            AppPaths.models,
            home.appendingPathComponent("Library/Application Support/MacWhisper/models"),
            home.appendingPathComponent(".cache/whisper"),
            URL(fileURLWithPath: "/opt/homebrew/share/whisper-cpp"),
            URL(fileURLWithPath: "/usr/local/share/whisper-cpp"),
        ]
        if let bundledModels = Bundle.main.resourceURL?.appendingPathComponent("models") {
            dirs.insert(bundledModels, at: 0)
        }
        let extra = UserDefaults.standard.string(forKey: "extraModelDir") ?? ""
        if !extra.isEmpty { dirs.insert(URL(fileURLWithPath: extra), at: 0) }
        return dirs
    }

    static var hasAnyModel: Bool { !allModels().isEmpty }

    private static func scanBinFiles(in dir: URL, maxDepth: Int = 2) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return [] }
        var found: [URL] = []
        func walk(_ current: URL, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(
                at: current,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for u in items {
                let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    if depth < maxDepth { walk(u, depth: depth + 1) }
                } else if u.pathExtension.lowercased() == "bin" {
                    found.append(u)
                }
            }
        }
        walk(dir, depth: 0)
        return found
    }

    static func allModels() -> [WhisperModel] {
        let fm = FileManager.default
        var out: [WhisperModel] = []
        var seen = Set<String>()
        for dir in searchDirs {
            for u in scanBinFiles(in: dir) where u.lastPathComponent.lowercased().hasPrefix("ggml") {
                let n = u.lastPathComponent.lowercased()
                if n.contains("silero") || n.contains("vad") || seen.contains(n) { continue }
                seen.insert(n)
                let size = Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                guard size >= 1_000_000 else { continue } // ignore broken/empty files
                let fam = classifyFamily(n)
                let quant = classifyQuant(n)
                let stem = u.deletingPathExtension().lastPathComponent
                let coreML = u.deletingLastPathComponent().appendingPathComponent("\(stem)-encoder.mlmodelc")
                let hasCoreML = fm.fileExists(atPath: coreML.path)
                out.append(WhisperModel(
                    url: u,
                    name: u.lastPathComponent,
                    family: fam,
                    quant: quant,
                    englishOnly: n.contains(".en"),
                    bytes: size,
                    hasCoreML: hasCoreML
                ))
            }
        }
        let order = ["tiny", "base", "small", "medium", "turbo", "kotoba", "large-v3", "large", "other"]
        return out.sorted {
            let a = (order.firstIndex(of: $0.family) ?? 99, quantOrder($0.quant), $0.name)
            let b = (order.firstIndex(of: $1.family) ?? 99, quantOrder($1.quant), $1.name)
            return a < b
        }
    }

    static func vadModels() -> [VADModel] {
        var out: [VADModel] = []
        var seen = Set<String>()
        for dir in searchDirs {
            for u in scanBinFiles(in: dir) {
                let n = u.lastPathComponent.lowercased()
                guard (n.contains("silero") || n.contains("vad")), !seen.contains(n) else { continue }
                seen.insert(n)
                let size = Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                guard size >= 100_000 else { continue }
                out.append(VADModel(url: u, name: u.lastPathComponent, bytes: size))
            }
        }
        return out.sorted { $0.name > $1.name } // prefer newer version names (e.g. v5.1.2)
    }

    static var bestVADModel: VADModel? { vadModels().first }

    /// Picks the best installed model for `(preset, language, profile)` with optional explicit path override.
    static func pick(
        preset: TranscribePreset,
        language: String,
        override: String = "",
        profile: HardwareProfile = .high
    ) -> WhisperModel? {
        let models = allModels()
        if !override.isEmpty, let m = models.first(where: { $0.url.path == override }) { return m }
        let multi = models.filter { !$0.englishOnly || language == "en" }
        let preferQuantized = (preset == .fast) || profile.preferQuantized
        let ramLimit = profile.maxModelRAMBytes

        func rank(_ m: WhisperModel) -> Int {
            if preferQuantized {
                switch m.quant {
                case .q5_0, .q5_1: return 0
                case .q8_0: return 1
                case .q4_0, .q4_1, .other: return 2
                case .f16: return 3
                }
            }
            switch m.quant {
            case .f16: return 0
            case .q8_0: return 1
            case .q5_1, .q5_0: return 2
            case .q4_1, .q4_0, .other: return 3
            }
        }

        func search(in pool: [WhisperModel], fams: [String]) -> WhisperModel? {
            for f in fams {
                let c = pool.enumerated()
                    .filter { $0.element.family == f }
                    .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
                    .map(\.element)
                if language == "en", let en = c.first(where: { $0.englishOnly }) { return en }
                if let m = c.first(where: { !$0.englishOnly }) ?? c.first { return m }
            }
            return nil
        }

        let jp = language == "ja"
        let fams: [String]
        switch preset {
        case .fast:
            fams = ["small", "base", "turbo", "medium", "tiny"]
        case .balanced:
            fams = jp ? ["kotoba", "turbo", "medium", "small"] : ["turbo", "medium", "small", "large-v3"]
        case .accurate:
            fams = jp ? ["kotoba", "large-v3", "large", "turbo"] : ["large-v3", "large", "turbo", "medium"]
        case .max:
            fams = jp ? ["kotoba", "large-v3", "large", "turbo"] : ["large-v3", "large", "turbo", "medium"]
        }

        // Prefer models within the hardware profile's safe RAM ceiling first; fall back to smallest available.
        let withinRAM = multi.filter { $0.estimatedRAM <= ramLimit }
        if let fit = search(in: withinRAM, fams: fams) { return fit }
        if let fallback = search(in: multi, fams: fams) { return fallback }
        return multi.min { $0.bytes < $1.bytes }
    }

    /// Picks a fast multilingual model for pre-pass language identification, matching the preset to avoid needless reloads.
    static func pickForLanguageID(preferred: WhisperModel?, preset: TranscribePreset = .balanced) -> WhisperModel? {
        if let p = preferred, !p.englishOnly { return p }
        let multi = allModels().filter { !$0.englishOnly }
        let order: [String] = preset == .fast
            ? ["small", "base", "turbo", "medium", "tiny", "large-v3", "large"]
            : ["turbo", "small", "medium", "base", "large-v3", "large", "tiny"]
        for fam in order {
            if let m = multi.first(where: { $0.family == fam }) { return m }
        }
        return multi.first ?? preferred
    }

    private static func classifyFamily(_ n: String) -> String {
        if n.contains("kotoba") { return "kotoba" }
        if n.contains("turbo") { return "turbo" }
        if n.contains("large-v3") { return "large-v3" }
        if n.contains("large") { return "large" }
        if n.contains("medium") { return "medium" }
        if n.contains("small") { return "small" }
        if n.contains("base") { return "base" }
        if n.contains("tiny") { return "tiny" }
        return "other"
    }

    private static func classifyQuant(_ n: String) -> WhisperModel.Quantization {
        if n.contains("q8_0") { return .q8_0 }
        if n.contains("q5_1") { return .q5_1 }
        if n.contains("q5_0") { return .q5_0 }
        if n.contains("q4_1") { return .q4_1 }
        if n.contains("q4_0") { return .q4_0 }
        if n.range(of: #"q\d_(\d|k)"#, options: .regularExpression) != nil { return .other }
        return .f16
    }

    private static func quantOrder(_ q: WhisperModel.Quantization) -> Int {
        switch q {
        case .f16: return 0
        case .q8_0: return 1
        case .q5_1: return 2
        case .q5_0: return 3
        case .q4_1: return 4
        case .q4_0: return 5
        case .other: return 6
        }
    }
}

/// Backward-compatible alias used by SettingsView & ToolViews.
enum ModelCatalog {
    static var searchDirs: [URL] { WhisperCatalog.searchDirs }
    static func all() -> [WhisperModel] { WhisperCatalog.allModels() }
    static func pick(preset: TranscribePreset, language: String, override: String) -> WhisperModel? {
        WhisperCatalog.pick(preset: preset, language: language, override: override)
    }
}
