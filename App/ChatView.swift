import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ChatView: View {
  @Environment(Store.self) private var store
  let id: UUID
  @State private var draft = ""
  @State private var pictures: [String] = []
  @State private var picked: [PhotosPickerItem] = []
  @State private var choosing = false
  @State private var needsVision = false
  @State private var editing: Message?
  @FocusState private var focused: Bool

  private var chat: Chat? { store.chats.first { $0.id == id } }
  private var busy: Bool { store.replying == id }
  private var canSend: Bool {
    store.status == .ready && store.replying == nil && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pictures.isEmpty)
  }

  var body: some View {
    @Bindable var store = store
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 24) {
        ForEach(chat?.messages ?? []) { m in
          MessageView(message: m, live: busy && m.id == chat?.messages.last?.id, last: m.id == chat?.messages.last?.id,
                      onEdit: { editing = m; draft = m.text; focused = true }, onRetry: { store.regenerate(id) })
        }
      }
      .frame(maxWidth: 760).padding(.horizontal, 24).padding(.vertical, 20).frame(maxWidth: .infinity)
    }
    .defaultScrollAnchor(.bottom)
    .scrollDismissesKeyboard(.interactively)
    .overlay { if chat?.messages.isEmpty ?? true { empty } }
    .safeAreaInset(edge: .bottom) { composer }
    .navigationTitle(chat?.title ?? "")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Picker("Model", selection: Binding(get: { store.settings.model }, set: { store.use($0) })) {
            ForEach(ModelKind.allCases.filter(store.installer.installed.contains)) { Text($0.name).tag($0) }
          }
          Toggle("Think before answering", systemImage: "brain", isOn: $store.settings.thinking)
        } label: {
          HStack(spacing: 6) { Text(store.settings.model.name); Image(systemName: "chevron.down").font(.caption) }
        }
        .disabled(store.replying != nil)
      }
    }
    .photosPicker(isPresented: $choosing, selection: $picked, maxSelectionCount: 4, matching: .images)
    .onChange(of: picked) { _, items in
      guard !items.isEmpty else { return }
      picked = []
      Task { for i in items { if let d = try? await i.loadTransferable(type: Data.self) { attach(d) } } }
    }
    .dropDestination(for: Data.self) { items, _ in items.forEach(attach); return !items.isEmpty }
    .alert("Photos need the vision model", isPresented: $needsVision) {
      if store.installer.installed.contains(.vision) { Button("Switch") { store.use(.vision); choosing = true } }
      else { Button("Download \(sizeText(ModelKind.vision.downloadBytes))") { store.installer.install(.vision) { store.use(.vision) } } }
      Button("Cancel", role: .cancel) {}
    } message: { Text("\(ModelKind.text.name) only reads text. \(ModelKind.vision.name) reads text and photos.") }
  }

  private var empty: some View {
    VStack(spacing: 8) {
      Text("Ask anything").font(.title.bold())
      Text("Small models make mistakes. Check important facts.").foregroundStyle(.secondary)
    }
  }

  private func attach(_ d: Data) {
    guard store.settings.model == .vision else { needsVision = true; return }
    guard pictures.count < 4 else { return }
    do { pictures.append(try Pictures.save(d)) } catch { store.alert = error.localizedDescription }
  }

  private func send() {
    guard canSend else { return }
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    if let e = editing { store.edit(e.id, in: id, text: text) } else { store.send(text, pictures: pictures) }
    draft = ""
    pictures = []
    editing = nil
  }

  private var composer: some View {
    VStack(alignment: .leading, spacing: 10) {
      statusLine
      if editing != nil {
        HStack {
          Text("Editing. Later messages will be replaced.").font(.footnote).foregroundStyle(.secondary)
          Spacer()
          Button("Cancel") { editing = nil; draft = "" }.font(.footnote)
        }
      }
      if !pictures.isEmpty {
        HStack(spacing: 10) {
          ForEach(pictures, id: \.self) { p in
            Thumbnail(name: p, size: 72).overlay(alignment: .topTrailing) {
              Button { Pictures.delete(p); pictures.removeAll { $0 == p } } label: {
                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6)).font(.title3).padding(6)
              }
              .accessibilityLabel("Remove photo")
            }
          }
        }
      }
      HStack(alignment: .bottom, spacing: 10) {
        Button { if store.settings.model == .vision { choosing = true } else { needsVision = true } } label: {
          Image(systemName: "photo").font(.title3).frame(width: 40, height: 40)
        }
        .accessibilityLabel("Add photo").disabled(editing != nil)
        TextField("Message", text: $draft, axis: .vertical)
          .lineLimit(1...8).focused($focused).padding(.vertical, 9)
          .onKeyPress(.return, phases: .down) { k in
            if k.modifiers.contains(.shift) { return .ignored }
            send()
            return .handled
          }
        if busy {
          Button { store.stop() } label: { Image(systemName: "stop.fill").frame(width: 40, height: 40) }
            .buttonStyle(.borderedProminent).buttonBorderShape(.circle).accessibilityLabel("Stop")
        } else {
          Button(action: send) { Image(systemName: "arrow.up").fontWeight(.semibold).frame(width: 40, height: 40) }
            .buttonStyle(.borderedProminent).buttonBorderShape(.circle).disabled(!canSend).accessibilityLabel("Send")
        }
      }
    }
    .padding(12)
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 26))
    .frame(maxWidth: 784).padding(.horizontal, 12).padding(.bottom, 10).frame(maxWidth: .infinity)
  }

  @ViewBuilder private var statusLine: some View {
    switch store.status {
    case .loading: HStack(spacing: 8) { ProgressView(); Text("Starting \(store.settings.model.name)").font(.footnote).foregroundStyle(.secondary) }
    case .tuning(let p): ProgressView(value: p) { Text("Finding the fastest settings for this iPad. This happens once.").font(.footnote).foregroundStyle(.secondary) }
    case .failed(let e):
      HStack { Label(e, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.red); Spacer(); Button("Try again") { store.start() }.font(.footnote) }
    default:
      if busy, let r = store.readingProgress { ProgressView(value: r) { Text("Reading").font(.footnote).foregroundStyle(.secondary) } }
    }
  }
}

