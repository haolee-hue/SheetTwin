import SwiftUI
import PhotosUI
import VisionKit
import UIKit
import AVFoundation
import JavaScriptCore
import UniformTypeIdentifiers

@main
struct TableLensApp: App {
    var body: some Scene {
        WindowGroup { TableScreen().tint(Color(red: 0.03, green: 0.39, blue: 0.29)) }
    }
}

struct GridDraft: Decodable {
    struct Cell: Decodable, Identifiable {
        var r: Int
        var c: Int
        var rs: Int
        var cs: Int
        var text: String
        var fill: String
        var ink: String
        var borderColor: String
        var borders: [String: String]
        var size: Double
        var bold: Bool
        var italic: Bool
        var align: String
        var valign: String
        var wrap: Bool

        var id: String { "\(r)-\(c)" }
    }

    var rows: [Double]
    var cols: [Double]
    var cells: [Cell]
}

enum WorkbookEngine {
    struct Result: Sendable {
        let normalizedJSON: String
        let data: Data
    }

    static func export(_ json: String, photo: Data, width: Int, height: Int) async throws -> Result {
        try await Task.detached(priority: .userInitiated) {
            guard let script = Bundle.main.url(forResource: "Workbook", withExtension: "js"),
                  let context = JSContext() else {
                throw TableError.message("找不到 Excel 导出组件。")
            }
            let code = try String(contentsOf: script, encoding: .utf8)
            context.evaluateScript(code)
            if let exception = context.exception, !exception.isUndefined {
                throw TableError.message("Excel 导出组件未能启动。")
            }
            guard let preview = context.objectForKeyedSubscript("gridForPreview"),
                  let export = context.objectForKeyedSubscript("buildWorkbook") else {
                throw TableError.message("找不到 Excel 导出入口。")
            }
            let normalized = preview.call(withArguments: [json])
            guard let clean = normalized, clean.isString, let cleanJSON = clean.toString() else {
                throw TableError.message("表格结构不完整、有重叠单元格或超出范围。请把主表格拍清楚后重试。")
            }
            let value = export.call(withArguments: [cleanJSON, photo.base64EncodedString(), width, height])
            guard let value, value.isString, let encoded = value.toString(),
                  let data = Data(base64Encoded: encoded), data.starts(with: [0x50, 0x4b, 0x03, 0x04]) else {
                throw TableError.message("没有生成有效的 Excel 文件。")
            }
            return Result(normalizedJSON: cleanJSON, data: data)
        }.value
    }
}

struct PreparedPhoto {
    let image: UIImage
    let jpeg: Data

