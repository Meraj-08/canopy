import CanopyBrainClient
import SwiftUI

extension LiveSessionController {
    func receiveHistoryCheck(_ event: HistoryCheck) {
        switch event {
        case .check:
            historyCheck = event
        case .result(let released):
            if released {
                historyCheck = nil
                detachSession()
                statusLine = "Checked. You can make a new request."
            } else {
                statusLine = "Pip couldn’t release that step. Check the app and try again."
            }
        }
    }
}

struct HistoryCheckNotice: View {
    @ObservedObject var session: LiveSessionController

    var body: some View {
        if case .check(let token, let message) = session.historyCheck, let connection = session.connection {
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                Button("I checked. Allow new requests") {
                    guard !session.isRunning, !session.nativeActionPending,
                          session.connection === connection,
                          case .check(token, _) = session.historyCheck else { return }
                    Task {
                        do { try await connection.checkedHistory(token) }
                        catch { session.statusLine = "Pip couldn’t release that step. Please reconnect." }
                    }
                }
                .disabled(session.isRunning || session.nativeActionPending)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.12))
        }
    }
}
