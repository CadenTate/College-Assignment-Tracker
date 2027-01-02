import EventKit
import SwiftUI
import UserNotifications
import Security
import UniformTypeIdentifiers

struct ContentView: View {
    @AppStorage("ics") private var raw = ""          // imported file text, re-parsed on launch
    @AppStorage("bufferDays") private var bufferDays = 2.0
    @AppStorage("dayStart") private var dayStart = 9.0
    @AppStorage("dayEnd") private var dayEnd = 22.0
    @AppStorage("maxPerDay") private var maxPerDay = 4.0
    @AppStorage("overrides") private var overridesJSON = "{}"
    @AppStorage("dismissed") private var dismissedJSON = "{}"   // assignment id -> "done" | "hidden"
    @AppStorage("autoSync") private var autoSync = false
    @AppStorage("syncStatus") private var syncStatus = ""
    @AppStorage("avoidCalendar") private var avoidCalendar = false
    @AppStorage("courses") private var coursesJSON = "{}"      // course -> CourseSetting (Pro)
    @AppStorage("seenHelp") private var seenHelp = false         // the How it works sheet opens once, on first launch
    @AppStorage("outcomes") private var outcomesJSON = "[]"    // finished tasks' real hours (Pro)
    @EnvironmentObject private var pro: Pro
    @State private var finishing: Plan?
    @State private var calendarBusy: [BusyEvent] = []
    @State private var calendarStatus = ""
    @State private var selectedDay: Date?
    @State private var showHelp = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var feedStatus = ""
    @State private var picking = false
    @State private var showSettings = false
    @State private var editing: Plan?
    @State private var error: String?
    @AppStorage("reminderCardClosed") private var reminderCardClosed = false
    @State private var reminders: UNAuthorizationStatus?
    @State private var completing: Set<String> = []      // checked off, still on screen while the check shows
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var settings: Settings { Settings(dayStartHour: dayStart, dayEndHour: dayEnd, maxPerDayHours: maxPerDay) }
    var overrides: [String: Override] {
        get { (try? JSONDecoder().decode([String: Override].self, from: Data(overridesJSON.utf8))) ?? [:] }
        nonmutating set { overridesJSON = (try? String(data: JSONEncoder().encode(newValue), encoding: .utf8)) ?? "{}" }
    }
    var dismissed: [String: String] {
        get { (try? JSONDecoder().decode([String: String].self, from: Data(dismissedJSON.utf8))) ?? [:] }
        nonmutating set { dismissedJSON = (try? String(data: JSONEncoder().encode(newValue), encoding: .utf8)) ?? "{}" }
    }
    var courses: [String: CourseSetting] {
        get { (try? JSONDecoder().decode([String: CourseSetting].self, from: Data(coursesJSON.utf8))) ?? [:] }
        nonmutating set { coursesJSON = (try? String(data: JSONEncoder().encode(newValue), encoding: .utf8)) ?? "{}" }
    }
    var outcomes: [Outcome] {
        get { (try? JSONDecoder().decode([Outcome].self, from: Data(outcomesJSON.utf8))) ?? [] }
        nonmutating set { outcomesJSON = (try? String(data: JSONEncoder().encode(newValue), encoding: .utf8)) ?? "[]" }
    }
    var courseNames: [String] { Array(Set(ICS.parse(raw).assignments.compactMap(\.course))).sorted() }
    /// Every planned assignment including finished ones, so completing a task keeps its hours in the week.
    var allPlans: [Plan] {
        let p = ICS.parse(raw), gone = dismissed
        // Pro features only apply while Pro is active, so a refund or restore on another device behaves.
        return Planner.plans(p.assignments.filter { gone[$0.id] == nil || gone[$0.id] == "done" }, busy: p.busy + (pro.isPro ? calendarBusy : []), bufferDays: bufferDays,
                             settings: settings, overrides: overrides,
                             courses: pro.isPro ? courses : [:], learned: pro.isPro ? Planner.learnedScales(outcomes) : [:])
    }
    var doneIDs: Set<String> { Set(dismissed.filter { $0.value == "done" }.keys) }
    /// What is still to do: the list, reminders, widget and calendar blocks use this.
    var plans: [Plan] { let d = doneIDs; return allPlans.filter { !d.contains($0.id) } }

    /// Developer reset: back to a first launch. Clears settings, the imported calendar, saved feed links, widget data and pending reminders.
    func resetAllData() {
        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
        UserDefaults(suiteName: WidgetBridge.group)?.removePersistentDomain(forName: WidgetBridge.group)
        Feed.setLinks([])
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        raw = ""; bufferDays = 2; dayStart = 9; dayEnd = 22; maxPerDay = 4
        overridesJSON = "{}"; dismissedJSON = "{}"; autoSync = false; syncStatus = ""; avoidCalendar = false
        coursesJSON = "{}"; outcomesJSON = "[]"; feedStatus = ""; selectedDay = nil; seenHelp = false; reminderCardClosed = false
    }

