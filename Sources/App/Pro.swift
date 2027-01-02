import EventKit
import StoreKit
import SwiftUI

/// One-time "Pro" unlock (non-consumable). Everything else is free.
@MainActor
final class Pro: ObservableObject {
    static let productID = "com.cadentate.assignmenttracker.pro"
    @Published private(set) var isPro = false
    @Published private(set) var price: String?
    @Published var message: String?
    @Published private(set) var loadIssue: String?    // why the product didn't load, for testers
    @Published private(set) var busy = false      // a purchase or restore is in progress; ignore further taps
    private var product: Product?
    private var updates: Task<Void, Never>?

    #if DEBUG
    /// Debug-only stand-in for a purchase, so the gated features can be exercised without an App Store account.
    @AppStorage("debugPro") private var debugPro = false
    func debugToggle() { debugPro.toggle(); recompute() }
    #endif
    private var entitled = false
    /// Set by a verified purchase in this session, so a stale entitlement list can't undo it.
    private var purchased = false

    init() {
        updates = Task { [weak self] in
            for await update in Transaction.updates {
                if case .verified(let t) = update {
                    if t.revocationDate != nil { await self?.revoked() }
                    await t.finish()
                }
                await self?.refresh()
            }
        }
        Task { await load(); await refresh() }
        recompute()
    }

    deinit { updates?.cancel() }

    private func recompute() {
        #if DEBUG
        isPro = entitled || debugPro
        #else
        isPro = entitled
        #endif
    }

    /// Fetches the product from the App Store. Returns false if it didn't come back (no connection, or the
    /// product isn't set up in App Store Connect yet). Safe to call again; a product that already loaded is kept.
    @discardableResult
    func load() async -> Bool {
        if product != nil { return true }
        do {
            let found = try await Product.products(for: [Self.productID])
            product = found.first
            loadIssue = found.isEmpty ? "The App Store returned no product for \(Self.productID). Check that the ID matches App Store Connect exactly, the product is Ready to Submit, and the Paid Apps Agreement is active." : nil
        } catch {
            product = nil
            loadIssue = "The App Store request failed: \(error.localizedDescription)"
        }
        price = product?.displayPrice
        return product != nil
    }

    /// The reason the product didn't load, shown only in TestFlight and debug builds (never to App Store customers).
    var diagnostic: String? {
        #if DEBUG
        return loadIssue
        #else
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" ? loadIssue : nil
        #endif
    }

    private func revoked() { purchased = false }

    func refresh() async {
        var found = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let t) = result, t.productID == Self.productID, t.revocationDate == nil { found = true }
        }
        entitled = found || purchased
        recompute()
    }

    func buy() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        message = nil
        // The first load can fail (offline at launch), so try again when the button is tapped.
        guard await load(), let product else { message = "The store isn't available right now. Check your connection and try again."; return }
        do {
            switch try await product.purchase() {
            case .success(let result):
                switch result {
                case .verified(let t):
                    purchased = true; entitled = true; recompute()   // unlock immediately, then tidy up
                    message = nil
                    await t.finish()
                    await refresh()
                case .unverified(_, let error):
                    message = "The purchase couldn't be verified: \(error.localizedDescription)"
                }
            case .pending: message = "Waiting for approval."
            case .userCancelled: break
            @unknown default: message = "The purchase didn't complete."
            }
        } catch { message = error.localizedDescription }
    }

    func restore() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        message = nil
        do { try await AppStore.sync(); await refresh(); message = isPro ? nil : "No earlier purchase found for this Apple ID." }
        catch StoreKitError.userCancelled { }      // closed the Apple ID sign-in sheet; nothing to report
        catch { message = error.localizedDescription }
    }
}

enum Perk: String, CaseIterable, Identifiable {
    case around, blocks, feeds, courses, learns, widget
    var id: String { rawValue }
    var title: String {
        switch self {
        case .around: "Plan around your whole life"
        case .blocks: "Study blocks in your calendar"
        case .feeds: "More than one feed"
        case .courses: "Per-course settings"
        case .learns: "Learns how long you take"
        case .widget: "Home screen widget"
        }
    }
    /// Shown when this is the feature the user tapped; the rest are listed by title only.
    var text: String? {
        switch self {
        case .around: "Skip work, clubs and appointments, not just classes."
        case .blocks: "Sessions appear in Apple Calendar and update when the plan changes."
        case .feeds: "Combine several schools or accounts."
        default: nil
        }
    }
}

