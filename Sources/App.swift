import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class Editor: ObservableObject {
    @Published var project = Project()
    @Published var video: URL?
    @Published var pdf: URL?
    @Published var page = 1
    @Published var pageCount = 0
    @Published var pageImage: CGImage?
    @Published var selected: UUID?
    @Published var message = "Choose a recording and a PDF score to begin."
    @Published var progress: Double?
    @Published var recognizing = false
    @Published var language = "eng"
    @Published var engine: URL?
    @Published var models: URL?
    var busy: Bool { recognizing || progress != nil }
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var previewImage: CGImage?
    @Published var previewSize: CGSize = .zero
    @Published var isVideoReady = false
    private var previewRenderer: RibbonRenderer?
    let player = AVPlayer()
    private var observer: Any?
    private var itemObserver: NSKeyValueObservation?
    private var task: Task<Void, Never>?
    private var loadPDF: Task<Void, Never>?

    init() {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.08, preferredTimescale: 600),
                                                   queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, time.seconds.isFinite else { return }
                self.time = time.seconds
                if let renderer = self.previewRenderer { self.previewImage = renderer.image(at: self.time) }
                let duration = self.player.currentItem?.duration.seconds ?? 0
                if duration.isFinite { self.duration = duration }
            }
        }
    }

    var selectionIndex: Int? { project.strips.firstIndex { $0.id == selected } }

    func choose(_ types: [UTType]) -> URL? {
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = types
        return dialog.runModal() == .OK ? dialog.url : nil
    }

    func setVideo(_ url: URL) {
        clearPreview()
        video = url
        time = 0
        duration = 0
        isVideoReady = false
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        itemObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.isVideoReady = item.status == .readyToPlay
                if self.isVideoReady {
                    if self.message == "Opening linked media…" && self.pageImage != nil {
                        self.message = "Project opened."
                    }
                } else if item.status == .failed {
                    self.message = item.error?.localizedDescription ?? "The recording could not be opened."
                }
            }
        }
    }

    func setPDF(_ url: URL, page requestedPage: Int = 1) {
        clearPreview()
        loadPDF?.cancel()
        pdf = url
        page = 1
        pageCount = 0
        pageImage = nil
        showPage(requestedPage)
    }

    func showPage(_ number: Int) {
        guard let pdf, number > 0, (pageCount == 0 || number <= pageCount) else { return }
        loadPDF?.cancel()
        loadPDF = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> (Int, Int, CGImage?) in
                guard let doc = CGPDFDocument(pdf as CFURL), doc.numberOfPages > 0 else { return (0, 1, nil) }
                let page = min(number, doc.numberOfPages)
                return (doc.numberOfPages, page, rasterPage(at: pdf, page: page, width: 950))
            }.value
            guard !Task.isCancelled, let self, self.pdf == pdf else { return }
            self.pageCount = result.0
            self.page = result.1
            self.pageImage = result.2
            if result.2 == nil {
                self.message = "This PDF could not be read. Choose it directly to grant file access."
            } else if self.message == "Opening linked media…" && self.isVideoReady {
                self.message = "Project opened."
            }
        }
    }

    func seek(_ seconds: Double) {
        player.pause()
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 60000),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func step(to seconds: Double) { seek(min(max(0, seconds), duration)) }

    func addStrip(_ rect: CGRect) {
        let strip = Strip(page: page, x: rect.minX, y: rect.minY, width: rect.width, height: rect.height,
                          cues: [Cue(time: (time * 100).rounded() / 100, position: 0)])
        project.strips.append(strip)
        selected = strip.id
        message = "Strip added at \(time.formatted(.number.precision(.fractionLength(2)))) s. Click inside it to place a cue."
    }

    func addCue(_ point: CGPoint) {
        guard let index = selectionIndex else { return }
        let strip = project.strips[index]
        let bounds = CGRect(x: strip.x, y: strip.y, width: strip.width, height: strip.height)
        guard strip.page == page, bounds.contains(point) else { return }
        let fraction = min(1, max(0, (point.x - strip.x) / strip.width))
        let seconds = (time * 100).rounded() / 100
        let before = strip.cues.filter { $0.time < seconds }.max { $0.time < $1.time }
        let after = strip.cues.filter { $0.time > seconds }.min { $0.time < $1.time }
        guard fraction >= (before?.position ?? 0), fraction <= (after?.position ?? 1) else {
            message = "Move the video playhead so the new cue follows the preceding note."
            return
        }
        project.strips[index].cues.removeAll { $0.time == seconds }
        project.strips[index].cues.append(Cue(time: seconds, position: fraction))
        message = "Cue added at \(seconds.formatted(.number.precision(.fractionLength(2)))) s."
    }

    func select(_ id: UUID) {
        selected = id
        if let index = selectionIndex {
            let strip = project.strips[index]
            showPage(strip.page)
            if let start = strip.ordered.first?.time { seek(start) }
        }
    }

    func save() {
        let dialog = NSSavePanel()
        dialog.nameFieldStringValue = "Untitled.scoreribbon"
        dialog.allowedContentTypes = [UTType(filenameExtension: "scoreribbon") ?? .json]
        guard dialog.runModal() == .OK, let url = dialog.url else { return }
        do {
            var copy = project
            copy.video = video?.path ?? ""
            copy.pdf = pdf?.path ?? ""
            try projectData(copy).write(to: url, options: .atomic)
            message = "Project saved."
        } catch { message = error.localizedDescription }
    }

    func open() {
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = [UTType(filenameExtension: "scoreribbon") ?? .json, .json]
        dialog.canChooseDirectories = true
        dialog.message = "Choose a Score Ribbon project file or its containing folder."
        guard dialog.runModal() == .OK, let selectedURL = dialog.url else { return }
        do {
            let url: URL
            if selectedURL.hasDirectoryPath {
                let projects = try FileManager.default.contentsOfDirectory(at: selectedURL, includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension.lowercased() == "scoreribbon" }
                guard projects.count == 1, let onlyProject = projects.first else {
                    message = "Choose a folder with one .scoreribbon project, or select the project file."
                    return
                }
                url = onlyProject
            } else {
                url = selectedURL
            }
            let value = try JSONDecoder().decode(Project.self, from: Data(contentsOf: url))
            clearPreview()
            loadPDF?.cancel()
            project = value
            video = nil
            isVideoReady = false
            pdf = nil
            pageCount = 0
            pageImage = nil
            selected = project.strips.first?.id
            player.replaceCurrentItem(with: nil)
            let (video, pdf) = mediaURLs(for: value, relativeTo: url)
            if (try? video.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { setVideo(video) }
            if (try? pdf.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                setPDF(pdf, page: project.strips.first?.page ?? 1)
            }
            if let start = project.strips.first?.ordered.first?.time { seek(start) }
            message = self.video != nil && self.pdf != nil ? "Opening linked media…" : "Choose the original recording and PDF to relink this project."
        } catch { message = error.localizedDescription }
    }

    func clearPreview() {
        if previewRenderer != nil {
            previewRenderer = nil
            previewImage = nil
        }
    }

    func togglePreview() {
        if previewRenderer != nil { clearPreview(); return }
        guard let pdf, let size = player.currentItem?.presentationSize, size.width > 0, size.height > 0 else {
            message = "Wait for the video to finish opening."
            return
        }
        do {
            let scale = min(1, 1000 / size.width)
            let renderer = try RibbonRenderer(project: project, pdf: pdf, width: max(2, Int(size.width * scale)),
                                              videoHeight: max(2, Int(size.height * scale)))
            previewSize = size
            previewRenderer = renderer
            previewImage = renderer.image(at: time)
        } catch { message = error.localizedDescription }
    }

    func chooseModelFolder() {
        let dialog = NSOpenPanel()
        dialog.canChooseFiles = false
        dialog.canChooseDirectories = true
        dialog.message = "Choose the folder containing the Audiveris OCR language models (.traineddata)."
        if dialog.runModal() == .OK { models = dialog.url }
    }

    func startRecognition() {
        guard let pdf else { return }
        let executable: URL
        do {
            if let found = try? audiveris(at: engine) {
                executable = found
            } else {
                guard let choice = choose([.applicationBundle]) else {
                    message = "Install Audiveris, then choose Audiveris.app to recognize the score."
                    return
                }
                executable = try audiveris(at: choice)
                engine = choice
            }
        } catch { message = error.localizedDescription; return }
        let dialog = NSSavePanel()
        dialog.nameFieldStringValue = pdf.deletingPathExtension().lastPathComponent + " - MusicXML"
        dialog.message = "Save a new folder with the editable MusicXML and an Audiveris project."
        guard dialog.runModal() == .OK, let output = dialog.url else { return }
        guard !FileManager.default.fileExists(atPath: output.path) else {
            message = "Choose a new folder name for the recognition output."
            return
        }
        let language = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let models = self.models
        recognizing = true
        message = "Recognizing notes and lyrics locally…"
        task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let scores = try await recognize(pdf: pdf, output: output, language: language,
                                                 engine: executable, models: models)
                await self?.finish("Saved \(scores.count) editable score file(s). Review the notes and lyrics before using them.")
                await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting(scores) }
            } catch is CancellationError {
                await self?.finish("Recognition canceled.")
            } catch { await self?.finish(error.localizedDescription) }
        }
    }

    func startExport() {
        guard let video, let pdf else { return }
        let dialog = NSSavePanel()
        dialog.nameFieldStringValue = (project.title.isEmpty ? "Performance" : project.title) + ".mp4"
        dialog.allowedContentTypes = [.mpeg4Movie]
        guard dialog.runModal() == .OK, let url = dialog.url else { return }
        guard url.standardizedFileURL.resolvingSymlinksInPath() != video.standardizedFileURL.resolvingSymlinksInPath()
        else { message = "Choose a different filename from the original recording."; return }
        player.pause()
        progress = 0
        message = "Rendering video…"
        let snapshot = project
        task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await export(project: snapshot, video: video, pdf: pdf, destination: url) { [weak self] fraction in
                    Task { @MainActor in
                        if self?.progress != nil { self?.progress = fraction }
                    }
                }
                await self?.finish("Exported \(url.lastPathComponent).")
            } catch is CancellationError {
                await self?.finish("Export canceled.")
            } catch { await self?.finish(error.localizedDescription) }
        }
    }

    func cancelExport() { task?.cancel() }

    private func finish(_ status: String) {
        progress = nil
        recognizing = false
        message = status
        task = nil
    }
}

