import SwiftUI

// MARK: Vocabulary page

struct VocabularyPage: View {
    let context: AppContext
    @ObservedObject private var preferences: Preferences
    @ObservedObject private var vocabulary: VocabularyStore
    @ObservedObject private var models: SpeechModelLibrary
    @ObservedObject private var cleanup: LocalLLMManager
    @State private var draftTerm = ""
    @FocusState private var fieldFocused: Bool

    init(context: AppContext) {
        self.context = context
        preferences = context.preferences
        vocabulary = context.vocabulary
        models = context.models
        cleanup = context.cleanup
    }

    private var vocabUnusedWithBark: Bool {
        !models.activeID.supportsVocabulary && !preferences.cleanupEnabled
    }

    private var activeWordsFooter: String {
        if preferences.cleanupEnabled {
            return "Used by transcript cleanup (\(preferences.cleanupModel.shortName))."
        }
        if models.activeID.supportsVocabulary {
            return "Used by \(models.activeID.shortName) while transcribing."
        }
        return "Turn on transcript cleanup to apply these words with \(models.activeID.shortName)."
    }

    var body: some View {
        SettingsPageBody {
            if vocabUnusedWithBark {
                WarningBanner(
                    title: "\(models.activeID.shortName) doesn’t use vocabulary on its own",
                    detail: "Turn on transcript cleanup to apply your words and punctuation automatically."
                ) {
                    Button("Turn On Cleanup") {
                        preferences.cleanupModel = .recommended
                        preferences.cleanupEnabled = true
                    }
                    .buttonStyle(.spectrum(.primary))
                }
            }
            wordsSection
            suggestionsSection
            learningSection
        }
    }

    private var wordsSection: some View {
        SettingsSection(
            title: "Your words · \(vocabulary.effectiveTerms.count)",
            footer: activeWordsFooter
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField("Add words, separated by commas", text: $draftTerm)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .focused($fieldFocused)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .fieldBackground(focused: fieldFocused)
                        .onSubmit(addDraft)
                    Button("Add", action: addDraft)
                        .buttonStyle(.spectrum)
                        .disabled(draftTerm.trimmed.isEmpty)
                }

                if vocabulary.manualTerms.isEmpty && vocabulary.autoApproved.isEmpty {
                    Text("No words yet. Add names, products, or jargon above, or let VibeScribe learn them as you dictate.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    FlowWrap(spacing: 6) {
                        ForEach(vocabulary.manualTerms, id: \.self) { term in
                            wordChip(term: term, isAuto: false, helpText: "Added by you") {
                                vocabulary.removeManual(term)
                            }
                        }
                        ForEach(vocabulary.autoApproved) { entry in
                            wordChip(
                                term: entry.term,
                                isAuto: true,
                                helpText: "Learned automatically (\(entrySubtitle(entry)))"
                            ) {
                                vocabulary.dismiss(entry.term)
                            }
                            .contextMenu {
                                Button("Keep permanently") { vocabulary.approve(entry.term) }
                                Button("Dismiss", role: .destructive) { vocabulary.dismiss(entry.term) }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    private func wordChip(
        term: String,
        isAuto: Bool,
        helpText: String,
        onRemove: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 5) {
            if isAuto {
                Image(systemName: "sparkle")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }
            Text(term)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Theme.tertiary)
            }
            .buttonStyle(.plain)
            .help(isAuto ? "Dismiss and stop suggesting" : "Remove word")
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Capsule().fill(Theme.iconWell))
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
        .help(helpText)
    }

    private var suggestionsSection: some View {
        SettingsSection(
            title: "Suggestions · \(vocabulary.candidates.count)",
            trailing: {
                if !vocabulary.candidates.isEmpty {
                    Button("Dismiss All") {
                        vocabulary.clearCandidates()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.secondary)
                }
            }
        ) {
            if vocabulary.candidates.isEmpty {
                Text(preferences.autoDiscoverVocabulary
                     ? "Names and jargon VibeScribe notices on your screen show up here."
                     : "Turn on Learn words from your screen below to get suggestions.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(vocabulary.candidates.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 { RowDivider() }
                    SettingsRow(title: entry.term, detail: entrySubtitle(entry)) {
                        HStack(spacing: 8) {
                            Button("Add") {
                                vocabulary.approve(entry.term)
                            }
                            .buttonStyle(.spectrum)
                            Button {
                                vocabulary.dismiss(entry.term)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Theme.tertiary)
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                            .help("Dismiss suggestion")
                        }
                    }
                }
            }
        }
    }

    private var learningSection: some View {
        SettingsSection(title: "Learning") {
            SettingsRow(
                title: "Learn words from your screen",
                detail: "Picks up names and jargon from the window you’re dictating into. Stays on this Mac."
            ) {
                SpectrumToggle(isOn: $preferences.autoDiscoverVocabulary, label: "Learn words from your screen")
            }
            RowDivider()
            SettingsRow(
                title: "Add frequent words automatically",
                detail: "Promotes words you see often across apps."
            ) {
                SpectrumToggle(isOn: $preferences.autoApproveVocabulary, label: "Add frequent words automatically")
            }
            .disabled(!preferences.autoDiscoverVocabulary)
            .opacity(preferences.autoDiscoverVocabulary ? 1 : 0.5)
            .help("Automatically adds words seen \(VocabularyStore.autoApproveMinCount)+ times across \(VocabularyStore.autoApproveMinApps)+ apps, or \(VocabularyStore.autoApproveSingleAppCount)+ times in one app.")
        }
    }

    private func addDraft() {
        let trimmed = draftTerm.trimmed
        guard !trimmed.isEmpty else { return }
        vocabulary.addManual(trimmed)
        draftTerm = ""
    }

    private func entrySubtitle(_ entry: VocabularyEntry) -> String {
        let times = entry.seenCount == 1 ? "Seen once" : "Seen \(entry.seenCount) times"
        guard !entry.apps.isEmpty else { return times }
        let appList = entry.apps.prefix(3).joined(separator: ", ")
        return "\(times) in \(appList)"
    }
}

// MARK: Recommended setup card (shown at top of Models page)

struct RecommendedSetupCard: View {
    let context: AppContext
    @ObservedObject private var preferences: Preferences
    @ObservedObject private var models: SpeechModelLibrary
    @ObservedObject private var cleanup: LocalLLMManager

    init(context: AppContext) {
        self.context = context
        preferences = context.preferences
        models = context.models
        cleanup = context.cleanup
    }

    private var speechRec: SpeechModelID { SpeechModelID.recommended }
    private var cleanupRec: CleanupModelID { CleanupModelID.recommended }

    private var isOnRecommended: Bool {
        models.activeID == speechRec
            && preferences.cleanupEnabled
            && preferences.cleanupModel == cleanupRec
            && (cleanup.states[cleanupRec]?.isReady ?? false)
    }

    private var isSettingUp: Bool {
        models.pendingID == speechRec
            || models.setup(for: speechRec).isRunning
            || (cleanup.states[cleanupRec]?.isBusy ?? false)
    }

    var body: some View {
        Group {
            if isOnRecommended {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.ok)
                    Text("You’re on the recommended setup")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.text)
                    Spacer()
                    Text("\(speechRec.shortName) + \(cleanupRec.shortName)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 12) {
                    ModelIcon(model: speechRec)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("Recommended setup")
                                .font(.system(size: 13, weight: .semibold))
                            Tag(
                                title: speechRec == .barkPlus ? "Best for English" : "Best overall",
                                color: Theme.accent
                            )
                        }
                        Text("\(speechRec.shortName) for speech, \(cleanupRec.shortName) to tidy the text. Fastest and most accurate.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.secondary)
                    }
                    Spacer(minLength: 8)
                    if isSettingUp {
                        Text("Setting up…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.secondary)
                    } else {
                        Button("Use Recommended") {
                            models.switchTo(speechRec)
                            preferences.cleanupModel = cleanupRec
                            preferences.cleanupEnabled = true
                            cleanup.downloadAndLoad(cleanupRec)
                        }
                        .buttonStyle(.spectrum(.primary))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.panel))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Theme.spectrumGradient, lineWidth: 1)
                .opacity(isOnRecommended ? 0.28 : 0.55)
        )
    }
}