struct PaywallView: View {
    @EnvironmentObject private var pro: Pro
    let plans: [Plan]
    let lead: Perk          // what the user just tapped
    @State private var clash: String?
    @State private var preview: String?
    @State private var checking = false
    @State private var needsAccess = false
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    private func check() async {
        checking = true
        defer { checking = false }
        guard let busy = await CalendarSync.busy() else {
            needsAccess = true; clash = nil
            preview = "Calendar access is off, so I can't check. Turn it on for this app in Privacy settings, then try again."
            return
        }
        needsAccess = false
        let c = Planner.conflicts(plans, busy: busy)
        clash = c.sessions == 0 ? nil : "\(c.sessions) of your sessions clash\(c.sessions == 1 ? "es" : "") with your calendar"
        preview = c.sessions == 0 ? "No planned sessions overlap your calendar right now." : "Pro would move \(c.sessions == 1 ? "it" : "them") around your events."
    }

    var body: some View {
        SheetScaffold(title: lead.title, subtitle: lead.text) {
            VStack(alignment: .leading, spacing: 0) {
                if clash != nil || preview != nil {
                    VStack(alignment: .leading, spacing: 4) {
                        if let clash { Text(clash).font(.title3.weight(.semibold)).foregroundStyle(Theme.warn) }
                        if let preview { Text(preview).font(.subheadline).foregroundStyle(Theme.muted) }
                    }
                    .padding(16)
                } else {
                    ActionRow(title: checking ? "Checking…" : "Check my calendar for conflicts") { Task { await check() } }
                }
                if needsAccess, let url = CalendarSync.settingsURL {
                    RowDivider()
                    ActionRow(title: "Open Calendar privacy settings") { openURL(url) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 16))

            VStack(alignment: .leading, spacing: 14) {
                Text("Pro also includes").font(.headline).foregroundStyle(Theme.ink)
                ForEach(Perk.allCases.filter { $0 != lead }) { p in
                    Text(p.title).font(.callout).foregroundStyle(Theme.ink)
                }
            }

            VStack(spacing: 10) {
                Button("Restore purchase") { Task { await pro.restore() } }
                    .font(.subheadline).foregroundStyle(Theme.slate).disabled(pro.busy)
                if pro.price == nil, let d = pro.diagnostic {
                    Text(d).font(.caption).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                }
                Text("It's a one-time purchase. The rest of the app stays free. Refunds go through Apple.")
                    .font(.footnote).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                #if DEBUG
                Button(pro.isPro ? "Debug: switch Pro off" : "Debug: simulate purchase") { pro.debugToggle() }
                    .font(.footnote).foregroundStyle(Theme.warn)
                #endif
            }
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {     // the button stays on screen however long the list or large the text
            VStack(spacing: 10) {
                Button { Task { await pro.buy() } } label: {
                    Text(pro.price.map { "Unlock for \($0)" } ?? "Unlock Pro")
                        .font(.system(.callout, weight: .semibold)).foregroundStyle(Theme.paper)
                        .frame(maxWidth: .infinity).padding(.vertical, 14).background(Theme.ink, in: Capsule())
                }.buttonStyle(PressStyle()).disabled(pro.busy).opacity(pro.busy ? 0.6 : 1)
                if let m = pro.message { Text(m).font(.footnote).foregroundStyle(Theme.warn) }
            }
            .frame(maxWidth: .infinity).padding(.horizontal, 20).padding(.vertical, 12).background(Theme.paper)
        }
        .presentationDetents([.large])
        .task { await pro.load() }      // pick up the price if the launch-time request missed
        .task { if EKEventStore.authorizationStatus(for: .event) == .fullAccess { await check() } }
        .onChange(of: pro.isPro) { _, on in if on { dismiss() } }
    }
}
