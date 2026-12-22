import CanopyBrainClient
import Foundation

extension OnboardingLaunch {
    func cancelScan() {
        scanID = UUID()
        scan?.cancel()
        scan = nil
        agreement = nil
        agreementRevision = nil
        screen.models.asking = nil
    }

    func discover(account: ModelAccountCheck? = nil, approval: OnboardingChoice? = nil,
                  textChoice: ModelTextChoice? = nil) {
        cancelScan()
        screen.task.hasModel = false
        let revision = session.sharingRevision
        guard let lookup else { screen.models.search = .couldNotLook; return }
        let id = scanID
        screen.models = OnboardingModels()
        if var choice = approval {
            choice.row.state = .checking
            screen.models.search = .found([choice])
        }
        scan = Task { [weak self] in
            do {
                guard self?.scanID == id, !Task.isCancelled else { return }
                let report = try await lookup(account, approval?.charge != nil ? account : nil)
                guard let self, self.scanID == id, !Task.isCancelled else { return }
                var choices = report.connections.map { row in
                    let kind: OnboardingChoice.Kind = row.local ? .local : row.id.hasSuffix("-api") ? .key : .plan
                    let state: ModelState = switch row.code {
                    case .consentRequired: .found
                    case .ready: kind == .plan ? .signedIn : kind == .local ? .found : .keySaved
                    case .keyUnverified where row.keyStored == true && !row.models.isEmpty: .keySaved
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
                    let row = report.connections[index]
                    let verified: Bool
                    if approval.kind == .local {
                        verified = row.local && row.selection != nil && row.selection == report.working &&
                            row.selection?.modelID == approval.model && self.session.preferredPlannerModel == row.selection
                    } else if let textChoice, let checkReply = self.checkReply,
                              row.recipient == textChoice.company, approval.model == textChoice.model.modelID,
                              row.selection == textChoice.model || (approval.kind == .key && row.keyStored == true &&
                                  row.code == .keyUnverified && row.models.contains(textChoice.model.modelID)),
                              revision == self.session.sharingRevision, self.session.canShareText(with: textChoice.model) {
                        let proof = try await checkReply(textChoice.model, id, approval.charge != nil)
                        guard self.scanID == id, !Task.isCancelled else { return }
                        verified = proof.sessionID == id && proof.model == textChoice.model &&
                            self.session.saveTextChoice(textChoice, revision: revision)
                    } else {
                        verified = false
                    }
                    if verified {
                        choices[index].row.state = .working
                        self.verifiedRevision = self.session.sharingRevision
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
            else if [.signedIn, .keySaved].contains(choice.row.state) {
                agreement = choice
                agreementRevision = session.sharingRevision
                screen.models.asking = id
            }
        case .cancelUse:
            if screen.models.asking != nil { cancelScan() }
        case .use(let id, let sendNamesAndText):
            guard let choice = screen.models.askingChoice, choice.id == id, choice == agreement,
                  agreementRevision == session.sharingRevision, let name = choice.model else {
                cancelScan()
                return
            }
            let provider = choice.kind == .key && id.hasSuffix("-api") ? String(id.dropLast(4)) : id
            let model = PlannerModelSelection(routeID: provider, modelID: name)
            guard let textChoice = ModelTextChoice(model: model, company: choice.company,
                                                   sendNamesAndText: sendNamesAndText) else {
                cancelScan()
                return
            }
            if !sendNamesAndText, let previous = session.activeTextChoice, previous.model == model {
                session.setTaskText(false, for: previous, revision: session.sharingRevision)
            }
            discover(account: ModelAccountCheck(rawValue: id), approval: choice, textChoice: textChoice)
        case .stopCheck(let id):
            if screen.models.checking?.id == id { discover() }
        case .showProblem(let id): screen.models.failed = id
        case .tryAgain: discover()
        case .addKey, .signIn, .howToGet, .howToStart, .getOllama: settings()
        default: break
        }
    }
}
