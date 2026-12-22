import Foundation
import Metal
import Observation
import os

/// What the speed tuner found for this iPad.
struct Tuning: Codable, Equatable {
  var prefetch: Int32 = 0
  var spin = false
  var nodes: Int32 = 15
  var tokensPerSecond: Double = 0
}

struct ReplyStats: Codable, Equatable {
  var tokens = 0, promptTokens = 0, cachedTokens = 0
  var decodeSeconds = 0.0, prefillSeconds = 0.0, perStep = 0.0
  var speed: Double { decodeSeconds > 0 ? Double(max(tokens - 1, 0)) / decodeSeconds : 0 }
  var readSpeed: Double { prefillSeconds > 0 ? Double(promptTokens - cachedTokens) / prefillSeconds : 0 }
}

struct Sampling: Codable, Equatable {
  var temperature: Float = 0.1
  var topK: Int32 = 50
  var repeatPenalty: Float = 1.1
}

/// Pixels as the engine reads them.
struct Pixels: Sendable {
  let rgb: [UInt8]
  let width, height, gridHeight, gridWidth: Int32
  var rows: Int { Int(gridHeight / 32) * Int(gridWidth / 32) }
}

/// What a running reply shares with the screen: the engine's thread adds, the screen reads a few times a second.
final class Stream: @unchecked Sendable {
  private var lock = os_unfair_lock()
  private var ids: [Int32] = []
  private var read = (done: 0, total: 0)
  private var stopped = false
  private func locked<T>(_ f: () -> T) -> T { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return f() }
  func add(_ id: Int32) -> Bool { locked { ids.append(id); return !stopped } }
  func reading(_ done: Int, _ total: Int) -> Bool { locked { read = (done, total); return !stopped } }
  func stop() { locked { stopped = true } }
  var isStopped: Bool { locked { stopped } }
  func take() -> (new: [Int32], done: Int, total: Int) { locked { let n = ids; ids.removeAll(keepingCapacity: true); return (n, read.done, read.total) } }
}

/// The Metal engine. Everything runs on one queue: the engine takes one call at a time.
final class Engine: @unchecked Sendable {
  static let chunk: Int32 = 1024
  private let queue = DispatchQueue(label: "engine", qos: .userInteractive)
  private var e: OpaquePointer?
  private(set) var contextSize = 0

  static var supported: Bool { MTLCreateSystemDefaultDevice()?.supportsFamily(.apple10) ?? false }