    /// Free: done right away. Pro: ask how long it took, so estimates can learn.
    func markDone(_ p: Plan) {
        if pro.isPro { finishing = p } else { complete(p.id) }
    }
    /// Shows the check for a moment, then moves the task to the done list.
    func complete(_ id: String) {
        guard completing.insert(id).inserted else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { dismissed[id] = "done"; completing.remove(id) }
        }
    }
    var dismissedItems: [(Assignment, String)] {
        let gone = dismissed
        return ICS.parse(raw).assignments.filter { gone[$0.id] != nil && $0.due > .now }
            .sorted { $0.due < $1.due }.map { ($0, gone[$0.id]!) }
    }

    /// Reads the user's calendar events when "avoid my calendar" is on, so plans route around them.
    func refreshCalendar() async {
        guard avoidCalendar, pro.isPro else { calendarBusy = []; calendarStatus = ""; return }
        if let b = await CalendarSync.busy() {
            calendarBusy = b
            calendarStatus = "Working around \(b.count) event\(b.count == 1 ? "" : "s") from your other calendars over the next 60 days."
        } else {
            calendarBusy = []; avoidCalendar = false
            calendarStatus = "Calendar access is off. You can turn it on in Settings > Privacy & Security > Calendars."
        }
    }

    /// Downloads a pasted link and saves it only if it works. Returns what went wrong, or nil.
    func connect(_ link: String) async -> String? {
        let t = link.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let text = try await Feed.fetch(t)
            let status = Feed.setLinks(pro.isPro ? Feed.links().filter { $0 != t } + [t] : [t])
            guard status == errSecSuccess else { return "Couldn't save the link to the Keychain (error \(status))." }
            raw = text
            feedStatus = "Updated \(Date.now.formatted(date: .omitted, time: .shortened))"
            return nil
        } catch { return error.localizedDescription }
    }

    func turnOnReminders() async {
        await Notifier.ask()
        reminders = await Notifier.status()
        await Notifier.schedule(Reminders.build(plans))
    }

    /// Re-downloads the saved feed, if any. A failed refresh keeps the last good data.
    func refreshFeed() async {
        let all = Feed.links()
        guard !all.isEmpty else { feedStatus = ""; return }
        let links = pro.isPro ? all : Array(all.prefix(Feed.freeLimit))
        do {
            raw = try await Feed.fetchAll(links)
            feedStatus = "Updated \(Date.now.formatted(date: .omitted, time: .shortened))"
        } catch { feedStatus = "Refresh failed: \(error.localizedDescription)" }
    }

    var body: some View {
        NavigationStack {
            let all = plans
            let ps = selectedDay.map { d in all.filter { p in p.sessions.contains { Calendar.current.isDate($0.start, inSameDayAs: d) } } } ?? all
            layout(all, ps)
            .background(Theme.paper)
            #if os(macOS)
            .frame(minWidth: 460, minHeight: 560)
            #endif
            .tint(Theme.slate)
            .task(id: scenePhase) { if scenePhase == .active { reminders = await Notifier.status(); await refreshFeed() } }
            .sensoryFeedback(.success, trigger: completing) { old, new in new.count > old.count }
            .sensoryFeedback(.selection, trigger: selectedDay)
            .task(id: "\(scenePhase)-\(avoidCalendar)-\(pro.isPro)") { if scenePhase == .active { await refreshCalendar() } }
            .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in Task { await refreshCalendar() } }
            .task(id: "\(raw.hashValue)-\(bufferDays)-\(dayStart)-\(dayEnd)-\(maxPerDay)-\(overridesJSON)-\(dismissedJSON)-\(autoSync)-\(calendarBusy.hashValue)-\(pro.isPro)-\(coursesJSON)-\(outcomesJSON)") {
                let ps = plans
                WidgetBridge.publish(ps, pro: pro.isPro)
                await Notifier.schedule(Reminders.build(ps))
                if autoSync && pro.isPro { syncStatus = await CalendarSync.run(ps) }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                        .labelStyle(.iconOnly).foregroundStyle(Theme.ink)
                }
            }
            .sheet(isPresented: $showHelp) { HelpView() }
            .onAppear { if !seenHelp { seenHelp = true; showHelp = true } }
            .sheet(item: $finishing) { p in
                FinishView(plan: p) { actual in
                    if let actual {
                        let info = Planner.estimateInfo(p.assignment.title)
                        outcomes = Array((outcomes + [Outcome(key: info.key, base: info.hours, actual: actual)]).suffix(200))
                    }
                    complete(p.id)
                }
            }
            .sheet(item: $editing) { p in
                EditView(plan: p, overrides: Binding(get: { overrides }, set: { overrides = $0 }))
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [UTType(filenameExtension: "ics") ?? .calendarEvent]) { result in
                do {
                    let url = try result.get()
                    guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
                    defer { url.stopAccessingSecurityScopedResource() }
                    raw = try String(contentsOf: url, encoding: .utf8)
                } catch { self.error = error.localizedDescription }
            }
            .alert("Import failed", isPresented: Binding(get: { error != nil }, set: { _ in error = nil })) { } message: { Text(error ?? "") }
        }
        .accessibilityHidden(showSettings)
        .overlay { settingsMenu }
    }

    /// Slides in from the right over the whole screen. Closes with the back arrow or a swipe to the right.
    private var settingsMenu: some View {
        ZStack {
            if showSettings {
                SettingsView(dayStart: $dayStart, dayEnd: $dayEnd, maxPerDay: $maxPerDay, autoSync: $autoSync, avoidCalendar: $avoidCalendar, calendarStatus: calendarStatus, syncStatus: $syncStatus, feedStatus: $feedStatus, onFeedChange: refreshFeed, onImport: { showSettings = false; picking = true }, onSample: { raw = SampleData.ics(); showSettings = false }, onResetAll: { resetAllData(); showSettings = false }, onHelp: { showHelp = true }, onClose: { showSettings = false },
                             courses: Binding(get: { courses }, set: { courses = $0 }), courseNames: courseNames,
                             onResetLearning: { outcomes = [] }, plans: plans, bufferDays: $bufferDays, reminders: reminders, onReminders: turnOnReminders, onConnect: connect)
                    .accessibilityAction(.escape) { showSettings = false }
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
            }
        }
        .animation(.snappy(duration: 0.3), value: showSettings)
    }


    /// Wide windows (Mac, iPad landscape) get a sidebar of controls and charts beside the task list; narrow ones stack.
    private func layout(_ all: [Plan], _ ps: [Plan]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                ScrollView {
                    header(all, wide: true).padding(28).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 330)
                Theme.hairline.frame(width: 1)
                taskList { rows(ps) }
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                    .background(Theme.paper)
            }
            .frame(minWidth: 720)
            taskList {
                header(all, wide: false).padding(.top, 4).padding(.bottom, 12)
                    .listRowSeparator(.hidden).listRowBackground(Color.clear).listRowInsets(rowInsets)
                rows(ps)
            }
        }
    }

    private func taskList<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        List { content() }.listStyle(.plain).scrollContentBackground(.hidden).background(Theme.paper)
    }

    @ViewBuilder private func header(_ all: [Plan], wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Date.now.formatted(.dateTime.weekday(.wide).month().day())).font(.footnote).foregroundStyle(Theme.muted)
                        if let next = all.first {
                            Button { editing = next } label: { NextUp(plan: next) }.buttonStyle(PressStyle())
                        } else {
                            Text(raw.isEmpty ? "Startby" : allPlans.isEmpty ? "Nothing due yet" : "Nothing left to start").display(.largeTitle).foregroundStyle(Theme.ink)
                        }
                    }
                    if reminders == .notDetermined && !reminderCardClosed && !all.isEmpty { reminderCard }
                    if !allPlans.isEmpty { WeekChart(load: Planner.dailyLoad(allPlans, done: doneIDs), selected: $selectedDay) }
                    if allPlans.isEmpty { emptyState } else { DayInfo(day: selectedDay ?? (wide ? Calendar.current.startOfDay(for: .now) : nil), plans: allPlans, done: doneIDs, canClear: selectedDay != nil, onClear: { selectedDay = nil }) }
                }
    }

    @ViewBuilder private func rows(_ ps: [Plan]) -> some View {
                ForEach(Array(ps.enumerated()), id: \.element.id) { i, p in
                    PlanRow(plan: p, edited: overrides[p.id] != nil, done: completing.contains(p.id), onDone: { markDone(p) })
                        .contentShape(Rectangle())
                        .onTapGesture { editing = p }
                        .swipeActions(edge: .trailing) {
                            Button("Done", systemImage: "checkmark") { markDone(p) }.tint(.green)
                            Button("Hide", systemImage: "eye.slash") { dismissed[p.id] = "hidden" }.tint(.gray)
                        }
                        .contextMenu {
                            Button("Edit", systemImage: "pencil") { editing = p }
                            Button("Mark done", systemImage: "checkmark") { markDone(p) }
                            Button("Hide", systemImage: "eye.slash") { dismissed[p.id] = "hidden" }
                        }
                        .overlay(alignment: .top) {
                            // Thicker line where the start day changes, so each day's work reads as a group.
                            let newDay = i > 0 && ps[i - 1].start.map { a in p.start.map { !Calendar.current.isDate(a, inSameDayAs: $0) } ?? true } ?? true
                            Theme.hairline.frame(height: newDay ? 2 : 0.5)
                        }
                        .listRowSeparator(.hidden).listRowBackground(Color.clear).listRowInsets(rowInsets)
                }

                if !dismissedItems.isEmpty {
                    Text("Done and hidden · \(dismissedItems.count)").font(.footnote).foregroundStyle(Theme.muted)
                        .padding(.top, 20).listRowSeparator(.hidden).listRowBackground(Color.clear).listRowInsets(rowInsets)
                    ForEach(dismissedItems, id: \.0.id) { a, why in
                        Label(a.title, systemImage: why == "done" ? "checkmark.circle" : "eye.slash")
                            .foregroundStyle(Theme.muted).padding(.vertical, 10)
                            .swipeActions(edge: .trailing) {
                                Button("Restore", systemImage: "arrow.uturn.backward") { dismissed[a.id] = nil }.tint(Theme.slate)
                            }
                            .contextMenu { Button("Restore", systemImage: "arrow.uturn.backward") { dismissed[a.id] = nil } }
                            .listRowSeparator(.hidden).listRowBackground(Color.clear).listRowInsets(rowInsets)
                    }
                }
    }

    private let rowInsets = EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)

    private var reminderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Want a reminder when it's time to start?").font(.headline).foregroundStyle(Theme.ink)
            HStack(spacing: 20) {
                Button("Remind me") { Task { await turnOnReminders() } }.fontWeight(.semibold)
                Button("Not now") { reminderCardClosed = true }.foregroundStyle(Theme.muted)
            }
            .font(.subheadline).buttonStyle(.borderless).padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(Theme.chip, in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private var emptyState: some View {
        if raw.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("Start your first plan").font(.headline).foregroundStyle(Theme.ink)
                VStack(spacing: 0) {
                    LinkField(onConnect: connect)
                    RowDivider()
                    ActionRow(title: "Import a .ics file") { picking = true }
                    #if DEBUG
                    RowDivider()
                    ActionRow(title: "Try sample data") { raw = SampleData.ics() }
                    #endif
                }
                .buttonStyle(.borderless).background(Theme.chip, in: RoundedRectangle(cornerRadius: 16))
                Text("In a browser: Canvas > Calendar > Calendar Feed")
                    .font(.footnote).foregroundStyle(Theme.muted)
                if !feedStatus.isEmpty { Text(feedStatus).font(.footnote).foregroundStyle(Theme.warn) }
            }
            .padding(.top, 10)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("New assignments will show up here.")
                    .font(.subheadline).foregroundStyle(Theme.muted)
                if !feedStatus.isEmpty { Text(feedStatus).font(.footnote).foregroundStyle(Theme.muted) }
            }
            .padding(.top, 10)
        }
    }

}