struct Thumbnail: View {
  let name: String, size: CGFloat
  @State private var image: UIImage?
  var body: some View {
    ZStack {
      Color(.tertiarySystemFill)
      if let image { Image(uiImage: image).resizable().scaledToFill() }
    }
    .frame(width: size, height: size).clipShape(.rect(cornerRadius: 14))
    .task { image = await Pictures.image(name)?.byPreparingThumbnail(ofSize: CGSize(width: size * 3, height: size * 3)) }
    .accessibilityLabel("Photo")
  }
}

struct MessageView: View {
  @Environment(Store.self) private var store
  let message: Message
  let live, last: Bool
  let onEdit, onRetry: () -> Void
  @State private var showThoughts = false

  var body: some View {
    if message.isUser {
      VStack(alignment: .trailing, spacing: 8) {
        if !message.pictures.isEmpty { HStack { ForEach(message.pictures, id: \.self) { Thumbnail(name: $0, size: 180) } } }
        if !message.text.isEmpty {
          Text(message.text).textSelection(.enabled).padding(.horizontal, 16).padding(.vertical, 11)
            .background(Color.accentColor.opacity(0.16), in: .rect(cornerRadius: 20))
        }
      }
      .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 60)
      .contextMenu {
        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
        Button("Edit", systemImage: "pencil", action: onEdit).disabled(store.replying != nil)
      }
    } else {
      VStack(alignment: .leading, spacing: 12) {
        if !message.thoughts.isEmpty {
          DisclosureGroup(isExpanded: $showThoughts) {
            Text(message.thoughts).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
          } label: { Text(live && message.text.isEmpty ? "Thinking" : "Thoughts").font(.subheadline).foregroundStyle(.secondary) }
        }
        if message.text.isEmpty && message.thoughts.isEmpty && live { ProgressView() }
        MarkdownView(text: message.text)
        if let n = message.note { Text(n).font(.footnote).foregroundStyle(.secondary) }
        footer
      }
    }
  }

  @ViewBuilder private var footer: some View {
    if live {
      if store.liveSpeed > 0 { Text("\(Int(store.liveSpeed)) tokens/s").font(.footnote).monospacedDigit().foregroundStyle(.secondary) }
    } else {
      HStack(spacing: 16) {
        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
        if last { Button("Try again", systemImage: "arrow.clockwise", action: onRetry).disabled(store.replying != nil) }
        if let s = message.stats, s.tokens > 1 {
          Text("\(Int(s.speed)) tokens/s").monospacedDigit().foregroundStyle(.secondary)
            .accessibilityLabel("\(Int(s.speed)) tokens per second")
          Menu {
            Text("\(s.tokens) tokens written")
            Text(String(format: "%.1f tokens per DFlash2 step", s.perStep))
            Text("\(s.promptTokens - s.cachedTokens) tokens read at \(Int(s.readSpeed))/s")
            Text("\(s.cachedTokens) tokens already remembered")
          } label: { Image(systemName: "info.circle").frame(width: 32, height: 32) }
            .accessibilityLabel("Speed details")
        }
      }
      .labelStyle(.iconOnly).font(.footnote).buttonStyle(.borderless).frame(minHeight: 32)
    }
  }
}
