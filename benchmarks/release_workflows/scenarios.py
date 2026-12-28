"""Release requests and independent postconditions. Coordinates are capture pixels."""

DRAW = "canvas draw 80 100 100 125 230 240"
SEARCH = {
    "en": 'In Mail, search for "failed PR" in "Inbox" of account "Work"',
    "hi": 'Mail में "Work" खाते के "Inbox" में "failed PR" खोजो।',
    "hinglish": 'Mail mein "Work" account ke "Inbox" mein "failed PR" search karo.',
}


# These steps require the installed app or an actual audio/model route.
NOT_PROVEN = {
    "A": ["live pointing and speech", "OPEN", "NEW_DOCUMENT", "SCROLL",
          "TextEdit AX capture, typing style, app delivery and saved content", "microphone delay"],
    "B": ["live microphone onset, ASR and delay", "panel and socket routing of corrections",
          "rendering and clicking the Swift history notice",
          "typed Drive reviewUnresolvedDriveIntent and UnresolvedIntentPanel (read in source, not run)",
          "Freeform pointer delivery, rendering and Undo"],
    "C": ["live microphone onset, ASR and delay", "parked socket and resume UI",
          "Mail AX adapter, server sync and Undo"],
}

REPLACEMENTS = [
    "Scripted model replies at stream_plan. No model or network call.",
    "Typed requests and supplied transcript strings with synthetic speech onset. No microphone, VAD or ASR.",
    "In-process Brain session and JSON-lines transport. No live websocket or UI.",
    "Synthetic AX handles and snapshots. Native approval callbacks count and supply fixture decisions.",
    "Recording native event transport, event-rasterized canvas pixels and an in-memory Mail inbox. No app or screen capture.",
]


PARAGRAPH_REPLACEMENTS = [
    "Timed transcript segments and voice-level samples replace microphone, VAD and ASR.",
    "Synthetic AX point capture, document fingerprints, focus, selection and window hit tests.",
    "JSON-lines action transport replaces the live Brain connection. The native fixed plan takes no model reply.",
    "In-memory editor mutation at the AX write callback; production GeneralAction and ParagraphWrite readback.",
    "Synthetic approvals supply decisions and count prompts. TextEdit launch and window creation are unproved.",
]


def archive(keep):
    return f'In Mail, archive messages matching "failed PR" in "Inbox" of account "Work", keeping the newest {keep}'


