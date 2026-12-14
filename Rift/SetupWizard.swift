import SwiftUI

struct SetupWizard: View {
    let catalog: RiftCatalog
    let finish: () -> Void

    @Environment(\.riftTheme) private var theme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage("riftSetupStep") private var savedStep = Step.welcome.rawValue
    @State private var connection: Connection?
    @State private var showsDiagnostics = false
    @State private var showsSetupHelp = false
    #if os(iOS) && !targetEnvironment(macCatalyst)
    @State private var showingTransfer = false
    #endif

    private enum Step: String {
        case welcome, pairing, servers, libraries, defaultServer, joining, done, imported

        var title: String {
            switch self {
            case .welcome: "Welcome to Rift"
            case .pairing: "Copy Setup to Apple TV"
            case .servers: "Connect Your Servers"
            case .libraries: "Choose Your Libraries"
            case .defaultServer: "Choose a Default Server"
            case .joining: "Review Joined Libraries"
            case .done, .imported: "You’re Ready to Watch"
            }
        }

        var number: Int? {
            switch self {
            case .welcome: 1
            case .servers: 2
            case .libraries: 3
            case .defaultServer: 4
            case .joining: 5
            case .done: 6
            case .pairing, .imported: nil
            }
        }

        var previous: Self? {
            switch self {
            case .welcome, .imported: nil
            case .servers, .pairing: .welcome
            case .libraries: .servers
            case .defaultServer: .libraries
            case .joining: .defaultServer
            case .done: .joining
            }
        }
    }

    private struct Connection: Identifiable {
        let provider: MediaProvider
        var id: String { provider.rawValue }
    }

    private var step: Step {
        get {
            if savedStep == "jellyfin" || savedStep == "emby" { return .servers }
            return Step(rawValue: savedStep) ?? .welcome
        }
        nonmutating set { savedStep = newValue.rawValue }
    }

    private var selectedLibraries: [MediaLibrary] {
        catalog.libraries.filter { catalog.isIncluded($0) }
    }

    private var joinedGroups: [LinkedLibrary] {
        catalog.includedLibraries.compactMap {
            guard case .linked(let group) = $0, group.canSave else { return nil }
            return group
        }
    }

    private var demoProviders: Set<MediaProvider> {
        Set(catalog.libraries.filter(\.isDemo).map(\.provider))
    }

    private var wideLayout: Bool {
        #if os(tvOS)
        true
        #else
        sizeClass == .regular
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    heading
                    Button("Setup Help", systemImage: "book") { showsSetupHelp = true }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("rift-setup-help")
                    content
                    if step == .servers || step == .pairing || step == .libraries {
                        Button("Diagnostics", systemImage: "list.bullet.rectangle") { showsDiagnostics = true }
                            .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 22)
                .padding(.horizontal, contentInset)
            }
            .id(step)

