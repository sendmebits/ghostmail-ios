//
//  ContentView.swift
//  ghostmail
//
//  Created by sendmebits on 2025-01-16.
//

import SwiftUI
import SwiftData

@MainActor
struct ContentView: View {
    @EnvironmentObject private var cloudflareClient: CloudflareClient
    @EnvironmentObject private var deepLinkRouter: DeepLinkRouter
    @Environment(\.modelContext) private var modelContext
    @State private var searchText = ""
    @Query private var emailAliases: [EmailAlias]
    @State private var needsRefresh = false
    @State private var showingCreateSheet = false
    @State private var deepLinkWebsite: String? = nil
    @AppStorage("themePreference") private var themePreferenceRaw: String = "Auto"

    // Split view state. Owned here (not in the list) so it survives the list being
    // rebuilt and is shared by the sidebar and detail columns.
    @State private var route: DetailRoute?
    @State private var listStatistics: [EmailStatistic] = []
    // Start with both columns showing whenever there is room for them. `.automatic` can
    // restore a detail-only layout when a collapsed window (folded Duo, narrow Split View)
    // grows while the list is on screen, leaving the user with an empty detail pane.
    @State private var columnVisibility: NavigationSplitViewVisibility = .doubleColumn
    
    private var themeColorScheme: ColorScheme? {
        switch themePreferenceRaw {
        case "Light": return .light
        case "Dark": return .dark
        default: return nil
        }
    }

    /// True when the selected alias no longer exists (deleted here, or removed by a sync).
    private var selectedAliasIsMissing: Bool {
        guard case .alias(let id) = route else { return false }
        return !emailAliases.contains { $0.persistentModelID == id }
    }
    
    var body: some View {
        Group {
            if cloudflareClient.isAuthenticated {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    EmailListView(
                        searchText: $searchText,
                        needsRefresh: $needsRefresh,
                        selection: $route,
                        emailStatistics: $listStatistics
                    )
                    .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 460)
                } detail: {
                    NavigationStack {
                        detailContent
                    }
                    // A new selection starts a fresh detail stack (and fresh edit state).
                    .id(route)
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                NavigationStack {
                    AuthenticationView()
                }
            }
        }
        .preferredColorScheme(themeColorScheme)
        .onChange(of: selectedAliasIsMissing) { _, isMissing in
            if isMissing { route = nil }
        }
        .sheet(isPresented: $showingCreateSheet, onDismiss: { deepLinkWebsite = nil }) {
            EmailCreateView(initialWebsite: deepLinkWebsite)
                .id(deepLinkWebsite ?? "manual-create")
        }
        .onReceive(deepLinkRouter.$pendingWebsiteHost.compactMap { $0 }) { host in
            // Empty string means open create sheet without a preset website
            deepLinkWebsite = host.isEmpty ? nil : host
            showingCreateSheet = true
            // Clear after presenting to avoid repeats
            deepLinkRouter.pendingWebsiteHost = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .ghostmailOpenCreate)) { _ in
            // Handle quick action notification by triggering deep link
            if let url = URL(string: "ghostmail://create") {
                deepLinkRouter.handle(url: url)
            }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch route {
        case .alias(let id):
            if let alias = emailAliases.first(where: { $0.persistentModelID == id }) {
                EmailDetailView(email: alias, needsRefresh: $needsRefresh, onFinish: { route = nil })
                    .id(id)
            } else {
                detailPlaceholder
            }
        case .weekly:
            WeeklyEmailsView(statistics: listStatistics)
        case .daily(let date):
            DailyEmailsView(date: date, statistics: listStatistics)
        case nil:
            detailPlaceholder
        }
    }

    private var detailPlaceholder: some View {
        ContentUnavailableView(
            "Select an Alias",
            systemImage: "envelope",
            description: Text("Choose an email alias from the list to see its details.")
        )
    }
}

#Preview {
    ContentView()
        .modelContainer(for: EmailAlias.self, inMemory: true)
}
