import AppKit
import IronPetCore
import SwiftUI

/// The text and numbers of the Time section, kept apart from the views so tests can check them.
enum TimeFormat {
    /// "2 h 05 m", "45 m" and "0 m".
    static func duration(_ minutes: Int) -> String {
        let minutes = max(0, minutes)
        guard minutes >= 60 else { return "\(minutes) m" }
        return String(format: "%d h %02d m", minutes / 60, minutes % 60)
    }

    /// The share of the longest row, 0 to 1, for a bar. Zero when nothing was counted.
    static func fraction(_ minutes: Int, of longest: Int) -> Double {
        guard longest > 0 else { return 0 }
        return min(1, max(0, Double(minutes) / Double(longest)))
    }

    /// "2 h 30 m more than the week before", "the same as the week before", or nil without a week before.
    static func change(current: Int, previous: Int?) -> String? {
        guard let previous else { return nil }
        let difference = current - previous
        if difference == 0 { return "the same as the week before" }
        return "\(duration(abs(difference))) \(difference > 0 ? "more" : "less") than the week before"
    }

    /// "23 to 29 Nov", the Monday to the Sunday of a review's week.
    static func week(starting start: Date, calendar: Calendar = .current) -> String {
        let end = calendar.date(byAdding: .day, value: 6, to: start) ?? start
        let day = Date.FormatStyle(timeZone: calendar.timeZone).day()
        let month = Date.FormatStyle(timeZone: calendar.timeZone).month(.abbreviated)
        return "\(start.formatted(day)) to \(end.formatted(day)) \(end.formatted(month))"
    }

    /// "Friday at 16:00", from the review settings.
    static func schedule(_ review: Config.Review, calendar: Calendar = .current) -> String {
        let name = calendar.weekdaySymbols[min(6, max(0, review.weekday - 1))]
        return "\(name) at \(String(format: "%02d:%02d", review.hour, review.minute))"
    }

    enum Content: Equatable { case captureOff, empty, list }

    static func content(captureEnabled: Bool, today: TimeSummary, week: TimeSummary) -> Content {
        guard captureEnabled else { return .captureOff }
        return today.totalMinutes == 0 && week.totalMinutes == 0 ? .empty : .list
    }

    enum Page: String, CaseIterable, Identifiable {
        case time = "Time", reviews = "Reviews"
        var id: String { rawValue }
    }

    /// The line under an empty Reviews list.
    static func nextReview(_ review: Config.Review, captureEnabled: Bool) -> String {
        if !review.enabled { return "The weekly review is off. Turn it on in Settings under Screen." }
        if !captureEnabled { return "The weekly review needs screen capture. Turn it on in Settings under Screen." }
        return "The next review runs on \(schedule(review))."
    }
}

/// The Time section: where active time went today and this week, and the weekly reviews.
struct TimeSection: View {
    @ObservedObject var review: ReviewAPI
    @ObservedObject private var config = SettingsAPI.live
    var onOpenSettings: () -> Void = {}

    /// `initialPage` and `initialReview` open the section on a page, and a review in full. Previews use them.
    init(review: ReviewAPI, onOpenSettings: @escaping () -> Void = {}, initialPage: TimeFormat.Page = .time, initialReview: String? = nil) {
        self.review = review
        self.onOpenSettings = onOpenSettings
        _page = State(initialValue: initialPage)
        var opened = ListNavigation<String>()
        if let initialReview { opened.open(initialReview) }
        _nav = State(initialValue: opened)
    }

