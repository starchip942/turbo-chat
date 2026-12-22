import Foundation
import Observation
import UIKit

struct Message: Codable, Identifiable, Equatable {
  var id = UUID()
  var isUser: Bool
  var text: String
  var thoughts = ""
  var pictures: [String] = []
  var stats: ReplyStats?
  var note: String?  // stopped, cut, failed
}

struct Chat: Codable, Identifiable, Equatable {
  var id = UUID()
  var title = "New chat"
  var updated = Date()
  var messages: [Message] = []
}

struct Settings: Codable, Equatable {
  var model = ModelKind.text
  var thinking = false
  var instructions = ""
  var context = 0  // 0: as long as this iPad's memory allows
  var sampling = Sampling()
  var tuning: [String: Tuning] = [:]
  var checked: [String: Bool] = [:]
}

@MainActor @Observable
final class Store {
  enum Status: Equatable { case none, loading, tuning(Double), ready, failed(String) }

  var chats: [Chat] = []
  var selected: UUID?
  var settings = Settings() { didSet { if settings != oldValue { save(settings, "settings.json") } } }
  private(set) var status = Status.none
  private(set) var loaded: ModelKind?
  private(set) var contextSize = 0
  /// The reply being written: its chat, its message, and how much of a long prompt is read.
  private(set) var replying: UUID?
  private(set) var readingProgress: Double?
  private(set) var liveSpeed = 0.0
  var alert: String?
  let installer = Installer()

  @ObservationIgnored private let engine = Engine()
  @ObservationIgnored private var stream: Stream?
  @ObservationIgnored private var active = true
  @ObservationIgnored let isDemo: Bool

  init(demo: Bool = false) {
    isDemo = demo
    if let s: Settings = read("settings.json") { settings = s }
    chats = (read("chats.json") as [Chat]?) ?? []
    chats.sort { $0.updated > $1.updated }
    selected = chats.first?.id
  }