  private func onQueue<T>(_ f: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in queue.async { c.resume(with: Result { try f() }) } }
  }

  /// Context sizes this iPad's memory allows right now, largest first. Each token takes 32 KB (the model's and the
  /// drafter's keys and values, 16 attention layers of 2 KB).
  static let sizes = [131_072, 98_304, 65_536, 32_768, 16_384]
  static func sizes(for kind: ModelKind, wanted: Int) -> [Int] {
    let gpu = Int(MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize ?? 0)
    let room = min(Int(os_proc_available_memory()), gpu > 0 ? gpu : .max)
    let fixed = (kind == .vision ? 4_200 : 3_300) << 20  // weights, their GPU copies, one chunk's work space, and slack
    let fits = sizes.filter { (wanted == 0 || $0 <= wanted) && $0 * 32_768 + fixed <= room }
    return fits.isEmpty ? [16_384] : fits
  }

  func load(_ kind: ModelKind, wanted: Int, tuning: Tuning) async throws -> Int {
    try await onQueue {
      self.close()
      var err = [CChar](repeating: 0, count: 1024)
      for ctx in Self.sizes(for: kind, wanted: wanted) {
        // room for the tuner's trees; a reply may use fewer
        guard let e = lfm_open(kind.file("target.bin"), kind.file("draft.bin"), Int32(ctx), Self.chunk, 15, &err, err.count) else { continue }
        if kind == .vision, lfm_open_vision(e, kind.file("tower.bin"), Bundle.main.resourcePath, &err, err.count) != 0 {
          lfm_close(e)
          throw AppError(String(cString: err))
        }
        lfm_tune(e, tuning.prefetch, tuning.spin ? 1 : 0)
        self.e = e
        self.contextSize = ctx
        return ctx
      }
      throw AppError("The model could not start: \(String(cString: err)). Close other apps and try again.")
    }
  }
  func unload() async { try? await onQueue { self.close() } }
  private func close() {
    if let e { lfm_close(e) }
    e = nil
    contextSize = 0
  }

  func reply(prompt: [Int32], pictures: [Pixels], limit: Int, sampling: Sampling, tuning: Tuning, stream: Stream) async throws -> ReplyStats {
    try await onQueue { try self.run(prompt, pictures, limit, sampling, tuning, UInt32.random(in: 1 ..< 1 << 31), stream) }
  }

  private func run(_ prompt: [Int32], _ pictures: [Pixels], _ limit: Int, _ s: Sampling, _ tuning: Tuning, _ seed: UInt32, _ stream: Stream) throws -> ReplyStats {
    guard let e else { throw AppError("The model isn't loaded.") }
    let n = min(limit, contextSize - 64 - prompt.count)
    guard n > 0 else { throw AppError("This chat is longer than the context. Start a new chat.") }
    var stats = lfm_stats()
    var err = [CChar](repeating: 0, count: 1024)
    let copies = pictures.map { p in
      let m = UnsafeMutablePointer<UInt8>.allocate(capacity: p.rgb.count)
      m.initialize(from: p.rgb, count: p.rgb.count)
      return m
    }
    defer { copies.forEach { $0.deallocate() } }
    let pics = zip(pictures, copies).map { lfm_picture(rgb: $1, w: $0.width, h: $0.height, hb: $0.gridHeight, wb: $0.gridWidth) }
    let rc = withExtendedLifetime(stream) {
      lfm_chat(e, prompt, Int32(prompt.count), pics, Int32(pics.count), Int32(n), Tokenizer.shared.imEnd, tuning.nodes,
               s.temperature, s.topK, seed, s.repeatPenalty,
               { done, total, u in Unmanaged<Stream>.fromOpaque(u!).takeUnretainedValue().reading(Int(done), Int(total)) ? 1 : 0 },
               { t, u in Unmanaged<Stream>.fromOpaque(u!).takeUnretainedValue().add(t) ? 1 : 0 },
               Unmanaged.passUnretained(stream).toOpaque(), &stats, &err, err.count)
    }
    guard rc == 0 else { throw AppError(String(cString: err)) }
    return ReplyStats(tokens: Int(stats.tokens), promptTokens: Int(stats.prompt_tokens), cachedTokens: Int(stats.cached_tokens),
                      decodeSeconds: stats.decode_ms / 1e3, prefillSeconds: stats.prefill_ms / 1e3,
                      perStep: stats.cycles > 0 ? Double(stats.accepted) / Double(stats.cycles) : 0)
  }

  // MARK: the speed tuner and the self-check

  private static let greedy = Sampling(temperature: 0, topK: 50, repeatPenalty: 1)
  private static let tuningPrompts = [
    "Write a Python function that checks whether a string is a palindrome, then explain it step by step.",
    "A train leaves at 9:40 and travels 150 km at 60 km/h. When does it arrive? Show the steps.",
    "Explain in four short paragraphs why the sky is blue.",
  ]

  /// Runs the same prompts with every setting, twice in a different order, and keeps the fastest. The settings change the
  /// speed only, never the answers' quality.
  func tune(progress: @escaping @Sendable (Double) -> Void) async throws -> Tuning {
    try await onQueue {
      guard let e = self.e else { throw AppError("The model isn't loaded.") }
      let prompts = Self.tuningPrompts.map { buildPrompt(system: "", turns: [PromptTurn(isUser: true, text: $0)], thinking: false) }
      func speed(_ t: Tuning) throws -> Double {
        lfm_tune(e, t.prefetch, t.spin ? 1 : 0)
        var tokens = 0, seconds = 0.0
        for p in prompts {
          let r = try self.run(p, [], 220, Self.greedy, t, 1, Stream())
          tokens += max(r.tokens - 1, 0)
          seconds += r.decodeSeconds
        }
        return seconds > 0 ? Double(tokens) / seconds : 0
      }
      var steps = 0.0
      let total = 1.0 + 12 + 6
      func tick() { steps += 1; progress(min(steps / total, 1)) }
      func fastest(_ options: [Tuning]) throws -> Tuning {
        var best = options.map { _ in 0.0 }
        for i in Array(options.indices) + options.indices.reversed() {
          best[i] = max(best[i], try speed(options[i]))
          tick()
        }
        let i = best.indices.max { best[$0] < best[$1] }!
        var t = options[i]
        t.tokensPerSecond = best[i]
        return t
      }
      _ = try speed(Tuning())  // warm up
      tick()
      var options: [Tuning] = []
      for prefetch in Int32(0)...2 { for spin in [false, true] { options.append(Tuning(prefetch: prefetch, spin: spin)) } }
      let a = try fastest(options)
      let b = try fastest([Int32(9), 12, 15].map { Tuning(prefetch: a.prefetch, spin: a.spin, nodes: $0) })
      lfm_tune(e, b.prefetch, b.spin ? 1 : 0)
      return b
    }
  }

  /// The chunked, remembering reader against Liquid's own one-shot reader: the same prompt, greedy, must go on the same way.
  func selfCheck() async throws -> Bool {
    try await onQueue {
      guard let e = self.e else { throw AppError("The model isn't loaded.") }
      let facts = (1...40).map { "Item \($0) weighs \($0 * 7 % 53) grams and costs \($0 * 13 % 97) coins." }.joined(separator: " ")
      let p = buildPrompt(system: "", turns: [PromptTurn(isUser: true, text: facts + "\nList the first eight items with their weights.")], thinking: false)
      guard p.count < Int(Self.chunk) else { throw AppError("self-check prompt") }
      var err = [CChar](repeating: 0, count: 1024)
      var stats = lfm_stats()
      let whole = Stream()
      guard lfm_generate(e, p, Int32(p.count), nil, 0, 64, Tokenizer.shared.imEnd, 15, 0, 50, 1, 1, 0,
                         { t, u in _ = Unmanaged<Stream>.fromOpaque(u!).takeUnretainedValue().add(t) },
                         Unmanaged.passUnretained(whole).toOpaque(), &stats, &err, err.count) == 0 else { throw AppError(String(cString: err)) }
      let expected = whole.take().new
      defer { lfm_set_chunk(e, Self.chunk) }
      lfm_set_chunk(e, 192)
      let chunked = Stream()
      _ = try self.run(p, [], 64, Self.greedy, Tuning(), 1, chunked)
      // a shorter prompt with the same start first, then the whole one from what is remembered
      lfm_forget(e)
      _ = try self.run(Array(p.prefix(p.count * 2 / 3)), [], 4, Self.greedy, Tuning(), 1, Stream())
      let kept = Stream()
      let r = try self.run(p, [], 64, Self.greedy, Tuning(), 1, kept)
      lfm_forget(e)
      func same(_ a: [Int32]) -> Int { zip(a, expected).prefix { $0 == $1 }.count }
      // (other matrix sizes round differently: a near-tie may go the other way late in the reply)
      let enough = min(24, expected.count)
      return same(chunked.take().new) >= enough && same(kept.take().new) >= enough && r.cachedTokens > 0
    }
  }
}
