import SwiftUI
import UIKit
import SwiftData

/// Filter option for destination address
enum DestinationFilter: Equatable {
    case all
    case address(String)
    
    var label: String {
        switch self {
        case .all: return "All"
        case .address(let addr): return addr
        }
    }
}

struct EmailListView: View {
    @Binding var searchText: String
    /// What the split view's detail column is showing; set by tapping a row or the chart.
    @Binding var selection: DetailRoute?
    @State private var sortOrder: SortOrder = .cloudflareOrder
    @Query private var emailAliases: [EmailAlias]
    @State private var showingCreateSheet = false
    @State private var showingComposeSheet = false
    @State private var showingSettings = false
    @State private var showingSMTPSettings = false
    @State private var showSMTPSetupAlert = false
    @State private var isLoading = false
    @State private var isInitialLoad = true
    @State private var isNetworking = false
    @State private var error: Error?
    @State private var showError = false
    @State private var showCopyToast = false
    @State private var copiedEmail = ""
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var cloudflareClient: CloudflareClient
    @Binding var needsRefresh: Bool
    @State private var toastWorkItem: DispatchWorkItem?
    @EnvironmentObject private var deepLinkRouter: DeepLinkRouter
    @AppStorage("themePreference") private var themePreferenceRaw: String = "Auto"

    // Filter state
    @State private var showFilterSheet = false
    @State private var destinationFilter: DestinationFilter = .all
    // Domain filter (by domain name - includes main domains and subdomains)
    enum DomainFilter: Equatable { case all, domain(String) }
    @State private var domainFilter: DomainFilter = .all
    // Status filter (all, dropped, disabled)
    enum StatusFilter: Equatable { case all, dropped, disabled }
    @State private var statusFilter: StatusFilter = .all
    // Pending (staged) filters used inside the filter sheet
    @State private var pendingDestinationFilter: DestinationFilter = .all
    @State private var pendingDomainFilter: DomainFilter = .all
    @State private var pendingStatusFilter: StatusFilter = .all
    
    // Statistics state. `emailStatistics` is owned by ContentView so the split view's
    // detail column (weekly / daily drill-downs) shows the same filtered data.
    @Binding var emailStatistics: [EmailStatistic]
    @State private var isLoadingStatistics = false
    @State private var isUsingCachedStatistics = false
    @AppStorage("showAnalytics") private var showAnalytics: Bool = false
    @State private var lastCacheCheckTime: Date = .distantPast
    
    // Missing token detection state (for iCloud restore scenarios)
    @State private var zonesWithMissingTokens: [CloudflareClient.CloudflareZone] = []
    @State private var showMissingTokenAlert = false
    @State private var zoneToAddToken: CloudflareClient.CloudflareZone? = nil
    @State private var hasCheckedForMissingTokens = false
    
    /// Alert message for missing token prompt
    private var missingTokenAlertMessage: String {
        if let firstZone = zonesWithMissingTokens.first {
            let domainName = firstZone.domainName.isEmpty ? "a domain" : firstZone.domainName
            return "The API token for \(domainName) is missing. This can happen after restoring from iCloud backup. Please re-enter the token to enable syncing for this domain."
        }
        return "Some API tokens are missing and need to be re-entered."
    }

    // Derived UI state
    private var isFilterActive: Bool {
        let destActive = destinationFilter != .all
        let domainActive: Bool
        switch domainFilter {
        case .all: domainActive = false
        default: domainActive = true
        }
        let statusActive = statusFilter != .all
        return destActive || domainActive || statusActive
    }

    // Only show aliases whose zoneId is in this device's configured zones
    // Also filter out subdomain aliases when subdomains are disabled for that zone
    private var allAliases: [EmailAlias] {
        let allowedZoneIds = Set(cloudflareClient.zones.map { $0.zoneId.trimmingCharacters(in: .whitespacesAndNewlines) })
        
        // Build a lookup for zone subdomain settings and main domain names
        var zoneInfo: [String: (domainName: String, subdomainsEnabled: Bool)] = [:]
        for zone in cloudflareClient.zones {
            let zoneId = zone.zoneId.trimmingCharacters(in: .whitespacesAndNewlines)
            zoneInfo[zoneId] = (zone.domainName.lowercased(), zone.subdomainsEnabled)
        }
        
        return emailAliases.filter { alias in
            let zoneId = alias.zoneId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard allowedZoneIds.contains(zoneId) else { return false }
            
            // Check if this is a subdomain alias and if subdomains are disabled
            if let info = zoneInfo[zoneId], !info.subdomainsEnabled {
                // Extract domain from email address
                let parts = alias.emailAddress.split(separator: "@")
                if parts.count == 2 {
                    let emailDomain = String(parts[1]).lowercased()
                    // If email domain doesn't match the zone's main domain, it's a subdomain
                    if emailDomain != info.domainName && !info.domainName.isEmpty {
                        return false // Hide subdomain aliases when subdomains are disabled
                    }
                }
            }
            
            return true
        }
    }
    
    private var themeColorScheme: ColorScheme? {
        switch themePreferenceRaw {
        case "Light": return .light
        case "Dark": return .dark
        default: return nil
        }
    }
    
    enum SortOrder: String, CaseIterable, Hashable {
        case alphabetical
        case cloudflareOrder
        
        var label: String {
            switch self {
            case .alphabetical: "Alphabetical"
            case .cloudflareOrder: "Most Recent"
            }
        }
        
        var systemImage: String {
            switch self {
            case .alphabetical: "textformat.abc"
            case .cloudflareOrder: "clock"
            }
        }
    }

