#if canImport(SwiftUI) && !os(watchOS)
import SwiftUI

/// One accuracy chip, styled the way Handy styles its grade chips (https://github.com/cjpais/Handy, MIT): A is solid, B is filled
/// lightly, C has an outline, D a dashed outline, F no frame. "?" is a language with no published number and a dash is a language
/// the model does not support.
public struct GradeChipView: View {
    public let rating: LanguageRating

    public init(rating: LanguageRating) { self.rating = rating }

    public var body: some View {
        Text(rating.label)
            .font(.system(.footnote, design: .rounded, weight: rating == .untested || rating == .unsupported ? .medium : .bold))
            .foregroundStyle(foreground)
            .frame(minWidth: 26, minHeight: 20)
            .padding(.horizontal, 3)
            .background(RoundedRectangle(cornerRadius: 5).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.secondary, style: stroke))
            .accessibilityLabel(Self.spoken(rating))
    }

    private static var backgroundColor: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    private var grade: AccuracyGrade? { if case .grade(let grade) = rating { grade } else { nil } }

    private var foreground: Color {
        switch grade {
        case .a: Self.backgroundColor
        case nil: Color.secondary
        default: Color.primary
        }
    }

    private var fill: Color {
        switch grade {
        case .a: Color.primary
        case .b: Color.secondary.opacity(0.25)
        default: Color.clear
        }
    }

    private var stroke: StrokeStyle {
        switch grade {
        case .c: StrokeStyle(lineWidth: 1)
        case .d: StrokeStyle(lineWidth: 1, dash: [3, 2])
        default: StrokeStyle(lineWidth: 0)
        }
    }

    static func spoken(_ rating: LanguageRating) -> String {
        switch rating {
        case .grade(let grade): "Grade \(grade.rawValue), \(grade.band)"
        case .untested: "Not tested"
        case .unsupported: "Not supported"
        }
    }
}

/// Four bars, filled up to the speed level. No level means the model has no published speed, which reads "Not rated".
public struct SpeedBarsView: View {
    public let level: SpeedLevel?

    public init(level: SpeedLevel?) { self.level = level }

    public var body: some View {
        Group {
            if let level {
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(1...4, id: \.self) { bar in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(bar <= level.rawValue ? Color.primary.opacity(0.7) : Color.secondary.opacity(0.25))
                            .frame(width: 4, height: CGFloat(3 + bar * 3))
                    }
                }
                .frame(height: 15)
            } else {
                Text("Not rated").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(level.map { "Speed \($0.rawValue) of 4, \($0.band)" } ?? "Speed not rated")
    }
}

/// What a model row shows under its name: a grade per language, or one overall grade when there are more than five, the speed bars and the
/// size. The languages are the ones the user cares about, so a row stays short.
public struct ModelRatingsView: View {
    public let model: SpeechModel
    public let focus: [String]
    /// The size to show: the size on disk once downloaded, the estimate before.
    public let sizeText: String

    public init(model: SpeechModel, focus: [String], sizeText: String) {
        self.model = model
        self.focus = focus
        self.sizeText = sizeText
    }

    /// One grade per language, or one overall grade once the row has more languages than it has room for, as Handy does. Never both.
    public static func showsOverall(focus: [String]) -> Bool { focus.count > RatingFocus.overallThreshold }

    public static func languageName(_ code: String) -> String { Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code }

    public var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if Self.showsOverall(focus: focus) {
                column("All") { GradeChipView(rating: overall) }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("All of \(focus.map(Self.languageName).joined(separator: ", ")), \(GradeChipView.spoken(overall))")
            } else {
                ForEach(focus, id: \.self) { code in
                    column(code.uppercased()) { GradeChipView(rating: model.rating(for: code)) }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(Self.languageName(code)), \(GradeChipView.spoken(model.rating(for: code)))")
                }
            }
            column("Speed") { SpeedBarsView(level: model.speedLevel) }
            column("Size") { Text(sizeText).font(.footnote).monospacedDigit().lineLimit(1).fixedSize() }
        }
    }

    private var overall: LanguageRating {
        guard focus.allSatisfy(model.supports) else { return .unsupported }
        return model.overallGrade(for: focus).map(LanguageRating.grade) ?? .untested
    }

    private func column<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 3) {
            Text(title).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            content()
        }
    }
}

/// The "?" that explains every grade letter and speed level, as Handy's does.
public struct RatingsLegendButton: View {
    @State private var open = false

    public init() {}

    public var body: some View {
        Button { open.toggle() } label: { Image(systemName: "questionmark.circle") }
            .buttonStyle(.borderless)
            .accessibilityLabel("What the grades and speed bars mean")
            .accessibilityIdentifier("ratings-legend")
            .popover(isPresented: $open) { RatingsLegendView().padding(16).frame(minWidth: 280, maxWidth: 360) }
    }
}

public struct RatingsLegendView: View {
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Accuracy").font(.headline)
            Text("Share of words wrong in published tests. Lower is better.").font(.footnote).foregroundStyle(.secondary)
            ForEach(AccuracyGrade.allCases, id: \.self) { grade in
                HStack { GradeChipView(rating: .grade(grade)); Text(grade.band).font(.footnote) }
            }
            HStack { GradeChipView(rating: .untested); Text("No published number for that language").font(.footnote) }
            HStack { GradeChipView(rating: .unsupported); Text("The model does not support it").font(.footnote) }
            Text("Speed").font(.headline).padding(.top, 4)
            Text("Time to turn 30 seconds of speech into text, or to speak one phrase.").font(.footnote).foregroundStyle(.secondary)
            ForEach(SpeedLevel.allCases.reversed(), id: \.self) { level in
                HStack { SpeedBarsView(level: level).frame(width: 30, alignment: .leading); Text(level.band).font(.footnote) }
            }
            HStack { SpeedBarsView(level: nil).frame(width: 60, alignment: .leading); Text("No published speed").font(.footnote) }
        }
        .accessibilityIdentifier("ratings-legend-content")
    }
}

#endif