struct HelpView: View {
    @AppStorage("bufferDays") private var bufferDays = 2.0

    var body: some View {
        SheetScaffold(title: "How it works") {
            card(bufferDays == 0 ? "Finish by the due date" : "Finish \(Int(bufferDays)) day\(bufferDays == 1 ? "" : "s") early") { MarginPicture(days: bufferDays) }
            card("Read the bars") {
                HStack(spacing: 24) {
                    bar(Theme.slate, "Planned"); bar(Theme.done, "Done"); bar(Theme.warn, "Won't fit")
                }
            }
            card("Tap to edit, swipe to finish") { swipe }
            Text("Hours are estimates. Not affiliated with Canvas or Instructure.").font(.footnote).foregroundStyle(Theme.muted)
        }
        .presentationDetents([.large])
    }

    private func card<C: View>(_ title: String, @ViewBuilder _ picture: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.headline).foregroundStyle(Theme.ink)
            picture().dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).background(Theme.chip, in: RoundedRectangle(cornerRadius: 16))
    }

    private func bar(_ c: Color, _ label: String) -> some View {
        VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 4).fill(c).frame(width: 44, height: 52)
            Text(label).font(.footnote).foregroundStyle(Theme.ink)
        }
        .frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }

    private var swipe: some View {
        HStack(alignment: .top, spacing: 6) {
            HStack(spacing: 10) {
                Circle().strokeBorder(Theme.slate, lineWidth: 1.5).frame(width: 20, height: 20)
                Text("Quiz 3").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                Spacer(minLength: 0)
                Image(systemName: "arrow.left").font(.subheadline).foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 12).frame(height: 48).background(Theme.paper, in: RoundedRectangle(cornerRadius: 8))
            action("checkmark", Theme.done, "Done")
            action("eye.slash", Theme.muted, "Hide")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tap a task to edit it. Swipe it left to mark it done or hide it.")
    }

    private func action(_ icon: String, _ c: Color, _ label: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.body.weight(.semibold)).foregroundStyle(Theme.paper)
                .frame(width: 56, height: 48).background(c, in: RoundedRectangle(cornerRadius: 8))
            Text(label).font(.footnote).foregroundStyle(Theme.ink)
        }
    }
}

