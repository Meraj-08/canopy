import CanopyBrainClient
import Foundation

extension OnboardingLaunch {
    func cancelScan() {
        scanID = UUID()
        scan?.cancel()
        scan = nil
        screen.models.asking = nil
    }

    func discover(account: ModelAccountCheck? = nil, approval: OnboardingChoice? = nil) {
        cancelScan()
        guard let service else { screen.models.search = .couldNotLook; return }
        let id = scanID
        screen.models = OnboardingModels()
        if var choice = approval {
            choice.row.state = .checking
            screen.models.search = .found([choice])
        }
        scan = Task { [weak self] in
            do {
                let report = try await service.discover(checkOnline: account,
                    creditsApprovedFor: approval?.charge != nil ? account : nil)
                guard let self, self.scanID == id, !Task.isCancelled else { return }
                var choices = report.connections.map { row in
                    let kind: OnboardingChoice.Kind = row.local ? .local : row.id.hasSuffix("-api") ? .key : .plan
                    let state: ModelState = switch row.code {
                    case .consentRequired: .found
                    case .ready: kind == .plan ? .signedIn : kind == .local ? .found : .keySaved
                    case .billingUnverified where row.needsCreditAgreement: .signedIn
                    case .notInstalled: .notInstalled
                    case .signedOut: .signedOut
                    case .offline: kind == .local ? .notRunning : .blocked(.offline)
                    case .limitReached: .blocked(.planUsedUp(resets: nil))
                    case .unsupported: .unsupported
                    case .keyMissing, .keyUnknown: .found
                    case .billingUnverified, .quotaUnknown: .blocked(.chargesUnclear(canAccept: false))
                    default: .blocked(.noModel)
                    }
                    let model = ModelRow(id: row.id, name: row.name, company: row.local ? nil : row.recipient,
                        state: state, recommended: row.id == report.recommended?.id ? report.recommendationReason : nil)
                    return OnboardingChoice(row: model, kind: kind, model: row.selection?.modelID ?? row.models.first,
                                            charge: row.needsCreditAgreement ? row.detail : nil)
                }
                if let approval, let index = choices.firstIndex(where: { $0.id == approval.id }) {
                    // Discovery proves availability only. A model must answer the exact check
                    // before it can be selected, even after the user accepted the disclosure.
                    if let selection = report.connections[index].selection, selection == report.working,
                       selection.modelID == approval.model, self.session.preferredPlannerModel == selection {
                        choices[index].row.state = .working
                        self.screen.task.hasModel = true
                    } else {
                        choices[index].row.state = .blocked(.noModel)
                        self.screen.models.failed = approval.id
                    }
                }
                self.screen.models.search = choices.isEmpty ? .nothingFound : .found(choices)
            } catch {
                guard let self, self.scanID == id else { return }
                self.screen.models.search = .couldNotLook
            }
        }
    }

    func modelAction(_ action: OnboardingAction) {
        switch action {
        case .lookAgain, .chooseAnother: discover()
        case .checkSignIn(let id):
            guard let account = ModelAccountCheck(rawValue: id),
                  screen.models.choices.contains(where: { $0.id == id && $0.row.state == .found }) else { return }
            discover(account: account)
        case .choose(let id):
            guard let choice = screen.models.choices.first(where: { $0.id == id }) else { return }
            if choice.kind == .local { discover(approval: choice) }
            else if [.signedIn, .keySaved].contains(choice.row.state) { screen.models.asking = id }
        case .cancelUse: screen.models.asking = nil
        case .use(let id, _):
            guard let choice = screen.models.askingChoice, choice.id == id else { return }
            discover(account: ModelAccountCheck(rawValue: id), approval: choice)
        case .stopCheck(let id):
            if screen.models.checking?.id == id { discover() }
        case .showProblem(let id): screen.models.failed = id
        case .tryAgain: discover()
        case .addKey, .signIn, .howToGet, .howToStart, .getOllama: settings()
        default: break
        }
    }
}
