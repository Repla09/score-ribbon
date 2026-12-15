import AppKit
import AVFoundation
import CoreText
import PDFKit

struct Cue: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var time: Double
    var position: Double
}

struct Strip: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var page: Int
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var cues: [Cue]

    var ordered: [Cue] { cues.sorted { $0.time < $1.time } }

    func position(at time: Double) -> Double {
        let points = ordered
        guard let first = points.first, let last = points.last else { return 0 }
        if time <= first.time { return first.position }
        for (a, b) in zip(points, points.dropFirst()) where time <= b.time {
            let fraction = (time - a.time) / (b.time - a.time)
            return a.position + (b.position - a.position) * fraction
        }
        return last.position
    }
}

struct Project: Codable, Equatable {
    var title = ""
    var video = ""
    var pdf = ""
    var strips: [Strip] = []
    var hideAfter: Double?
    var preserveFrameRate = true
}

struct RibbonError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

func rasterPage(at url: URL, page: Int, width: Int) -> CGImage? {
    guard page > 0, let doc = CGPDFDocument(url as CFURL), let source = doc.page(at: page)
    else { return nil }
    let rect = source.getBoxRect(.cropBox)
    let rotated = abs(source.rotationAngle) % 180 != 0
    let ratio = rotated ? rect.width / rect.height : rect.height / rect.width
    let height = max(1, Int((Double(width) * ratio).rounded()))
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: width * 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    let canvas = CGRect(x: 0, y: 0, width: width, height: height)
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(canvas)
    let natural = CGSize(width: rotated ? rect.height : rect.width,
                         height: rotated ? rect.width : rect.height)
    ctx.scaleBy(x: CGFloat(width) / natural.width, y: CGFloat(height) / natural.height)
    ctx.concatenate(source.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: natural),
                                              rotate: 0, preserveAspectRatio: true))
    ctx.drawPDFPage(source)
    return ctx.makeImage()
}

func crop(_ page: CGImage, _ strip: Strip) -> CGImage? {
    let rect = CGRect(x: strip.x * Double(page.width), y: strip.y * Double(page.height),
                      width: strip.width * Double(page.width), height: strip.height * Double(page.height))
    return page.cropping(to: rect.integral)
}

private func tintInk(_ image: CGImage) -> CGImage? {
    let width = image.width, height = image.height
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: width * 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    for i in stride(from: 0, to: width * height * 4, by: 4) {
        let alpha = max(0, min(255, (242 - Int(data[i])) * 255 / 225))
        data[i] = UInt8(alpha * 252 / 255)
        data[i + 1] = UInt8(alpha * 246 / 255)
        data[i + 2] = UInt8(alpha * 229 / 255)
        data[i + 3] = UInt8(alpha)
    }
    return ctx.makeImage()
}