/// Work, then the days kept spare, then the due date. The spare part grows with `days`.
struct MarginPicture: View {
    let days: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            part("Work") {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 4).fill(Theme.slate)
                    RoundedRectangle(cornerRadius: 4).fill(Theme.slate)
                }
                .frame(width: 80)
            }
            if days > 0 {
                part("Spare") {
                    RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.muted, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .overlay { Text("\(Int(days)) day\(days == 1 ? "" : "s")").font(.caption).foregroundStyle(Theme.ink).lineLimit(1).minimumScaleFactor(0.7).padding(.horizontal, 4) }
                        .frame(width: 52 + min(days, 14) * 7)
                }
            }
            part("Due") { Image(systemName: "flag.fill").font(.title2).foregroundStyle(Theme.warn) }
            Spacer(minLength: 0)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: days)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(days == 0 ? "Work ends by the due date" : "Work ends \(Int(days)) day\(days == 1 ? "" : "s") before the due date")
    }

    private func part<C: View>(_ label: String, @ViewBuilder _ shape: () -> C) -> some View {
        VStack(spacing: 6) {
            shape().frame(height: 36)
            Text(label).font(.footnote).foregroundStyle(Theme.ink)
        }
    }
}

/// Shared look for the Settings and Edit sheets: paper background, bold title, rounded chip-colored groups.
struct SheetScaffold<Content: View>: View {
    let title: String
    var subtitle: String?
    var onBack: (() -> Void)? = nil
    var onInfo: (() -> Void)? = nil
    var showsDone = true
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: onInfo != nil ? .center : .top) {
                    if let onBack {
                        Button(action: onBack) {
                            Image(systemName: "chevron.left").font(.title3.weight(.semibold)).foregroundStyle(Theme.slate)
                                .frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("Close settings")
                        Spacer()
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).display(.title).foregroundStyle(Theme.ink)
                        if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(Theme.muted) }
                    }
                    Spacer()
                    if let onInfo {
                        Button(action: onInfo) {
                            Image(systemName: "info.circle").font(.title3).foregroundStyle(Theme.slate)
                                .frame(minWidth: 44, minHeight: 44, alignment: .trailing).contentShape(Rectangle())
                        }
                            .buttonStyle(.plain).accessibilityLabel("How it works")
                            .padding(.trailing, showsDone ? 10 : 0)
                    }
                    if showsDone {
                        Button("Done") { dismiss() }.font(.system(.subheadline, weight: .semibold)).foregroundStyle(Theme.slate)
                    }
                }
                content
            }
            .padding(20)
        }
        .scrollDismissesKeyboard(.interactively)
        #if os(macOS)
        .frame(minWidth: showsDone ? 500 : nil, minHeight: 560)
        #endif
        .background(Theme.paper).presentationBackground(Theme.paper).tint(Theme.slate)
    }
}

struct SheetSection<Content: View>: View {
    var title: String?
    var footer: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { Text(title).font(.footnote).foregroundStyle(Theme.muted) }
            VStack(spacing: 0) { content }.background(Theme.chip, in: RoundedRectangle(cornerRadius: 16))
            if let footer { Text(footer).font(.footnote).foregroundStyle(Theme.muted) }
        }
    }
}

/// Paste box for a Canvas link, with a send button. Checks the link before accepting it.
struct LinkField: View {
    let onConnect: (String) async -> String?
    @State private var link = ""
    @State private var problem: String?
    @State private var working = false
    private var empty: Bool { link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submit() {
        guard !empty, !working else { return }
        working = true; problem = nil
        Task { problem = await onConnect(link); working = false; if problem == nil { link = "" } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("Canvas calendar feed link", text: $link, prompt: Text("Paste Canvas calendar feed link").foregroundStyle(Theme.muted))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never)
                    #endif
                    .font(.callout).submitLabel(.go).onSubmit(submit)
                if working { ProgressView() } else {
                    Button(action: submit) {
                        Image(systemName: "arrow.right.circle.fill").font(.title2).foregroundStyle(Theme.slate).opacity(empty ? 0.35 : 1)
                    }
                    .buttonStyle(PressStyle()).disabled(empty).accessibilityLabel("Save link")
                }
            }
            if let problem { Text(problem).font(.footnote).foregroundStyle(Theme.warn) }
        }
        .padding(16)
    }
}

/// The task to start next, and when. The first thing on the main screen.
struct NextUp: View {
    let plan: Plan
    private var now: Bool { plan.start.map { $0 <= .now.addingTimeInterval(60) } ?? false }
    private var when: String {
        guard let s = plan.sessions.first else { return "ASAP. There's no free time left before it's due." }
        let cal = Calendar.current, time = s.start.formatted(.dateTime.hour().minute())
        if now { return "Start now, until \(s.end.formatted(.dateTime.hour().minute()))" }
        if cal.isDateInToday(s.start) { return "Start by \(time) today" }
        if cal.isDateInTomorrow(s.start) { return "Start by \(time) tomorrow" }
        return "Start by " + s.start.formatted(.dateTime.weekday(.wide).hour().minute())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(plan.assignment.title).display(.largeTitle).foregroundStyle(Theme.ink).lineLimit(2).minimumScaleFactor(0.7)
            Text(when).font(.title3.weight(.semibold)).foregroundStyle(plan.sessions.isEmpty ? Theme.warn : Theme.slate)
        }
        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

struct RowDivider: View {
    var body: some View { Theme.hairline.frame(height: 0.5).padding(.leading, 16) }
}

/// "9 AM" or "9:30 AM" (or 24-hour), using the phone's clock setting, for hours since midnight.
func timeLabel(_ h: Double) -> String {
    let m = Int((h * 60).rounded())
    let d = Calendar.current.date(bySettingHour: (m / 60) % 24, minute: m % 60, second: 0, of: .now)!
    return m % 60 == 0 ? d.formatted(.dateTime.hour()) : d.formatted(.dateTime.hour().minute())
}

struct StepRow: View {
    let label: String
    let value: String
    let minus: () -> Void
    let plus: () -> Void

