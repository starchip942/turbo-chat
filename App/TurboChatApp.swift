import SwiftUI

@main
struct TurboChatApp: App {
  @State private var store = CommandLine.arguments.contains("-demo") ? Store.demo() : Store()
  @Environment(\.scenePhase) private var phase
  var body: some Scene {
    WindowGroup {
      RootView().environment(store)
        .onAppear { if !store.isDemo { store.start() } }
        .onChange(of: phase) { _, p in store.setActive(p != .background) }
        .alert("Turbo Chat", isPresented: Binding(get: { store.alert != nil }, set: { if !$0 { store.alert = nil } })) {
          Button("OK") {}
        } message: { Text(store.alert ?? "") }
    }
    .commands {
      CommandGroup(replacing: .newItem) { Button("New Chat") { store.newChat() }.keyboardShortcut("n") }
    }
  }
}

struct RootView: View {
  @Environment(Store.self) private var store
  @State private var settings = CommandLine.arguments.contains("-settings")
  private var welcome: Bool { store.installer.installed.isEmpty || CommandLine.arguments.contains("-welcome") }

  var body: some View {
    if !Engine.supported && !store.isDemo {
      ContentUnavailableView("This iPad can't run the engine", systemImage: "cpu",
                             description: Text("Turbo Chat needs an M5 chip or newer."))
    } else if welcome {
      WelcomeView()
    } else {
      NavigationSplitView {
        Sidebar(settings: $settings)
      } detail: {
        if let id = store.selected { ChatView(id: id).id(id) }
        else {
          ContentUnavailableView { Label("No chat selected", systemImage: "bubble.left.and.text.bubble.right") } actions: {
            Button("New Chat") { store.newChat() }.buttonStyle(.borderedProminent)
          }
        }
      }
      .sheet(isPresented: $settings) { SettingsView() }
    }
  }
}

struct Sidebar: View {
  @Environment(Store.self) private var store
  @Binding var settings: Bool
  @State private var renaming: Chat?
  @State private var title = ""

  var body: some View {
    @Bindable var store = store
    List(selection: $store.selected) {
      ForEach(store.chats) { c in
        Text(c.title).lineLimit(1).tag(c.id).frame(minHeight: 32)
          .swipeActions { Button("Delete", role: .destructive) { store.delete(c.id) } }
          .contextMenu {
            Button("Rename", systemImage: "pencil") { title = c.title; renaming = c }
            Button("Delete", systemImage: "trash", role: .destructive) { store.delete(c.id) }
          }
      }
    }
    .overlay { if store.chats.isEmpty { Text("Your chats appear here").foregroundStyle(.secondary) } }
    .navigationTitle("Chats")
    .toolbar {
      ToolbarItem(placement: .topBarLeading) { Button("Settings", systemImage: "gearshape") { settings = true } }
      ToolbarItem(placement: .topBarTrailing) { Button("New Chat", systemImage: "square.and.pencil") { store.newChat() } }
    }
    .alert("Rename chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("Name", text: $title)
      Button("Cancel", role: .cancel) {}
      Button("Save") { if let r = renaming { store.rename(r.id, title) } }
    }
  }
}

struct WelcomeView: View {
  @Environment(Store.self) private var store
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 28) {
        VStack(alignment: .leading, spacing: 10) {
          Text("Turbo Chat").font(.largeTitle.bold())
          Text("A chat model that runs on this iPad. After the download it works without internet, and your chats stay here.")
            .font(.title3).foregroundStyle(.secondary)
        }
        VStack(spacing: 14) { ForEach(ModelKind.allCases) { ModelRow(kind: $0) } }
        Text("The models are Liquid AI's, downloaded from Hugging Face under the LFM Open License.").font(.footnote).foregroundStyle(.secondary)
      }
      .frame(maxWidth: 620, alignment: .leading).padding(32).frame(maxWidth: .infinity)
    }
    .defaultScrollAnchor(.center, for: .alignment)
  }
}

/// A model: download, progress, use, delete.
struct ModelRow: View {
  @Environment(Store.self) private var store
  let kind: ModelKind
  @State private var confirm = false