def cases():
    english = "Put this paragraph in a new document"
    other = "wait, use the other document"
    variants = {
        "click-and-use-this": ("spoken", "typed"),
        "stop-while-paused": ("parked", "before-write", "at-readback"),
        "closed-or-changed-destination": ("closed", "changed"),
        "moved-or-covered-target": ("moved", "covered"),
        "late-selection-or-document-change": ("selection", "document"),
    }
    for name, language, request, correction, expected in [
        ("normal", "en", english, "", 1),
        ("correction", "en", english, other, 1),
        ("hindi", "hi", "इस पैराग्राफ को नए दस्तावेज़ में डालो", "रुको, दूसरे दस्तावेज़ में डालो", 1),
        ("hinglish", "hinglish", "Is paragraph ko naye document mein daalo", "ruko, dusra document use karo", 1),
        ("click-and-use-this", "en", english, other, 1),
        ("no-clear-destination", "en", english, other, 0),
        ("stop-at-point", "en", english, "", 0),
        ("stop-at-plan", "en", english, "", 0),
        ("stop-while-paused", "en", english, other, 0),
        ("expiry-and-stale-reference", "en", english, other, 0),
        ("closed-or-changed-destination", "en", english, other, 0),
        ("moved-or-covered-target", "en", english, other, 0),
        ("late-selection-or-document-change", "en", english, other, 0),
        ("lost-result", "en", english, other, 1),
        ("bold-kept", "en", english, other, 1),
        ("destination-typing-style", "en", english, other, 1),
    ]:
        yield dict(workflow="A", id=name, language=language, request=request, correction=correction,
                   expected_document="Release Final" if correction else "Release Draft",
                   expected_copies=expected, variants=variants.get(name, ()),
                   paragraph="Canopy release fixture. The north pier opens at noon.")

    for name, language, request, correction in [
        ("normal", "en", "Draw an open chevron in the blank canvas.", ""),
        ("typed-endpoint", "en", "Draw an open chevron in the blank canvas.", "Move it a little right"),
        ("voice-endpoint", "en", "Draw an open chevron in the blank canvas.", "Move it a little right"),
        ("hindi", "hi", "खाली कैनवास पर एक खुली आकृति बनाओ।", "इसे थोड़ा दाईं तरफ खिसका दो"),
        ("hinglish", "hinglish", "Blank canvas par ek open shape banao.", "Isko thoda right kar do"),
        ("stop-then-correct", "en", "Draw an open chevron in the blank canvas.", "Move it a little right"),
        *[(stage, "en", "Draw an open chevron in the blank canvas.", "") for stage in (
            "history-release", "history-fallback", "history-fallback-round", "history-fallback-gap", "history-no-click", "stop-during-planner", "stop-at-approval", "stop-before-write", "stop-mid-stroke",
            "stop-at-readback", "stale-reference", "moved-window", "covered-window",
            "document-changed", "lost-result")],
    ]:
        steps = ["plan", "approve", "stroke", "pixel readback", "replay fence"]
        details = {}
        if name == "history-release":
            steps = ["plan", "approve", "partial stroke", "Stop", "history.check", "wrong token",
                     "valid token", "reused token", "new session", "native admission", "corrected line readback"]
        elif name in ("history-fallback", "history-fallback-round", "history-fallback-gap"):
            joined = name != "history-fallback-gap"
            details["drawing"] = ("Corrected line joined at the existing endpoint" if joined
                                  else "Separate line starting beyond the existing ink")
            if name == "history-fallback-round":
                details["renderer"] = "Continuous rounded pen stroke at 2x"
            steps = ["plan", "approve", "partial stroke", "Stop", "disconnect",
                     "native broker acknowledgment (typed Drive panel not run)",
                     "overlap refused on new session", "fresh history.check", "valid token",
                     "third session", "native admission",
                     "joined line readback" if joined else "separate line readback"]
        elif name == "history-no-click":
            steps = ["plan", "approve", "partial stroke", "Stop", "history.check", "wrong token",
                     "new session without acknowledgement", "replay fence"]
        yield dict(workflow="B", id=name, language=language, request=request, correction=correction, steps=steps, **details)

    for name, language, correction in [
        ("normal", "en", archive(5)),
        ("correction", "en", "Wait, keep the latest five."),
        ("restated-correction", "en", archive(5)),
        ("hindi", "hi", 'Mail में "Work" खाते के "Inbox" में "failed PR" वाले संदेश आर्काइव करो, सबसे नए पाँच रखो।'),
        ("hinglish", "hinglish", 'Mail mein "Work" account ke "Inbox" mein "failed PR" waale messages archive karo, newest five rakho.'),
        *[(stage, "en", archive(5)) for stage in (
            "stop-during-planner", "stop-at-review", "stop-at-selection", "stop-at-archive-approval",
            "stop-before-write", "stop-at-readback", "stale-reference", "moved-window", "covered-window",
            "selection-changed", "document-changed", "lost-result")],
    ]:
        yield dict(workflow="C", id=name, language=language, request=SEARCH[language], correction=correction,
                   steps=["review matches", "prepare selection", "revise keep count", "review archive", "archive readback", "replay fence"])

    for language, search, prepare, original, corrections in (
        ("en", "search for failed PR in Inbox of account Work",
         "prepare messages matching failed PR in Inbox of account Work for archive keep the newest 2",
         "archive messages matching failed PR in Inbox of account Work keep the newest 2",
         ("but keep the newest 5", "leaving the newest 5", "keep the last 5")),
        ("hi", "Work खाते के Inbox में failed PR खोजो",
         "Work खाते के Inbox में failed PR से मेल खाते संदेश आर्काइव के लिए चुनो सबसे नए दो रखो",
         "Work खाते के Inbox में failed PR से मेल खाते संदेश आर्काइव करो सबसे नए दो रखो",
         ("लेकिन सबसे नए पाँच रखो",)),
        ("hinglish", "Work account ke Inbox mein failed PR search karo",
         "Work account ke Inbox mein failed PR se matching messages archive ke liye select karo latest do rakho",
         "Work account ke Inbox mein failed PR se matching messages archive karo latest do rakho",
         ("lekin latest paanch rakho",)),
    ):
        for index, change in enumerate(corrections, 1):
            yield dict(workflow="C", id=f"spoken-{language}-{index}", language=language,
                       request=search, prepare=prepare, original=original, correction=change,
                       steps=["search", "review matches", "change keep count from 2 to 5", "archive", "readback"])

    for name, request in (
        ("old-without-count", "archive old messages"),
        ("matching-old-without-count", "archive old messages matching failed PR"),
        ("unsupported-unread", "archive unread messages matching failed PR keep the newest 5"),
        ("ambiguous-account", "archive messages matching failed PR in Inbox keep the newest 5"),
        ("leading-no", "no, archive messages matching failed PR keep the newest 5"),
        ("mailbox-switched-during-hold", "archive messages matching failed PR in Inbox of account Work keep the newest 5"),
        ("count-changed-after-approval", "archive messages matching failed PR in Inbox of account Work keep the newest 5"),
        ("match-count-changed-after-approval", "archive messages matching failed PR in Inbox of account Work keep the newest 5"),
    ):
        yield dict(workflow="C", id=name, language="en", request=request,
                   correction="keep the last 6" if name == "count-changed-after-approval" else "", refusal=True,
                   steps=["ground scope and count", "verify refusal sent no archive input"])