// MARK: Speech model comparison popover

struct ModelComparePopover: View {
    let models: SpeechModelLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Speech model comparison")
                .font(.system(size: 12.5, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    Text("Model").foregroundStyle(Theme.tertiary)
                    Text("Size").foregroundStyle(Theme.tertiary).gridColumnAlignment(.trailing)
                    Text("Speed").foregroundStyle(Theme.tertiary).gridColumnAlignment(.trailing)
                    Text("Errors").foregroundStyle(Theme.tertiary).gridColumnAlignment(.trailing)
                    Text("First start").foregroundStyle(Theme.tertiary).gridColumnAlignment(.trailing)
                }
                .font(.system(size: 10.5, weight: .semibold))

                ForEach(SpeechModelID.available) { id in
                    let setup = models.setup(for: id)
                    GridRow {
                        Text(id.name).font(.system(size: 12, weight: .medium))
                        Text(setup.totalBytes.map(Format.bytes) ?? "–").monospacedDigit()
                        Text(Format.seconds(id.secondsPerMinute)).monospacedDigit()
                        Text(String(format: "%.1f%%", id.wordErrorRate)).monospacedDigit()
                        Text(Format.seconds(id.compileSeconds)).monospacedDigit()
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.secondary)
                }
            }
            Text("Speed is seconds per minute of speech on an M4 Pro. Errors are average English word error rate (lower is better).")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 440)
    }
}

// MARK: Transcript cleanup section (shown on Models page)

struct TranscriptCleanupSection: View {
    let context: AppContext
    @ObservedObject private var preferences: Preferences
    @ObservedObject private var permissions: Permissions
    @ObservedObject private var cleanup: LocalLLMManager
    @State private var confirmDelete: CleanupModelID?