  var body: some View {
    let inst = store.installer
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 14) {
        Image(systemName: kind == .text ? "text.bubble" : "photo.on.rectangle").font(.title2).foregroundStyle(.tint).frame(width: 36)
        VStack(alignment: .leading, spacing: 2) {
          Text(kind.name).font(.headline)
          Text("\(kind.blurb) · \(sizeText(kind.downloadBytes)) download").font(.subheadline).foregroundStyle(.secondary)
        }
        Spacer(minLength: 8)
        if inst.installed.contains(kind) {
          if store.settings.model == kind { Label("In use", systemImage: "checkmark").foregroundStyle(.secondary).font(.subheadline) }
          else { Button("Use") { store.use(kind) }.buttonStyle(.bordered) }
          Menu { Button("Delete download", systemImage: "trash", role: .destructive) { confirm = true } } label: {
            Image(systemName: "ellipsis").frame(width: 36, height: 36)
          }
          .accessibilityLabel("More for \(kind.name)")
        } else if inst.busy(kind) {
          Button("Cancel") { inst.cancel(kind) }.buttonStyle(.bordered)
        } else {
          Button("Download") { inst.install(kind) { store.use(kind); if store.chats.isEmpty { store.newChat() } } }.buttonStyle(.borderedProminent)
        }
      }
      switch inst.state(kind) {
      case .idle: EmptyView()
      case .downloading(let done, let total):
        ProgressView(value: Double(done), total: Double(total)) { Text("\(sizeText(done)) of \(sizeText(total))").font(.footnote).monospacedDigit() }
      case .checking: ProgressView { Text("Checking the download").font(.footnote) }.progressViewStyle(.linear)
      case .preparing(let x): ProgressView(value: x) { Text("Preparing it for this chip").font(.footnote) }
      case .failed(let e): Label(e, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.red)
      }
    }
    .padding(18)
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 18))
    .confirmationDialog("Delete \(kind.name)? You can download it again later. Your chats stay.", isPresented: $confirm, titleVisibility: .visible) {
      Button("Delete", role: .destructive) { store.removeModel(kind) }
    }
  }
}

struct SettingsView: View {
  @Environment(Store.self) private var store
  @Environment(\.dismiss) private var dismiss
  @State private var context = 0

  var body: some View {
    @Bindable var store = store
    NavigationStack {
      Form {
        Section("Models") {
          ForEach(ModelKind.allCases) { ModelRow(kind: $0).listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)) }
        }
        Section {
          Picker("Chat memory", selection: $context) {
            Text("Longest that fits").tag(0)
            ForEach(Engine.sizes, id: \.self) { Text("\($0 / 1024)K tokens").tag($0) }
          }
          if store.contextSize > 0 { LabeledContent("In use now", value: "\(store.contextSize / 1024)K tokens") }
        } header: { Text("Context") } footer: {
          Text("How much of a chat the model can remember. 1K tokens is about 750 English words. Small models follow the most recent parts best.")
        }
        Section {
          let t = store.loaded.flatMap { store.settings.tuning[$0.rawValue] }
          LabeledContent("Tuned speed", value: t.map { "\(Int($0.tokensPerSecond)) tokens/s" } ?? "Not measured")
          if let k = store.loaded, let ok = store.settings.checked[k.rawValue] {
            LabeledContent("Engine self-check", value: ok ? "Passed" : "Failed")
          }
          switch store.status {
          case .tuning(let p): ProgressView(value: p) { Text("Trying settings").font(.footnote) }
          default: Button("Tune again") { store.retune() }.disabled(store.status != .ready || store.replying != nil)
          }
        } header: { Text("Speed") } footer: {
          Text("Tries different engine settings on this iPad and keeps the fastest. It works best when the iPad is cool, charged and not in Low Power Mode.")
        }
        Section {
          TextField("For example: Keep answers short.", text: $store.settings.instructions, axis: .vertical).lineLimit(2...6)
        } header: { Text("Instructions for every chat") }
        Section {
          LabeledContent("Creativity") {
            Slider(value: $store.settings.sampling.temperature, in: 0...1.2, step: 0.1).frame(maxWidth: 260)
            Text(store.settings.sampling.temperature, format: .number.precision(.fractionLength(1))).monospacedDigit().frame(width: 34)
          }
          Button("Reset to Liquid's settings") { store.settings.sampling = Sampling() }.disabled(store.settings.sampling == Sampling())
        } footer: { Text("0.1 is Liquid's recommended value. Lower values are also faster, because the drafter guesses more words right.") }
      }
      .navigationTitle("Settings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
      .onAppear { context = store.settings.context }
      .onChange(of: context) { _, c in
        guard c != store.settings.context else { return }
        store.settings.context = c
        Task { await store.load() }
      }
    }
  }
}