func projectData(_ project: Project) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try encoder.encode(project)
}

func mediaURLs(for project: Project, relativeTo url: URL) -> (URL, URL) {
    func location(_ path: String) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return url.deletingLastPathComponent().appendingPathComponent(path)
    }
    return (location(project.video), location(project.pdf))
}

struct MoviePlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

struct ScorePage: View {
    @ObservedObject var editor: Editor
    let image: CGImage
    @State private var dragStart: CGPoint?
    @State private var dragEnd: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let ratio = min(geometry.size.width / CGFloat(image.width), geometry.size.height / CGFloat(image.height))
            let width = CGFloat(image.width) * ratio
            let height = CGFloat(image.height) * ratio
            ZStack(alignment: .topLeading) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: width, height: height)
                ForEach(editor.project.strips.filter { $0.page == editor.page }) { strip in
                    let isSelected = editor.selected == strip.id
                    let box = CGRect(x: strip.x * width, y: strip.y * height,
                                     width: strip.width * width, height: strip.height * height)
                    Rectangle().fill(Color.orange.opacity(isSelected ? 0.14 : 0.05))
                        .overlay(Rectangle().strokeBorder(.orange.opacity(isSelected ? 1 : 0.45),
                                                          lineWidth: isSelected ? 2 : 1))
                        .frame(width: box.width, height: box.height)
                        .offset(x: box.minX, y: box.minY)
                    if isSelected {
                        ForEach(strip.cues) { cue in
                            Rectangle().fill(.orange).frame(width: 1.5, height: box.height)
                                .offset(x: box.minX + cue.position * box.width, y: box.minY)
                        }
                    }
                }
                if let start = dragStart, let end = dragEnd {
                    let box = rect(start, end)
                    Rectangle().fill(.orange.opacity(0.2))
                        .overlay(Rectangle().strokeBorder(.orange, lineWidth: 2))
                        .frame(width: box.width, height: box.height)
                        .offset(x: box.minX, y: box.minY)
                }
            }
            .frame(width: width, height: height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    dragStart = limited(value.startLocation, width, height)
                    dragEnd = limited(value.location, width, height)
                }
                .onEnded { value in
                    defer { dragStart = nil; dragEnd = nil }
                    let point = limited(value.location, width, height)
                    let box = rect(limited(value.startLocation, width, height), point)
                    if box.width > 12 && box.height > 8 {
                        editor.addStrip(CGRect(x: box.minX / width, y: box.minY / height,
                                               width: box.width / width, height: box.height / height))
                    } else {
                        editor.addCue(CGPoint(x: point.x / width, y: point.y / height))
                    }
                })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func limited(_ point: CGPoint, _ width: CGFloat, _ height: CGFloat) -> CGPoint {
        CGPoint(x: min(max(0, point.x), width), y: min(max(0, point.y), height))
    }

    private func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}

