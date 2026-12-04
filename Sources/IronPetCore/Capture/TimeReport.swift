import Foundation

/// The `time_report` tool: active time from the ledger, for the agents the user runs and for the weekly review.
extension ScreenMCP {
    static var timeTools: [[String: Any]] {
        [["name": "time_report",
          "description": "Where the user's active time went between since and until, longest first. Time counts while the user used the keyboard or mouse in a window "
              + "within 5 minutes, or while a call, recording or video kept the display awake. Idle time, a locked screen, a pause, excluded apps and private windows "
              + "are not counted. group_by app lists apps, window lists pages and window titles, project applies the user's project rules and files the rest under "
              + "\"No project\". Without screen capture there is nothing to report. Each group has minutes, the number of stretches, and the first and last time. "
              + "Minutes are measured, not estimated.\n\n" + guide,
          "inputSchema": ["type": "object",
                          "properties": ["since": ["type": "string", "description": "Start of the range"], "until": ["type": "string", "description": "End of the range. Default now"],
                                         "group_by": ["type": "string", "enum": ["app", "window", "project"], "description": "Default app"],
                                         "limit": ["type": "integer", "minimum": 1, "maximum": 200, "description": "Most groups returned. Default 50"]],
                          "required": ["since"]]]]
    }

    /// Most groups one report lists. The rest are counted in `more`.
    package static let maxTimeGroups = 50

    package static func timeReport(_ args: [String: Any], since: Date, until: Date, ledger: TimeLedger, rules: [Config.Review.ProjectRule],
                                   calendar: Calendar) -> Result<Any, Failure> {
        let raw = (args["group_by"] as? String) ?? "app"
        guard let groupBy = TimeLedger.GroupBy(rawValue: raw) else { return .failure(Failure(message: "group_by must be app, window or project, not \(raw)")) }
        guard until > since else { return .failure(Failure(message: "until must be after since")) }
        let report = ledger.report(since: since, until: until, groupBy: groupBy, rules: rules)
        let limit = max(1, min((args["limit"] as? Int) ?? maxTimeGroups, 200))
        let rows = report.groups.prefix(limit).map { group -> [String: Any] in
            var row: [String: Any] = ["name": group.name, "minutes": group.minutes, "stretches": group.spanCount,
                                      "first": format(group.first, calendar), "last": format(group.last, calendar)]
            if let app = group.app { row["app"] = app }
            return row
        }
        var result: [String: Any] = ["since": format(since, calendar), "until": format(until, calendar), "group_by": groupBy.rawValue,
                                     "total_minutes": Int((report.totalSeconds / 60).rounded()), "groups": rows]
        if report.groups.count > limit { result["more"] = report.groups.count - limit }
        return .success(result)
    }
}