func findFFmpeg() throws -> URL {
    let candidates = [ProcessInfo.processInfo.environment["SCORE_RIBBON_FFMPEG"],
                      "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]
    if let path = candidates.compactMap({ $0 }).first(where: FileManager.default.isExecutableFile) {
        return URL(fileURLWithPath: path)
    }
    throw RibbonError("FFmpeg is required for video export. Install it with brew install ffmpeg.")
}

final class RibbonRenderer {
    private struct FrameStrip {
        let start: Double
        let strip: Strip
        let image: CGImage
        let rect: CGRect
    }

    let width: Int
    let height: Int
    private let buffer: CGContext
    private let gradient: CGGradient
    private let line: CTLine
    private let lineBounds: CGRect
    private let titleSize: Double
    private let frames: [FrameStrip]
    private let hideAfter: Double?

    init(project: Project, pdf: URL, width: Int, videoHeight: Int) throws {
        self.width = width
        height = max(2, Int(Double(videoHeight) * 0.43) / 2 * 2)
        hideAfter = project.hideAfter
        let title = project.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let space = CGColorSpaceCreateDeviceRGB()
        let bitmap = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: space, bitmapInfo: bitmap),
              let shade = CGGradient(colorsSpace: space, colors: [
                  CGColor(red: 0.055, green: 0.046, blue: 0.043, alpha: 0.69),
                  CGColor(red: 0.067, green: 0.054, blue: 0.047, alpha: 0.72),
                  CGColor(red: 0.075, green: 0.060, blue: 0.050, alpha: 0.56),
                  CGColor(red: 0.075, green: 0.060, blue: 0.050, alpha: 0)
              ] as CFArray, locations: [0, 0.52, 0.82, 1]) else {
            throw RibbonError("The overlay canvas could not be created.")
        }
        buffer = ctx
        gradient = shade
        let preferred = min(Double(videoHeight) * 0.092, Double(width) * 0.061)
        func titleLine(size: Double) -> CTLine {
            let font = CTFontCreateWithName("SnellRoundhand" as CFString, size, nil)
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                    CGColor(red: 1, green: 0.91, blue: 0.73, alpha: 1)
            ]
            return CTLineCreateWithAttributedString(NSAttributedString(string: title, attributes: attributes))
        }
        let trial = titleLine(size: preferred)
        let maxWidth = Double(width) * 0.86
        let trialWidth = CTLineGetBoundsWithOptions(trial, .useGlyphPathBounds).width
        titleSize = preferred * min(1, maxWidth / max(1, trialWidth))
        line = titleLine(size: titleSize)
        lineBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        var pages: [Int: CGImage] = [:]
        var list: [FrameStrip] = []
        let contentWidth = Double(width) * 0.94
        let base = Double(height) * 0.085
        let bandCeiling = Double(height) * (title.isEmpty ? 0.81 : 0.68)
        for strip in project.strips {
            let points = strip.ordered
            guard let first = points.first, first.time.isFinite, first.time >= 0,
                  points.allSatisfy({ $0.time.isFinite && $0.position.isFinite &&
                      (0...1).contains($0.position) }),
                  zip(points, points.dropFirst()).allSatisfy({ $0.time < $1.time && $0.position <= $1.position }),
                  strip.x >= 0, strip.y >= 0, strip.width > 0, strip.height > 0,
                  strip.x + strip.width <= 1.000001, strip.y + strip.height <= 1.000001 else {
                throw RibbonError("Each strip needs a valid PDF crop and increasing cue times and positions.")
            }
            if pages[strip.page] == nil {
                pages[strip.page] = rasterPage(at: pdf, page: strip.page, width: min(3500, max(1600, width * 2)))
            }
            guard let page = pages[strip.page], let cropped = crop(page, strip), let image = tintInk(cropped)
            else { throw RibbonError("Could not render the crop on PDF page \(strip.page).") }
            let scale = min(contentWidth / Double(image.width), (bandCeiling - base) / Double(image.height))
            let imageWidth = scale * Double(image.width), imageHeight = scale * Double(image.height)
            let rect = CGRect(x: (Double(width) - imageWidth) / 2,
                              y: base + (bandCeiling - base - imageHeight) / 2,
                              width: imageWidth, height: imageHeight)
            list.append(FrameStrip(start: first.time, strip: strip, image: image, rect: rect))
        }
        frames = list.sorted { $0.start < $1.start }
        guard !frames.isEmpty else { throw RibbonError("Add and time at least one score strip.") }
        guard zip(frames, frames.dropFirst()).allSatisfy({ $0.start < $1.start }),
              hideAfter.map({ $0.isFinite && $0 > (frames.last?.start ?? 0) }) ?? true
        else { throw RibbonError("Strip start times must be unique and precede the hide time.") }
    }

    private func draw(at time: Double) {
        let ctx = buffer
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        let start = frames[0].start
        let fadeIn = min(1, max(0, (time - start + 0.45) / 0.45))
        let fadeOut = hideAfter.map { min(1, max(0, ($0 - time) / 0.62)) } ?? 1
        let opacity = fadeIn * fadeOut
        if opacity > 0 {
            let active = frames.last(where: { $0.start <= time + 0.000001 }) ?? frames[0]
            ctx.saveGState()
            ctx.setAlpha(opacity)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: height),
                                   options: [])
            ctx.interpolationQuality = .high
            ctx.draw(active.image, in: active.rect)
            let playhead = active.rect.minX + active.strip.position(at: time) * active.rect.width
            let headWidth = max(1.5, Double(width) / 530)
            ctx.setFillColor(red: 1, green: 0.69, blue: 0.38, alpha: 0.86)
            ctx.fill(CGRect(x: playhead - headWidth / 2, y: active.rect.minY + 1,
                            width: headWidth, height: max(2, active.rect.height - 2)))
            if !lineBounds.isEmpty {
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: (Double(width) - lineBounds.width) / 2 - lineBounds.minX,
                                           y: Double(height) * 0.72 - lineBounds.minY)
                ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: titleSize * 0.13,
                              color: CGColor(gray: 0, alpha: 0.85))
                CTLineDraw(line, ctx)
            }
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }
    }

    func image(at time: Double) -> CGImage? {
        draw(at: time)
        return buffer.makeImage()
    }

    func frame(at time: Double) -> Data {
        draw(at: time)
        return Data(bytesNoCopy: buffer.data!, count: width * height * 4, deallocator: .none)
    }
}

