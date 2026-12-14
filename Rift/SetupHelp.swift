import SwiftUI

// The bundled Markdown also serves as the standalone setup guide.
struct SetupGuideDocument {
    struct Section: Identifiable {
        let id: Int
        let title: String
        let level: Int
        var blocks: [Block] = []
        var codes: [Code] = []
    }

    enum Block {
        case paragraph(String)
        case log(name: String, description: String)
    }

    struct Code: Identifiable {
        let id: String
        let meaning: String
        let nextStep: String

        func matches(_ query: String) -> Bool {
            let code = query.replacingOccurrences(of: " ", with: "-")
            return query.isEmpty || id.localizedCaseInsensitiveContains(code) ||
                meaning.localizedCaseInsensitiveContains(query) || nextStep.localizedCaseInsensitiveContains(query)
        }
    }

    static let bundled: Self? = {
        guard let url = Bundle.main.url(forResource: "Setup_Guide", withExtension: "md"),
              let markdown = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let guide = Self(markdown: markdown)
        return guide.sections.isEmpty ? nil : guide
    }()

    let sections: [Section]

    init(markdown: String) {
        var sections: [Section] = []
        for line in markdown.split(whereSeparator: \.isNewline) {
            let row = line.trimmingCharacters(in: .whitespaces)
            if row.isEmpty || row.hasPrefix("# ") { continue }
            if row.hasPrefix("## ") || row.hasPrefix("### ") {
                let level = row.prefix { $0 == "#" }.count
                sections.append(Section(id: sections.count, title: String(row.dropFirst(level + 1)), level: level))
                continue
            }
            guard let last = sections.indices.last else { continue }
            if row.hasPrefix("|"), row.hasSuffix("|") {
                let cells = row.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                guard let first = cells.first, !first.hasPrefix("---") else { continue }
                if cells.count == 3, first.hasPrefix("RIFT-") {
                    sections[last].codes.append(Code(id: first, meaning: cells[1], nextStep: cells[2]))
                } else if cells.count == 2, first != "Where to look" {
                    sections[last].blocks.append(.log(name: first, description: cells[1]))
                }
            } else {
                sections[last].blocks.append(.paragraph(row))
            }
        }
        self.sections = sections
    }
}

struct SetupHelpScreen: View {
    let showsSettingsBack: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.riftTheme) private var theme
    @State private var page: Page
    @State private var selectedCode: String?
    @State private var query = ""
    @FocusState private var queryFocused: Bool

    init(showsSettingsBack: Bool = false, errorCode: String? = nil) {
        self.showsSettingsBack = showsSettingsBack
        _page = State(initialValue: errorCode == nil ? .setup : .codes)
        _selectedCode = State(initialValue: errorCode)
    }

    private enum Page: String, CaseIterable, Identifiable {
        case setup = "Setup Guide"
        case codes = "Error Codes"

        var id: Self { self }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if showsSettingsBack { SettingsBackButton { dismiss() } }
                Text(selectedCode == nil ? "Setup Help" : "Error Code Reference")
                    .font(.title.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if !showsSettingsBack { Button("Done") { dismiss() } }
                #if os(tvOS)
                if showsSettingsBack { SettingsCloseButton() }
                #endif
            }
            if let guide = SetupGuideDocument.bundled {
                if selectedCode != nil {
                    Button("Browse All Error Codes") { selectedCode = nil }
                        .buttonStyle(.bordered)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack { pageButtons }
                        VStack(alignment: .leading) { pageButtons }
                    }
                    if page == .codes {
                        TextField("Search by error code or keyword", text: $query)
                            #if os(iOS)
                            .textFieldStyle(.roundedBorder)
                            #endif
                            .focused($queryFocused)
                            .submitLabel(.search)
                            .onSubmit { queryFocused = false }
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("rift-help-code-search")
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if page == .setup {
                            ForEach(guide.sections.filter { !$0.blocks.isEmpty }) { section in
                                guideSection(section)
                            }
                        } else {
                            codeSections(guide)
                        }
                    }
                    .frame(maxWidth: 850, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                #if os(iOS)
                .scrollDismissesKeyboard(.immediately)
                #endif
                .id(selectedCode ?? page.rawValue)
            } else {
                ContentUnavailableView("Setup Help Unavailable", systemImage: "book.closed")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.background.ignoresSafeArea())
    }

    private var pageButtons: some View {
        ForEach(Page.allCases) { option in
            Button(option.rawValue) {
                queryFocused = false
                page = option
            }
                .buttonStyle(.borderedProminent)
                .tint(page == option ? theme.primaryButton : theme.surface)
                .accessibilityAddTraits(page == option ? .isSelected : [])
        }
    }

    private func guideSection(_ section: SetupGuideDocument.Section) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(section.title)
                .font(section.level == 2 ? .title2.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(section.blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let paragraph):
                    markdownText(paragraph)
                case .log(let name, let description):
                    VStack(alignment: .leading, spacing: 4) {
                        markdownText(name)
                        markdownText(description).foregroundStyle(theme.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(tvOS)
        .focusable()
        #endif
    }

    @ViewBuilder private func codeSections(_ guide: SetupGuideDocument) -> some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches: (SetupGuideDocument.Code) -> Bool = { code in
            if let selectedCode { return code.id == selectedCode }
            return code.matches(search)
        }
        let groups = guide.sections.filter { $0.codes.contains(where: matches) }
        if groups.isEmpty {
            if let selectedCode {
                ContentUnavailableView("Error Code Unavailable", systemImage: "book.closed",
                                       description: Text("The reference has no entry for \(selectedCode)."))
            } else {
                ContentUnavailableView.search(text: search)
            }
        }
        ForEach(groups) { section in
            Text(section.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            ForEach(section.codes.filter(matches)) { code in
                VStack(alignment: .leading, spacing: 7) {
                    Text(code.id).font(.callout.monospaced().weight(.semibold))
                        .foregroundStyle(theme.accent)
                    markdownText(code.meaning).font(.headline)
                    Text("What to try").font(.subheadline.weight(.semibold))
                    markdownText(code.nextStep).foregroundStyle(theme.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(theme.surface, in: .rect(cornerRadius: 12))
                #if os(tvOS)
                .focusable()
                #endif
            }
        }
    }

    private func markdownText(_ value: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let markdown = try? AttributedString(markdown: value, options: options) else { return Text(value) }
        return Text(markdown)
    }
}