    private func round(_ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(.footnote, weight: .bold)).foregroundStyle(Theme.ink)
                .frame(width: 30, height: 30).background(Theme.paper, in: Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(symbol == "minus" ? "Decrease \(label)" : "Increase \(label)")
    }

    var body: some View {
        HStack {
            Text(label).font(.callout).foregroundStyle(Theme.ink)
            Spacer()
            HStack(spacing: 6) {
                round("minus", minus)
                Text(value).font(.system(.subheadline, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.ink).frame(minWidth: 54)
                round("plus", plus)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

struct ActionRow: View {
    let title: String
    var color: Color = Theme.slate
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.callout).foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Opens a web page in the browser.
struct LinkRow: View {
    let title: String
    let url: String
    var body: some View {
        Link(destination: URL(string: url)!) {
            HStack {
                Text(title).font(.callout)
                Spacer()
                Image(systemName: "arrow.up.right").font(.system(.footnote, weight: .semibold)).accessibilityHidden(true)
            }
            .foregroundStyle(Theme.slate).padding(16).contentShape(Rectangle())
        }
    }
}

struct ProTag: View {
    var body: some View {
        Text("Pro").font(.system(.caption, weight: .bold)).foregroundStyle(Theme.slate)
            .padding(.horizontal, 6).padding(.vertical, 2).background(Theme.slate.opacity(0.15), in: Capsule())
    }
}

struct SettingsView: View {
    @Binding var dayStart: Double
    @Binding var dayEnd: Double
    @Binding var maxPerDay: Double
    @Binding var autoSync: Bool
    @Binding var avoidCalendar: Bool
    let calendarStatus: String
    @Binding var syncStatus: String
    @Binding var feedStatus: String
    let onFeedChange: () async -> Void
    let onImport: () -> Void
    let onSample: () -> Void
    let onResetAll: () -> Void
    let onHelp: () -> Void
    let onClose: () -> Void
    @Binding var courses: [String: CourseSetting]
    let courseNames: [String]
    let onResetLearning: () -> Void
    let plans: [Plan]
    @Binding var bufferDays: Double   // the default safety margin; a course can override it
    let reminders: UNAuthorizationStatus?
    let onReminders: () async -> Void
    let onConnect: (String) async -> String?
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var pro: Pro
    @State private var links = Feed.links()
    @State private var newLink = ""
    @State private var confirmReset = false
    @State private var paywallPerk: Perk?
    @State private var path: [Page] = []
    @ScaledMetric(relativeTo: .callout) private var iconWidth = 24.0

    enum Page: String, CaseIterable {
        case start = "Get started", hours = "Study hours", calendar = "Calendar and reminders", individual = "Course settings"
        case learning = "Learning", about = "About", debug = "Debug"

        var icon: String {
            switch self {
            case .start: "link"
            case .hours: "clock"
            case .calendar: "calendar"
            case .individual: "slider.horizontal.3"
            case .learning: "chart.line.uptrend.xyaxis"
            case .about: "info"
            case .debug: "hammer"
            }
        }
    }

    private var pages: [Page] {
        Page.allCases.filter {
            switch $0 {
            case .start: return links.isEmpty
            case .individual, .learning: return pro.isPro
            case .debug:
                #if DEBUG
                return true
                #else
                return false
                #endif
            default: return true
            }
        }
    }

    /// A Pro toggle: turning it on without Pro opens the paywall instead.
    private func gated(_ b: Binding<Bool>, _ perk: Perk) -> Binding<Bool> {
        Binding(get: { b.wrappedValue && pro.isPro },
                set: { on in if on && !pro.isPro { paywallPerk = perk } else { b.wrappedValue = on } })
    }

    /// A time-of-day picker (hours and minutes, in the phone's 12 or 24 hour format) backed by hours since midnight.
    private func timeBinding(_ h: Binding<Double>, isEnd: Bool) -> Binding<Date> {
        Binding(
            get: {
                let m = Int((h.wrappedValue * 60).rounded())
                return Calendar.current.date(bySettingHour: (m / 60) % 24, minute: m % 60, second: 0, of: .now)!
            },
            set: { d in
                let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                var v = Double(c.hour ?? 0) + Double(c.minute ?? 0) / 60
                if isEnd && v == 0 { v = 24 }                        // midnight as an end time means the end of the day
                h.wrappedValue = isEnd ? max(dayStart + 1, v) : min(dayEnd - 1, v)   // keep at least an hour of window
            })
    }

    private func timeRow(_ label: String, _ h: Binding<Double>, isEnd: Bool) -> some View {
        HStack {
            Text(label).font(.callout).foregroundStyle(Theme.ink)
            Spacer()
            DatePicker(label, selection: timeBinding(h, isEnd: isEnd), displayedComponents: .hourAndMinute).labelsHidden()
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    /// Saves a pasted feed link and downloads it. Returns false if it was empty, needs Pro, or couldn't be saved.
    private func addLink(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if links.count >= Feed.freeLimit && !pro.isPro { paywallPerk = .feeds; return false }
        links.append(t)
        let status = Feed.setLinks(links)
        if status == errSecSuccess { Task { await onFeedChange() }; return true }
        links.removeLast(); feedStatus = "Couldn't save the link to the Keychain (error \(status))."
        return false
    }

    private func toggleRow(_ title: String, _ b: Binding<Bool>) -> some View {
        Toggle(isOn: b) {
            HStack(spacing: 8) { Text(title); if !pro.isPro { ProTag() } }
        }
        .font(.callout).tint(Theme.slate).padding(.horizontal, 16).padding(.vertical, 10)
    }

    var body: some View {
        NavigationStack(path: $path) {
            SheetScaffold(title: "Settings", onBack: onClose, onInfo: onHelp, showsDone: false) {
                SheetSection {
                    ForEach(pages, id: \.self) { page in
                        if page != pages.first { RowDivider() }
                        NavigationLink(value: page) {
                            HStack(spacing: 12) {
                                Image(systemName: page.icon).foregroundStyle(Theme.slate).frame(width: iconWidth).accessibilityHidden(true)
                                Text(page.rawValue).foregroundStyle(Theme.ink).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.system(.footnote, weight: .semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true)
                            }
                            .font(.callout).padding(16).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded {
                if $0.translation.width > 80, abs($0.translation.height) < 60 { onClose() }
            })
            .navigationTitle("Settings")   // names the back button
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .navigationDestination(for: Page.self) { page in
                SheetScaffold(title: page.rawValue, showsDone: false) { content(page) }
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
            }
        }
        .confirmationDialog("Reset all data?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset", role: .destructive, action: onResetAll)
        } message: {
            Text("This clears your imported calendar, saved links, settings and widget data, like a fresh install.")
        }
        .sheet(item: $paywallPerk) { PaywallView(plans: plans, lead: $0).environmentObject(pro) }
    }

    @ViewBuilder private func content(_ page: Page) -> some View {
        switch page {
        case .start:
            SheetSection(footer: feedStatus.isEmpty ? nil : feedStatus) {
                LinkField { link in
                    let problem = await onConnect(link)
                    links = Feed.links()
                    if problem == nil { path = [] }
                    return problem
                }
                RowDivider()
                ActionRow(title: "Import a .ics file", action: onImport)
            }
        case .hours:
            SheetSection {
                timeRow("Start", $dayStart, isEnd: false)
                RowDivider()
                timeRow("End", $dayEnd, isEnd: true)
                RowDivider()
                StepRow(label: "Most hours per task, per day", value: "\(Int(maxPerDay)) h",
                        minus: { maxPerDay = max(1, maxPerDay - 1) }, plus: { maxPerDay = min(12, maxPerDay + 1) })
                RowDivider()
                StepRow(label: "Finish early by", value: bufferDays == 0 ? "None" : "\(Int(bufferDays)) day\(bufferDays == 1 ? "" : "s")",
                        minus: { bufferDays = max(0, bufferDays - 1) }, plus: { bufferDays = min(14, bufferDays + 1) })
            }
        case .calendar:
            SheetSection(footer: calendarFooter) {
                if reminders == .denied, let url = CalendarSync.settingsURL {
                    ActionRow(title: "Turn on reminders in iPhone Settings") { openURL(url) }
                } else if reminders == .notDetermined {
                    ActionRow(title: "Turn on reminders") { Task { await onReminders() } }
                } else {
                    HStack { Text("Reminders").foregroundStyle(Theme.ink); Spacer(); Text("On").foregroundStyle(Theme.muted) }.font(.callout).padding(16)
                }
                RowDivider()
                toggleRow("Avoid my calendar events", gated($avoidCalendar, .around))
                RowDivider()
                toggleRow("Add study blocks to calendar", gated($autoSync, .blocks))
                RowDivider()
                ActionRow(title: "Sync now") {
                    if pro.isPro { Task { syncStatus = await CalendarSync.run(plans) } } else { paywallPerk = .blocks }
                }
            }
            SheetSection(title: "Calendar feeds", 
                         footer: (feedStatus.isEmpty ? "" : feedStatus + "\n") + "Keep this link private. Not affiliated with Canvas or Instructure.") {
                ForEach(Array(links.enumerated()), id: \.offset) { i, l in
                    HStack {
                        Image(systemName: "link").foregroundStyle(Theme.slate)
                        Text(Feed.label(l)).font(.callout).foregroundStyle(Theme.ink)
                        Spacer()
                        Button { links.remove(at: i); Feed.setLinks(links); Task { await onFeedChange() } } label: {
                            Image(systemName: "xmark.circle").foregroundStyle(Theme.warn)
                        }.buttonStyle(.plain).accessibilityLabel("Remove feed")
                    }
                    .padding(16)
                    RowDivider()
                }
                TextField(links.isEmpty ? "Paste Canvas calendar feed link" : "Add another feed link", text: $newLink)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never)
                    #endif
                    .font(.callout).padding(16)
                RowDivider()
                ActionRow(title: links.isEmpty ? "Save and refresh" : "Add feed") {
                    if addLink(newLink) { newLink = "" }
                }
            }
        case .individual:
            SheetSection(footer: courseNames.isEmpty ? "Courses appear after you import a feed." : nil) {
                    ForEach(Array(courseNames.enumerated()), id: \.element) { i, c in
                        if i > 0 { RowDivider() }
                        VStack(alignment: .leading, spacing: 0) {
                            Text(c).font(.system(.footnote, weight: .semibold)).foregroundStyle(Theme.muted).padding(.horizontal, 16).padding(.top, 12)
                            StepRow(label: "Estimates", value: "×\((courses[c]?.hoursScale ?? 1).formatted())",
                                    minus: { courses[c, default: CourseSetting()].hoursScale = max(0.5, (courses[c]?.hoursScale ?? 1) - 0.25) },
                                    plus: { courses[c, default: CourseSetting()].hoursScale = min(3, (courses[c]?.hoursScale ?? 1) + 0.25) })
                            StepRow(label: "Finish early by", value: courses[c]?.bufferDays.map { "\(Int($0)) d" } ?? "Default",
                                    minus: { courses[c, default: CourseSetting()].bufferDays = max(0, (courses[c]?.bufferDays ?? bufferDays) - 1) },
                                    plus: { courses[c, default: CourseSetting()].bufferDays = min(14, (courses[c]?.bufferDays ?? bufferDays) + 1) })
                        }
                    }
                }
        case .learning:
            SheetSection {
                    ActionRow(title: "Clear memory", color: Theme.warn, action: onResetLearning)
                }
        case .about:
            SheetSection {
                LinkRow(title: "Privacy policy", url: "https://cadentate.github.io/College-Assignment-Tracker/privacy-policy")
                RowDivider()
                LinkRow(title: "Support", url: "https://cadentate.github.io/College-Assignment-Tracker/support")
            }
        case .debug:
            #if DEBUG
            SheetSection {
                ActionRow(title: "Try sample data", action: onSample)
                RowDivider()
                ActionRow(title: "Reset all data (new user)", color: Theme.warn) { confirmReset = true }
                if pro.isPro {
                    RowDivider()
                    ActionRow(title: "Debug: switch Pro off", color: Theme.warn) { pro.debugToggle() }
                }
            }
            #endif
        }
    }

    private var calendarFooter: String {
        let notes = [calendarStatus, syncStatus].filter { !$0.isEmpty }
        return notes.isEmpty
            ? "Study blocks go in their own calendar."
            : notes.joined(separator: " ")
    }

    private func hour(_ h: Double) -> String { timeLabel(h) }
}

/// Pro: asked when a task is marked done, so estimates can learn.
struct FinishView: View {
    let plan: Plan
    let onFinish: (Double?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var actual: Double

    init(plan: Plan, onFinish: @escaping (Double?) -> Void) {
        self.plan = plan; self.onFinish = onFinish
        _actual = State(initialValue: plan.hours)
    }

    var body: some View {
        SheetScaffold(title: "Nice work", subtitle: plan.assignment.title) {
            SheetSection(title: "How long did it take?") {
                StepRow(label: plan.kind == .study ? "Time studying" : "Time working", value: "\(actual.formatted()) h",
                        minus: { actual = max(0.5, actual - 0.5) }, plus: { actual = min(60, actual + 0.5) })
                RowDivider()
                ActionRow(title: "Save and mark done") { onFinish(actual); dismiss() }
                RowDivider()
                ActionRow(title: "Skip", color: Theme.muted) { onFinish(nil); dismiss() }
            }
        }
        .presentationDetents([.medium])
    }
}

struct EditView: View {
    let plan: Plan
    @Binding var overrides: [String: Override]
    @Environment(\.dismiss) private var dismiss
    // `plan` is a snapshot from when the sheet opened; live values come from the override.
    var hours: Double { overrides[plan.id]?.hours ?? plan.hours }
    var buffer: Double { overrides[plan.id]?.bufferDays ?? plan.bufferDays }
    var kind: TaskKind { overrides[plan.id]?.kind ?? plan.kind }

    var body: some View {
        SheetScaffold(title: plan.assignment.title, subtitle: plan.assignment.course) {
            SheetSection(title: "Type") {
                Picker("Type", selection: Binding(get: { kind }, set: { overrides[plan.id, default: Override()].kind = $0 })) {
                    Text("Assignment").tag(TaskKind.complete)
                    Text("Study").tag(TaskKind.study)
                }
                .pickerStyle(.segmented).padding(10)
            }
            SheetSection(title: "Plan") {
                MarginPicture(days: buffer).padding(16)
                RowDivider()
                StepRow(label: kind == .study ? "Study time" : "Work needed", value: "\(hours.formatted()) h",
                        minus: { overrides[plan.id, default: Override()].hours = max(0.5, hours - 0.5) },
                        plus: { overrides[plan.id, default: Override()].hours = min(60, hours + 0.5) })
                RowDivider()
                StepRow(label: "Finish early by", value: "\(Int(buffer)) day\(buffer == 1 ? "" : "s")",
                        minus: { overrides[plan.id, default: Override()].bufferDays = max(0, buffer - 1) },
                        plus: { overrides[plan.id, default: Override()].bufferDays = min(14, buffer + 1) })
            }
            if overrides[plan.id] != nil {
                SheetSection(title: "Defaults") {
                    ActionRow(title: "Reset to defaults", color: Theme.warn) { overrides[plan.id] = nil; dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// Planned hours for the next 7 days; terracotta marks days with work that won't fully fit.
struct WeekChart: View {
    let load: [DayLoad]
    @Binding var selected: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func isSelected(_ d: Date) -> Bool { selected.map { Calendar.current.isDate($0, inSameDayAs: d) } ?? false }
    private var maxHours: Double { max(load.map(\.hours).max() ?? 1, 4) }
    private var total: Double { load.reduce(0) { $0 + $1.hours } }
    private var doneTotal: Double { load.reduce(0) { $0 + $1.doneHours } }
    private func num(_ h: Double) -> String { h.formatted(.number.precision(.fractionLength(0...1))) }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Planned hours").foregroundStyle(Theme.muted)
                Spacer()
                Text("\(num(total)) h this week" + (doneTotal > 0 ? " · \(num(doneTotal)) h done" : "")).foregroundStyle(Theme.ink)
            }
            .font(.footnote).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(load) { d in
                    Button { selected = isSelected(d.day) ? nil : d.day } label: {
                    VStack(spacing: 5) {
                        let barHeight = max(4, 78 * d.hours / maxHours)
                        let doneShare = d.hours > 0 ? d.doneHours / d.hours : 0
                        VStack(spacing: 0) {
                            Rectangle().fill(d.short ? Theme.warn : Theme.slate.opacity(d.hours > 0 ? 1 : 0.25))
                            Rectangle().fill(Theme.done).frame(height: barHeight * doneShare)   // finished work, same bar
                        }
                        .frame(height: barHeight).clipShape(RoundedRectangle(cornerRadius: 4))
                        .frame(height: 78, alignment: .bottom)
                        .opacity(selected == nil || isSelected(d.day) ? 1 : 0.35)
                        Text(d.day.formatted(.dateTime.weekday(.narrow)))
                            .font(.system(.caption, weight: Calendar.current.isDateInToday(d.day) ? .bold : .regular))
                            .foregroundStyle(Calendar.current.isDateInToday(d.day) || isSelected(d.day) ? Theme.ink : Theme.muted)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(isSelected(d.day) ? Theme.paper : .clear, in: Capsule())
                    }
                    .frame(maxWidth: .infinity, alignment: .bottom).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(d.day.formatted(.dateTime.weekday(.wide))), \(d.hours.formatted(.number.precision(.fractionLength(0...1)))) hours planned" + (d.doneHours > 0 ? ", \(num(d.doneHours)) done" : ""))
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: load.map { [$0.hours, $0.doneHours] })
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: selected)
        }
        .padding(14).background(Theme.chip, in: RoundedRectangle(cornerRadius: 18))
    }
}

/// What's on for the picked day (or a hint when nothing is picked).
struct DayInfo: View {
    let day: Date?
    let plans: [Plan]
    var done: Set<String> = []
    var canClear = true
    let onClear: () -> Void
    private var cal: Calendar { .current }

    var body: some View {
        if let day {
            let items = Planner.sessions(on: day, in: plans)
            let hours = items.reduce(0) { $0 + $1.session.duration } / 3600
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(cal.isDateInToday(day) ? "Today" : day.formatted(.dateTime.weekday(.wide).month().day()))
                        .font(.system(.body, weight: .semibold)).tracking(-0.3).foregroundStyle(Theme.ink)
                    Spacer()
                    if canClear { Button("Show all", action: onClear).font(.footnote).foregroundStyle(Theme.slate) }
                }
                let doneHours = items.filter { done.contains($0.plan.id) }.reduce(0) { $0 + $1.session.duration } / 3600
                Text(items.isEmpty ? "Nothing planned. A free day." : "\(hours.formatted(.number.precision(.fractionLength(0...1)))) h across \(items.count) session\(items.count == 1 ? "" : "s")" + (doneHours > 0 ? " · \(doneHours.formatted(.number.precision(.fractionLength(0...1)))) h done" : ""))
                    .font(.footnote).foregroundStyle(Theme.muted)
                ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                    let finished = done.contains(it.plan.id)
                    HStack(spacing: 8) {
                        if finished { Image(systemName: "checkmark.circle.fill").font(.caption2).foregroundStyle(Theme.done) }
                        else { Circle().fill(Theme.accent(for: it.plan.assignment.course)).frame(width: 7, height: 7) }
                        Text("\(it.session.start.formatted(.dateTime.hour().minute())) – \(it.session.end.formatted(.dateTime.hour().minute()))")
                            .font(.footnote).monospacedDigit().foregroundStyle(Theme.muted)
                        Text(it.plan.assignment.title).font(.subheadline).foregroundStyle(finished ? Theme.muted : Theme.ink)
                            .strikethrough(finished).lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.hairline, lineWidth: 0.5))
        } else {
            Text("Tap a day to see your daily tasks")
                .font(.footnote).foregroundStyle(Theme.muted)
        }
    }
}

struct PlanRow: View {
    let plan: Plan
    let edited: Bool
    var done = false
    let onDone: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var short: Bool { plan.shortfall > 0 }
    private var tint: Color { short ? Theme.warn : Theme.accent(for: plan.assignment.course) }
    private var cal: Calendar { .current }

    private func num(_ h: Double) -> String { h.formatted(.number.precision(.fractionLength(0...1))) }

    private var dueLabel: String {
        let due = plan.assignment.due
        if cal.isDateInToday(due) { return cal.component(.hour, from: due) >= 17 ? "due tonight" : "due today" }
        if cal.isDateInTomorrow(due) { return "due tomorrow" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: .now), to: due).day ?? 99
        return days < 7 ? "due " + due.formatted(.dateTime.weekday(.abbreviated)) : "due " + due.formatted(.dateTime.month(.abbreviated).day())
    }
    private var progress: Double { plan.hours > 0 ? max(0, min(1, (plan.hours - plan.shortfall) / plan.hours)) : 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Button(action: onDone) {
                    ZStack {
                        Circle().strokeBorder(done ? Theme.done : tint, lineWidth: 1.5)
                        Circle().fill(Theme.done).scaleEffect(done ? 1 : 0.5).opacity(done ? 1 : 0)
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.paper).opacity(done ? 1 : 0)
                    }
                    .frame(width: 22, height: 22).padding(6).contentShape(Rectangle())
                }
                .buttonStyle(PressStyle()).padding(-6).accessibilityLabel("Mark done")
                VStack(alignment: .leading, spacing: 2) {
                    let line = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                    line {
                        Text(plan.assignment.title).font(.system(.body, weight: .semibold)).tracking(-0.3).foregroundStyle(Theme.ink)
                        if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                        Text(dueLabel).font(.footnote).foregroundStyle(short ? Theme.warn : Theme.muted).multilineTextAlignment(.trailing).layoutPriority(1)
                    }
                    if let c = plan.assignment.course { Text(c).font(.footnote).foregroundStyle(Theme.muted) }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                if short {      // only when it can't all fit, so a full bar is never mistaken for finished work
                    Capsule().fill(Theme.hairline).frame(height: 5)
                        .overlay(alignment: .leading) { GeometryReader { g in Capsule().fill(tint).frame(width: g.size.width * progress) } }
                }
                Text(short ? "\(num(plan.hours - plan.shortfall)) of \(num(plan.hours)) h fit · \(num(plan.shortfall)) h short"
                           : "\(num(plan.hours)) h to \(plan.kind.verb)\(edited ? " ✎" : "")")
                    .foregroundStyle(short ? Theme.warn : Theme.muted).font(.footnote)
            }
            .padding(.leading, 34)
            if plan.intoBuffer && !short {
                Text("Cuts into your spare days").font(.footnote).foregroundStyle(Theme.warn).padding(.leading, 34)
            }
            FlowLayout(spacing: 6) {
                if plan.sessions.isEmpty {
                    Text("ASAP").font(.system(.footnote, weight: .semibold)).foregroundStyle(tint)
                        .padding(.horizontal, 9).padding(.vertical, 3).background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                }
                ForEach(plan.sessions, id: \.start) { s in
                    Text("\(s.start.formatted(.dateTime.weekday(.abbreviated).hour().minute())) – \(s.end.formatted(.dateTime.hour().minute()))")
                        .font(.footnote).foregroundStyle(tint)
                        .padding(.horizontal, 9).padding(.vertical, 3).background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(.leading, 34)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 16)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: done)
    }
}
