import SwiftUI

struct UsageView: View {
    @Bindable var model: AppModel
    @State private var addingProvider: Provider?
    @State private var renaming: UsageAccount?
    @State private var removing: UsageAccount?
    @State private var refreshingAll = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Usage").font(.largeTitle.weight(.semibold))
                        Text("Refreshes every 15 minutes, and every 5 minutes while this page is open. Signed-out accounts are checked hourly.")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task {
                            refreshingAll = true
                            defer { refreshingAll = false }
                            await model.refreshAllAccounts(onlyIfStale: false)
                        }
                    } label: {
                        Label("Refresh All", systemImage: "arrow.clockwise")
                    }
                    .disabled(refreshingAll)
                    Menu {
                        ForEach(Provider.allCases, id: \.self) { provider in
                            Button("\(provider.label) Account…") { addingProvider = provider }
                        }
                    } label: {
                        Label("Add Account", systemImage: "plus")
                    }
                    .fixedSize()
                }

                ForEach(Provider.allCases, id: \.self) { provider in
                    if let path = model.cliPaths[provider] {
                        Text("\(provider.label): \(path)").font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if model.accounts.isEmpty {
                    ContentUnavailableView(
                        "No accounts yet",
                        systemImage: "gauge.medium",
                        description: Text("Add a Claude or Codex account to see how much of its limits you've used.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 16, alignment: .top)], spacing: 16) {
                        ForEach(model.accounts) { account in
                            AccountCard(model: model, account: account, rename: { renaming = account }, remove: { removing = account })
                        }
                    }
                }
            }
            .padding(28)
        }
        .onAppear {
            model.usagePageVisible = true
            Task { await model.refreshAllAccounts(onlyIfStale: true) }
        }
        .onDisappear { model.usagePageVisible = false }
        .navigationTitle("Usage")
        .sheet(item: $addingProvider) { provider in
            AddAccountSheet(model: model, provider: provider)
        }
        .sheet(item: $renaming) { account in
            RenameAccountSheet(model: model, account: account)
        }
        .confirmationDialog(
            "Remove \(removing?.label ?? "this account")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { account in
            Button("Remove", role: .destructive) { Task { await model.removeAccount(account.id) } }
        } message: { account in
            let spaces = model.spacesDepending(onFolder: account.sessionFolder.path)
            if spaces.isEmpty {
                Text("Parallax stops tracking this account, signs out its private command-line login and moves its login folder to the Trash. App spaces and the account itself aren't changed.")
            } else {
                Text("Parallax stops tracking this account. The login stays because \(spaces.map(\.name).joined(separator: ", ")) \(spaces.count == 1 ? "uses" : "use") it.")
            }
        }
    }
}

extension Provider: Identifiable {
    var id: String { rawValue }
}

private struct AccountCard: View {
    var model: AppModel
    var account: UsageAccount
    var rename: () -> Void
    var remove: () -> Void

    private var busy: Bool { model.busyAccounts.contains(account.id) }

    @ViewBuilder
    private func renewalLine(now: Date) -> some View {
        if let renewal = account.renewal(at: now) {
            let calendar = Calendar.current
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: renewal.date)).day ?? 0
            let relative = days == 0 ? "today" : days == 1 ? "in 1 day" : "in \(days) days"
            let date = formattedDate(renewal.date, now: now)
            let help = !renewal.estimated ? "End of the current paid period, from Codex's sign-in."
                : account.provider == .claude ? "Estimated from when the subscription started, assuming monthly billing."
                : "Estimated from the last paid period Codex reported, assuming monthly billing."
            Text("\(renewal.estimated ? "Renews about" : "Renews") \(date) · \(relative)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(help)
        }
    }

    private func formattedDate(_ date: Date, now: Date) -> String {
        let format = Date.FormatStyle().month(.abbreviated).day()
        let sameYear = Calendar.current.component(.year, from: now) == Calendar.current.component(.year, from: date)
        return date.formatted(sameYear ? format : format.year())
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let now = context.date
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.label).font(.headline)
                        Text([account.email, account.plan].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        renewalLine(now: now)
                    }
                    Spacer()
                    Text(account.provider.label)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                    Menu {
                        Button("Rename…", action: rename)
                        Button("Sign In Again") { Task { await model.signIn(account.id) } }
                            .disabled(busy)
                        Divider()
                        Button("Remove…", role: .destructive, action: remove)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("More for \(account.label)")
                }

                if !account.signedIn {
                    Button("Sign In") { Task { await model.signIn(account.id) } }
                        .disabled(busy)
                    Text("Usage uses its own command-line login, separate from your app spaces.").font(.caption).foregroundStyle(.secondary)
                } else if account.windows.isEmpty {
                    Text("No usage read yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(account.windows, id: \.title) { UsageBar(window: $0) }
                }

                ForEach(account.availableResets(at: now), id: \.kind) { reset in
                    let kind = reset.kind.prefix(1).uppercased() + reset.kind.dropFirst()
                    let count = reset.count > 1 ? " · \(reset.count) left" : ""
                    let expiry = reset.expiresAt.map { " · use by \(formattedDate($0, now: now))" } ?? ""
                    Label("\(kind) available\(count)\(expiry)", systemImage: "arrow.counterclockwise.circle")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .help(account.provider == .claude ? "Use it in Claude Code with /limit-reset." : "Use it in Codex with /usage.")
                }

                if let error = account.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack {
                    if busy {
                        ProgressView().controlSize(.small)
                        Text(model.signingIn.contains(account.id) ? "Finish signing in in your browser…" : account.signedIn ? "Refreshing…" : "Checking sign-in…")
                            .font(.caption).foregroundStyle(.secondary)
                        if model.signingIn.contains(account.id) {
                            Button("Cancel") { model.cancelSignIn(account.id) }
                        }
                    } else if let last = account.lastRefreshed {
                        Text("Updated \(relativeTime(last, now: now))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await model.refresh(account.id) }
                    } label: {
                        Label(account.signedIn ? "Refresh" : "Check Again", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy)
                    .help(account.signedIn ? "Refresh \(account.label)" : "Check Again")
                }
                .frame(maxHeight: .infinity, alignment: .bottom)

            }
            .padding(16)
            // Fill the row so cards beside each other share a height and their footers line up.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct AddAccountSheet: View {
    var model: AppModel
    var provider: Provider
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add \(provider.label) Account").font(.title2.weight(.semibold))
            Text(provider == .claude
                 ? "Parallax runs `claude auth login` in a private folder. Sign in with the account whose usage you want to see."
                 : "Parallax opens the Codex sign-in page. Sign in with the account whose usage you want to see.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Name, for example Work", text: $label)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Sign In") {
                    let name = label.trimmingCharacters(in: .whitespaces)
                    dismiss()
                    Task { await model.addAccount(provider: provider, label: name) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}

private struct RenameAccountSheet: View {
    var model: AppModel
    var account: UsageAccount
    @Environment(\.dismiss) private var dismiss
    @State private var label: String

    init(model: AppModel, account: UsageAccount) {
        self.model = model
        self.account = account
        _label = State(initialValue: account.label)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Account").font(.title2.weight(.semibold))
            TextField("Name", text: $label).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.renameAccount(account.id, to: label.trimmingCharacters(in: .whitespaces))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 380)
    }
}
