import CanopyBrainClient
import SwiftUI

extension LiveSessionController {
    func canCheckHistory(_ token: UUID, on conn: BrainConnection) -> Bool {
        guard !isRunning, !nativeActionPending, checkingHistory == nil, connection === conn,
              case .check(token, _, let command) = historyCheck else { return false }
        guard let stoppedWrite else { return true }
        guard let command else { return false }
        return localWriter?.matches(stoppedWrite, command: command) == true
    }

    func checkHistory(_ token: UUID, on conn: BrainConnection) {
        guard canCheckHistory(token, on: conn) else { return }
        checkingHistory = token
        Task {
            guard connection === conn, checkingHistory == token else { return }
            do { try await conn.checkedHistory(token) }
            catch {
                guard connection === conn, checkingHistory == token else { return }
                checkingHistory = nil
                expireHistoryCheck(on: conn)
                statusLine = "Changes are still blocked. Reconnect and review the interrupted request."
            }
        }
    }

    func receiveHistoryCheck(_ event: HistoryCheck) {
        switch event {
        case .check:
            guard checkingHistory == nil else { return }
            historyCheck = event
        case .withdrawn(let token):
            // Brain reconciled its journal. Native receipts still require their own evidence.
            guard case .check(token, _, _) = historyCheck else { return }
            historyCheck = nil
            if checkingHistory == token { checkingHistory = nil }
        case .result(let released, let token):
            guard let clicked = checkingHistory, case .check(clicked, _, let command) = historyCheck,
                  token == nil || token == clicked else { return }
            checkingHistory = nil
            guard released else {
                statusLine = "Changes are still blocked. Check the app and try again."
                return
            }
            defer { detachSession() }
            guard let broker = localWriter else {
                statusLine = "Changes are still blocked. Restart Canopy and review the interrupted step."
                return
            }
            if let stoppedWrite {
                guard token == clicked, let command else {
                    statusLine = "Changes are still blocked. Type a request in Act to review the interrupted step."
                    return
                }
                do { try broker.acknowledgeStoppedWrite(stoppedWrite, command: command) }
                catch {
                    statusLine = "Changes are still blocked. Restart Canopy and type a request in Act to review the interrupted step."
                    return
                }
            }
            if broker.hasBlockingReceipts {
                statusLine = "Changes are still blocked. Type a request in Act to review the interrupted steps."
                return
            }
            statusLine = "Checked. You can make a new request."
        }
    }
}

struct HistoryCheckNotice: View {
    @ObservedObject var session: LiveSessionController

    var body: some View {
        if case .check(let token, let message, _) = session.historyCheck, let connection = session.connection {
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                Button("I checked. Allow new requests") {
                    session.checkHistory(token, on: connection)
                }
                .disabled(!session.canCheckHistory(token, on: connection))
                if session.stoppedWrite != nil, !session.nativeActionPending, session.checkingHistory == nil,
                   !session.canCheckHistory(token, on: connection) {
                    Text("Changes are still blocked. Type a request in Act to review the interrupted step.")
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.12))
        }
    }
}
