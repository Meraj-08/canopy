import CanopyBrainClient
import SwiftUI

extension LiveSessionController {
    func canCheckHistory(_ token: UUID, on conn: BrainConnection) -> Bool {
        guard !isRunning, !nativeActionPending, !checkingHistory, connection === conn,
              case .check(token, _) = historyCheck else { return false }
        return true
    }

    func checkHistory(_ token: UUID, on conn: BrainConnection) {
        guard canCheckHistory(token, on: conn) else { return }
        checkingHistory = true
        Task {
            guard connection === conn, case .check(token, _) = historyCheck else { return }
            do { try await conn.checkedHistory(token) }
            catch {
                guard connection === conn else { return }
                checkingHistory = false
                expireHistoryCheck(on: conn)
                statusLine = "Pip couldn’t release that step. Please reconnect."
            }
        }
    }

    func receiveHistoryCheck(_ event: HistoryCheck) {
        switch event {
        case .check:
            guard !checkingHistory else { return }
            historyCheck = event
        case .result(let released):
            checkingHistory = false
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
                    session.checkHistory(token, on: connection)
                }
                .disabled(!session.canCheckHistory(token, on: connection))
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.12))
        }
    }
}
