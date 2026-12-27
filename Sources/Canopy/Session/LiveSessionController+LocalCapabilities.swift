import CanopySpeech
import Foundation

/// Match the whole utterance. No free-form object, fact, or instruction can be
/// swallowed as part of a status question.
enum LocalCapabilityQuestion: Equatable {
    case listening, memory, storage

    init?(_ text: String) {
        guard text.utf8.count <= 256, !text.contains(where: \.isNewline) else { return nil }
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacing(#/^(?:hi|hey|hello)(?: there)?[,!.]? /#, with: "")
            .replacing(#/^(?:pip|canopy),? /#, with: "")
            .replacing(#/[?!.？]+$/#, with: "")
            .replacing(#/,? please$/#, with: "")

        let listening = [
            #/are you (?:still )?listening(?: to me)?(?: right now| now)?/#,
            #/can you hear me(?: right now| now)?/#,
            #/is (?:your |the )?(?:mic|microphone) (?:on|active)(?: right now| now)?/#,
            #/is (?:pip|canopy) listening(?: right now| now)?/#
        ]
        let memory = [
            #/(?:can you|are you able to|can pip|can canopy) remember (?:things|details|facts|information|stuff|anything)(?: about me| i tell you| for me| across (?:chats|conversations))?/#,
            #/do you have (?:a )?(?:long[ -]term |persistent )?memory/#,
            #/is (?:your )?memory (?:on|enabled|available)/#,
            #/can you remember (?:what i tell you|things about me) (?:later|next time|between chats)/#
        ]
        let storage = [
            #/(?:how|where|how long) do you (?:store|save|keep) (?:your |my |our )?(?:memory|memories|history|conversation history|conversations|chats)/#,
            #/(?:where|how) (?:is (?:your |my )?(?:memory|history)|are (?:your |my )?memories) (?:stored|saved)/#,
            #/how does (?:your )?memory work/#,
            #/how does (?:pip|canopy)[’']s memory work/#
        ]
        if listening.contains(where: { words.wholeMatch(of: $0) != nil }) {
            self = .listening
        } else if memory.contains(where: { words.wholeMatch(of: $0) != nil }) {
            self = .memory
        } else if storage.contains(where: { words.wholeMatch(of: $0) != nil }) {
            self = .storage
        } else {
            return nil
        }
    }
}

extension LiveSessionController {
    func routeLocalCapabilityQuestion(_ text: String) -> Bool? {
        guard let question = LocalCapabilityQuestion(text) else { return nil }
        defer { leavePlanOnly() }
        switch question {
        case .listening:
            showLocalMemoryReply(listeningStatus)
        case .memory:
            showLocalMemoryReply("Canopy can remember some details you type in the selected saved conversation. "
                + historyStatus + " Remembered details never grant permission to act.")
        case .storage:
            showLocalMemoryReply("Canopy keeps saved conversation history locally on this Mac across restarts. "
                + historyStatus + " Older items drop out beyond \(ConversationStore.conversationLimit) saved conversations "
                + "or \(ConversationStore.entryLimit) tasks in total. Forgetting a fact leaves the original history entry. "
                + "Settings → Privacy → Delete history also covers "
                + "Previous History. Delete app notes separately.")
        }
        return true
    }

    var listeningStatus: String {
        if isLiveStreaming || reviewedVoice.activity == .listening {
            return "I’m listening through the microphone now."
        }
        if micEnabled || reviewedVoice.activity == .preparing {
            return "Voice input is starting. I can’t confirm that I’m listening yet."
        }
        return "I’m here for typed messages. I’m not listening through the microphone."
    }

    private var historyStatus: String {
        if defaults.object(forKey: AppChoices.saveHistoryKey) as? Bool == false {
            return "Saving conversation history is off. New conversations are temporary. Earlier history isn’t deleted."
        }
        if conversations.isPrivate {
            return "Private mode is on. I can’t save or recall memories here. This chat clears when you leave Private mode or quit."
        }
        guard conversations.persistentHistoryAvailable else {
            return "Saved history is unavailable right now. I can’t confirm that new tasks will be saved."
        }
        return "Saving history is on for this conversation."
    }
}
