import SwiftUI

/// Enough Markdown for a chat: headings, lists, quotes, code, tables, bold and the like.
enum Block: Equatable {
  case paragraph(String), heading(Int, String), item(Int, String, String), quote(String), code(String, String), table([[String]]), rule

  static func parse(_ text: String) -> [Block] {
    var out: [Block] = [], para: [String] = []
    func flush() { if !para.isEmpty { out.append(.paragraph(para.joined(separator: "\n"))); para = [] } }
    let lines = text.components(separatedBy: "\n")
    var i = 0
    while i < lines.count {
      let line = lines[i], t = line.trimmingCharacters(in: .whitespaces)
      if t.hasPrefix("```") {
        flush()
        var code: [String] = []
        i += 1
        while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.append(lines[i]); i += 1 }
        out.append(.code(String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces), code.joined(separator: "\n")))
        i += 1
        continue
      }
      if t.isEmpty { flush(); i += 1; continue }
      let hashes = t.prefix { $0 == "#" }.count
      if (1...6).contains(hashes), t.dropFirst(hashes).first == " " {
        flush(); out.append(.heading(hashes, String(t.dropFirst(hashes + 1)))); i += 1; continue
      }
      if t == "---" || t == "***" || t == "___" { flush(); out.append(.rule); i += 1; continue }
      if t.hasPrefix("|"), i + 1 < lines.count, isDivider(lines[i + 1]) {
        flush()
        var rows = [cells(t)]
        i += 2
        while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") { rows.append(cells(lines[i])); i += 1 }
        out.append(.table(rows))
        continue
      }
      let depth = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
      if let f = t.first, "-*+•".contains(f), t.dropFirst().first == " " {
        flush(); out.append(.item(min(depth, 4), "•", String(t.dropFirst(2)))); i += 1; continue
      }
      let digits = t.prefix { $0.isASCII && $0.isNumber }
      if (1...3).contains(digits.count), let p = t.dropFirst(digits.count).first, p == "." || p == ")", t.dropFirst(digits.count + 1).first == " " {
        flush(); out.append(.item(min(depth, 4), digits + ".", String(t.dropFirst(digits.count + 2)))); i += 1; continue
      }
      if t.hasPrefix("> ") { flush(); out.append(.quote(String(t.dropFirst(2)))); i += 1; continue }
      para.append(line)
      i += 1
    }
    flush()
    return out
  }
  private static func isDivider(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespaces)
    return t.hasPrefix("|") && t.contains("-") && t.allSatisfy { "|-: ".contains($0) }
  }
  private static func cells(_ s: String) -> [String] {
    var t = s.trimmingCharacters(in: .whitespaces)
    if t.hasPrefix("|") { t.removeFirst() }
    if t.hasSuffix("|") { t.removeLast() }
    return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
  }
}

func inline(_ s: String) -> AttributedString {
  (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
}

struct MarkdownView: View {
  let text: String
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      // a block that hasn't changed isn't drawn again
      ForEach(Array(Block.parse(text).enumerated()), id: \.offset) { BlockView(block: $0.element).equatable() }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct BlockView: View, Equatable {
  let block: Block
  nonisolated static func == (a: BlockView, b: BlockView) -> Bool { a.block == b.block }

  var body: some View {
    switch block {
    case .paragraph(let s): Text(inline(s)).lineSpacing(4).textSelection(.enabled)
    case .heading(let n, let s):
      Text(inline(s)).font(n == 1 ? .title2.bold() : n == 2 ? .title3.bold() : .headline).padding(.top, 4).textSelection(.enabled)
        .accessibilityAddTraits(.isHeader)
    case .item(let depth, let mark, let s):
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(mark).foregroundStyle(.secondary).monospacedDigit().frame(minWidth: 16, alignment: .trailing)
        Text(inline(s)).lineSpacing(3).textSelection(.enabled)
      }
      .padding(.leading, CGFloat(depth) * 20)
    case .quote(let s):
      Text(inline(s)).foregroundStyle(.secondary).padding(.leading, 14)
        .overlay(alignment: .leading) { Capsule().fill(.tertiary).frame(width: 3) }
    case .code(let lang, let code): CodeView(language: lang, code: code)
    case .table(let rows): TableView(rows: rows)
    case .rule: Divider()
    }
  }
}

struct CodeView: View {
  let language: String, code: String
  @State private var copied = false
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text(language.isEmpty ? "Code" : language).font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button {
          UIPasteboard.general.string = code
          copied = true
          Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc").font(.caption) }
          .frame(minHeight: 32)
      }
      .padding(.horizontal, 14).padding(.top, 6)
      ScrollView(.horizontal, showsIndicators: false) {
        Text(code).font(.system(.callout, design: .monospaced)).textSelection(.enabled).padding(14).padding(.top, -4)
      }
    }
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
  }
}

struct TableView: View {
  let rows: [[String]]
  var body: some View {
    let columns = rows.map(\.count).max() ?? 0
    ScrollView(.horizontal, showsIndicators: false) {
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 10) {
        ForEach(rows.indices, id: \.self) { r in
          GridRow {
            ForEach(0..<columns, id: \.self) { c in
              Text(inline(c < rows[r].count ? rows[r][c] : "")).fontWeight(r == 0 ? .semibold : .regular).frame(maxWidth: 320, alignment: .leading)
            }
          }
          if r == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
        }
      }
      .padding(.vertical, 4)
    }
  }
}
