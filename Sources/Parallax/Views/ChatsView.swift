import SwiftUI

struct ChatsView: View {
    @Bindable var model: AppModel
    @State private var showsBackups = false
    /// The chat or, among the backups, the backup folder.
    @State private var selected: String?
    @State private var search = ""
    @State private var pending: ChatTransfer?
    @State private var preparing: UUID?
    @State private var hint: String?

    private var spaces: [(app: ManagedApp, space: Space)] { model.claudeSpaces }

    private func matches(_ chat: Chat) -> Bool {
        let text = (chat.title + " " + chat.newest.cwd).lowercased()
        return search.lowercased().split(separator: " ").allSatisfy { text.contains($0) }
    }

    var body: some View {
        Group {
            if spaces.count < 2 {
                ContentUnavailableView(
                    "Continue Claude chats across accounts",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Add the Claude app and create a space for each Claude account. Your Claude Code chats from every account then appear here, and you can continue any of them in another account.")
                )
            } else {
                HStack(spacing: 0) {
                    list.frame(width: 380).frame(maxHeight: .infinity)
                    Divider()
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onChange(of: selected) { hint = nil }
        .onChange(of: showsBackups) { selected = nil }
        .navigationTitle("Chats")
        .searchable(text: $search, placement: .toolbar, prompt: showsBackups ? "Search backups" : "Search chats")
        .toolbar {
            Toggle(isOn: $showsBackups) { Label("Backups", systemImage: "clock.arrow.circlepath").labelStyle(.titleAndIcon) }
                .help("Show the chats Parallax deleted or replaced in the last 14 days")
            Button {
                Task { await reload() }
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
        }
        .task(id: showsBackups) { await reload() }
        .sheet(item: $pending, onDismiss: { Task { await model.reloadChatBackups() } }) { transfer in
            ContinueSheet(model: model, transfer: transfer)
        }
    }

    private func reload() async {
        if showsBackups { await model.reloadChatBackups() }
        await model.reloadChats()
    }

    private var list: some View {
        let chats = showsBackups ? [] : model.chats.filter(matches)
        let backups = showsBackups ? model.chatBackups.filter { matches($0.chat) } : []
        return List(selection: $selected) {
            ForEach(chats) { chat in
                row(chat) { "\(chat.project) · \(relativeTime(chat.sidebarOrder, now: $0))" }.tag(chat.id)
            }
            ForEach(backups) { backup in
                row(backup.chat) { "\(what(backup)) · \(relativeTime(backup.savedAt, now: $0))" }.tag(backup.id)
            }
        }
        .overlay {
            if model.loadingChats && !showsBackups && model.chats.isEmpty { ProgressView() }
            else if !model.loadingChats && chats.isEmpty && backups.isEmpty {
                Text(showsBackups ? "No backups found" : "No chats found").foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ chat: Chat, caption: @escaping (Date) -> String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(chat.title).lineLimit(2)
            TimelineView(.everyMinute) { context in
                Text(caption(context.date)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var detail: some View {
        if let backup = showsBackups ? model.chatBackups.first(where: { $0.id == selected }) : nil {
            page(backup.chat, verb: "Restore",
                 note: "Restoring puts this chat back in the space you choose, with the messages it had. If that space has another version of it, that one is saved here first. Backups are kept for 14 days.",
                 details: LabeledContent(what(backup)) { Text(backup.savedAt, format: .dateTime) },
                 status: { id in model.chats.contains { $0.id == backup.chat.id && $0.copies.contains { $0.spaceID == id } } ? "Has this chat" : "Doesn't have this chat" },
                 prepare: { try await model.prepareRestore(backup, in: $0) })
        } else if let chat = showsBackups ? nil : model.chats.first(where: { $0.id == selected }) {
            page(chat, verb: "Continue",
                 note: "Messages, names, sub-chats and accepted chat approvals carry over, and a new copy starts with the chat's settings. After that, each space keeps its own settings, permission mode, worktree and tool grants. Sign-ins and claude.ai artifacts stay with each account.",
                 details: LabeledContent("Latest in") { Text(names(chat.latestSpaces)) },
                 status: { status(chat, in: $0) },
                 prepare: { try await model.prepareContinue(chat, in: $0) })
        } else {
            ContentUnavailableView(showsBackups ? "Select a backup" : "Select a chat", systemImage: "bubble.left",
                                   description: showsBackups ? Text("Chats Parallax deleted or replaced to match your other spaces are kept here for 14 days.") : nil)
        }
    }

    private func page(_ chat: Chat, verb: String, note: String, details: some View, status: @escaping (UUID) -> String,
                      prepare: @escaping (UUID) async throws -> ChatTransfer) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(chat.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                LabeledContent("Project") { Text(chat.newest.cwd).textSelection(.enabled) }
                LabeledContent("Last message") { Text(chat.lastActivity, format: .dateTime) }
                details
                Divider()
                Text("\(verb) in").font(.headline)
                ForEach(spaces, id: \.space.id) { pair in
                    HStack {
                        RunningDot(running: model.running[pair.space.id] != nil)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(pair.space.name)
                            Text(status(pair.space.id)).font(.caption).foregroundStyle(.secondary)
                        }
                        if let account = model.account(for: pair.space, in: pair.app) { UsageBadge(account: account) }
                        Spacer()
                        if preparing == pair.space.id { ProgressView().controlSize(.small) }
                        Button("\(verb) Here") { start(in: pair.space, prepare) }
                            .disabled(preparing != nil || model.syncingClaudeChats)
                            .accessibilityLabel("\(verb) in \(pair.space.name)")
                    }
                    .padding(.vertical, 4)
                }
                if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }

    private func names(_ ids: Set<UUID>) -> String { spaces.map(\.space).filter { ids.contains($0.id) }.map(\.name).joined(separator: ", ") }

    private func what(_ backup: ChatBackup) -> String {
        let name = backup.spaceID.map { names([$0]) } ?? ""
        return (backup.reason == .deleted ? "Deleted" : "Replaced") + (name.isEmpty ? "" : " in \(name)")
    }

    private func status(_ chat: Chat, in spaceID: UUID) -> String {
        if chat.latestSpaces.contains(spaceID) { return "Has the latest messages" }
        return chat.copies.contains { $0.spaceID == spaceID } ? "Has an older copy" : "Doesn't have this chat yet"
    }

    private func start(in space: Space, _ prepare: @escaping (UUID) async throws -> ChatTransfer) {
        preparing = space.id
        let started = selected
        Task {
            defer { preparing = nil }
            do {
                var transfer = try await prepare(space.id)
                guard selected == started else { return }
                model.refreshRunning()
                if transfer.kind == .upToDate, transfer.versions.isEmpty, model.running[space.id] != nil {
                    model.show(space.id)
                    hint = "\(space.name) already has this chat and is open. Select it in Claude's sidebar; Parallax can't pick a chat inside a running Claude."
                } else {
                    transfer.transcript = Data()
                    pending = transfer
                }
            } catch {
                model.report(error.localizedDescription)
            }
        }
    }
}

extension ChatTransfer: Identifiable {
    var id: String { "\(chatID)-\(targetSpaceID)" }
}

private struct ContinueSheet: View {
    var model: AppModel
    @State var transfer: ChatTransfer
    @Environment(\.dismiss) private var dismiss
    @State private var working = false

    private var target: Space? { model.claudeSpaces.first { $0.space.id == transfer.targetSpaceID }?.space }
    private var sourceName: String { model.claudeSpaces.first { $0.space.id == transfer.source.spaceID }?.space.name ?? "the other space" }
    private var chat: Chat? { model.chats.first { $0.id == transfer.chatID } }
    private var blocking: [ClaudeBlocker] { model.instancesBlocking(transfer) }
    private var verb: String { transfer.backup == nil ? "Continue" : "Restore" }

    var body: some View {
        let confirmed = blocking
        VStack(alignment: .leading, spacing: 14) {
            Text("\(verb) in \(target?.name ?? "space")").font(.title2.weight(.semibold))
            if let title = (transfer.backup?.chat ?? chat)?.title { Text(title).font(.headline) }
            if !transfer.versions.isEmpty {
                Text("This chat was continued separately in different spaces. Choose the version to go on with:")
                    .fixedSize(horizontal: false, vertical: true)
                Picker("Version", selection: Binding(get: { transfer.version?.id }, set: { choose($0) })) {
                    ForEach(transfer.versions) { Text(describe($0)).tag(Optional($0.id)) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .disabled(working)
            }
            Text(explanation).fixedSize(horizontal: false, vertical: true)
            if !blocking.isEmpty {
                Label("Claude will be quit in \(blocking.map(\.name).joined(separator: " and ")) so its files can be updated safely. Finish any reply in progress first.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                if model.waitingForQuit {
                    Text(AppModel.quitWaitingText)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel") {
                    if model.waitingForQuit { model.stopWaitingForQuit() } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(working && !model.waitingForQuit)
                Button(confirmed.isEmpty ? verb : "Quit Claude and \(verb)") { run(confirmed: confirmed) }
                    .keyboardShortcut(confirmed.isEmpty ? .defaultAction : nil)
                    .disabled(working)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func describe(_ version: ChatVersion) -> String {
        let holders = Set(version.copies.map(\.spaceID))
        let names = model.claudeSpaces.map(\.space).filter { holders.contains($0.id) }.map(\.name).joined(separator: ", ")
        let used = version.lastActivity.formatted(date: .abbreviated, time: .shortened)
        return "\(names): last used \(used), \(countText(version.ownMessages, "message")) of its own"
    }

    private var explanation: String {
        let name = target?.name ?? "this space"
        if let backup = transfer.backup {
            return switch transfer.kind {
            case .upToDate, .updateMetadata: "\(name) already has these messages. Claude opens with them."
            case .add: "The chat is put back in \(name), then Claude opens with it."
            case .update, .replaceDiverged:
                "\(name)'s current version is replaced with the one saved \(backup.savedAt.formatted(date: .abbreviated, time: .shortened)), then Claude opens with it. The current version is saved first."
            }
        }
        return switch transfer.kind {
        case .upToDate where !transfer.versions.isEmpty, .updateMetadata where !transfer.versions.isEmpty:
            "\(name) already has this version. Claude opens with it."
        case .upToDate: "\(name) already has the latest messages. Claude opens with this chat."
        case .updateMetadata: "\(name) already has the latest messages. Its name, approvals and other details are brought up to date, then Claude opens with it."
        case .add: "The chat and its accepted approvals are copied from \(sourceName) into \(name), then Claude opens with it. Previously unconfirmed imports still need approval in Claude."
        case .update: "\(name) has an older copy. It's updated with the newer messages from \(sourceName), then Claude opens with it."
        case .replaceDiverged:
            "\(name)'s own version is replaced with the one from \(sourceName), then Claude opens with it. The replaced version stays under Backups on the Chats page for 14 days."
        }
    }

    private func prepare(version: ChatCopy?) async throws -> ChatTransfer {
        if let backup = transfer.backup { return try await model.prepareRestore(backup, in: transfer.targetSpaceID) }
        guard let chat else { throw ChatError.chatGone }
        return try await model.prepareContinue(chat, in: transfer.targetSpaceID, version: version)
    }

    private func choose(_ id: URL?) {
        guard let version = transfer.versions.first(where: { $0.id == id }) else { return }
        working = true
        Task {
            defer { working = false }
            do {
                var chosen = try await prepare(version: version.copies[0])
                chosen.transcript = Data()
                transfer = chosen
            } catch {
                model.report(error.localizedDescription)
                dismiss()
            }
        }
    }

    private func run(confirmed: [ClaudeBlocker]) {
        working = true
        Task {
            defer { working = false }
            if !confirmed.isEmpty {
                guard await model.quitAndWait(confirmed.map(\.instance)) else {
                    if !model.terminationRequested { model.report(AppModel.quitFailure(confirmed.map(\.name))) }
                    dismiss()
                    return
                }
            }
            guard !model.terminationRequested else { return }
            // Re-read after confirmation and quitting: either account may have changed.
            await model.reloadChats()
            do {
                var fresh = try await prepare(version: transfer.versions.isEmpty ? nil : transfer.source)
                model.refreshRunning()
                if fresh.needsReconfirmation(after: transfer, blockers: model.instancesBlocking(fresh).map { $0.instance.processIdentifier }) {
                    fresh.transcript = Data()
                    transfer = fresh
                    return
                }
                await model.continueChat(fresh)
            } catch {
                model.report(error.localizedDescription)
                dismiss()
                return
            }
            dismiss()
        }
    }
}
