import SwiftUI

@main
struct TelecommandeApp: App {
    var body: some Scene { WindowGroup { RemoteView().preferredColorScheme(.dark) } }
}

@MainActor
final class Box: ObservableObject {
    @Published var status = "Connexion…"
    private let adb = ADB()
    private var connected = false
    private var last: Task<Void, Never>?
    var ip: String { UserDefaults.standard.string(forKey: "ip") ?? "192.168.1.65" }

    // Les actions passent l'une après l'autre.
    private func enqueue(_ job: @escaping () async -> Void) {
        let previous = last
        last = Task { await previous?.value; await job() }
    }

    private func open() async throws {
        status = "Connexion…"
        try await adb.connect(host: ip) { Task { @MainActor in self.status = "Accepte la demande sur la télé" } }
        status = "Préparation…"
        try await adb.startMonkey()
        connected = true
        status = "Connecté"
    }

    func reconnect() {
        enqueue {
            self.connected = false
            do { try await self.open() } catch { self.status = error.localizedDescription }
        }
    }

    private func perform(_ action: @escaping (ADB) async throws -> Void) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        enqueue {
            for attempt in 1...2 {
                do {
                    if !self.connected { try await self.open() }
                    try await action(self.adb)
                    return
                } catch {
                    self.connected = false
                    if attempt == 2 { self.status = error.localizedDescription }
                }
            }
        }
    }

    func run(_ command: String) { perform { try await $0.shell(command) } }

    func key(_ code: Int, long: Bool = false) {
        perform { adb in
            if long {
                try await adb.tell("key down \(code)")
                try await Task.sleep(nanoseconds: 1_000_000_000)
                try await adb.tell("key up \(code)")
            } else {
                try await adb.tell("press \(code)")
            }
        }
    }

    func type(_ text: String) {
        let ok = text.folding(options: .diacriticInsensitive, locale: nil)
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || " .,@_-".contains($0)) }
        if !ok.isEmpty { run("input text '\(ok.replacingOccurrences(of: " ", with: "%s"))'") }
    }
}

struct RemoteView: View {
    @StateObject private var box = Box()
    @AppStorage("ip") private var ip = "192.168.1.65"
    @State private var text = ""
    @State private var settings = false
    @Environment(\.scenePhase) private var phase
    private let grey = Color(white: 0.13)

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                HStack {
                    Button(box.status) { box.reconnect() }.font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button { settings = true } label: { Image(systemName: "gearshape") }
                    round("power", "Veille", 26, size: 44)
                }
                pad
                HStack(spacing: 36) {
                    round("chevron.left", "Retour", 4)
                    round("house", "Accueil", 3)
                    round("line.3.horizontal", "Menu", 82)
                }
                HStack(alignment: .top, spacing: 36) {
                    VStack(spacing: 14) {
                        round("playpause", "Lecture ou pause", 85)
                        round("speaker.slash", "Muet", 164)
                    }
                    VStack(spacing: 0) {
                        key("plus", "Volume plus", 24)
                        key("minus", "Volume moins", 25)
                    }.background(grey, in: Capsule())
                    Button("OK long") { box.key(23, long: true) }
                        .font(.footnote.bold()).frame(width: 72, height: 72).background(grey, in: Circle())
                }
                HStack {
                    TextField("Écrire sur la télé", text: $text)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .onSubmit(send)
                        .padding(12).background(grey, in: RoundedRectangle(cornerRadius: 12))
                    Button(action: send) { Image(systemName: "paperplane.fill") }
                    Button { box.key(67) } label: { Image(systemName: "delete.left") }
                }.font(.title3)
            }.padding(24)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            Text("by Faouzi").font(.caption2).foregroundStyle(.white.opacity(0.4)).padding(.bottom, 4)
        }
        .background(Color.black)
        .tint(.white)
        .onAppear { box.reconnect() }
        .onChange(of: phase) { if $0 == .active { box.reconnect() } }
        .alert("Adresse IP de la box", isPresented: $settings) {
            TextField("192.168.1.65", text: $ip).keyboardType(.decimalPad)
            Button("Connecter") { box.reconnect() }
        }
    }

    private func send() { box.type(text); text = "" }

    private var pad: some View {
        ZStack {
            Circle().fill(grey)
            VStack { key("chevron.up", "Haut", 19); Spacer(); key("chevron.down", "Bas", 20) }.padding(6)
            HStack { key("chevron.left", "Gauche", 21); Spacer(); key("chevron.right", "Droite", 22) }.padding(6)
            Button("OK") { box.key(23) }
                .font(.title2.bold()).foregroundStyle(.white)
                .frame(width: 120, height: 120).background(Color(white: 0.22), in: Circle())
        }.frame(width: 280, height: 280)
    }

    private func key(_ icon: String, _ name: String, _ code: Int) -> some View {
        Button { box.key(code) } label: {
            Image(systemName: icon).font(.title2).frame(width: 72, height: 72).contentShape(Rectangle())
        }.accessibilityLabel(name)
    }

    private func round(_ icon: String, _ name: String, _ code: Int, size: CGFloat = 72) -> some View {
        Button { box.key(code) } label: {
            Image(systemName: icon).font(.title3).frame(width: size, height: size).background(grey, in: Circle())
        }.accessibilityLabel(name)
    }
}
