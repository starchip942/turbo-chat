import CryptoKit
import Foundation
import Observation

/// The two models: Liquid's official 4-bit files, each with its DFlash2 drafter.
enum ModelKind: String, Codable, CaseIterable, Identifiable {
  case text, vision
  var id: String { rawValue }
  var name: String { self == .text ? "LFM3 1.7B" : "LFM3 Vision 2B" }
  var blurb: String { self == .text ? "Fastest for text" : "Text and photos" }

  struct File { let url: URL; let bytes: Int64; let sha256: String }
  /// The official downloads, pinned: target, drafter[, vision part].
  var downloads: [File] {
    func hf(_ repo: String, _ rev: String, _ name: String) -> URL { URL(string: "https://huggingface.co/LiquidAI/\(repo)/resolve/\(rev)/\(name)")! }
    switch self {
    case .text:
      return [
        File(url: hf("LFM3-1.7B-GGUF", "cd0c74c575b5c416f3011b5b4c298077f26ca8c2", "LFM3-1.7B-QAD-Q4_0.gguf"), bytes: 1_049_615_680,
             sha256: "43a7d09a0e9cba91b63eb7052488b9564569bddfd65754d2e426465e572a7452"),
        File(url: hf("LFM3-1.7B-DFlash2-GGUF", "d061c25fbbc1c516a1e0ff077e0195bf860d2277", "LFM3-1.7B-DFlash2-Q4_0.gguf"), bytes: 231_948_000,
             sha256: "21f902addbb3c402f022a63fc2b06f94393eccc091de3c9da7f61451ddd63707"),
      ]
    case .vision:
      return [
        File(url: hf("LFM3-VL-2B-GGUF", "1add221a5ea6c047fcf1eaaf2d247939d7cf8849", "LFM3-VL-2B-QAD-Q4_0.gguf"), bytes: 1_049_615_648,
             sha256: "621c455376cb96a20891697deb9975c6fb47dd5ea98ed3ad1f3b7e8f24f0b1e6"),
        File(url: hf("LFM3-VL-2B-DFlash2-GGUF", "029d22bdaef815fd6ec44e9a6b01521b947a1729", "LFM3-VL-2B-DFlash2-Q4_0.gguf"), bytes: 231_948_064,
             sha256: "f6df837d96a28440f252450cabc8ba9555300eb86f68231c75ffeac9c596feeb"),
        File(url: hf("LFM3-VL-2B-GGUF", "1add221a5ea6c047fcf1eaaf2d247939d7cf8849", "mmproj-LFM3-VL-2B-F16.gguf"), bytes: 378_996_032,
             sha256: "1d8e6e58eefc093e09d6332f081516e1ddbd5b35cfca7f35463fb270db230b1e"),
      ]
    }
  }
  /// The engine's files the converter makes from them: name, size and SHA-256 (the same as Liquid's own converter's).
  var engineFiles: [(name: String, bytes: Int64, sha256: String)] {
    switch self {
    case .text:
      return [("target.bin", 1_497_628_672, "18cb076755c818e215a65c5d1c884d494ea0c0516bf12953701f94fd5b957f83"),
              ("draft.bin", 307_363_840, "f98328815072ee4f66a68e9c93290f635a68d4f88b89ccf572c0a238858c8a04")]
    case .vision:
      return [("target.bin", 1_497_628_672, "14abc39f3636aba33f5b486b22be1fda553bd814deb3578653431b98e7ca5670"),
              ("draft.bin", 389_349_376, "7b7b4c4fd06715985adf6b0fa6b0b509f090d1136c99bf02d968895565917f51"),
              ("tower.bin", 378_778_624, "8320c3ad9ad08fb33fe492fcf780cbed1d22bd2649050a68b3312da49e112dbc")]
    }
  }
  var downloadBytes: Int64 { downloads.reduce(0) { $0 + $1.bytes } }
  var storedBytes: Int64 { engineFiles.reduce(0) { $0 + $1.bytes } }
  var folder: URL { appFolder.appendingPathComponent("models/\(rawValue)", isDirectory: true) }
  func file(_ name: String) -> String { folder.appendingPathComponent(name).path }
  var installed: Bool {
    engineFiles.allSatisfy { f in
      (try? FileManager.default.attributesOfItem(atPath: file(f.name))[.size] as? Int64) == f.bytes
    } && FileManager.default.fileExists(atPath: file("ready"))
  }
}

let appFolder: URL = {
  let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("TurboChat", isDirectory: true)
  try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
  return d
}()

struct AppError: LocalizedError {
  let message: String
  init(_ m: String) { message = m }
  var errorDescription: String? { message }
}

