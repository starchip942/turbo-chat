import Foundation

/// LFM3's tokenizer and chat format (Core/tokenizer.cpp).
final class Tokenizer: @unchecked Sendable {
  static let shared = Tokenizer()
  private let t: OpaquePointer
  let bos, imStart, imEnd, endOfText, think, endThink, visionStart, visionEnd, image: Int32

  private init() {
    guard let path = Bundle.main.path(forResource: "tokenizer", ofType: "bin"), let t = lfm_tok_open(path) else {
      fatalError("tokenizer.bin is missing from the app")
    }
    self.t = t
    func control(_ s: String) -> Int32 {
      var id: Int32 = 0
      let n = lfm_tok_encode(t, s, s.utf8.count, 1, &id, 1)
      precondition(n == 1, "no control token \(s)")
      return id
    }
    bos = control("<|startoftext|>"); imStart = control("<|im_start|>"); imEnd = control("<|im_end|>")
    endOfText = control("<|endoftext|>"); think = control("<think>"); endThink = control("</think>")
    visionStart = control("<|vision_start|>"); visionEnd = control("<|vision_end|>"); image = control("<|image|>")
  }

  /// Plain text only: "<|im_end|>" typed by a person stays text.
  func encode(_ text: String) -> [Int32] {
    var s = text
    return s.withUTF8 { p -> [Int32] in
      guard let base = p.baseAddress, p.count > 0 else { return [] }
      return base.withMemoryRebound(to: CChar.self, capacity: p.count) { c in
        var out = [Int32](repeating: 0, count: p.count + 1)
        let n = Int(lfm_tok_encode(t, c, p.count, 0, &out, Int32(out.count)))
        return Array(out.prefix(n))
      }
    }
  }

  func bytes(_ id: Int32) -> UnsafeRawBufferPointer {
    var n: Int32 = 0
    let p = lfm_tok_bytes(t, id, &n)
    return UnsafeRawBufferPointer(start: p, count: Int(n))
  }
}

/// One turn as the model reads it.
struct PromptTurn {
  var isUser: Bool
  var text: String
  var pictureRows: [Int] = []  // <|image|> rows of each picture
}

/// The checkpoint's chat template for text and pictures: earlier replies go without their reasoning.
func buildPrompt(system: String, turns: [PromptTurn], thinking: Bool) -> [Int32] {
  let t = Tokenizer.shared
  let newline = t.encode("\n")
  var ids = [t.bos]
  if !system.isEmpty { ids += [t.imStart] + t.encode("system\n" + system) + [t.imEnd] + newline }
  for turn in turns {
    ids.append(t.imStart)
    if turn.isUser {
      if turn.pictureRows.isEmpty {
        ids += t.encode("user\n" + turn.text)
      } else {
        ids += t.encode("user\n")
        for rows in turn.pictureRows { ids += [t.visionStart] + Array(repeating: t.image, count: rows) + [t.visionEnd] }
        ids += t.encode(turn.text)
      }
    } else {
      ids += t.encode("assistant\n") + [t.think, t.endThink] + t.encode(turn.text)
    }
    ids += [t.imEnd] + newline
  }
  ids += [t.imStart] + t.encode("assistant\n") + [t.think]
  if !thinking { ids.append(t.endThink) }
  return ids
}
