import IronPetKit
import SwiftUI

/// Compact watchOS approval card for a single pending `RemoteApproval`.
struct WatchApprovalView: View {
    let approval: RemoteApproval
    @ObservedObject var model: WatchApprovalModel
    var agentId: String? = nil

    private var isBusy: Bool {
        model.busyIDs.contains(approval.id)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let agentName = approval.agentName, !agentName.isEmpty {
                    Text(agentName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("watch-approval-agent")
                }

                Label(approval.title, systemImage: SharedSymbols.approval)
                    .font(.headline)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("watch-approval-title")

                if let runsOn = approval.runsOn, !runsOn.isEmpty {
                    Label("Runs on \(runsOn)", systemImage: SharedSymbols.sourceMac)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("watch-approval-runs-on")
                }

                if !approval.detail.isEmpty {
                    Text(approval.detail)
                        .font(.system(.footnote, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                        .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityIdentifier("watch-approval-detail")
                }

                if let error = model.lastError {
                    Label(error, systemImage: SharedSymbols.warning)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("watch-approval-error")
                }

                VStack(spacing: 6) {
                    Button {
                        Task { await model.approve(approval, agentId: agentId) }
                    } label: {
                        Label("Approve", systemImage: SharedSymbols.allow)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(isBusy)
                    .accessibilityIdentifier("watch-approval-approve-\(approval.id)")

                    Button(role: .destructive) {
                        Task { await model.reject(approval, agentId: agentId) }
                    } label: {
                        Label("Reject", systemImage: SharedSymbols.deny)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isBusy)
                    .accessibilityIdentifier("watch-approval-reject-\(approval.id)")
                }
            }
            .padding(.horizontal, 4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watch-approval-\(approval.id)")
    }
}