    @State private var page: TimeFormat.Page
    @State private var today = TimeSummary(since: .distantPast, until: .distantPast, totalMinutes: 0, apps: [])
    @State private var week = TimeSummary(since: .distantPast, until: .distantPast, totalMinutes: 0, apps: [])
    @State private var reviews: [WeeklyReviewRecord] = []
    @State private var nav = ListNavigation<String>()
    private let timer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    var body: some View {
        ListScreen(title: IronPetSection.time.title, detailOpen: nav.opened != nil, trailing: {
            Picker("Page", selection: $page) {
                ForEach(TimeFormat.Page.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 150)
            .accessibilityLabel("Time page")
        }) {
            switch page {
            case .time: timePage
            case .reviews: reviewsPage
            }
        }
        .onAppear {
            refresh()
        }
        .onReceive(timer) { _ in refresh() }
        .onReceive(review.changes.objectWillChange) { _ in DispatchQueue.main.async { refresh() } }
        .onChange(of: page) { _ in nav.close() }
    }

    private func refresh() {
        today = review.timeToday()
        week = review.timeThisWeek()
        reviews = review.reviews()
    }

    // MARK: Time

    @ViewBuilder private var timePage: some View {
        switch TimeFormat.content(captureEnabled: review.captureEnabled(), today: today, week: week) {
        case .captureOff:
            VStack(spacing: 6) {
                Image(systemName: "clock").scaledFont(22).foregroundStyle(.tertiary)
                Text("Time needs screen capture").scaledFont(12.5, weight: .medium)
                Text("ironpet counts active time from the windows screen capture reads. Capture is off, so nothing is counted.")
                    .scaledFont(.caption).foregroundStyle(.secondary)
                Button("Open Settings", action: onOpenSettings).controlSize(.small).padding(.top, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            EmptyState(symbol: "clock", title: "No active time yet",
                       detail: "Time counts while you use the keyboard or mouse in a window. Idle time, a locked screen and a pause are left out.")
        case .list:
            ListScroll {
                TimeCard(title: "Today", summary: today)
                TimeCard(title: "This week", summary: week)
                Text("Counted while you type, click or scroll, or while a call or video keeps the screen awake. Excluded apps and private windows are never counted.")
                    .scaledFont(.caption).foregroundStyle(.secondary).padding(.horizontal, 2)
            }
        }
    }

    // MARK: Reviews

    @ViewBuilder private var reviewsPage: some View {
        if let id = nav.opened, let record = reviews.first(where: { $0.id == id }) {
            ReviewDetail(record: record, onBack: { nav.close() })
                .onExitCommand { nav.close() }
        } else if reviews.isEmpty {
            EmptyState(symbol: "calendar.badge.clock", title: "No reviews yet",
                       detail: TimeFormat.nextReview(config.config.review, captureEnabled: review.captureEnabled()))
        } else {
            ListScroll {
                ForEach(reviews) { record in
                    ListRow(title: "Week of \(TimeFormat.week(starting: record.weekStart))",
                            description: [TimeFormat.duration(record.activeMinutes) + " active",
                                          TimeFormat.change(current: record.activeMinutes, previous: record.previousMinutes),
                                          "\(record.routines.count) \(record.routines.count == 1 ? "routine" : "routines")"]
                                .compactMap { $0 }.joined(separator: ", "),
                            emphasized: true, onOpen: { nav.open(record.id) },
                            leading: { ListRowIcon(symbol: "calendar") }, extra: { EmptyView() },
                            trailing: { _ in Image(systemName: "chevron.right").scaledFont(11).foregroundStyle(.tertiary) })
                }
            }
        }
    }
}

/// One range: the total and a bar per app.
private struct TimeCard: View {
    let title: String
    let summary: TimeSummary

    var body: some View {
        CardSection(title: title, trailing: {
            Text(TimeFormat.duration(summary.totalMinutes)).scaledFont(13, weight: .semibold).monospacedDigit()
                .accessibilityLabel("\(title), \(TimeFormat.duration(summary.totalMinutes)) in total")
        }) {
            VStack(alignment: .leading, spacing: 8) {
                if summary.apps.isEmpty {
                    Text("Nothing counted yet.").scaledFont(.caption).foregroundStyle(.secondary)
                }
                let longest = summary.apps.map(\.minutes).max() ?? 0
                ForEach(summary.apps.prefix(8)) { app in
                    TimeBarRow(name: app.name, minutes: app.minutes, fraction: TimeFormat.fraction(app.minutes, of: longest))
                }
                if summary.apps.count > 8 {
                    let rest = summary.apps.dropFirst(8).reduce(0) { $0 + $1.minutes }
                    Text("\(summary.apps.count - 8) more apps, \(TimeFormat.duration(rest))").scaledFont(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct TimeBarRow: View {
    let name: String
    let minutes: Int
    let fraction: Double

    var body: some View {
        HStack(spacing: 10) {
            Text(name).scaledFont(12.5).lineLimit(1).frame(width: 130, alignment: .leading)
            // Drawn by hand: ProgressView is AppKit-backed and does not render in previews.
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(Color.accentColor.opacity(0.75)).frame(width: max(4, proxy.size.width * fraction))
                }
            }
            .frame(height: 6)
            Text(TimeFormat.duration(minutes)).scaledFont(12.5).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 64, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(TimeFormat.duration(minutes))")
    }
}

/// One review in full: the report as posted to the chat, then each routine with what it saw.
struct ReviewDetail: View {
    let record: WeeklyReviewRecord
    let onBack: () -> Void

    var body: some View {
        ListDetailPage(section: "Reviews", onBack: onBack) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Week of \(TimeFormat.week(starting: record.weekStart))").scaledFont(24, weight: .bold)
                Text([TimeFormat.duration(record.activeMinutes) + " active", TimeFormat.change(current: record.activeMinutes, previous: record.previousMinutes)]
                    .compactMap { $0 }.joined(separator: ", "))
                    .scaledFont(12).foregroundStyle(.secondary)
                Text("Posted \(record.postedAt.formatted(date: .abbreviated, time: .shortened))").scaledFont(12).foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardMaterial()
            ForEach(Array(record.routines.enumerated()), id: \.element.id) { index, routine in
                CardSection(title: "\(index + 1). \(routine.title)", trailing: {
                    Text(TimeFormat.duration(routine.minutes)).scaledFont(13, weight: .semibold).monospacedDigit()
                }) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(routine.evidence, id: \.self) { line in
                            Label { Text(line).scaledFont(12.5) } icon: { Image(systemName: "eye").scaledFont(11).foregroundStyle(.secondary) }
                        }
                        if !routine.why.isEmpty { DetailField(label: "Why it is slow", value: routine.why) }
                        if !routine.improvement.isEmpty { DetailField(label: "Try", value: routine.improvement) }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            CardSection(title: "Report as posted") {
                MarkdownView(text: record.report, size: 13).padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
