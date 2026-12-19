import AppKit
import CanopyDesktop

extension Workspace {
    func routineSmokeTest() async {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Canopy-Routines-" + UUID().uuidString, isDirectory: true)
        do {
            let library = RoutineLibrary(directory: folder)
            let source = "Draft in TextEdit: {{input}}\nInspect TextEdit\nOpen Calculator"
            let saved = try library.save(name: "Workflow acceptance", source: source)
            defer { try? FileManager.default.removeItem(at: folder) }
            let reopened = RoutineLibrary(directory: folder)
            guard let item = try reopened.list().first, item == saved else { exit(1) }
            instructions = try RoutineTemplate.expand(item.source, value: "नमस्ते then open Safari")
            guard plan == [.draft("नमस्ते then open Safari"), .inspect(.textEdit), .open(.calculator, nil)]
            else { exit(1) }
            runFixture()
            await task?.value
            guard outcome == "Complete", previousApp == .calculator,
                  receipts.first?.verifiedGoals == 3, receipts.first?.actions == 3,
                  desktopStatus.contains("Draft-"), desktopStatus.contains(" × "),
                  try reopened.list().first?.source == source else {
                print(outcome, desktopStatus)
                exit(1)
            }
            try reopened.remove(id: item.id)
            guard try library.list().isEmpty else { exit(1) }
            print("Saved, reopened, bound Hindi data, verified TextEdit and Calculator, removed test routine.")
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
        exit(0)
    }
}