struct EditorView: View {
    @StateObject var editor = Editor()

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Button("Open Project") { editor.open() }
                Button("Save Project") { editor.save() }
                Divider().frame(height: 19)
                Button(editor.video?.lastPathComponent ?? "Choose Video…") {
                    if let url = editor.choose([.movie, .mpeg4Movie]) { editor.setVideo(url) }
                }
                Button(editor.pdf?.lastPathComponent ?? "Choose Score PDF…") {
                    if let url = editor.choose([.pdf]) { editor.setPDF(url) }
                }
                Spacer()
                Button("Export MP4…") { editor.startExport() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!editor.isVideoReady || editor.pageImage == nil || editor.project.strips.isEmpty)
            }
            .disabled(editor.busy)
            HSplitView {
                VStack(alignment: .leading, spacing: 9) {
                    if editor.video != nil {
                        MoviePlayer(player: editor.player)
                            .overlay {
                                if let image = editor.previewImage {
                                    GeometryReader { geometry in
                                        let video = editor.previewSize
                                        let factor = min(geometry.size.width / video.width, geometry.size.height / video.height)
                                        let renderWidth = video.width * factor
                                        let renderHeight = video.height * factor
                                        Image(decorative: image, scale: 1).resizable()
                                            .frame(width: renderWidth, height: renderWidth * CGFloat(image.height) / CGFloat(image.width))
                                            .frame(width: renderWidth, height: renderHeight, alignment: .bottom)
                                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    }
                                    .allowsHitTesting(false)
                                }
                            }
                            .frame(minHeight: 170, idealHeight: 265, maxHeight: 330)
                    } else {
                        ContentUnavailableView("Performance Video", systemImage: "video")
                            .frame(height: 190)
                    }
                    HStack {
                        Button("−0.1 s") { editor.step(to: editor.time - 0.1) }
                        Text(editor.time.formatted(.number.precision(.fractionLength(2))) + " s")
                            .monospacedDigit().frame(minWidth: 66)
                        Button("+0.1 s") { editor.step(to: editor.time + 0.1) }
                        Spacer()
                        Button("Hide Overlay Here") { editor.project.hideAfter = editor.time }
                        if let end = editor.project.hideAfter {
                            Button(end.formatted(.number.precision(.fractionLength(1))) + " s ×") {
                                editor.project.hideAfter = nil
                            }
                            .help("Clear hide time")
                        }
                    }
                    .disabled(editor.video == nil)
                    Divider()
                    HStack {
                        TextField("Name above the score", text: $editor.project.title)
                            .textFieldStyle(.roundedBorder)
                        Button(editor.previewImage == nil ? "Preview Overlay" : "Hide Preview") { editor.togglePreview() }
                            .disabled(!editor.isVideoReady || editor.pageImage == nil || editor.project.strips.isEmpty)
                    }
                    Toggle("Keep source frame rate (up to 60 fps)", isOn: $editor.project.preserveFrameRate)
                    HStack {
                        Button("Recognize to MusicXML…") { editor.startRecognition() }
                            .disabled(editor.pdf == nil)
                        TextField("OCR language", text: $editor.language)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 86)
                            .help("Tesseract language code, for example eng or ita+eng")
                        Menu("OCR Setup") {
                            Button("Choose Audiveris…") { editor.engine = editor.choose([.applicationBundle]) }
                            Button("Choose Language Model Folder…") { editor.chooseModelFolder() }
                        }
                        Spacer(minLength: 0)
                    }
                    Text("Score strips").font(.headline)
                    stripList
                    if let index = editor.selectionIndex {
                        cueList(index)
                    }
                }
                .frame(minWidth: 430, idealWidth: 485, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.trailing, 10)
                VStack(spacing: 9) {
                    HStack {
                        Button { editor.showPage(editor.page - 1) } label: { Image(systemName: "chevron.left") }
                            .disabled(editor.page <= 1)
                        Spacer()
                        Text(editor.pageCount > 0 ? "Page \(editor.page) of \(editor.pageCount)" : "Score PDF")
                        Spacer()
                        Button { editor.showPage(editor.page + 1) } label: { Image(systemName: "chevron.right") }
                            .disabled(editor.page >= editor.pageCount)
                    }
                    if let image = editor.pageImage {
                        ScorePage(editor: editor, image: image)
                        Text("Drag around a system to start a strip at the current time. Seek to a note and click its position to add a cue.")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    } else {
                        ContentUnavailableView("Sheet Music", systemImage: "music.note.list")
                    }
                }
                .frame(minWidth: 340, idealWidth: 425, maxWidth: .infinity, maxHeight: .infinity)
                .padding(.leading, 10)
            }
            .disabled(editor.busy)
            Divider()
            HStack {
                Text(editor.message).font(.caption).textSelection(.enabled)
                Spacer()
                if let progress = editor.progress {
                    ProgressView(value: progress).frame(width: 125)
                } else if editor.recognizing {
                    ProgressView().controlSize(.small)
                }
                if editor.busy { Button("Cancel") { editor.cancelExport() } }
            }
        }
        .padding(16)
        .frame(minWidth: 840, minHeight: 650)
        .onChange(of: editor.project) { _, _ in editor.clearPreview() }
    }

    private var stripList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(editor.project.strips) { strip in
                    HStack {
                        Button {
                            editor.select(strip.id)
                        } label: {
                            HStack {
                                Image(systemName: editor.selected == strip.id ? "circle.inset.filled" : "circle")
                                Text("Page \(strip.page) · \((strip.ordered.first?.time ?? 0).formatted(.number.precision(.fractionLength(2)))) s")
                            }
                        }.buttonStyle(.plain)
                        Spacer()
                        Text("\(strip.cues.count) cues").font(.caption).foregroundStyle(.secondary)
                        Button {
                            editor.project.strips.removeAll { $0.id == strip.id }
                            if editor.selected == strip.id { editor.selected = nil }
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .help("Remove score strip")
                    }
                    .padding(.horizontal, 6).padding(.vertical, 4)
                }
            }
        }
        .frame(minHeight: 60, maxHeight: 135)
    }

    private func cueList(_ index: Int) -> some View {
        ScrollView {
            VStack(alignment: .leading) {
                ForEach(editor.project.strips[index].ordered) { cue in
                    HStack {
                        Button(cue.time.formatted(.number.precision(.fractionLength(2))) + " s") {
                            editor.seek(cue.time)
                        }.buttonStyle(.plain).monospacedDigit()
                        Text(cue.position.formatted(.percent.precision(.fractionLength(0))))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if editor.project.strips[index].cues.count > 1 {
                            Button {
                                editor.project.strips[index].cues.removeAll { $0.id == cue.id }
                            } label: { Image(systemName: "xmark.circle") }
                                .buttonStyle(.borderless)
                                .help("Remove cue")
                        }
                    }
                }
            }.padding(.horizontal, 6)
        }.frame(minHeight: 45, maxHeight: 125)
    }
}

