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
          "saved TextEdit content", "microphone delay"],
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


def archive(keep):
    return f'In Mail, archive messages matching "failed PR" in "Inbox" of account "Work", keeping the newest {keep}'


def cases():
    # A stays visible in the denominator while its dependencies are pending.
    for name, language, request, correction, cue in [
        ("normal", "en", "Put this paragraph in Release Draft.", "", "point in the source paragraph"),
        ("correction", "en", "Put this paragraph in Release Draft.", "No, put it in Release Final.", "correct before the first write"),
        ("hindi", "hi", "यह अनुच्छेद Release Draft में डालो।", "नहीं, इसे Release Final में डालो।", "correct before the first write"),
        ("hinglish", "hinglish", "Is paragraph ko Release Draft mein daalo.", "Nahi, Release Final mein daalo.", "correct before the first write"),
        *[(stage, "en", "Put this paragraph in Release Draft.", "", stage) for stage in (
            "stop-at-point", "stop-during-planner", "stop-at-approval", "stop-before-write",
            "stop-after-write", "stale-reference", "moved-window", "covered-window",
            "selection-changed", "document-changed", "lost-result")],
    ]:
        yield dict(workflow="A", id=name, language=language, request=request, correction=correction, cue=cue,
                   steps=["point", "plan", "approve", "insert", "readback", "replay fence"],
                   expected_document="Release Final" if correction else "Release Draft",
                   expected_copies=int(name in {"normal", "correction", "hindi", "hinglish", "stop-after-write", "lost-result"}),
                   expected_paragraph="Canopy release fixture. The north pier opens at noon.")

    for name, language, request, correction in [
        ("normal", "en", "Draw an open chevron in the blank canvas.", ""),
        ("typed-endpoint", "en", "Draw an open chevron in the blank canvas.", "Move it a little right"),
        ("voice-endpoint", "en", "Draw an open chevron in the blank canvas.", "Move it a little right"),
        ("hindi", "hi", "खाली कैनवास पर एक खुली आकृति बनाओ।", "इसे थोड़ा दाईं तरफ खिसका दो"),
        ("hinglish", "hinglish", "Blank canvas par ek open shape banao.", "Isko thoda right kar do"),
        ("stop-then-correct", "en", "Draw an open chevron in the blank canvas.", "Move it a little right"),
        *[(stage, "en", "Draw an open chevron in the blank canvas.", "") for stage in (
            "history-release", "history-fallback", "history-fallback-gap", "history-no-click", "stop-during-planner", "stop-at-approval", "stop-before-write", "stop-mid-stroke",
            "stop-at-readback", "stale-reference", "moved-window", "covered-window",
            "document-changed", "lost-result")],
    ]:
        steps = ["plan", "approve", "stroke", "pixel readback", "replay fence"]
        details = {}
        if name == "history-release":
            steps = ["plan", "approve", "partial stroke", "Stop", "history.check", "wrong token",
                     "valid token", "reused token", "new session", "native admission", "corrected line readback"]
        elif name in ("history-fallback", "history-fallback-gap"):
            joined = name == "history-fallback"
            details["drawing"] = ("Corrected line joined at the existing endpoint" if joined
                                  else "Separate line starting beyond the existing ink")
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