func export(project: Project, video: URL, pdf: URL, destination: URL,
            progress: @escaping (Double) -> Void) async throws {
    let encoder = try findFFmpeg()
    let asset = AVURLAsset(url: video)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw RibbonError("The recording has no video track.")
    }
    let size = try await track.load(.naturalSize)
    let transform = try await track.load(.preferredTransform)
    let oriented = CGRect(origin: .zero, size: size).applying(transform)
    let width = max(2, Int(oriented.width.rounded()) / 2 * 2)
    let height = max(2, Int(oriented.height.rounded()) / 2 * 2)
    let duration = try await asset.load(.duration).seconds
    let sourceRate = Double(try await track.load(.nominalFrameRate))
    let fps = project.preserveFrameRate && sourceRate.isFinite && sourceRate >= 12
        ? min(60, sourceRate) : 30
    guard duration.isFinite, duration > 0 else { throw RibbonError("The recording has no usable duration.") }
    let renderer = try RibbonRenderer(project: project, pdf: pdf, width: width, videoHeight: height)
    let fm = FileManager.default
    let scratch = fm.temporaryDirectory.appendingPathComponent("ScoreRibbon-\(UUID().uuidString)")
    try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: scratch) }
    let log = scratch.appendingPathComponent("ffmpeg.log")
    guard fm.createFile(atPath: log.path, contents: nil) else { throw RibbonError("Could not create the export log.") }
    let logHandle = try FileHandle(forWritingTo: log)
    defer { try? logHandle.close() }
    let temp = destination.deletingLastPathComponent().appendingPathComponent(".ScoreRibbon-\(UUID().uuidString).mp4")
    defer { try? fm.removeItem(at: temp) }
    let pipe = Pipe()
    let process = Process()
    process.executableURL = encoder
    process.standardInput = pipe
    process.standardError = logHandle
    let fpsArgument = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), fps)
    let descriptions = try await asset.loadTracks(withMediaType: .audio).first?.load(.formatDescriptions) ?? []
    let isAAC = descriptions.first.map { CMFormatDescriptionGetMediaSubType($0) == kAudioFormatMPEG4AAC } ?? false
    let audioArguments = isAAC ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "192k"]
    process.arguments = ["-hide_banner", "-loglevel", "error", "-i", video.path,
        "-f", "rawvideo", "-pixel_format", "bgra", "-video_size", "\(width)x\(renderer.height)",
        "-framerate", fpsArgument, "-i", "pipe:0",
        "-filter_complex", "[0:v:0]setpts=PTS-STARTPTS,scale=\(width):\(height),setsar=1,fps=\(fpsArgument)[bg];[bg][1:v]overlay=x=0:y=main_h-overlay_h:alpha=premultiplied:eof_action=pass[v]",
        "-map", "[v]", "-map", "0:a:0?", "-c:v", "libx264", "-preset", "fast", "-crf", "17",
        "-pix_fmt", "yuv420p"] + audioArguments + ["-movflags", "+faststart", temp.path]
    signal(SIGPIPE, SIG_IGN)
    try process.run()
    var writeFailure: Error?
    let count = Int(ceil(duration * fps))
    do {
        for index in 0..<count {
            try Task.checkCancellation()
            try pipe.fileHandleForWriting.write(contentsOf: renderer.frame(at: Double(index) / fps))
            if index % max(1, Int(fps / 2)) == 0 { progress(Double(index) / Double(count)) }
        }
    } catch {
        writeFailure = error
    }
    // FFmpeg encodes the rest of the recording before it exits, even after SIGTERM.
    // The partial file is discarded, so it can be killed.
    if writeFailure is CancellationError, process.isRunning { kill(process.processIdentifier, SIGKILL) }
    try? pipe.fileHandleForWriting.close()
    process.waitUntilExit()
    if writeFailure is CancellationError { throw CancellationError() }
    guard process.terminationStatus == 0, writeFailure == nil else {
        let detail = (try? String(contentsOf: log, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        throw RibbonError(detail.flatMap { $0.isEmpty ? nil : $0 } ?? writeFailure?.localizedDescription ?? "FFmpeg failed during export.")
    }
    if fm.fileExists(atPath: destination.path) {
        _ = try fm.replaceItemAt(destination, withItemAt: temp)
    } else {
        try fm.moveItem(at: temp, to: destination)
    }
    progress(1)
}