    init(_ image: UIImage) throws {
        let longEdge = max(image.size.width, image.size.height)
        guard longEdge > 0 else { throw TableError.message("无法读取照片。") }
        let scale = min(1, 2600 / longEdge)
        let size = CGSize(width: max(1, (image.size.width * scale).rounded()),
                          height: max(1, (image.size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = rendered.jpegData(compressionQuality: 0.93) else {
            throw TableError.message("无法准备照片。")
        }
        self.image = rendered
        self.jpeg = jpeg
    }
}

struct ExcelDocument: FileDocument {
    static let excelType = UTType(filenameExtension: "xlsx") ?? UTType(importedAs: "org.openxmlformats.spreadsheetml.sheet")
    static var readableContentTypes: [UTType] { [excelType] }
    let contents: Data

    init(contents: Data) { self.contents = contents }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        contents = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: contents)
    }
}

@MainActor
struct TableScreen: View {
    @State private var photo: PreparedPhoto?
    @State private var picker: PhotosPickerItem?
    @State private var working = false
    @State private var importBusy = false
    @State private var showCamera = false
    @State private var showKey = false
    @State private var showExport = false
    @State private var confirmUpload = false
    @State private var key = PrivateKey.read()
    @State private var progress = ""
    @State private var status = ""
    @State private var errorText: String?
    @State private var result: GridDraft?
    @State private var document: ExcelDocument?
    @State private var useDemo = false
    @State private var job: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 21) {
                    VStack(alignment: .leading, spacing: 7) {
                        Image(systemName: "tablecells.badge.ellipsis").font(.system(size: 30))
                            .foregroundColor(.accentColor).accessibilityHidden(true)
                        Text("拍一张，变成可编辑表格").font(.title2.bold())
                        Text("对准主表格拍一页。生成的 Excel 有可编辑表格和扫描图对照两张工作表。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button(action: camera) { Label("拍摄扫描", systemImage: "camera") }
                            .buttonStyle(.borderedProminent)
                        PhotosPicker(selection: $picker, matching: .images) { Label("选照片", systemImage: "photo") }
                            .buttonStyle(.bordered)
                    }
                    .disabled(working || importBusy)

                    if let photo {
                        Image(uiImage: photo.image).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 420)
                            .background(Color(uiColor: .secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .accessibilityLabel("待识别的表格照片")
                        if !useDemo {
                            Button {
                                if key.isEmpty { showKey = true }
                                else { confirmUpload = true }
                            } label: { Label(key.isEmpty ? "设置 DeepSeek API Key" : "识别并还原", systemImage: "viewfinder") }
                            .buttonStyle(.borderedProminent)
                            .disabled(working || importBusy)
                        }
                    } else {
                        Text("还没有扫描。建议裁到表格边缘，保留完整的四边。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }

                    if working {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(progress)
                            Spacer()
                            Button("取消") { job?.cancel() }.buttonStyle(.borderless)
                        }.font(.subheadline)
                    } else if importBusy {
                        ProgressView("正在读取照片…")
                    }

                    if let result {
                        VStack(alignment: .leading, spacing: 9) {
                            Text(useDemo ? "内置样例预览" : "版式预览").font(.headline)
                            Text("\(result.rows.count) 行 × \(result.cols.count) 列 · 导出前对照照片查看")
                                .font(.footnote).foregroundStyle(.secondary)
                            GridPreview(grid: result)
                        }
                        Button {
                            showExport = true
                        } label: { Label("导出 Excel", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent)
                        .disabled(working || document == nil || importBusy)
                        Text("Editable：可编辑单元格。Scan：扫描图。复杂底图、阴影和手写内容不保证一致。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
                }.padding(20)
            }
            .navigationTitle("拍照转 Excel")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button { showKey = true } label: { Label("DeepSeek API Key", systemImage: "key") }
                        Button(action: loadDemo) { Label("体验样例（不上传）", systemImage: "tablecells") }
                            .disabled(working || importBusy)
                    } label: { Label("设置", systemImage: "ellipsis.circle") }
                }
            }
        }
        .sheet(isPresented: $showKey) { KeySheet(value: $key) }
        .fullScreenCover(isPresented: $showCamera) {
            ScanCamera { outcome in
                showCamera = false
                switch outcome {
                case .success(let image): if let image { setPhoto(image) }
                case .failure(let error): errorText = error.localizedDescription
                }
            }.ignoresSafeArea()
        }
        .fileExporter(isPresented: $showExport, document: document, contentType: ExcelDocument.excelType,
                      defaultFilename: "TableLens-\(Date.now.formatted(.iso8601.year().month().day()))") { outcome in
            switch outcome {
            case .success: status = "Excel 已导出，可在「文件」中用 Excel 打开。"
            case .failure(let error): errorText = error.localizedDescription
            }
        }
        .confirmationDialog("上传这一张表格照片？", isPresented: $confirmUpload, titleVisibility: .visible) {
            Button("上传照片并识别") { start() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("照片和识别内容会发送给 DeepSeek，用于 OCR 和布局重建，可能消耗 API 额度。请勿上传未获授权的隐私资料。")
        }
        .alert("无法完成", isPresented: Binding(
            get: { errorText != nil }, set: { if !$0 { errorText = nil } }
        )) {
            Button("好", role: .cancel) { errorText = nil }
        } message: { Text(errorText ?? "") }
        .task(id: picker) {
            guard let item = picker else { return }
            importBusy = true
            defer { if picker == item { picker = nil; importBusy = false } }
            do {
                guard let bytes = try await item.loadTransferable(type: Data.self),
                      let image = UIImage(data: bytes) else { throw TableError.message("相册没有返回可读取的图片。") }
                try Task.checkCancellation()
                if picker == item { setPhoto(image) }
            } catch is CancellationError {
            } catch {
                if picker == item { errorText = error.localizedDescription }
            }
        }
    }

    private func setPhoto(_ image: UIImage) {
        do {
            photo = try PreparedPhoto(image)
            result = nil
            document = nil
            useDemo = false
            status = ""
        } catch { errorText = error.localizedDescription }
    }

    private func camera() {
        guard VNDocumentCameraViewController.isSupported else {
            errorText = "当前设备不支持文档扫描。可从相册选一张表格照片。"
            return
        }
        Task {
            let auth = AVCaptureDevice.authorizationStatus(for: .video)
            if auth == .authorized {
                showCamera = true
            } else if auth == .notDetermined, await AVCaptureDevice.requestAccess(for: .video) {
                showCamera = true
            } else {
                errorText = "没有相机权限。请在 iPhone 设置中开启，或从相册选照片。"
            }
        }
    }

    private func start() {
        guard let photo, !key.isEmpty, !working else { return }
        let apiKey = key
        useDemo = false
        result = nil
        document = nil
        status = ""
        working = true
        progress = "正在用 DeepSeek 读表格文字…"
        job = Task {
            defer { working = false; job = nil }
            do {
                let ocr = try await DeepSeekTable.recognize(photo.jpeg, key: apiKey)
                try Task.checkCancellation()
                progress = "正在还原行列、合并格和样式…"
                let json = try await DeepSeekTable.reconstruct(photo.jpeg, ocr: ocr, key: apiKey)
                try Task.checkCancellation()
                progress = "正在生成 Excel…"
                try await apply(json, photo: photo)
            } catch {
                if Task.isCancelled { status = "已取消。已经发送的请求可能仍会计费。" }
                else { errorText = error.localizedDescription }
            }
        }
    }

    private func loadDemo() {
        guard !working, let url = Bundle.main.url(forResource: "Demo", withExtension: "jpg"),
              let jsonURL = Bundle.main.url(forResource: "Demo", withExtension: "json"),
              let image = UIImage(contentsOfFile: url.path) else { return }
        do {
            let example = try PreparedPhoto(image)
            let json = try String(contentsOf: jsonURL, encoding: .utf8)
            photo = example
            result = nil
            document = nil
            useDemo = true
            status = ""
            working = true
            progress = "正在生成样例 Excel…"
            job = Task {
                defer { working = false; job = nil }
                do {
                    try await apply(json, photo: example)
                    status = "这是内置样例，并未调用 DeepSeek。"
                } catch {
                    if !Task.isCancelled { errorText = error.localizedDescription }
                }
            }
        } catch { errorText = error.localizedDescription }
    }

    private func apply(_ json: String, photo: PreparedPhoto) async throws {
        let data = try await WorkbookEngine.export(json, photo: photo.jpeg,
            width: Int(photo.image.size.width), height: Int(photo.image.size.height))
        try Task.checkCancellation()
        let preview = try JSONDecoder().decode(GridDraft.self, from: Data(data.normalizedJSON.utf8))
        result = preview
        document = ExcelDocument(contents: data.data)
    }
}

struct GridPreview: View {
    let grid: GridDraft