            actions
                .padding(.horizontal, contentInset)
                .padding(.vertical, 14)
        }
        .frame(maxWidth: wideLayout ? 1220 : 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { RiftWaveBackdrop().ignoresSafeArea() }
        #if os(tvOS)
        .onExitCommand(perform: step.previous == nil ? nil : goBack)
        #endif
        .sheet(item: $connection) { connection in
            switch connection.provider {
            case .plex:
                PlexLinkScreen(catalog: catalog)
            case .jellyfin:
                MediaServerLinkScreen(provider: .jellyfin, prefillDemoAddress: true) {
                    try await catalog.connectJellyfin(server: $0, username: $1, password: $2)
                }
            case .emby:
                MediaServerLinkScreen(provider: .emby, prefillDemoAddress: true) {
                    try await catalog.connectEmby(server: $0, username: $1, password: $2)
                }
            }
        }
        .sheet(isPresented: $showsDiagnostics) { DiagnosticsScreen() }
        .sheet(isPresented: $showsSetupHelp) { SetupHelpScreen() }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        .sheet(isPresented: $showingTransfer) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Send Setup to Apple TV").font(.title.bold()).accessibilityAddTraits(.isHeader)
                    Text("On Apple TV, choose Set Up with iPhone or iPad on the welcome screen.")
                        .foregroundStyle(theme.secondary)
                    DeviceSyncControls(catalog: catalog)
                    Button("Done") { showingTransfer = false }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: 580, alignment: .leading)
                .padding(26)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { RiftWaveBackdrop().ignoresSafeArea() }
        }
        #endif
    }

    private var contentInset: CGFloat { wideLayout ? 30 : 22 }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let number = step.number {
                Text("Step \(number) of 6")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.accent)
                ProgressView(value: Double(number), total: 6)
                    .tint(theme.accent)
                    .frame(width: 112)
                    .accessibilityHidden(true)
            }
            Text(step.title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("rift-setup-heading")
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome:
            welcome
        case .pairing:
            #if os(tvOS)
            SetupGuide(symbol: "iphone.and.arrow.forward", title: "Already set up Rift on your phone?",
                       detail: "Copy your server sign-ins, library choices, joined libraries and default server to this Apple TV.")
            DeviceSyncControls(catalog: catalog) {
                step = catalog.linked ? .imported : .servers
            }
            #endif
        case .servers:
            servers
        case .libraries:
            libraries
        case .defaultServer:
            SetupGuide(symbol: "star.circle", title: "Choose where Rift starts",
                       detail: "This is useful when the same movie or episode is available on more than one server. You can still choose another copy from the title’s page.")
            DefaultServerOptions(catalog: catalog, libraries: selectedLibraries)
        case .joining:
            joining
        case .done, .imported:
            completion
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Your movies and shows from Plex, Jellyfin and Emby, together in one app.")
                .font(.title3)
            if !wideLayout {
                Text("Try the built-in demo from the next screen.")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(theme.accent)
            }
            columns {
                SetupDemoPreview()
            } second: {
                welcomeFeatures
            }
        }
    }

    private var welcomeFeatures: some View {
        VStack(alignment: .leading, spacing: 15) {
            SetupGuide(symbol: "rectangle.stack", title: "Browse your libraries",
                       detail: "Choose what appears in Rift, and bring matching libraries together.")
            SetupGuide(symbol: "play.circle", title: "Pick up where you left off",
                       detail: "Continue Watching takes you back to your spot.")
            SetupGuide(symbol: "person.crop.circle.badge.checkmark", title: "Try the built-in demo",
                       detail: "Use the sample sign-in on the next screen to explore Rift without a media server.")
        }
    }

    private var servers: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Open a service to sign in. Connect as many as you like and leave the others for later.")
                .foregroundStyle(theme.secondary)

            columns {
                VStack(alignment: .leading, spacing: 10) {
                    server(.plex, name: catalog.plexLinked ? "Account linked" : nil, error: catalog.plexError,
                           detail: "Use a Plex link code.")
                    server(.jellyfin, name: catalog.jellyfinAccount?.serverName, error: catalog.jellyfinError,
                           detail: "Server address and sign-in.")
                    server(.emby, name: catalog.embyAccount?.serverName, error: catalog.embyError,
                           detail: "Server address and sign-in.")
                    if catalog.loading {
                        ProgressView("Finding libraries…")
                    } else if catalog.error != nil {
                        Button("Retry Library Scan") { Task { await catalog.refresh() } }
                            .buttonStyle(.bordered)
                    }
                }
            } second: {
                VStack(alignment: .leading, spacing: 12) {
                    SetupGuide(symbol: "play.rectangle", title: "Built-in Demo",
                               detail: "Open Jellyfin or Emby and use this login. Connect both to see their movie libraries join.")
                    SetupDemoCredentials()
                }
                .modifier(SetupPanel())
            }
        }
    }

    private func server(_ provider: MediaProvider, name: String?, error: String?, detail: String) -> some View {
        let action = provider == .plex ? "Link Plex" : "Connect \(provider.rawValue)"
        return VStack(alignment: .leading, spacing: 8) {
            if let name {
                providerRow(provider, title: provider.rawValue, detail: name, symbol: "checkmark.circle.fill")
                    .modifier(SetupPanel())
                    .accessibilityElement(children: .combine)
                    .accessibilityValue("Connected")
            } else {
                Button { connection = Connection(provider: provider) } label: {
                    providerRow(provider, title: action, detail: detail, symbol: "chevron.right")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(action)
                .accessibilityHint(detail)
                .accessibilityIdentifier("rift-setup-provider-\(provider.rawValue.lowercased())")
            }
            if let error { Text(error).font(.callout).foregroundStyle(theme.secondary) }
        }
    }

    private func providerRow(_ provider: MediaProvider, title: String, detail: String, symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(provider.logoAsset)
                .resizable()
                .renderingMode(.original)
                .scaledToFit()
                .frame(width: wideLayout ? 42 : 32, height: wideLayout ? 42 : 32)
                .clipShape(.rect(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).font(.callout)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Image(systemName: symbol).font(.callout.weight(.semibold))
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var libraries: some View {
        VStack(alignment: .leading, spacing: 16) {
            SetupGuide(symbol: "rectangle.stack.badge.checkmark", title: "Choose what appears in Rift",
                       detail: "Libraries start selected. Turn off any you want to hide from browsing and search. You can change this in Settings → Manage Libraries.")
            if catalog.libraries.isEmpty {
                if catalog.loading {
                    ProgressView("Finding libraries…")
                } else {
                    Text("No movie or TV libraries were found. Go back to check your server, or continue and choose libraries later.")
                        .foregroundStyle(theme.secondary)
                }
            }
            ForEach(SetupServer.grouped(catalog.libraries)) { server in
                VStack(alignment: .leading, spacing: 12) {
                    Label(server.name, systemImage: "server.rack")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(server.libraries) { library in
                        Toggle(isOn: Binding(get: { catalog.isIncluded(library) },
                                             set: { catalog.setIncluded($0, for: library) })) {
                            Label(library.name, systemImage: library.kind == "show" ? "tv" : "film")
                        }
                        .accessibilityIdentifier("rift-setup-library-\(library.id)")
                    }
                }
                .modifier(SetupPanel())
            }
            if !catalog.libraries.isEmpty && selectedLibraries.isEmpty {
                Text("Select at least one library to continue.").foregroundStyle(theme.secondary)
            }
        }
    }

    private var joining: some View {
        VStack(alignment: .leading, spacing: 16) {
            SetupGuide(symbol: "link", title: "Matching libraries appear together",
                       detail: "Rift groups selected libraries with the same name and media type. Open a joined library to browse its titles in one place.")
            if joinedGroups.isEmpty {
                Text("Your selected libraries will appear separately.").foregroundStyle(theme.secondary)
            }
            ForEach(joinedGroups) { group in
                VStack(alignment: .leading, spacing: 10) {
                    Label(group.name, systemImage: "rectangle.stack.fill").font(.headline)
                    ForEach(group.sources) { source in
                        Label(source.connectionName, systemImage: "server.rack").font(.callout)
                            .foregroundStyle(theme.secondary)
                    }
                }
                .modifier(SetupPanel())
            }
            SetupGuide(symbol: "slider.horizontal.3", title: "Have libraries with different names?",
                       detail: "For example, Movies and Films can be joined in Settings → Joined Libraries → Join Libraries Manually.")
        }
    }

    private var completion: some View {
        VStack(alignment: .leading, spacing: 18) {
            if catalog.linked {
                SetupGuide(symbol: "checkmark.circle.fill", title: step == .imported ? "Setup copied" : "Setup saved",
                           detail: step == .imported ? "Your servers and library choices are ready on this Apple TV." :
                               "Open Rift to browse your selected libraries. You can change your setup in Settings.")
                if !demoProviders.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        SetupGuide(symbol: "play.circle.fill", title: "Start with The Signal Run",
                                   detail: "Open Rift, then pick The Signal Run in Continue Watching or search for it by name. Try resuming the movie or watching its trailer.")
                        if demoProviders.count == 2 {
                            Text("You can also join Rift Demo Series and Rift Demo Shows in Settings → Joined Libraries.")
                                .foregroundStyle(theme.secondary)
                        }
                    }
                    .modifier(SetupPanel())
                }
            } else {
                SetupGuide(symbol: "server.rack", title: "Connect whenever you’re ready",
                           detail: "You can add a server or try the demo later from Home or Settings → Servers.")
            }
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if catalog.linked {
                Button("Send Setup to Apple TV", systemImage: "appletv") { showingTransfer = true }
                    .buttonStyle(.bordered)
            }
            #endif
        }
    }

    private func columns<First: View, Second: View>(@ViewBuilder _ first: () -> First,
                                                    @ViewBuilder second: () -> Second) -> some View {
        let layout = wideLayout ? AnyLayout(HStackLayout(alignment: .top, spacing: 22)) :
            AnyLayout(VStackLayout(alignment: .leading, spacing: 18))
        return layout {
            first().frame(maxWidth: .infinity, alignment: .leading)
            second().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { actionButtons }
            VStack(alignment: .leading, spacing: 8) { actionButtons }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .controlSize(.large)
        #endif
    }

    @ViewBuilder private var actionButtons: some View {
        switch step {
        case .welcome:
            #if os(tvOS)
            primary("Set Up on Apple TV") { step = .servers }
            Button("Set Up with iPhone or iPad", systemImage: "iphone") { step = .pairing }
                .buttonStyle(.bordered)
            #else
            primary("Get Started") { step = .servers }
            #endif
        case .pairing:
            back
        case .servers:
            primary(catalog.linked ? "Continue" : "Set Up Later") {
                step = catalog.linked ? .libraries : .done
            }
            back
        case .libraries:
            primary("Continue") {
                if !catalog.libraries.isEmpty && !selectedLibraries.contains(where: { $0.serverID == catalog.defaultServerID }) {
                    catalog.setDefaultServer("")
                }
                step = .defaultServer
            }
            .disabled(catalog.loading || (!catalog.libraries.isEmpty && selectedLibraries.isEmpty))
            back
        case .defaultServer:
            primary("Continue") { step = .joining }
            back
        case .joining:
            primary("Continue") { step = .done }
            back
        case .done, .imported:
            primary("Open Rift", action: finish)
            if step == .done { back }
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                #if os(iOS)
                .frame(maxWidth: step == .welcome && !wideLayout ? .infinity : nil)
                #endif
        }
        .buttonStyle(.borderedProminent)
        .tint(theme.primaryButton)
        .accessibilityIdentifier("rift-setup-continue")
    }

    private var back: some View {
        Button("Back", action: goBack).buttonStyle(.bordered)
    }

    private func goBack() {
        if step == .done, !catalog.linked {
            step = .servers
        } else if let previous = step.previous {
            step = previous
        }
    }
}

struct SetupGuide: View {
    let symbol: String
    let title: String
    let detail: String
    @Environment(\.riftTheme) private var theme

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(theme.accent)
                .font(.body.weight(.semibold))
                .frame(width: 40, height: 40)
                .background(theme.accent.opacity(0.12), in: .rect(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct SetupConnectionTitle: View {
    let provider: MediaProvider
    let title: String

    var body: some View {
        HStack(spacing: 13) {
            Image(provider.logoAsset)
                .resizable().renderingMode(.original).scaledToFit()
                .frame(width: 48, height: 48)
                .clipShape(.rect(cornerRadius: 10))
                .accessibilityHidden(true)
            Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
        }
    }
}

struct SetupPanel: ViewModifier {
    @Environment(\.riftTheme) private var theme

    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.surface.opacity(0.88), in: .rect(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(theme.accent.opacity(0.15))
                    .allowsHitTesting(false)
            }
    }
}

struct SetupDemoCredentials: View {
    var showsAddress = true
    @Environment(\.riftTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if showsAddress { value("Server URL", DemoServer.address) }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 24) { signIn }
                VStack(alignment: .leading, spacing: 9) { signIn }
            }
        }
    }

    @ViewBuilder private var signIn: some View {
        value("Username", DemoServer.credential)
        value("Password", DemoServer.credential)
    }

    private func value(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.caption.weight(.semibold)).foregroundStyle(theme.secondary)
            Text(value).font(.callout.monospaced())
                .foregroundStyle(theme.accent)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct SetupDemoPreview: View {
    @Environment(\.riftTheme) private var theme
    #if os(tvOS)
    private let heroAspect: CGFloat = 2.35
    private let usesWideThumbnails = true
    #else
    private let heroAspect: CGFloat = 16.0 / 9
    private let usesWideThumbnails = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Demo Preview", systemImage: "house").font(.caption.weight(.semibold))
                .foregroundStyle(theme.accent)
            Text("Continue Watching").font(.headline)
            if let sample = DemoServer.previewTitles.first {
                artwork(sample, backdrop: true, aspect: heroAspect)
                    .overlay(alignment: .bottomLeading) {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(sample.title, systemImage: "play.circle.fill").font(.headline)
                            ProgressView(value: 8, total: 24).tint(.white)
                                .frame(maxWidth: 150)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(alignment: .bottom) {
                            LinearGradient(colors: [.clear, .black.opacity(0.88)], startPoint: .top, endPoint: .bottom)
                        }
                    }
                    .clipShape(.rect(cornerRadius: 11))
            }
            Text("Demo Library").font(.headline)
            HStack(alignment: .top, spacing: 8) {
                ForEach(DemoServer.previewTitles.dropFirst()) { sample in
                    VStack(alignment: .leading, spacing: 4) {
                        artwork(sample, backdrop: usesWideThumbnails,
                                aspect: usesWideThumbnails ? 16.0 / 9 : 2.0 / 3)
                            .clipShape(.rect(cornerRadius: 8))
                        Text(sample.title)
                            .font(.caption.weight(.medium))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .modifier(SetupPanel())
        .accessibilityElement(children: .combine)
    }

    private func artwork(_ sample: DemoServer.PreviewTitle, backdrop: Bool, aspect: CGFloat) -> some View {
        Color.black
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                if let url = DemoServer.artworkURL(for: sample.id, backdrop: backdrop),
                   let image = UIImage(contentsOfFile: url.path) {
                    GeometryReader { geometry in
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }
                }
            }
            .accessibilityHidden(true)
    }
}
struct DefaultServerOptions: View {
    let catalog: RiftCatalog
    let libraries: [MediaLibrary]
    @Environment(\.riftTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Automatic plays from Plex when it has a copy, then tries your other servers in the order you connected them. Choosing a server here gives it priority.")
                .foregroundStyle(theme.secondary)
            option("Automatic", id: "")
            let servers = SetupServer.grouped(libraries)
            ForEach(servers) { server in
                option(server.name, id: server.id)
            }
            if !catalog.defaultServerID.isEmpty && !servers.contains(where: { $0.id == catalog.defaultServerID }) {
                Text("Your default server is currently unavailable.").foregroundStyle(theme.secondary)
            }
        }
    }

    private func option(_ name: String, id: String) -> some View {
        let selected = catalog.defaultServerID == id
        return Button {
            catalog.setDefaultServer(id)
        } label: {
            Label(name, systemImage: selected ? "checkmark.circle.fill" : "circle")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct SetupServer: Identifiable {
    let id: String
    let name: String
    let libraries: [MediaLibrary]

    static func grouped(_ libraries: [MediaLibrary]) -> [Self] {
        Dictionary(grouping: libraries, by: \.serverID).compactMap { id, sources in
            guard let first = sources.first else { return nil }
            return Self(id: id, name: first.artworkServerName, libraries: sources)
        }
        .sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}