struct ScoreRibbonApp: App {
    var body: some Scene {
        WindowGroup("Score Ribbon") { EditorView() }
            .defaultSize(width: 1000, height: 755)
    }
}

@main
enum Entry {
    static func main() async {
        let args = CommandLine.arguments
        if args.count == 1 {
            await MainActor.run { ScoreRibbonApp.main() }
        } else if args.count == 4, args[1] == "render" {
            do {
                let url = URL(fileURLWithPath: args[2])
                let destination = URL(fileURLWithPath: args[3])
                let project = try JSONDecoder().decode(Project.self, from: Data(contentsOf: url))
                let (video, pdf) = mediaURLs(for: project, relativeTo: url)
                guard destination.standardizedFileURL.resolvingSymlinksInPath() != video.standardizedFileURL.resolvingSymlinksInPath(),
                      destination.standardizedFileURL.resolvingSymlinksInPath() != pdf.standardizedFileURL.resolvingSymlinksInPath()
                else { throw RibbonError("The output path must differ from the inputs.") }
                try await export(project: project, video: video, pdf: pdf, destination: destination) { fraction in
                    print("\rRendering \(Int(fraction * 100))%", terminator: "")
                    fflush(stdout)
                }
                print("\nExported \(destination.path)")
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        } else if args.count == 5, args[1] == "recognize" {
            do {
                let files = try await recognize(pdf: URL(fileURLWithPath: args[2]),
                                                output: URL(fileURLWithPath: args[3]),
                                                language: args[4], engine: nil, models: nil)
                for file in files { print(file.path) }
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        } else {
            print("""
                Usage: ScoreRibbon render PROJECT.scoreribbon OUTPUT.mp4
                       ScoreRibbon recognize SCORE.pdf NEW_OUTPUT_FOLDER OCR_LANGUAGE
                """)
            exit(args.contains("--help") ? 0 : 2)
        }
    }
}
