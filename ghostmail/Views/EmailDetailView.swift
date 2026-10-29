import SwiftUI
import SwiftData
import UIKit

struct EmailDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var cloudflareClient: CloudflareClient
    @State private var isEditing = false
    @State private var isLoading = false
    @State private var error: Error?
    @State private var showError = false
    @State private var showCopyToast = false
    @State private var copiedText = ""
    @State private var websiteUIImage: UIImage?
    @State private var isLoadingIcon = false
    @Bindable private var email: EmailAlias
    @Binding var needsRefresh: Bool
    /// Set when this view is the root of the split view's detail column, where
    /// `dismiss()` has nothing to pop. It clears the selection instead, which returns
    /// to the list when the split view is collapsed and shows the placeholder when not.
    /// Left nil when pushed from the statistics screens, where `dismiss()` is correct.
    private let onFinish: (() -> Void)?
    @AppStorage("themePreference") private var themePreferenceRaw: String = "Auto"
    
    // Use @State for temporary edits
    @State private var tempWebsite: String
    @State private var tempNotes: String
    @State private var tempIsEnabled: Bool
    @State private var tempForwardTo: String
    @State private var tempUsername: String = ""
    @State private var tempActionType: EmailRuleActionType
    @State private var availableForwardingAddresses: [String] = []
    
    @State private var showDeleteConfirmation = false
    @State private var toastWorkItem: DispatchWorkItem?
    @AppStorage("showAnalytics") private var showAnalytics: Bool = false
    @State private var emailStatistic: EmailStatistic?
    @State private var isLoadingStatistics = false
    @State private var showStatisticsDetail = false
    @State private var showEmailCompose = false
    
    init(email: EmailAlias, needsRefresh: Binding<Bool>, onFinish: (() -> Void)? = nil) {
        self.email = email
        self._needsRefresh = needsRefresh
        self.onFinish = onFinish
        _tempWebsite = State(initialValue: email.website)
        _tempNotes = State(initialValue: email.notes)
        _tempIsEnabled = State(initialValue: email.isEnabled)
        _tempForwardTo = State(initialValue: email.forwardTo)
        _tempActionType = State(initialValue: email.actionType)
        
        
        // Extract username from email address
        if let username = email.emailAddress.split(separator: "@").first {
            _tempUsername = State(initialValue: String(username))
        } else {
            _tempUsername = State(initialValue: "")
        }
    }
    
    // Determine domain and zone for this alias to support multi-zone editing
    private var aliasDomain: String {
        let parts = email.emailAddress.split(separator: "@")
        if parts.count == 2 { return String(parts[1]) }
        // Fallback to zone's domain name if available
        if let z = aliasZone, !z.domainName.isEmpty { return z.domainName }
        return cloudflareClient.emailDomain
    }

    private var aliasZone: CloudflareClient.CloudflareZone? {
        if !email.zoneId.isEmpty, let z = cloudflareClient.zones.first(where: { $0.zoneId == email.zoneId }) {
            return z
        }
        // Fallback: try match by domain name from the email address
        let parts = email.emailAddress.split(separator: "@")
        if parts.count == 2 {
            let domain = String(parts[1])
            if let z = cloudflareClient.zones.first(where: { $0.domainName == domain }) {
                return z
            }
        }
        return nil
    }

    private var formattedCreatedDate: String {
        guard let created = email.created else {
            return "Created by Cloudflare"
        }
        
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: created)
    }
    
    private func actionTypeLabel(for actionType: EmailRuleActionType) -> String {
        switch actionType {
        case .forward: return "Forward"
        case .drop: return "Drop"
        case .reject: return "Reject"
        }
    }
    
    private func showToastWithTimer(_ text: String) {
        // Cancel any existing timer
        toastWorkItem?.cancel()
        
        // Show the new toast
        copiedText = text
        showCopyToast = true
        
        // Create and save new timer
        let workItem = DispatchWorkItem {
            withAnimation {
                showCopyToast = false
            }
        }
        toastWorkItem = workItem
        
        // Schedule the new timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: workItem)
    }
    
    /// Copies `text` to the system pasteboard.
    ///
    /// When `isSensitive == true`, uses `Pasteboard.copySensitive` so the value
    /// is local-only (no Universal Clipboard) and auto-clears after 60 seconds.
    /// Use that for forward-to addresses and notes; the alias address itself
    /// is intended to be pasted into another app, so it stays a normal copy.
    private func copyToClipboard(_ text: String, isSensitive: Bool = false) {
        let generator = UIImpactFeedbackGenerator(style: .heavy)
        generator.impactOccurred()
        if isSensitive {
            Pasteboard.copySensitive(text)
        } else {
            UIPasteboard.general.string = text
        }
        showToastWithTimer(text)
    }

    /// Returns a valid URL for a website string, adding https:// if the scheme is missing.
    private func urlFrom(_ website: String) -> URL? {
        var s = website.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
            s = "https://" + s
        }
        return URL(string: s)
    }
    
    private var fullEmailAddress: String { "\(tempUsername)@\(aliasDomain)" }
    
    var body: some View {
        ZStack {
            ScrollView {
                VStack(spacing: 20) {
                    // Header with email icon
                    VStack(spacing: 16) {
                        // Icon area: mirror the logic used in EmailRowView
                        ZStack {
                            if cloudflareClient.shouldShowWebsiteLogos && !email.website.isEmpty {
                                if let uiImage = websiteUIImage {
                                    Image(uiImage: uiImage)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 64, height: 64)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                } else if isLoadingIcon {
                                    ProgressView()
                                        .frame(width: 64, height: 64)
                                } else {
                                    Image(systemName: "globe")
                                        .font(.system(size: 48, weight: .medium))
                                        .foregroundStyle(
                                            LinearGradient(
                                                colors: [Color.accentColor, Color.accentColor.opacity(0.8)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                        .frame(width: 64, height: 64)
                                }
                            } else {
                                if !email.website.isEmpty {
                                    Image(systemName: "globe")
                                        .font(.system(size: 48, weight: .medium))
                                        .foregroundStyle(
                                            LinearGradient(
                                                colors: [Color.accentColor, Color.accentColor.opacity(0.8)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                        .frame(width: 64, height: 64)
                                } else {
                                    Image(systemName: "envelope.fill")
                                        .font(.system(size: 48, weight: .medium))
                                        .foregroundStyle(
                                            LinearGradient(
                                                colors: [Color.accentColor, Color.accentColor.opacity(0.8)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                        .frame(width: 64, height: 64)
                                }
                            }
                        }
                        .padding(.top, 20)
                        .task(id: email.website) {
                            websiteUIImage = nil
                            guard !email.website.isEmpty, cloudflareClient.shouldShowWebsiteLogos else { return }
                            isLoadingIcon = true
                            if let img = await IconCache.shared.image(for: email.website) {
                                websiteUIImage = img
                            } else {
                                websiteUIImage = nil
                            }
                            isLoadingIcon = false
                        }
                        
                        VStack(spacing: 8) {
                            if isEditing {
                                VStack(spacing: 4) {
                                    TextField("username", text: $tempUsername)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .keyboardType(.emailAddress)
                                        .textContentType(.username)
                                        .multilineTextAlignment(.center)
                                        .font(.system(.title2, design: .rounded, weight: .medium))
                                        .padding(8)
                                        .background(Color(.systemGray6))
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .padding(.horizontal)
                                    
                                    Text("@\(aliasDomain)")
                                        .foregroundStyle(.primary)
                                        .font(.system(.title2, design: .rounded, weight: .medium))
                                        .frame(maxWidth: .infinity, alignment: .center)
                                }
                            } else {
                                Text(email.emailAddress)
                                    .font(.system(.title2, design: .rounded, weight: .medium))
                                    .foregroundStyle(email.actionType != .forward ? .red : .primary)
                                    .multilineTextAlignment(.center)
                                    .strikethrough(!email.isEnabled)
                                    .contentShape(Rectangle())
                                    .contextMenu {
                                        Button {
                                            if !email.emailAddress.isEmpty {
                                                copyToClipboard(email.emailAddress)
                                            }
                                        } label: {
                                            Text("Copy Address")
                                            Image(systemName: "doc.on.doc")
                                        }
                                    }
                            }
                            
                            HStack(spacing: 12) {
                                Button {
                                    copyToClipboard(email.emailAddress)
                                } label: {
                                    Label("Copy Address", systemImage: "doc.on.doc")
                                        .font(.system(.subheadline, design: .rounded))
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                                .tint(.accentColor)
                                
                                if SMTPService.shared.loadSettings()?.isValid == true {
                                    Button {
                                        showEmailCompose = true
                                    } label: {
                                        Label("Send Mail", systemImage: "paperplane.fill")
                                            .font(.system(.subheadline, design: .rounded))
                                    }
                                    .buttonStyle(.bordered)
                                    .buttonBorderShape(.capsule)
                                    .tint(.accentColor)
                                }
                            }
                            .opacity(isEditing ? 0 : 1)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 10)
                    
                    // 7-Day Trend Chart Section
                    if showAnalytics {
                        if let statistic = emailStatistic, !statistic.receivedDates.isEmpty {
                            VStack(spacing: 12) {
                                Button {
                                    showStatisticsDetail = true
                                } label: {
                                    VStack(spacing: 0) {
                                        EmailTrendChartView(statistics: [statistic])
                                            .frame(height: 160)
                                            .padding(.vertical, 4)
                                    }
                                    .padding()
                                    .background(.regularMaterial)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12)
                                            .stroke(.quaternary, lineWidth: 0.5)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal)
                        } else if isLoadingStatistics {
                            // Placeholder skeleton while loading
                            VStack(spacing: 0) {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.secondary.opacity(0.1))
                                    .frame(height: 160)
                                    .overlay(
                                        ProgressView()
                                    )
                                    .padding(.vertical, 8)
                            }
                            .padding()
                            .background(.regularMaterial)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(.quaternary, lineWidth: 0.5)
                            )
                            .padding(.horizontal)
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "chart.bar.xaxis")
                                    .font(.system(size: 40))
                                    .foregroundStyle(.secondary.opacity(0.5))
                                Text("No Activity In The Last 7 Days")
                                    .font(.system(.subheadline, design: .rounded, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 32)
                            .padding(.horizontal)
                            .background(.regularMaterial)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(.quaternary, lineWidth: 0.5)
                            )
                            .padding(.horizontal)
                        }
                    }
                    
                    // Content sections
                    VStack(spacing: 16) {
                        // Destination section - always show, but display DROP/REJECT for non-forward actions
                        DetailSection(title: "Destination") {
                            if isEditing && tempActionType == .forward {
                                if !availableForwardingAddresses.isEmpty {
                                    Picker("Forward to", selection: $tempForwardTo) {
                                        ForEach(availableForwardingAddresses, id: \.self) { address in
                                            Text(address).tag(address)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .onAppear {
                                        // Ensure we have a valid selection for this zone
                                        if tempForwardTo.isEmpty || !availableForwardingAddresses.contains(tempForwardTo) {
                                            tempForwardTo = availableForwardingAddresses.first ?? ""
                                        }
                                    }
                                } else if !cloudflareClient.forwardingAddresses.isEmpty {
                                    // Fallback to global list if zone-specific list not loaded yet
                                    Picker("Forward to", selection: $tempForwardTo) {
                                        ForEach(Array(cloudflareClient.forwardingAddresses).sorted(), id: \.self) { address in
                                            Text(address).tag(address)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                } else {
                                    Text("No forwarding addresses available")
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                // Show forwarding address or DROP/REJECT
                                switch isEditing ? tempActionType : email.actionType {
                                case .forward:
                                    Text(email.forwardTo.isEmpty ? "Not specified" : email.forwardTo)
                                        .foregroundStyle(.secondary)
                                case .drop:
                                    HStack {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.red)
                                        Text("DROP")
                                            .fontWeight(.bold)
                                            .foregroundStyle(.red)
                                    }
                                case .reject:
                                    HStack {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.red)
                                        Text("REJECT")
                                            .fontWeight(.bold)
                                            .foregroundStyle(.red)
                                    }
                                }
                            }
                        }
                        .contentShape(Rectangle())
                        .onLongPressGesture {
                            // Only copy if forwarding and has a destination
                            if !isEditing && email.actionType == .forward && !email.forwardTo.isEmpty {
                                copyToClipboard(email.forwardTo, isSensitive: true)
                            }
                        }
                        .contextMenu {
                            if !isEditing && email.actionType == .forward && !email.forwardTo.isEmpty {
                                Button {
                                    copyToClipboard(email.forwardTo, isSensitive: true)
                                } label: {
                                    Label("Copy Destination", systemImage: "doc.on.doc")
                                }
                            }
                        }
                        
                        // Website section
                        if isEditing || !email.website.isEmpty {
                            if isEditing {
                                DetailSection(title: "Website") {
                                    TextField("Website", text: $tempWebsite)
                                        .textInputAutocapitalization(.never)
                                        .keyboardType(.URL)
                                }
                            } else {
                                DetailSection(title: "Website") {
                                    Text(email.website)
                                        .foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                                .contextMenu {
                                    // Open website in Safari when possible
                                    if let url = urlFrom(email.website) {
                                        Button {
                                            let generator = UIImpactFeedbackGenerator(style: .medium)
                                            generator.impactOccurred()
                                            UIApplication.shared.open(url)
                                        } label: {
                                            Text("Open Website")
                                            Image(systemName: "safari")
                                        }
                                    }

                                    // Copy website to clipboard
                                    Button {
                                        if !email.website.isEmpty {
                                            copyToClipboard(email.website)
                                        }
                                    } label: {
                                        Text("Copy Website")
                                        Image(systemName: "doc.on.doc")
                                    }
                                }
                            }
                        }
                        
                        // Notes section
                        if isEditing || !email.notes.isEmpty {
                            if isEditing {
                                DetailSection(title: "Notes") {
                                    TextField("Notes", text: $tempNotes, axis: .vertical)
                                        .lineLimit(3...6)
                                }
                            } else {
                                DetailSection(title: "Notes") {
                                    Text(email.notes)
                                        .foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                                .contextMenu {
                                    Button {
                                        if !email.notes.isEmpty {
                                            copyToClipboard(email.notes, isSensitive: true)
                                        }
                                    } label: {
                                        Text("Copy Notes")
                                        Image(systemName: "doc.on.doc")
                                    }
                                }
                            }
                        }
                        
                        // Status section
                        DetailSection(title: "Status") {
                            if isEditing {
                                Toggle("Enabled", isOn: $tempIsEnabled)
                                    .tint(.accentColor)
                                
                                Picker("Action", selection: $tempActionType) {
                                    Text("Forward").tag(EmailRuleActionType.forward)
                                    Text("Drop").tag(EmailRuleActionType.drop)
                                    Text("Reject").tag(EmailRuleActionType.reject)
                                }
                                .pickerStyle(.menu)
                            } else {
                                HStack {
                                    Text("Enabled")
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Toggle("", isOn: .constant(email.isEnabled))
                                        .disabled(true)
                                        .tint(.accentColor)
                                }
                                
                                HStack {
                                    Text("Action")
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(actionTypeLabel(for: email.actionType))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        
                        // Created section
                        DetailSection(title: "Created") {
                            Text(formattedCreatedDate)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onLongPressGesture {
                            copyToClipboard(formattedCreatedDate)
                        }
                        .contextMenu {
                            Button {
                                copyToClipboard(formattedCreatedDate)
                            } label: {
                                Label("Copy Date", systemImage: "doc.on.doc")
                            }
                        }
                        
                        // Delete button
                        if isEditing {
                            Button(role: .destructive) {
                                showDeleteConfirmation = true
                            } label: {
                                Text("Delete Email Alias")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .padding(.top, 20)
                        }
                    }
                    .padding(.horizontal)
                }
                // Keep the cards at a readable width on wide displays (unfolded iPhone Duo,
                // iPad, wide Split View windows) and center them; a no-op on narrow ones.
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                // Refresh statistics (bypass cache for fresh data)
                if showAnalytics {
                    await loadStatistics(useCache: false)
                }
                
                // Refresh the website icon
                guard !email.website.isEmpty, cloudflareClient.shouldShowWebsiteLogos else { return }
                isLoadingIcon = true
                websiteUIImage = nil
                if let img = await IconCache.shared.refreshImage(for: email.website) {
                    websiteUIImage = img
                } else {
                    websiteUIImage = nil
                }
                isLoadingIcon = false
            }
            .navigationTitle("Email Details")
            .navigationBarTitleDisplayMode(.inline)
            .opacity(email.isEnabled ? 1.0 : 0.8)
            .onAppear {
                let parts = email.emailAddress.split(separator: "@")
                tempUsername = String(parts[0])
                
                // Load forwarding addresses immediately on appear
                Task {
                    do {
                        // Load zone-specific forwarding addresses if we can resolve the zone
                        if let z = aliasZone {
                            let set = try await cloudflareClient.fetchForwardingAddresses(accountId: z.accountId, token: z.apiToken)
                            await MainActor.run {
                                self.availableForwardingAddresses = Array(set).sorted()
                                if self.tempForwardTo.isEmpty || !self.availableForwardingAddresses.contains(self.tempForwardTo) {
                                    self.tempForwardTo = self.availableForwardingAddresses.first ?? ""
                                }
                            }
                        } else {
                            try await cloudflareClient.refreshForwardingAddresses()
                            await MainActor.run {
                                self.availableForwardingAddresses = Array(cloudflareClient.forwardingAddresses).sorted()
                                if self.tempForwardTo.isEmpty || !self.availableForwardingAddresses.contains(self.tempForwardTo) {
                                    self.tempForwardTo = self.availableForwardingAddresses.first ?? ""
                                }
                            }
                        }
                    } catch {
                        self.error = error
                        self.showError = true
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(isEditing ? "Save" : "Edit") {
                        if isEditing {
                            Task {
                                await saveChanges()
                            }
                        } else {
                            // Before entering edit mode, make sure we have forwarding addresses
                            if cloudflareClient.forwardingAddresses.isEmpty {
                                Task {
                                    isLoading = true
                                    do {
                                        try await cloudflareClient.refreshForwardingAddresses()
                                        withAnimation {
                                            enterEditMode()
                                        }
                                    } catch {
                                        self.error = error
                                        self.showError = true
                                    }
                                    isLoading = false
                                }
                            } else {
                                withAnimation {
                                    enterEditMode()
                                }
                            }
                        }
                    }
                }
            }
            .disabled(isLoading)
            
            // Toast overlay
            if showCopyToast {
                VStack {
                    Spacer()
                    Text("\(copiedText) copied!")
                        .font(.system(.subheadline, design: .rounded, weight: .medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.1), radius: 10, x: 0, y: 5)
                        .padding(.bottom, 32)
                        .transition(.move(edge: .bottom))
                }
            }
        }
        .alert("Error Saving Changes", isPresented: $showError, presenting: error) { _ in
            Button("OK", role: .cancel) { }
        } message: { error in
            Text(error.localizedDescription)
        }
        .alert("Delete Email Alias", isPresented: $showDeleteConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                Task {
                    await deleteEmailAlias()
                }
            }
        } message: {
            Text("Are you sure you want to delete this email alias?")
        }
        .preferredColorScheme(themeColorScheme)
        .onChange(of: showAnalytics) { _, _ in
            Task {
                await loadStatistics()
            }
        }
        .navigationDestination(isPresented: $showStatisticsDetail) {
            if let statistic = emailStatistic {
                EmailStatisticsDetailView(statistic: statistic)
            }
        }
        .sheet(isPresented: $showEmailCompose) {
            EmailComposeView(fromEmail: email.emailAddress)
        }
        .task {
            if showAnalytics {
                await loadStatistics()
            }
        }
    }
    
    private var themeColorScheme: ColorScheme? {
        switch themePreferenceRaw {
        case "Light": return .light
        case "Dark": return .dark
        default: return nil
        }
    }
    
    private func loadStatistics(useCache: Bool = true) async {
        guard showAnalytics, let zone = aliasZone else {
            emailStatistic = nil
            return
        }
        
        // Try to load from cache first for instant display
        if useCache, let cached = await StatisticsCache.shared.loadAsync() {
            let statistic = cached.statistics.first { $0.emailAddress == email.emailAddress }
            await MainActor.run {
                self.emailStatistic = statistic
            }
            
            // If cache is fresh (< 24 hours), we're done
            if !cached.isStale {
                return
            }
            // If stale, continue to fetch fresh data in background
        }
        
        isLoadingStatistics = true
        
        do {
            let allStats = try await cloudflareClient.fetchEmailStatistics(for: zone)
            
            // Update the cache with fresh data for all emails in this zone
            // This benefits both the list view and other detail views
            if !allStats.isEmpty {
                // Merge with existing cache to preserve data from other zones
                if let existingCache = await StatisticsCache.shared.loadAsync() {
                    // Remove old stats for this zone and add new ones
                    let otherZoneStats = existingCache.statistics.filter { stat in
                        !allStats.contains { $0.emailAddress == stat.emailAddress }
                    }
                    StatisticsCache.shared.save(otherZoneStats + allStats)
                } else {
                    StatisticsCache.shared.save(allStats)
                }
            }
            
            // Find the statistic for this specific email
            let stat = allStats.first { $0.emailAddress == email.emailAddress }
            
            await MainActor.run {
                self.emailStatistic = stat
                self.isLoadingStatistics = false
            }
        } catch {
            debugLog("Error loading statistics for \(email.emailAddress): \(error)")
            await MainActor.run {
                self.emailStatistic = nil
                self.isLoadingStatistics = false
            }
        }
    }
    
    private func deleteEmailAlias() async {
        isLoading = true
        
        do {
            if let tag = email.cloudflareTag {
                if let z = aliasZone {
                    try await cloudflareClient.deleteEmailRule(tag: tag, in: z)
                } else {
                    try await cloudflareClient.deleteEmailRule(tag: tag)
                }
                modelContext.delete(email)
                try modelContext.save()
                needsRefresh = true
                finish(afterSave: false)
            } else {
                // No Cloudflare rule reference (e.g. partial sync) — tell the user
                // instead of silently doing nothing
                throw CloudflareClient.CloudflareError(message: "This alias has no Cloudflare rule reference yet. Pull to refresh the list and try again.")
            }
        } catch {
            self.error = error
            self.showError = true
        }
        
        isLoading = false
    }
    
    private func saveChanges() async {
        isLoading = true
        
        do {
            debugLog("Saving changes for email: \(email.emailAddress)")
            debugLog("Website: '\(tempWebsite)' -> '\(email.website)'")
            debugLog("Notes: '\(tempNotes)' -> '\(email.notes)'")
            
            let newActionType = tempActionType
            
            // Validate BEFORE touching the model or calling the API, so a failure
            // leaves both local data and the user's entered values untouched
            if newActionType == .forward {
                guard !tempForwardTo.isEmpty else {
                    throw CloudflareClient.CloudflareError(message: "Please choose a forwarding address.")
                }
                if let z = aliasZone {
                    // If zone-specific list is empty, fetch to validate
                    if availableForwardingAddresses.isEmpty {
                        let set = try await cloudflareClient.fetchForwardingAddresses(accountId: z.accountId, token: z.apiToken)
                        availableForwardingAddresses = Array(set).sorted()
                    }
                    guard availableForwardingAddresses.contains(tempForwardTo) else {
                        throw CloudflareClient.CloudflareError(message: "Selected forwarding address isn't verified for this domain's account.")
                    }
                }
            }
            
            // Update Cloudflare FIRST — if the API call fails, the local record
            // stays consistent with the server instead of holding unsynced changes
            if let tag = email.cloudflareTag {
                if let z = aliasZone {
                    try await cloudflareClient.updateEmailRule(
                        tag: tag,
                        emailAddress: fullEmailAddress,
                        isEnabled: tempIsEnabled,
                        forwardTo: tempForwardTo,
                        in: z,
                        actionType: newActionType.rawValue
                    )
                } else {
                    try await cloudflareClient.updateEmailRule(
                        tag: tag,
                        emailAddress: fullEmailAddress,
                        isEnabled: tempIsEnabled,
                        forwardTo: tempForwardTo,
                        actionType: newActionType.rawValue
                    )
                }
            }
            
            // API succeeded — now update the model with the temporary values
            email.emailAddress = fullEmailAddress
            email.website = tempWebsite
            email.notes = tempNotes
            email.isEnabled = tempIsEnabled
            email.forwardTo = newActionType == .forward ? tempForwardTo : ""
            email.actionType = newActionType
            
            // Ensure user identifier is set for CloudKit sync
            if email.userIdentifier.isEmpty {
                email.userIdentifier = UserDefaults.standard.string(forKey: "userIdentifier") ?? UUID().uuidString
                debugLog("Set user identifier for email: \(email.userIdentifier)")
            }
            
            // Correct legacy zoneId if needed
            if let z = aliasZone, email.zoneId != z.zoneId {
                email.zoneId = z.zoneId
            }
            
            // Save to SwiftData
            try modelContext.save()
            
            needsRefresh = true
            
            // Leave the screen after a successful save
            finish(afterSave: true)
        } catch {
            debugLog("Error saving changes: \(error)")
            self.error = error
            self.showError = true
            // Keep the temp values the user entered so they can correct and retry;
            // the model was not modified on failure.
        }
        
        isLoading = false
    }
    
    /// Leaves this screen after a successful save or delete.
    ///
    /// - Pushed from a statistics screen (`onFinish == nil`): pop with `dismiss()`.
    /// - Root of the split view's detail column: a delete always clears the selection.
    ///   After a save, a collapsed split view returns to the list, as the old stack did.
    ///   When the list is already visible alongside, stay on the saved alias in view
    ///   mode instead of blanking the detail column.
    private func finish(afterSave: Bool) {
        guard let onFinish else {
            dismiss()
            return
        }
        if afterSave && horizontalSizeClass != .compact {
            withAnimation { isEditing = false }
        } else {
            onFinish()
        }
    }
    
    private func enterEditMode() {
        let parts = email.emailAddress.split(separator: "@")
        tempUsername = String(parts[0])
        tempWebsite = email.website
        tempNotes = email.notes
        tempIsEnabled = email.isEnabled
        tempForwardTo = email.forwardTo
        tempActionType = email.actionType
        isEditing = true

        // Load zone-specific forwarding addresses for the edit session
        Task {
            do {
                if let z = aliasZone {
                    let set = try await cloudflareClient.fetchForwardingAddresses(accountId: z.accountId, token: z.apiToken)
                    await MainActor.run {
                        self.availableForwardingAddresses = Array(set).sorted()
                        if self.tempForwardTo.isEmpty || !self.availableForwardingAddresses.contains(self.tempForwardTo) {
                            self.tempForwardTo = self.availableForwardingAddresses.first ?? ""
                        }
                    }
                } else {
                    try await cloudflareClient.refreshForwardingAddresses()
                    await MainActor.run {
                        self.availableForwardingAddresses = Array(cloudflareClient.forwardingAddresses).sorted()
                        if self.tempForwardTo.isEmpty || !self.availableForwardingAddresses.contains(self.tempForwardTo) {
                            self.tempForwardTo = self.availableForwardingAddresses.first ?? ""
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.error = error
                    self.showError = true
                }
            }
        }
    }
}

// Helper view for consistent section styling
struct DetailSection<Content: View>: View {
    let title: String
    let content: Content
    
    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                .foregroundStyle(.primary)
            
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(.quaternary, lineWidth: 0.5)
        )
    }
} 
