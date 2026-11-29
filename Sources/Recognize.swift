import Foundation

func audiveris(at app: URL? = nil) throws -> URL {
    let bundled = Bundle.main.bundleURL.deletingLastPathComponent()
        .appendingPathComponent("Recognition/Audiveris.app/Contents/MacOS/Audiveris")
    let system = URL(fileURLWithPath: "/Applications/Audiveris.app/Contents/MacOS/Audiveris")
    let user = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications/Audiveris.app/Contents/MacOS/Audiveris")
    let specified = ProcessInfo.processInfo.environment["SCORE_RIBBON_AUDIVERIS"].map {
        URL(fileURLWithPath: $0)
    }
    let selected = app?.appendingPathComponent("Contents/MacOS/Audiveris")
    if let found = [selected, specified, bundled, system, user].compactMap({ $0 })
        .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) { return found }
    throw RibbonError("Choose Audiveris.app or install it in Applications to recognize sheet music.")
}

func recognize(pdf: URL, output: URL, language: String, engine: URL?, models: URL?) async throws -> [URL] {
    let codes = language.split(separator: "+", omittingEmptySubsequences: false)
    guard !codes.isEmpty, codes.count <= 5,
          codes.allSatisfy({ $0.count == 3 && $0.utf8.allSatisfy { (97...122).contains($0) } })
    else { throw RibbonError("Enter a three-letter OCR language code such as eng or ita+eng.") }
    let fm = FileManager.default
    let scratch = fm.temporaryDirectory.appendingPathComponent("ScoreRibbon-OMR-\(UUID().uuidString)")
    try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: scratch) }
    let log = scratch.appendingPathComponent("Recognition.log")
    guard fm.createFile(atPath: log.path, contents: nil) else { throw RibbonError("Could not create the recognition log.") }
    let handle = try FileHandle(forWritingTo: log)
    defer { try? handle.close() }

    let process = Process()
    process.executableURL = try engine ?? audiveris()
    process.currentDirectoryURL = scratch
    let bundled = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Recognition/tessdata")
    var environment = ProcessInfo.processInfo.environment
    if let models {
        environment["TESSDATA_PREFIX"] = models.path
    } else if environment["TESSDATA_PREFIX"] == nil, fm.fileExists(atPath: bundled.path) {
        environment["TESSDATA_PREFIX"] = bundled.path
    }
    if let folder = environment["TESSDATA_PREFIX"] {
        for code in codes {
            guard fm.fileExists(atPath: URL(fileURLWithPath: folder).appendingPathComponent("\(code).traineddata").path)
            else { throw RibbonError("The OCR model for \(code) is missing from \(folder).") }
        }
    }
    process.environment = environment
    process.arguments = ["-batch", "-transcribe", "-export",
                         "-constant", "org.audiveris.omr.text.Language.defaultSpecification=\(language)",
                         "-output", scratch.path, "--", pdf.path]
    process.standardOutput = handle
    process.standardError = handle
    try process.run()
    do {
        while process.isRunning {
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        try Task.checkCancellation()
    } catch {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        throw error
    }
    let report = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    let files = try fm.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
        .filter { ["mxl", "musicxml", "xml", "omr"].contains($0.pathExtension.lowercased()) }
    let scores = files.filter { $0.pathExtension != "omr" }
    if report.contains("Could not initialize TessBaseAPI") || report.contains("Tesseract couldn't load any languages") ||
        report.localizedCaseInsensitiveContains("Tesseract not available") {
        throw RibbonError("The lyric recognizer could not load its models. Choose the tessdata folder with the full Audiveris-compatible language files.")
    }
    guard process.terminationStatus == 0, !scores.isEmpty else {
        let detail = report.split(separator: "\n").suffix(5).joined(separator: "\n")
        throw RibbonError(detail.isEmpty ? "Audiveris did not export a score." : detail)
    }
    let temporaryOutput = output.deletingLastPathComponent()
        .appendingPathComponent(".ScoreRibbon-recognition-\(UUID().uuidString)")
    try fm.createDirectory(at: temporaryOutput, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: temporaryOutput) }
    for file in files + [log] {
        try fm.copyItem(at: file, to: temporaryOutput.appendingPathComponent(file.lastPathComponent))
    }
    try fm.moveItem(at: temporaryOutput, to: output)
    return scores.map { output.appendingPathComponent($0.lastPathComponent) }
}