  // MARK: files
  private func read<T: Decodable>(_ name: String) -> T? {
    (try? Data(contentsOf: appFolder.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
  }
  private func save<T: Encodable>(_ v: T, _ name: String) {
    guard !isDemo, let d = try? JSONEncoder().encode(v) else { return }
    try? d.write(to: appFolder.appendingPathComponent(name), options: .atomic)
  }
  private func saveChats() { save(chats, "chats.json") }

  // MARK: chats
  var current: Chat? { chats.first { $0.id == selected } }
  func newChat() {
    if let c = chats.first(where: { $0.messages.isEmpty }) { selected = c.id; return }
    let c = Chat()
    chats.insert(c, at: 0)
    selected = c.id
  }
  func delete(_ id: UUID) {
    if replying == id { stop() }
    chats.first { $0.id == id }?.messages.flatMap(\.pictures).forEach(Pictures.delete)
    chats.removeAll { $0.id == id }
    if selected == id { selected = chats.first?.id }
    saveChats()
  }
  func rename(_ id: UUID, _ title: String) {
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, let i = chats.firstIndex(where: { $0.id == id }) else { return }
    chats[i].title = t
    saveChats()
  }

  // MARK: the model
  func start() {
    guard installer.installed.contains(settings.model) else {
      if let other = installer.installed.first { settings.model = other; Task { await load() } }
      return
    }
    Task { await load() }
  }

  func load() async {
    let kind = settings.model
    if case .loading = status { return }
    if case .tuning = status { return }
    guard !isDemo, installer.installed.contains(kind) else { return }
    stop()
    status = .loading
    loaded = nil
    do {
      let tuning = settings.tuning[kind.rawValue]
      contextSize = try await engine.load(kind, wanted: settings.context, tuning: tuning ?? Tuning())
      loaded = kind
      if settings.checked[kind.rawValue] == nil { settings.checked[kind.rawValue] = try await engine.selfCheck() }
      if tuning == nil { try await runTuner(kind) }
      status = .ready
    } catch {
      loaded = nil
      status = .failed(error.localizedDescription)
    }
    if settings.model != kind, status == .ready { await load() }
  }

  private func runTuner(_ kind: ModelKind) async throws {
    status = .tuning(0)
    UIApplication.shared.isIdleTimerDisabled = true
    defer { UIApplication.shared.isIdleTimerDisabled = false }
    settings.tuning[kind.rawValue] = try await engine.tune { p in
      Task { @MainActor in if case .tuning = self.status { self.status = .tuning(p) } }
    }
  }
  func retune() {
    guard status == .ready, replying == nil, let kind = loaded else { return }
    Task {
      do {
        settings.checked[kind.rawValue] = try await engine.selfCheck()
        try await runTuner(kind)
        status = .ready
      } catch { status = .failed(error.localizedDescription) }
    }
  }
  func use(_ kind: ModelKind) {
    guard settings.model != kind || loaded != kind else { return }
    settings.model = kind
    Task { await load() }
  }
  func removeModel(_ kind: ModelKind) {
    Task {
      if loaded == kind { stop(); await engine.unload(); loaded = nil; status = .none }
      installer.remove(kind)
      start()
    }
  }
  /// iOS stops GPU work in the background: end the reply cleanly.
  func setActive(_ on: Bool) {
    active = on
    if !on, replying != nil { stop() }
    if on, case .failed = status, loaded == nil { start() }
  }

  // MARK: replies
  func stop() { stream?.stop() }

  func send(_ text: String, pictures: [String]) {
    if current == nil { newChat() }
    guard let id = selected, let i = chats.firstIndex(where: { $0.id == id }), replying == nil else { return }
    chats[i].messages.append(Message(isUser: true, text: text, pictures: pictures))
    if chats[i].title == "New chat" {
      let line = text.split(separator: "\n").first.map(String.init) ?? "Photo"
      chats[i].title = String(line.prefix(48))
    }
    chats[i].updated = Date()
    chats.sort { $0.updated > $1.updated }
    saveChats()
    reply(id)
  }
  func regenerate(_ id: UUID) {
    guard replying == nil, let i = chats.firstIndex(where: { $0.id == id }) else { return }
    while let m = chats[i].messages.last, !m.isUser { chats[i].messages.removeLast() }
    guard !chats[i].messages.isEmpty else { return }
    reply(id)
  }
  func edit(_ message: UUID, in id: UUID, text: String) {
    guard replying == nil, let i = chats.firstIndex(where: { $0.id == id }),
          let m = chats[i].messages.firstIndex(where: { $0.id == message }) else { return }
    chats[i].messages[m].text = text
    chats[i].messages[(m + 1)...].flatMap(\.pictures).forEach(Pictures.delete)
    chats[i].messages.removeSubrange((m + 1)...)
    reply(id)
  }

  private func reply(_ id: UUID) {
    guard status == .ready, let kind = loaded, let i = chats.firstIndex(where: { $0.id == id }) else { return }
    var history = chats[i].messages
    if kind == .text, history.contains(where: { !$0.pictures.isEmpty }) {
      alert = "This chat has photos. Switch to \(ModelKind.vision.name) to continue it."
      return
    }
    let answer = Message(isUser: false, text: "")
    chats[i].messages.append(answer)
    let stream = Stream()
    self.stream = stream
    replying = id
    readingProgress = nil
    liveSpeed = 0
    let settings = settings, contextSize = contextSize, engine = engine
    UIApplication.shared.isIdleTimerDisabled = true

    Task {
      var parser = ReplyParser(thinking: settings.thinking)
      let job = Task.detached(priority: .userInitiated) { () throws -> (ReplyStats, Bool) in
        // photos, then the prompt; the oldest turns go when the chat outgrows the context
        var pixels: [UUID: [Pixels]] = [:]
        for m in history where !m.pictures.isEmpty { pixels[m.id] = try m.pictures.map(Pictures.pixels) }
        func prompt() -> [Int32] {
          buildPrompt(system: settings.instructions.trimmingCharacters(in: .whitespacesAndNewlines), turns: history.map {
            PromptTurn(isUser: $0.isUser, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines), pictureRows: pixels[$0.id]?.map(\.rows) ?? [])
          }, thinking: settings.thinking)
        }
        var ids = prompt(), cut = false
        let room = contextSize - 64 - 1024
        if ids.count > room {
          // down to three quarters at once, so that the next turns still start like this one
          while ids.count > room * 3 / 4, history.count > 1 {
            history.removeFirst()
            while let f = history.first, !f.isUser, history.count > 1 { history.removeFirst() }
            ids = prompt()
            cut = true
          }
          guard ids.count <= room else { throw AppError("This message is longer than the context of \(contextSize.formatted()) tokens.") }
        }
        let tuning = settings.tuning[kind.rawValue] ?? Tuning()
        let stats = try await engine.reply(prompt: ids, pictures: history.flatMap { pixels[$0.id] ?? [] }, limit: 16_384,
                                           sampling: settings.sampling, tuning: tuning, stream: stream)
        return (stats, cut)
      }

      // the screen: 15 times a second, whatever the speed
      let began = ContinuousClock.now
      var firstToken: ContinuousClock.Instant?
      var count = 0
      let screen = Task { @MainActor in
        while !Task.isCancelled {
          let t = stream.take()
          if !t.new.isEmpty {
            if firstToken == nil { firstToken = .now }
            count += t.new.count
            parser.add(t.new)
            update(id, answer.id) { $0.text = parser.answer; $0.thoughts = parser.thoughts }
            if let f = firstToken {
              let s = (ContinuousClock.now - f) / .seconds(1)
              if s > 0.25 { liveSpeed = Double(count) / s }
            }
            readingProgress = nil
          } else if firstToken == nil, t.total > 0, t.done < t.total, ContinuousClock.now - began > .milliseconds(400) {
            readingProgress = Double(t.done) / Double(t.total)
          }
          try? await Task.sleep(for: .milliseconds(66))
        }
      }
      let result = await job.result
      screen.cancel()
      await screen.value
      parser.add(stream.take().new)
      parser.finish()
      update(id, answer.id) { m in
        m.text = parser.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        m.thoughts = parser.thoughts.trimmingCharacters(in: .whitespacesAndNewlines)
        switch result {
        case .success(let (stats, cut)):
          m.stats = stats
          if stream.isStopped { m.note = "Stopped" }
          else if !parser.ended { m.note = "Stopped at the length limit" }
          else if cut { m.note = "The oldest messages no longer fit and were left out" }
        case .failure(let e):
          m.note = stream.isStopped ? "Stopped" : e.localizedDescription
        }
      }
      replying = nil
      readingProgress = nil
      self.stream = nil
      UIApplication.shared.isIdleTimerDisabled = false
      saveChats()
    }
  }

  private func update(_ chat: UUID, _ message: UUID, _ f: (inout Message) -> Void) {
    guard let i = chats.firstIndex(where: { $0.id == chat }), let m = chats[i].messages.lastIndex(where: { $0.id == message }) else { return }
    f(&chats[i].messages[m])
  }

  // MARK: screenshots without the engine
  static func demo() -> Store {
    let s = Store(demo: true)
    ModelKind.allCases.forEach(s.installer.demo)
    s.status = .ready
    s.loaded = .text
    s.contextSize = 65_536
    s.settings = Settings()
    s.chats = [
      Chat(title: "Sample layout", messages: [
        Message(isUser: true, text: "Show me a list, some code and a table."),
        Message(isUser: false, text: "## A heading\n\nThis is **sample text** for checking the layout, with `inline code`.\n\n- First point\n- Second point\n  - A smaller point\n\n1. One\n2. Two\n\n```python\ndef greet(name):\n    return f\"Hello, {name}!\"\n```\n\n| Fruit | Color |\n|---|---|\n| Apple | Red |\n| Lemon | Yellow |\n\nThat is all.",
                thoughts: "The person wants to see formatting.", stats: nil),
      ]),
      Chat(title: "Another chat"),
    ]
    s.selected = s.chats[0].id
    return s
  }
}

/// Token bytes to text: complete characters only, the reasoning apart from the answer.
struct ReplyParser {
  private var bytes: [UInt8] = []
  private var inThoughts: Bool
  private(set) var thoughts = "", answer = ""
  private(set) var ended = false
  init(thinking: Bool) { inThoughts = thinking }

  mutating func add(_ ids: [Int32]) {
    let t = Tokenizer.shared
    for id in ids where !ended {
      if id == t.imEnd || id == t.endOfText { flush(all: true); ended = true }
      else if id == t.endThink { flush(all: true); inThoughts = false }
      else if id == t.think { flush(all: true); inThoughts = true }
      else { bytes.append(contentsOf: t.bytes(id)) }
    }
    flush(all: false)
  }
  mutating func finish() { flush(all: true) }

  private mutating func flush(all: Bool) {
    var n = bytes.count
    if !all {  // keep a character's first bytes until the rest comes
      var i = bytes.count - 1, back = 0
      while i >= 0, back < 3, bytes[i] & 0xC0 == 0x80 { i -= 1; back += 1 }
      if i >= 0 {
        let b = bytes[i], need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1
        if need > back + 1 { n = i }
      }
    }
    guard n > 0 else { return }
    let s = String(decoding: bytes[..<n], as: UTF8.self)
    bytes.removeFirst(n)
    if inThoughts { thoughts += s } else { answer += s }
  }
}