    init(
        searchText: Binding<String>,
        needsRefresh: Binding<Bool>,
        selection: Binding<DetailRoute?>,
        emailStatistics: Binding<[EmailStatistic]>
    ) {
        self._searchText = searchText
        self._needsRefresh = needsRefresh
        self._selection = selection
        self._emailStatistics = emailStatistics
        // Filter out logged out aliases
        self._emailAliases = Query(filter: #Predicate<EmailAlias> { alias in
            alias.isLoggedOut == false
        })

        // Load persisted sort order
        if let rawSort = UserDefaults.standard.string(forKey: "EmailListView.sortOrder"),
           let loadedSort = SortOrder(rawValue: rawSort) {
            _sortOrder = State(initialValue: loadedSort)
        }

        // Load persisted destination filter
        if let filterType = UserDefaults.standard.string(forKey: "EmailListView.destinationFilterType") {
            if filterType == "all" {
                _destinationFilter = State(initialValue: .all)
            } else if filterType == "address",
                      let addr = UserDefaults.standard.string(forKey: "EmailListView.destinationFilterAddress") {
                _destinationFilter = State(initialValue: .address(addr))
            }
        }
        // Load persisted domain filter
        if let domainType = UserDefaults.standard.string(forKey: "EmailListView.domainFilterType") {
            if domainType == "all" {
                _domainFilter = State(initialValue: .all)
            } else if domainType == "domain",
                      let domainName = UserDefaults.standard.string(forKey: "EmailListView.domainFilterDomain"),
                      !domainName.isEmpty {
                _domainFilter = State(initialValue: .domain(domainName))
            }
        }
    }
    
    // Persist sortOrder and destinationFilter when changed
    private func persistSortOrder(_ newValue: SortOrder) {
        UserDefaults.standard.set(newValue.rawValue, forKey: "EmailListView.sortOrder")
    }

    private func persistDestinationFilter(_ newValue: DestinationFilter) {
        switch newValue {
        case .all:
            UserDefaults.standard.set("all", forKey: "EmailListView.destinationFilterType")
            UserDefaults.standard.removeObject(forKey: "EmailListView.destinationFilterAddress")
        case .address(let addr):
            UserDefaults.standard.set("address", forKey: "EmailListView.destinationFilterType")
            UserDefaults.standard.set(addr, forKey: "EmailListView.destinationFilterAddress")
        }
    }
    
    private func persistDomainFilter(_ newValue: DomainFilter) {
        switch newValue {
        case .all:
            UserDefaults.standard.set("all", forKey: "EmailListView.domainFilterType")
            UserDefaults.standard.removeObject(forKey: "EmailListView.domainFilterDomain")
        case .domain(let domainName):
            UserDefaults.standard.set("domain", forKey: "EmailListView.domainFilterType")
            UserDefaults.standard.set(domainName, forKey: "EmailListView.domainFilterDomain")
        }
    }
    
    var sortedEmails: [EmailAlias] {
        let filtered = filteredEmails
        switch sortOrder {
        case .alphabetical:
            return filtered.sorted { $0.emailAddress < $1.emailAddress }
        case .cloudflareOrder:
            return filtered.sorted { $0.sortIndex < $1.sortIndex }
        }
    }

    var filteredEmails: [EmailAlias] {
        // Combine all filter operations into a single pass for better performance
        // This avoids creating intermediate arrays for each filter step
        return allAliases.filter { alias in
            // Check status filter (all, dropped, disabled)
            let matchesStatus: Bool
            switch statusFilter {
            case .all:
                matchesStatus = true
            case .dropped:
                matchesStatus = alias.actionType != .forward
            case .disabled:
                matchesStatus = !alias.isEnabled
            }
            guard matchesStatus else { return false }
            
            // Check search text filter
            let matchesSearch: Bool
            if searchText.isEmpty {
                matchesSearch = true
            } else {
                matchesSearch = alias.emailAddress.localizedCaseInsensitiveContains(searchText) ||
                    alias.website.localizedCaseInsensitiveContains(searchText)
            }
            guard matchesSearch else { return false }
            
            // Check destination filter
            let matchesDestination: Bool
            switch destinationFilter {
            case .all:
                matchesDestination = true
            case .address(let addr):
                // Email addresses are case-insensitive
                matchesDestination = alias.forwardTo.caseInsensitiveCompare(addr) == .orderedSame
            }
            guard matchesDestination else { return false }
            
            // Check domain filter
            let matchesDomain: Bool
            switch domainFilter {
            case .all:
                matchesDomain = true
            case .domain(let filterDomainName):
                // Extract domain from email address
                let parts = alias.emailAddress.split(separator: "@")
                if parts.count == 2 {
                    matchesDomain = String(parts[1]).lowercased() == filterDomainName.lowercased()
                } else {
                    matchesDomain = false
                }
            }
            
            return matchesDomain
        }
    }

    var allDestinationAddresses: [String] {
        // Use the same source as SettingsView so the filter list is consistent
        Array(cloudflareClient.forwardingAddresses).sorted()
    }
    
    // Get all available domains (main domains + subdomains with subdomain feature enabled)
    var allAvailableDomains: [String] {
        var domains: [String] = []
        
        for zone in cloudflareClient.zones {
            // Add main domain
            if !zone.domainName.isEmpty {
                domains.append(zone.domainName)
            }
            
            // Add subdomains only if enabled for this zone
            if zone.subdomainsEnabled {
                domains.append(contentsOf: zone.subdomains)
            }
        }
        
        return domains.sorted()
    }
    
    // Computed property for empty state view to avoid complex expressions
    private var emptyStateView: some View {
        if allAliases.isEmpty {
            // No aliases exist at all - show first-time user message
            return ContentUnavailableView(
                "No Email Aliases",
                systemImage: "envelope.badge.shield.half.filled",
                description: Text("Create your first email alias using the + button")
            )
        } else {
            // Aliases exist but search/filter returned no results
            return ContentUnavailableView(
                "No Email Aliases",
                systemImage: "magnifyingglass",
                description: Text("No aliases match your current search or filters")
            )
        }
    }
    
    private func refreshEmailRules(showLoading: Bool = false) async {
        // Coalesce concurrent refreshes regardless of UI loading state
        guard !isNetworking else { return }
        isNetworking = true
        if showLoading { isLoading = true }
        
        do {
            try await cloudflareClient.syncEmailRules(modelContext: modelContext)
            // So new aliases from other devices get metadata: ask app to pull from CloudKit
            NotificationCenter.default.post(name: .requestCloudKitMetadataPull, object: nil)
        } catch {
            // Treat user-initiated cancellations and timeouts as non-fatal
            // Timeouts are common when returning from background as the network wakes up
            if isNonFatalNetworkError(error) {
                debugLog("Refresh failed with non-fatal error (ignored): \(error.localizedDescription)")
            } else {
                debugLog("Error during refresh: \(error)")
                self.error = error
                self.showError = true
            }
        }
        
        if showLoading { isLoading = false }
        isNetworking = false
        isInitialLoad = false
    }
    
    /// Determines if an error is non-fatal and shouldn't be shown to the user.
    /// Includes cancellations and timeouts which commonly occur during background/foreground transitions.
    private func isNonFatalNetworkError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled, .timedOut, .networkConnectionLost, .notConnectedToInternet:
                return true
            default:
                break
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCancelled, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet:
                return true
            default:
                break
            }
        }
        return false
    }
    
    private func showToastWithTimer(_ email: String) {
        // Cancel any existing timer
        toastWorkItem?.cancel()
        
        // Show the new toast
        copiedEmail = email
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
    
    // Unified refresh action used by both list and empty-state scroll view
    private func refreshAction() async {
        // Fast local deduplication first
        do {
            let deleted = try EmailAlias.deduplicate(in: modelContext)
            if deleted > 0 { debugLog("Deduplicated \(deleted) aliases during refresh") }
        } catch {
            debugLog("Error during refresh deduplication: \(error)")
        }
        
        // Run alias sync and statistics fetch in parallel for faster refresh
        async let aliasRefresh: () = refreshEmailRules()
        async let statsRefresh: () = loadStatistics(useCache: false)
        
        // Wait for both to complete
        _ = await (aliasRefresh, statsRefresh)
    }
    
    // Store unfiltered statistics for efficient re-filtering
    @State private var unfilteredStatistics: [EmailStatistic] = []
    
    private func loadStatistics(useCache: Bool = true) async {
        guard showAnalytics else {
            emailStatistics = []
            unfilteredStatistics = []
            return
        }
        
        // Prevent concurrent statistics loads
        guard !isLoadingStatistics else {
            debugLog("Statistics load already in progress, skipping")
            return
        }
        
        // Check cache freshness BEFORE setting loading state to avoid spinner flicker
        if useCache, let cached = await StatisticsCache.shared.loadAsync() {
            let cacheTimestamp = UserDefaults.standard.object(forKey: "EmailStatisticsCacheTimestamp") as? Date
            
            // Update last check time
            if let ts = cacheTimestamp {
                lastCacheCheckTime = ts
            }
            
            // If cache is fresh, just use it without showing loading state
            if !cached.isStale {
                debugLog("📊 Cache is fresh, skipping network fetch")
                
                // Only update if data actually changed to prevent unnecessary re-renders
                let newFiltered = filterStatistics(cached.statistics)
                let hasChanged = newFiltered.count != emailStatistics.count ||
                    zip(newFiltered, emailStatistics).contains { $0.emailAddress != $1.emailAddress || $0.count != $1.count }
                
                if hasChanged {
                    await MainActor.run {
                        self.unfilteredStatistics = cached.statistics
                        self.emailStatistics = newFiltered
                        self.isUsingCachedStatistics = true
                    }
                }
                return
            }
            
            // Cache is stale - show cached data immediately while we fetch fresh data
            let newFiltered = filterStatistics(cached.statistics)
            let hasChanged = newFiltered.count != emailStatistics.count ||
                zip(newFiltered, emailStatistics).contains { $0.emailAddress != $1.emailAddress || $0.count != $1.count }
            
            if hasChanged {
                await MainActor.run {
                    self.unfilteredStatistics = cached.statistics
                    self.emailStatistics = newFiltered
                    self.isUsingCachedStatistics = true
                }
            } else {
                await MainActor.run {
                    self.isUsingCachedStatistics = true
                }
            }
            
            debugLog("📊 Cache is stale, fetching fresh data while showing cached")
        }
        
        // Set loading state only when we need to fetch from network
        isLoadingStatistics = true
        
        // Fetch statistics for all zones in parallel for faster refresh
        var allStats: [EmailStatistic] = []
        let zones = cloudflareClient.zones
        let forceFull = !useCache  // Force full fetch on manual refresh
        
        await withTaskGroup(of: [EmailStatistic].self) { group in
            for zone in zones {
                group.addTask {
                    do {
                        return try await self.cloudflareClient.fetchEmailStatistics(
                            for: zone,
                            cachedData: nil,
                            cacheTimestamp: nil,
                            forceFull: forceFull
                        )
                    } catch {
                        debugLog("Error fetching statistics for zone \(zone.zoneId): \(error)")
                        return []
                    }
                }
            }
            
            // Collect results from all zones
            for await zoneStats in group {
                allStats.append(contentsOf: zoneStats)
            }
        }
        
        // Deduplicate statistics by email address (merges details from multiple sources)
        allStats = deduplicateStatistics(allStats)
        
        // Only update if we got actual data from the network
        // This prevents network failures from clearing cached data
        if !allStats.isEmpty {
            // Cache the raw statistics before filtering
            StatisticsCache.shared.save(allStats)
            
            // Filter statistics based on current filters
            let filteredStats = filterStatistics(allStats)
            
            await MainActor.run {
                self.unfilteredStatistics = allStats
                self.emailStatistics = filteredStats
                self.isLoadingStatistics = false
                self.isUsingCachedStatistics = false
            }
        } else {
            // Network fetch returned empty - keep showing cached data if we have it
            debugLog("📊 Network fetch returned empty, keeping cached data")
            await MainActor.run {
                self.isLoadingStatistics = false
                // Don't clear isUsingCachedStatistics if we're still showing cached data
                if self.unfilteredStatistics.isEmpty {
                    self.isUsingCachedStatistics = false
                }
            }
        }
    }
    
    /// Re-filter existing statistics without reloading from network
    private func refilterStatistics() {
        guard showAnalytics else {
            emailStatistics = []
            return
        }
        emailStatistics = filterStatistics(unfilteredStatistics)
    }
    
    private func filterStatistics(_ stats: [EmailStatistic]) -> [EmailStatistic] {
        // If aliases haven't loaded yet, show all statistics without filtering
        // This prevents the chart from appearing empty during initial load
        if allAliases.isEmpty {
            return stats
        }
        
        // Get the email addresses from filteredEmails (aliases)
        let filteredEmailAddresses = Set(filteredEmails.map { $0.emailAddress })
        
        // Get ALL known alias email addresses (for identifying catch-all emails)
        let allAliasAddresses = Set(allAliases.map { $0.emailAddress })
        
        // Filter statistics to include:
        // 1. Statistics for emails that pass the current filters
        // 2. Statistics for catch-all emails (emails that don't have an alias)
        let filtered = stats.filter { stat in
            // Include if it's in the filtered aliases
            if filteredEmailAddresses.contains(stat.emailAddress) {
                return true
            }
            
            // Also include catch-all emails (not defined as any alias) if no specific filters are active
            // Only show catch-all when showing "all" status and no search/destination/domain filters
            if statusFilter == .all 
               && searchText.isEmpty 
               && destinationFilter == .all 
               && domainFilter == .all 
               && !allAliasAddresses.contains(stat.emailAddress) {
                return true
            }
            
            return false
        }
        
        return filtered
    }
    
    /// Deduplicate statistics by email address, merging details and removing duplicate events
    private func deduplicateStatistics(_ stats: [EmailStatistic]) -> [EmailStatistic] {
        var emailDetailsMap: [String: [EmailStatistic.EmailDetail]] = [:]
        
        // Collect all details for each email address
        for stat in stats {
            emailDetailsMap[stat.emailAddress, default: []].append(contentsOf: stat.emailDetails)
        }
        
        // Deduplicate details within each email address by (from, date) pair
        return emailDetailsMap.map { email, details in
            // Use a Set to track unique (from, date) combinations
            var seenKeys = Set<String>()
            var uniqueDetails: [EmailStatistic.EmailDetail] = []
            
            for detail in details {
                // Create a unique key from sender and timestamp
                let key = "\(detail.from)|\(detail.date.timeIntervalSince1970)"
                if !seenKeys.contains(key) {
                    seenKeys.insert(key)
                    uniqueDetails.append(detail)
                }
            }
            
            let sortedDetails = uniqueDetails.sorted { $0.date > $1.date }
            return EmailStatistic(
                emailAddress: email,
                count: sortedDetails.count,
                receivedDates: sortedDetails.map { $0.date },
                emailDetails: sortedDetails
            )
        }.sorted { $0.count > $1.count }
    }
    
    /// Count emails from the last 7 days only (to match chart display)
    private var last7DaysEmailCount: Int {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        
        var count = 0
        for stat in emailStatistics {
            for date in stat.receivedDates {
                let dayStart = calendar.startOfDay(for: date)
                // Only count emails from the last 7 days
                if let daysAgo = calendar.dateComponents([.day], from: dayStart, to: today).day,
                   daysAgo >= 0 && daysAgo < 7 {
                    count += 1
                }
            }
        }
        return count
    }
    
    /// Check if cache has been updated since we last loaded and reload if so
    private func checkAndReloadIfCacheUpdated() {
        guard showAnalytics else { return }
        
        // Get cache timestamp
        guard let cacheTimestamp = UserDefaults.standard.object(forKey: "EmailStatisticsCacheTimestamp") as? Date else {
            return
        }
        
        // If cache has been updated since we last checked, reload from cache
        if cacheTimestamp > lastCacheCheckTime {
            debugLog("Statistics cache updated, reloading data...")
            lastCacheCheckTime = cacheTimestamp
            
            Task {
                await loadStatisticsFromCache()
            }
        }
    }
    
    /// Load statistics from cache only (used when cache is updated by background sync)
    private func loadStatisticsFromCache() async {
        guard showAnalytics else { return }
        
        guard let cached = await StatisticsCache.shared.loadAsync() else {
            return
        }
        
        let newFiltered = filterStatistics(cached.statistics)
        
        // Only update if data actually changed to prevent unnecessary re-renders
        let hasChanged = newFiltered.count != emailStatistics.count ||
            zip(newFiltered, emailStatistics).contains { $0.emailAddress != $1.emailAddress || $0.count != $1.count }
        
        guard hasChanged else {
            debugLog("📊 Statistics unchanged, skipping update")
            return
        }
        
        await MainActor.run {
            self.unfilteredStatistics = cached.statistics
            self.emailStatistics = newFiltered
            debugLog("Statistics refreshed from updated cache (\(cached.statistics.count) addresses)")
        }
    }
    
    private var content: some View {
        ZStack {
            if isLoading && isInitialLoad {
                ProgressView()
            } else if sortedEmails.isEmpty {
                // Wrap empty state in a ScrollView so pull-to-refresh works even when empty
                ScrollView {
                    VStack {
                        emptyStateView
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .refreshable {
                    await refreshAction()
                }
            } else {
                List(selection: $selection) {
                    // Chart Section - always show when analytics enabled (even with no data)
                    if showAnalytics {
                        if !isLoadingStatistics || !emailStatistics.isEmpty {
                            // Show chart with data or empty chart (all zeros)
                            Section {
                                // Chart header row (not pinned - part of content)
                                Button {
                                    selection = .weekly
                                } label: {
                                    HStack {
                                        // Left side: 7-Day Trend with chart icon
                                        HStack(spacing: 5) {
                                            Image(systemName: "chart.bar.fill")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(Color.accentColor)
                                            Text("7-Day Trend")
                                                .font(.system(.subheadline, design: .rounded, weight: .semibold))
                                                .foregroundStyle(Color.accentColor)
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(Color.accentColor.opacity(0.5))
                                        }
                                        if isLoadingStatistics && isUsingCachedStatistics {
                                            ProgressView()
                                                .scaleEffect(0.7)
                                        }
                                        Spacer()
                                        // Right side: Total count with envelope icon (no pill)
                                        HStack(spacing: 5) {
                                            Text("\(last7DaysEmailCount)")
                                                .font(.system(.subheadline, design: .rounded, weight: .bold))
                                                .foregroundStyle(Color.accentColor)
                                            Image(systemName: "envelope.fill")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                                .listRowSeparator(.hidden)
                                
                                // The chart itself
                                EmailTrendChartView(
                                    statistics: emailStatistics,
                                    showTotalBadge: false,
                                    onDayTapped: { date in
                                        selection = .daily(date)
                                    }
                                )
                                .frame(height: 148)
                                .opacity(isLoadingStatistics && isUsingCachedStatistics ? 0.7 : 1.0)
                                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
                                .listRowSeparator(.hidden)
                            }
                        } else if isLoadingStatistics {
                            // Placeholder skeleton while loading (only shown if no cache available)
                            Section {
                                // Header row (not pinned)
                                HStack {
                                    HStack(spacing: 5) {
                                        Image(systemName: "chart.bar.fill")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                        Text("7-Day Trend")
                                            .font(.system(.subheadline, design: .rounded, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    ProgressView()
                                        .scaleEffect(0.7)
                                    Spacer()
                                }
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                                .listRowSeparator(.hidden)
                                
                                // Skeleton chart placeholder
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.secondary.opacity(0.1))
                                    .frame(height: 180)
                                    .overlay(
                                        ProgressView()
                                    )
                                    .padding(.top, -24)
                                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
                                    .listRowSeparator(.hidden)
                            }
                        }
                    }
                    
                    ForEach(sortedEmails, id: \.id) { email in
                        EmailListRowLink(email: email) { copied in
                            showToastWithTimer(copied)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable {
                    await refreshAction()
                }
            }
            // Floating Action Button
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Menu {
                        Button {
                            openComposeIfSMTPConfigured()
                        } label: {
                            Label("Send Mail", systemImage: "paperplane")
                        }
                        
                        Button {
                            showingCreateSheet = true
                        } label: {
                            Label("Create Alias", systemImage: "plus")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 32, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 60, height: 60)
                            .background(Color.accentColor)
                            .clipShape(Circle())
                            .shadow(color: .black.opacity(0.15), radius: 4, x: 0, y: 2)
                    } primaryAction: {
                        showingCreateSheet = true
                    }
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.5)
                            .onEnded { _ in
                                let generator = UIImpactFeedbackGenerator(style: .medium)
                                generator.impactOccurred()
                            }
                    )
                    .padding()
                }
            }
            // Toast overlay
            if showCopyToast {
                VStack {
                    Spacer()
                    Text("\(copiedEmail) copied!")
                        .padding()
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .padding(.bottom, 32)
                        .transition(.move(edge: .bottom))
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var mainToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Menu {
                // Sort option
                Picker("Sort Order", selection: $sortOrder) {
                    ForEach([SortOrder.cloudflareOrder, .alphabetical], id: \.self) { order in
                        Label(order.label, systemImage: order.systemImage)
                    }
                }
                // Filter option
                Button {
                    // Stage current filters before presenting the sheet
                    pendingDestinationFilter = destinationFilter
                    pendingDomainFilter = domainFilter
                    pendingStatusFilter = statusFilter
                    showFilterSheet = true
                } label: {
                    Label("Filter", systemImage: isFilterActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
            } label: {
                Image(systemName: isFilterActive ? "ellipsis.circle.fill" : "ellipsis.circle")
                    .imageScale(.large)
                    .accessibilityLabel("Menu")
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                showingSettings = true
            } label: {
                Image(systemName: "gear")
            }
        }
    }

    var body: some View {
        bodyContent
            .missingTokenHandling(
                showMissingTokenAlert: $showMissingTokenAlert,
                zonesWithMissingTokens: $zonesWithMissingTokens,
                zoneToAddToken: $zoneToAddToken,
                missingTokenAlertMessage: missingTokenAlertMessage
            )
    }
    
    /// Split from `bodyContent` so the compiler can type-check the main list chrome separately from lifecycle modifiers.
    private var contentWithNavigationChrome: some View {
        content
            .background(Color(.systemBackground).ignoresSafeArea())
            .preferredColorScheme(themeColorScheme)
            .toolbar { mainToolbar }
            .navigationTitle("\(sortedEmails.count) Email Alias\(sortedEmails.count == 1 ? "" : "es")")
            .searchable(text: $searchText, prompt: "Search emails or websites")
    }

    @ViewBuilder
    private var bodyContent: some View {
        contentWithNavigationChrome
            .onChange(of: sortOrder) { _, newValue in
                persistSortOrder(newValue)
            }
            .onChange(of: destinationFilter) { _, newValue in
                persistDestinationFilter(newValue)
                refilterStatistics()
            }
            .onChange(of: domainFilter) { _, newValue in
                persistDomainFilter(newValue)
                refilterStatistics()
            }
            .onChange(of: statusFilter) { _, _ in
                refilterStatistics()
            }
            .onChange(of: searchText) { _, _ in
                refilterStatistics()
            }
            .onChange(of: showAnalytics) { _, _ in
                Task {
                    await loadStatistics()
                }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
            }
            .sheet(isPresented: $showingSMTPSettings) {
                SMTPSettingsView()
            }
            .sheet(isPresented: $showFilterSheet) {
                FilterSheetView(
                    pendingDestinationFilter: $pendingDestinationFilter,
                    pendingDomainFilter: $pendingDomainFilter,
                    pendingStatusFilter: $pendingStatusFilter,
                    destinationFilter: $destinationFilter,
                    domainFilter: $domainFilter,
                    statusFilter: $statusFilter,
                    showFilterSheet: $showFilterSheet,
                    allDestinationAddresses: allDestinationAddresses,
                    allAvailableDomains: allAvailableDomains
                )
            }
            .sheet(isPresented: $showingComposeSheet) {
                composeSheetContent
            }
            .sheet(isPresented: $showingCreateSheet) {
                EmailCreateView { createdEmail in
                    showToastWithTimer(createdEmail)
                }
            }
            .alert("Error", isPresented: $showError, presenting: error) { _ in
                Button("OK", role: .cancel) { }
            } message: { error in
                Text(error.localizedDescription)
            }
            .alert("SMTP Server Required", isPresented: $showSMTPSetupAlert) {
                Button("Settings") {
                    showingSMTPSettings = true
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Configure SMTP email sending in Settings before sending mail.")
            }
            .task {
                await initialLoad()
            }
            .onChange(of: needsRefresh) { _, needsRefresh in
                if needsRefresh {
                    Task {
                        await refreshEmailRules()
                        self.needsRefresh = false
                    }
                }
            }
            .onChange(of: cloudflareClient.zones) { _, _ in
                Task {
                    await handleZoneChange()
                }
            }
            .onChange(of: cloudflareClient.keychainWasUnavailable) { _, unavailable in
                // Keychain became readable again (device unlocked): run the
                // missing-token check that was deferred during a locked launch.
                if !unavailable {
                    checkForMissingTokens()
                }
            }
            .onAppear {
                checkAndReloadIfCacheUpdated()
            }
            .onReceive(NotificationCenter.default.publisher(for: .statisticsCacheUpdated)) { _ in
                checkAndReloadIfCacheUpdated()
            }
    }
    
    @ViewBuilder
    private var composeSheetContent: some View {
        let enabledAliases = emailAliases.filter { $0.isEnabled }.map { $0.emailAddress }.sorted()
        let lastUsedEmail = UserDefaults.standard.string(forKey: "lastUsedFromEmail")
        let defaultEmail = lastUsedEmail != nil && enabledAliases.contains(lastUsedEmail!) 
            ? lastUsedEmail! 
            : (enabledAliases.first ?? "")
        
        EmailComposeView(
            fromEmail: defaultEmail,
            availableEmails: enabledAliases
        )
    }
    
    private func openComposeIfSMTPConfigured() {
        guard SMTPService.shared.loadSettings()?.isValid == true else {
            showSMTPSetupAlert = true
            return
        }
        
        showingComposeSheet = true
    }
    
    private func initialLoad() async {
        // Ensure we have forwarding addresses ready for the filter picker
        do {
            if cloudflareClient.zones.count > 1 {
                try await cloudflareClient.refreshForwardingAddressesAllZones()
            } else {
                try await cloudflareClient.ensureForwardingAddressesLoaded()
            }
        } catch {
            debugLog("Error loading forwarding addresses for list view: \(error)")
        }
        
        // Show loading spinner only on truly empty initial load
        if isInitialLoad && emailAliases.isEmpty {
            await refreshEmailRules(showLoading: true)
        } else {
            // Mark as loaded immediately to avoid blocking UI
            isInitialLoad = false
            
            // Silent background refresh to pick up any changes
            Task.detached(priority: .utility) {
                await MainActor.run {
                    Task {
                        await refreshEmailRules(showLoading: false)
                    }
                }
            }
        }
        
        // Load statistics
        await loadStatistics()
        
        // Check for zones with missing API tokens (e.g., after iCloud restore)
        checkForMissingTokens()
    }
    
    /// Check if any configured zones are missing their API tokens
    /// This can happen when restoring from iCloud backup since tokens are stored in Keychain
    private func checkForMissingTokens() {
        // Empty tokens while the Keychain is unreadable (device locked during a
        // background launch) don't mean the tokens are gone. Skip without marking
        // the check as done; it re-runs when `keychainWasUnavailable` clears.
        guard !cloudflareClient.keychainWasUnavailable else { return }
        
        // Only check once per app session to avoid repeatedly prompting
        guard !hasCheckedForMissingTokens else { return }
        hasCheckedForMissingTokens = true
        
        // Find zones with missing tokens
        let missingTokenZones = cloudflareClient.zones.filter { zone in
            zone.apiToken.isEmpty
        }
        
        if !missingTokenZones.isEmpty {
            zonesWithMissingTokens = missingTokenZones
            showMissingTokenAlert = true
        }
    }
    
    private func handleZoneChange() async {
        // Keep forwarding addresses in sync when zones change
        do {
            if cloudflareClient.zones.count > 1 {
                try await cloudflareClient.refreshForwardingAddressesAllZones()
            } else {
                try await cloudflareClient.refreshForwardingAddresses()
            }
        } catch {
            debugLog("Error refreshing addresses after zone change: \(error)")
        }
        await refreshEmailRules()
    }
}

struct EmailRowView: View {
    let email: EmailAlias
    @EnvironmentObject private var cloudflareClient: CloudflareClient
    let onCopy: () -> Void
    @State private var websiteUIImage: UIImage?
    @State private var isLoadingIcon = false
    
    var body: some View {
        HStack(spacing: 16) {
            // Icon area: website icon (if available), globe when website exists but no icon, envelope when no website
            ZStack {
                // Always show normal icon regardless of action type
                if cloudflareClient.shouldShowWebsiteLogos && !email.website.isEmpty {
                    // Show website icon if loaded
                    if let uiImage = websiteUIImage {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else if isLoadingIcon {
                        ProgressView()
                            .frame(width: 40, height: 40)
                    } else {
                        // Globe fallback when website is specified but icon not found yet/failed
                        Image(systemName: "globe")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [
                                        Color.accentColor,
                                        Color.accentColor.opacity(0.7)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 40, height: 40)
                    }
                } else {
                    // If logos disabled or no website: show globe if website present, else envelope
                    if !email.website.isEmpty {
                        Image(systemName: "globe")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [
                                        Color.accentColor,
                                        Color.accentColor.opacity(0.7)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 40, height: 40)
                    } else {
                        Image(systemName: "envelope.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [
                                        Color.accentColor,
                                        Color.accentColor.opacity(0.7)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 40, height: 40)
                    }
                }

                // Status indicator for disabled aliases
                if !email.isEnabled {
                    Circle()
                        .fill(.gray)
                        .frame(width: 10, height: 10)
                        .overlay(
                            Circle()
                                .stroke(Color.background, lineWidth: 2)
                        )
                        .offset(x: 12, y: 12)
                }
            }
            
            VStack(alignment: .leading, spacing: 4) {
                Text(email.emailAddress)
                    .font(.system(.body, design: .rounded, weight: .medium))
                    .foregroundStyle(email.actionType != .forward ? .red : .primary)
                    .strikethrough(!email.isEnabled)
                
                if !email.website.isEmpty && cloudflareClient.shouldShowWebsitesInList {
                    Text(email.website)
                        .font(.system(.subheadline, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 8)
            
            Spacer()
            
            // Drop/Reject indicator on the right side
            if email.actionType != .forward {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.red)
            }
        }
        .contentShape(Rectangle())
        .opacity(email.isEnabled ? 1.0 : 0.6)
        .task(id: email.website) {
            websiteUIImage = nil
            // Only load actual logo images when the setting is enabled
            guard !email.website.isEmpty, cloudflareClient.shouldShowWebsiteLogos else { return }

            // If we already know this host has no icon, avoid showing a spinner or fetching again
            if IconCache.shared.hasMissingIcon(for: email.website) {
                isLoadingIcon = false
                websiteUIImage = nil
                return
            }

            isLoadingIcon = true
            if let img = await IconCache.shared.image(for: email.website) {
                websiteUIImage = img
            } else {
                websiteUIImage = nil
            }
            isLoadingIcon = false
        }
    }
}
// Compact wrapper for a list row + NavigationLink + copy gestures
private struct EmailListRowLink: View {
    let email: EmailAlias
    let onCopied: (String) -> Void

    var body: some View {
        NavigationLink(value: DetailRoute.alias(email.persistentModelID)) {
            EmailRowView(email: email) {
                let generator = UIImpactFeedbackGenerator(style: .heavy)
                generator.impactOccurred()
                UIPasteboard.general.string = email.emailAddress
                onCopied(email.emailAddress)
            }
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
            let generator = UIImpactFeedbackGenerator(style: .heavy)
            generator.prepare()
            generator.impactOccurred()
            UIPasteboard.general.string = email.emailAddress
            onCopied(email.emailAddress)
        })
    }
}

// Add this extension to get the background color
extension Color {
    static let background = Color(uiColor: .systemBackground)
} 

// Extracted filter sheet view to reduce type-check complexity in main view
private struct FilterSheetView: View {
    @Binding var pendingDestinationFilter: DestinationFilter
    @Binding var pendingDomainFilter: EmailListView.DomainFilter
    @Binding var pendingStatusFilter: EmailListView.StatusFilter
    @Binding var destinationFilter: DestinationFilter
    @Binding var domainFilter: EmailListView.DomainFilter
    @Binding var statusFilter: EmailListView.StatusFilter
    @Binding var showFilterSheet: Bool
    let allDestinationAddresses: [String]
    let allAvailableDomains: [String]

    @EnvironmentObject private var cloudflareClient: CloudflareClient

    var body: some View {
        NavigationStack {
            List {
                Section(header: Text("Destination Address")) {
                    Button(action: { pendingDestinationFilter = .all }) {
                        HStack {
                            Text("All")
                            if pendingDestinationFilter == .all {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    ForEach(allDestinationAddresses, id: \.self) { addr in
                        Button(action: { pendingDestinationFilter = .address(addr) }) {
                            HStack {
                                Text(addr)
                                if pendingDestinationFilter == .address(addr) {
                                    Spacer()
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Section(header: Text("Domain")) {
                    Button(action: { pendingDomainFilter = .all }) {
                        HStack {
                            Text("All")
                            if pendingDomainFilter == .all {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    ForEach(allAvailableDomains, id: \.self) { domainName in
                        Button(action: { pendingDomainFilter = .domain(domainName) }) {
                            HStack {
                                Text(domainName)
                                if pendingDomainFilter == .domain(domainName) {
                                    Spacer()
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                
                Section(header: Text("Status")) {
                    Button(action: { pendingStatusFilter = .all }) {
                        HStack {
                            Text("All")
                            if pendingStatusFilter == .all {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Button(action: { pendingStatusFilter = .dropped }) {
                        HStack {
                            Text("Alias set to Drop")
                            if pendingStatusFilter == .dropped {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Button(action: { pendingStatusFilter = .disabled }) {
                        HStack {
                            Text("Alias set to Disabled")
                            if pendingStatusFilter == .disabled {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showFilterSheet = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Clear") {
                        // Reset filters to defaults and apply immediately
                        destinationFilter = .all
                        domainFilter = .all
                        statusFilter = .all
                        pendingDestinationFilter = .all
                        pendingDomainFilter = .all
                        pendingStatusFilter = .all
                        showFilterSheet = false
                    }
                    .disabled(destinationFilter == .all && domainFilter == .all && statusFilter == .all)
                }
            }
            .safeAreaInset(edge: .bottom) {
                ZStack {
                    VStack {
                        Button {
                            destinationFilter = pendingDestinationFilter
                            domainFilter = pendingDomainFilter
                            statusFilter = pendingStatusFilter
                            showFilterSheet = false
                        } label: {
                            Text("Apply Filters")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .tint(.blue)
                        .disabled(pendingDestinationFilter == destinationFilter && pendingDomainFilter == domainFilter && pendingStatusFilter == statusFilter)
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .padding(.bottom)
                    }
                    .background(.ultraThinMaterial)
                }
            }
        }
    }
}

// MARK: - Missing Token View Modifier

/// View modifier to handle missing API token alerts and sheets
private struct MissingTokenModifier: ViewModifier {
    @Binding var showMissingTokenAlert: Bool
    @Binding var zonesWithMissingTokens: [CloudflareClient.CloudflareZone]
    @Binding var zoneToAddToken: CloudflareClient.CloudflareZone?
    let missingTokenAlertMessage: String
    
    func body(content: Content) -> some View {
        content
            .alert("API Token Required", isPresented: $showMissingTokenAlert) {
                Button("Add Token") {
                    if let firstZone = zonesWithMissingTokens.first {
                        zoneToAddToken = firstZone
                    }
                }
                Button("Later", role: .cancel) {
                    // Remove the first zone from the list and show next if available
                    if !zonesWithMissingTokens.isEmpty {
                        zonesWithMissingTokens.removeFirst()
                    }
                    if !zonesWithMissingTokens.isEmpty {
                        // Show alert for the next zone after a brief delay
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            showMissingTokenAlert = true
                        }
                    }
                }
            } message: {
                Text(missingTokenAlertMessage)
            }
            .sheet(item: $zoneToAddToken) { zone in
                MissingTokenSheet(zone: zone) {
                    // After successfully adding token, remove from list and check for more
                    zonesWithMissingTokens.removeAll { $0.zoneId == zone.zoneId }
                    if !zonesWithMissingTokens.isEmpty {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            showMissingTokenAlert = true
                        }
                    }
                }
            }
    }
}

private extension View {
    func missingTokenHandling(
        showMissingTokenAlert: Binding<Bool>,
        zonesWithMissingTokens: Binding<[CloudflareClient.CloudflareZone]>,
        zoneToAddToken: Binding<CloudflareClient.CloudflareZone?>,
        missingTokenAlertMessage: String
    ) -> some View {
        modifier(MissingTokenModifier(
            showMissingTokenAlert: showMissingTokenAlert,
            zonesWithMissingTokens: zonesWithMissingTokens,
            zoneToAddToken: zoneToAddToken,
            missingTokenAlertMessage: missingTokenAlertMessage
        ))
    }
}

/// Sheet for re-entering a missing API token (displayed after iCloud restore)
private struct MissingTokenSheet: View {
    @EnvironmentObject private var cloudflareClient: CloudflareClient
    let zone: CloudflareClient.CloudflareZone
    let onSuccess: () -> Void
    
    @State private var apiToken = ""
    @State private var isLoading = false
    @State private var errorMessage = ""
    @State private var showError = false
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                                .font(.title2)
                            Text("API Token Missing")
                                .font(.system(.headline, design: .rounded))
                        }
                        Text("The API token for this domain was not found. This typically happens after restoring from an iCloud backup. Please re-enter your Cloudflare API token.")
                            .font(.system(.subheadline, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                
                Section {
                    HStack {
                        Text("Domain")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(zone.domainName.isEmpty ? "Unknown" : zone.domainName)
                            .font(.system(.body, design: .rounded))
                    }
                    
                    HStack {
                        Text("Zone ID")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(zone.zoneId.prefix(6))...\(zone.zoneId.suffix(4))")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                
                Section {
                    SecureField("API Token", text: $apiToken)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Create a token in Cloudflare with Email Routing permissions")
                            .font(.system(.caption, design: .rounded))
                        Link("Create API Token on Cloudflare →", destination: URL(string: "https://dash.cloudflare.com/profile/api-tokens")!)
                            .font(.system(.caption, design: .rounded))
                    }
                }
                
                Section {
                    Button {
                        saveToken()
                    } label: {
                        HStack {
                            Spacer()
                            if isLoading {
                                ProgressView()
                            } else {
                                Text("Save Token")
                                    .font(.system(.body, design: .rounded, weight: .semibold))
                            }
                            Spacer()
                        }
                    }
                    .disabled(apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading)
                }
            }
            .navigationTitle(zone.domainName.isEmpty ? "Add Token" : zone.domainName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Skip") {
                        dismiss()
                    }
                }
            }
            .alert("Error", isPresented: $showError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
        }
    }
    
    private func saveToken() {
        isLoading = true
        
        Task {
            do {
                try await cloudflareClient.updateZoneToken(
                    zoneId: zone.zoneId,
                    apiToken: apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                
                // Check and auto-enable analytics if this zone's API has permission
                await cloudflareClient.checkAndEnableAnalyticsIfPermitted()
                
                await MainActor.run {
                    isLoading = false
                    onSuccess()
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    isLoading = false
                    errorMessage = error.localizedDescription
                    showError = true
                }
            }
        }
    }
}