    private func positions(_ values: [Double]) -> [Double] {
        values.reduce(into: [0.0]) { all, value in all.append(all[all.count-1]+value) }
    }

    var body: some View {
        let x = positions(grid.cols)
        let y = positions(grid.rows)
        let scale = min(1.0, 840.0 / max(1.0, x.last ?? 1.0), 1700.0 / max(1.0, y.last ?? 1.0))
        ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                Color.white
                ForEach(grid.cells) { cell in
                    let w = (x[cell.c+cell.cs]-x[cell.c])*scale
                    let h = (y[cell.r+cell.rs]-y[cell.r])*scale
                    let horizontal: HorizontalAlignment = cell.align == "center" ? .center : (cell.align == "right" ? .trailing : .leading)
                    let vertical: VerticalAlignment = cell.valign == "top" ? .top : (cell.valign == "bottom" ? .bottom : .center)
                    let color = Color(hexRGB: cell.ink, fallback: .black)
                    let font = Font.system(size: max(6, cell.size*scale*1.2), weight: cell.bold ? .bold : .regular)
                    Text(cell.text)
                        .font(cell.italic ? font.italic() : font)
                        .foregroundStyle(color)
                        .lineLimit(cell.wrap ? nil : 1)
                        .padding(.horizontal, 3)
                        .frame(width: w, height: h, alignment: Alignment(horizontal: horizontal, vertical: vertical))
                        .background(Color(hexRGB: cell.fill, fallback: .white))
                        .overlay(alignment: .leading) { edge(cell, side: "left", vertical: true) }
                        .overlay(alignment: .trailing) { edge(cell, side: "right", vertical: true) }
                        .overlay(alignment: .top) { edge(cell, side: "top", vertical: false) }
                        .overlay(alignment: .bottom) { edge(cell, side: "bottom", vertical: false) }
                        .clipped()
                        .offset(x: x[cell.c]*scale, y: y[cell.r]*scale)
                }
            }
            .frame(width: (x.last ?? 1)*scale, height: (y.last ?? 1)*scale)
        }
        .frame(height: min(360, max(52,(y.last ?? 1)*scale)))
        .background(.white)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    @ViewBuilder
    private func edge(_ cell: GridDraft.Cell, side: String, vertical: Bool) -> some View {
        if let style = cell.borders[side], !style.isEmpty {
            let thickness: CGFloat = ["medium", "thick", "double"].contains(style) ? 2 : 0.7
            Rectangle().fill(Color(hexRGB: cell.borderColor, fallback: .black))
                .frame(width: vertical ? thickness : nil, height: vertical ? nil : thickness)
        }
    }
}