    init(context: AppContext) {
        self.context = context
        preferences = context.preferences
        permissions = context.permissions
        cleanup = context.cleanup
    }

    private var selectedID: CleanupModelID { preferences.cleanupModel }
    private var selectedState: CleanupModelState {
        cleanup.states[selectedID] ?? (cleanup.isDownloaded(selectedID) ? .downloaded : .notDownloaded)
    }

    var body: some View {
        SettingsSection(title: "Transcript cleanup") {
            SettingsRow(
                title: "Clean up transcripts",
                detail: "Removes ums, fixes punctuation, and spells your words. Runs on this Mac."
            ) {
                SpectrumToggle(isOn: $preferences.cleanupEnabled, label: "Clean up transcripts")
            }

            if preferences.cleanupEnabled {
                RowDivider()
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Text("Model")
                            .font(.system(size: 13, weight: .medium))
                        Picker("", selection: $preferences.cleanupModel) {
                            ForEach(CleanupModelID.allCases) { id in
                                Text(id.pickerLabel).tag(id)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 250)

                        Spacer(minLength: 8)
                        statusTrailing
                        moreMenu
                    }
                    progressRow
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)

                RowDivider()
                SettingsRow(
                    title: "Use the window you’re dictating into",
                    detail: "Reads standard apps via Accessibility and terminal/GPU apps (like Alacritty) via on-device Vision OCR. Stays on this Mac."
                ) {
                    SpectrumToggle(isOn: $preferences.useScreenContext, label: "Use the window you’re dictating into")
                }

                if preferences.useScreenContext && (!permissions.accessibility.isGranted || !permissions.screenRecording.isGranted) {
                    RowDivider()
                    HStack(spacing: 10) {
                        StatusDot(color: Theme.warn, size: 7)
                        Text(screenContextPermissionHint)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.secondary)
                        Spacer(minLength: 8)
                        if !permissions.accessibility.isGranted {
                            Button("Allow Accessibility") { permissions.requestAccessibility() }
                                .buttonStyle(.spectrum)
                        }
                        if !permissions.screenRecording.isGranted {
                            Button("Allow Screen Recording") { permissions.requestScreenRecording() }
                                .buttonStyle(.spectrum)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
        .onAppear {
            permissions.refresh()
            permissions.beginPolling()
        }
        .onDisappear { permissions.endPolling() }
        .animation(.easeInOut(duration: 0.16), value: preferences.cleanupEnabled)
        .alert(
            "Delete \(confirmDelete?.shortName ?? "")?",
            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
            presenting: confirmDelete
        ) { id in
            Button("Delete", role: .destructive) {
                cleanup.deleteModel(id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { id in
            Text("This frees \(id.sizeLabel). You can download it again later.")
        }
    }

    private var screenContextPermissionHint: String {
        switch (permissions.accessibility.isGranted, permissions.screenRecording.isGranted) {
        case (false, false):
            return "Needs Accessibility (for standard apps) and Screen Recording (for terminals like Alacritty)."
        case (false, true):
            return "Needs Accessibility to read standard app text."
        case (true, false):
            return "Allow Screen Recording to also read terminals like Alacritty via on-device OCR."
        case (true, true):
            return ""
        }
    }

    @ViewBuilder
    private var statusTrailing: some View {
        switch selectedState {
        case .ready:
            Label("In use", systemImage: "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.ok)
                .fixedSize()
        case .downloaded:
            Button("Use") { cleanup.loadModel(selectedID) }
                .buttonStyle(.spectrum)
        case .notDownloaded:
            Button("Download") { cleanup.downloadAndLoad(selectedID) }
                .buttonStyle(.spectrum)
        case .failed:
            Button("Try again") { cleanup.downloadAndLoad(selectedID) }
                .buttonStyle(.spectrum)
        case .downloading, .verifying, .loading:
            EmptyView()
        }
    }

    private var moreMenu: some View {
        Menu {
            if cleanup.isDownloaded(selectedID) {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([cleanup.modelURL(for: selectedID)])
                }
                Button("Delete…", role: .destructive) {
                    confirmDelete = selectedID
                }
                .disabled(selectedState.isBusy)
            } else {
                Button("Download \(selectedID.shortName)") {
                    cleanup.downloadAndLoad(selectedID)
                }
                .disabled(selectedState.isBusy)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.secondary)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 24, height: 24)
    }

    @ViewBuilder
    private var progressRow: some View {
        switch selectedState {
        case .downloading(let progress):
            ModelProgressLine(
                label: "Downloading \(selectedID.shortName)",
                progress: progress,
                detail: "\(Int(progress * 100))%"
            ) {
                Button("Cancel") {
                    cleanup.unloadModel()
                }
                .buttonStyle(.spectrum)
            }
        case .verifying:
            Text("Checking download…")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.secondary)
        case .loading:
            Text("Getting ready…")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.secondary)
        case .failed(let message):
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.bad)
        case .notDownloaded, .downloaded, .ready:
            EmptyView()
        }
    }
}