func sizeText(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

func sha256(of path: String) throws -> String {
  guard let f = FileHandle(forReadingAtPath: path) else { throw AppError("A model file is missing.") }
  defer { try? f.close() }
  var h = SHA256()
  while let d = try autoreleasepool(invoking: { try f.read(upToCount: 8 << 20) }), !d.isEmpty { h.update(data: d) }
  return h.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Downloads a model and turns it into the engine's files, once.
@MainActor @Observable
final class Installer {
  enum Phase: Equatable { case idle, downloading(done: Int64, total: Int64), checking, preparing(Double), failed(String) }
  private(set) var phase: [ModelKind: Phase] = [:]
  private(set) var installed: Set<ModelKind> = Set(ModelKind.allCases.filter(\.installed))
  @ObservationIgnored private var tasks: [ModelKind: Task<Void, Never>] = [:]

  func state(_ k: ModelKind) -> Phase { phase[k] ?? .idle }
  func busy(_ k: ModelKind) -> Bool { tasks[k] != nil }
  func demo(_ k: ModelKind) { installed.insert(k) }

  func install(_ k: ModelKind, then done: @escaping @MainActor () -> Void) {
    guard tasks[k] == nil else { return }
    phase[k] = .downloading(done: 0, total: k.downloadBytes)
    tasks[k] = Task {
      do {
        try await run(k)
        installed.insert(k)
        phase[k] = .idle
        tasks[k] = nil
        done()
      } catch {
        phase[k] = Task.isCancelled ? .idle : .failed(error.localizedDescription)
        tasks[k] = nil
      }
    }
  }
  func cancel(_ k: ModelKind) { tasks[k]?.cancel() }
  func remove(_ k: ModelKind) {
    try? FileManager.default.removeItem(at: k.folder)
    installed.remove(k)
    phase[k] = .idle
  }

  private func run(_ k: ModelKind) async throws {
    let fm = FileManager.default
    var folder = k.folder
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try folder.setResourceValues(values)
    let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? .max
    let need = k.downloadBytes + k.storedBytes + 300_000_000
    guard free > need else { throw AppError("Not enough free storage: this needs about \(sizeText(need)) while it sets up.") }

    var before: Int64 = 0
    var paths: [String] = []
    for f in k.downloads {
      let dst = folder.appendingPathComponent(f.url.lastPathComponent)
      if (try? fm.attributesOfItem(atPath: dst.path)[.size] as? Int64) != f.bytes {
        let base = before
        try await Download(resume: dst.appendingPathExtension("resume")).get(f.url, to: dst) { got in
          Task { @MainActor in
            if case .downloading = self.state(k) { self.phase[k] = .downloading(done: base + got, total: k.downloadBytes) }
          }
        }
      }
      before += f.bytes
      phase[k] = .downloading(done: before, total: k.downloadBytes)
      paths.append(dst.path)
    }
    try Task.checkCancellation()
    phase[k] = .checking
    let expected = k.downloads.map(\.sha256)
    let sources = paths
    try await Task.detached(priority: .userInitiated) {
      for (p, sha) in zip(sources, expected) where try sha256(of: p) != sha {
        try? FileManager.default.removeItem(atPath: p)
        throw AppError("A download was damaged. Please try again.")
      }
    }.value
    try Task.checkCancellation()
    phase[k] = .preparing(0)
    guard let recipe = Bundle.main.resourceURL?.appendingPathComponent("Recipes/\(k.rawValue)").path else { throw AppError("The app is incomplete.") }
    let out = k.engineFiles.map { k.file($0.name) }, sums = k.engineFiles.map(\.sha256)
    let report: @Sendable (Double) -> Void = { x in Task { @MainActor in if case .preparing = self.state(k) { self.phase[k] = .preparing(x) } } }
    try await Task.detached(priority: .userInitiated) {
      final class Box { let f: @Sendable (Double) -> Void; init(_ f: @escaping @Sendable (Double) -> Void) { self.f = f } }
      let box = Box(report)
      var err = [CChar](repeating: 0, count: 512)
      let rc = withExtendedLifetime(box) {
        lfm_convert(sources[0], sources[1], sources.count > 2 ? sources[2] : nil, recipe, out[0], out[1], out.count > 2 ? out[2] : nil,
                    { x, u in Unmanaged<Box>.fromOpaque(u!).takeUnretainedValue().f(x * 0.9) },
                    Unmanaged.passUnretained(box).toOpaque(), &err, err.count)
      }
      guard rc == 0 else { throw AppError("Setting up the model failed: \(String(cString: err))") }
      for (p, sha) in zip(out, sums) where try sha256(of: p) != sha { throw AppError("Setting up the model failed its check.") }
      for p in sources { try? FileManager.default.removeItem(atPath: p) }
    }.value
    fm.createFile(atPath: k.file("ready"), contents: Data())
  }
}

/// One file, resumable.
final class Download: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let resumeFile: URL
  private var dst = URL(fileURLWithPath: "/")
  private var progress: (Int64) -> Void = { _ in }
  private var cont: CheckedContinuation<Void, Error>?
  private var moved: Error?
  private var last = Date.distantPast
  init(resume: URL) { resumeFile = resume }

  func get(_ url: URL, to dst: URL, progress: @escaping (Int64) -> Void) async throws {
    self.dst = dst
    self.progress = progress
    let conf = URLSessionConfiguration.default
    conf.waitsForConnectivity = true
    conf.timeoutIntervalForRequest = 60
    let session = URLSession(configuration: conf, delegate: self, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let saved = try? Data(contentsOf: resumeFile)
    try? FileManager.default.removeItem(at: resumeFile)
    let task = saved.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
    let file = resumeFile
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { c in
        cont = c
        task.resume()
      }
    } onCancel: {
      task.cancel { d in try? d?.write(to: file) }
    }
  }

  func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten n: Int64, totalBytesExpectedToWrite: Int64) {
    guard Date().timeIntervalSince(last) > 0.2 else { return }
    last = Date()
    progress(n)
  }
  func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo at: URL) {
    if let r = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(r.statusCode) {
      moved = AppError("The download server answered with error \(r.statusCode).")
      return
    }
    do {
      try? FileManager.default.removeItem(at: dst)
      try FileManager.default.moveItem(at: at, to: dst)
    } catch { moved = error }
  }
  func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let d = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data { try? d.write(to: resumeFile) }
    let c = cont
    cont = nil
    if let e = error ?? moved { c?.resume(throwing: e) } else { c?.resume() }
  }
}