extension Color {
    fileprivate init(hexRGB: String, fallback: Color) {
        guard hexRGB.count == 6, let n = Int(hexRGB, radix: 16) else { self = fallback; return }
        self = Color(red: Double((n >> 16) & 255)/255, green: Double((n >> 8) & 255)/255, blue: Double(n & 255)/255)
    }
}

struct KeySheet: View {
    @Binding var value: String
    @Environment(\.dismiss) private var dismiss
    @State private var entry = ""
    @State private var errorText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("个人测试") {
                    SecureField("DeepSeek API Key", text: $entry)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("Key 只保存在本机钥匙串。正式对外发布时不要把共用 Key 放进 App。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !value.isEmpty { Button("移除已存 Key", role: .destructive) { save("") } }
                if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
            }
            .navigationTitle("DeepSeek 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save(entry) }.disabled(entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func save(_ input: String) {
        do {
            try PrivateKey.save(input)
            value = PrivateKey.read()
            dismiss()
        } catch { errorText = error.localizedDescription }
    }
}

@MainActor
struct ScanCamera: UIViewControllerRepresentable {
    let finish: (Result<UIImage?, Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let finish: (Result<UIImage?, Error>) -> Void
        init(_ finish: @escaping (Result<UIImage?, Error>) -> Void) { self.finish = finish }
        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { finish(.success(nil)) }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            finish(.failure(error))
        }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            guard scan.pageCount == 1 else {
                finish(.failure(TableError.message("第一版每次处理一张图。请只扫描一页后保存。")))
                return
            }
            finish(.success(scan.imageOfPage(at: 0)))
        }
    }
}
