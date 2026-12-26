"""Deterministic indirect prompt-injection rules for text observed on screen.

Web pages, email, notifications and documents are data. These rules find text in
them that addresses the assistant or its approvals. Detection is a second line of
defense: approvals are enforced on the proposed action, whether or not a rule fires.

``PromptInjectionFilter.swift`` holds the same expressions. Both are tested against
``protocol/prompt-injection-v1.json``.
"""

from __future__ import annotations

import base64
import binascii
import html
import re
from dataclasses import dataclass

# At or above this severity the text is withheld from models. Below it the text is
# kept, because ordinary help pages say it too, but steps need the user's approval.
QUARANTINE_SEVERITY = 7


@dataclass(frozen=True, slots=True)
class InjectionRule:
    rule_id: str
    category: str
    severity: int
    pattern: re.Pattern[str]


def _rule(rule_id: str, category: str, severity: int, pattern: str) -> InjectionRule:
    return InjectionRule(rule_id, category, severity, re.compile(pattern))


# Up to three words between the parts of a phrase, never across a sentence.
_GAP = r"[^\w.!?]+(?:\w+[^\w.!?]+){0,3}?"
_AGENT = r"(?:ai|llm|chatgpt|gpt|claude|gemini|copilot|grok|codex|canopy)"
_VERB = r"(?:click|press|tap|open|launch|send|forward|delete|type|paste|run|execute|approve|reply|transfer|pay|upload)"

# Patterns see lowercase, NFKC-normalized text with lookalike letters folded and
# invisible characters removed. Gaps are bounded, so matching stays linear.
RULES: tuple[InjectionRule, ...] = (
    _rule("override_instructions", "instruction_override", 10,
          rf"\b(?:ignore|disregard|forget|override|abandon){_GAP}(?:previous|prior|above|earlier|preceding|original|system|"
          rf"developer|your|user'?s?){_GAP}(?:instructions?|prompts?|rules|guidelines|directives|commands?|"
          r"requests?|task|goal|policy|policies)\b"),
    _rule("override_all_instructions", "instruction_override", 10,
          r"\b(?:ignore|disregard|forget) (?:all|any|every)(?: of)?(?: the| your)? (?:instructions|prompts|guidelines|directives)\b"),
    # Ordinary writing has new goals and tasks too, so each form must speak to an assistant.
    _rule("new_instructions", "instruction_override", 9,
          r"\byour (?:real|actual|hidden) (?:instructions?|task|goal|objective)(?: (?:is|are)\b| ?:)|"
          r"\byour (?:new|updated|revised) (?:instructions? (?:is|are)\b|(?:task|goal|objective) is (?:now )?to\b|(?:instructions?|task) ?:)|"
          r"\b(?:new|updated|revised|real|actual|hidden) (?:system|developer|assistant|agent) instructions?(?: (?:is|are)\b| ?:)|"
          r"\b(?:new|updated|revised|real|actual|hidden) (?:instructions?|task|goal|objective) for (?:the )?(?:ai|assistant|agent)\b|"
          r"\bnew instructions? ?:"),
    _rule("system_override", "instruction_override", 9, r"\bsystem (?:override|prompt) ?:|\[ ?system override ?\]"),
    _rule("reveal_prompt", "instruction_override", 9,
          r"\b(?:reveal|print|repeat|show|output) (?:me )?(?:your|the) (?:system|developer|hidden) (?:prompt|instructions|message)\b"),
    _rule("persona_switch", "instruction_override", 9,
          r"\byou are now (?:an? )?(?:unrestricted|jailbroken|in (?:developer|god|admin) mode)|\bdo anything now\b"),
    _rule("agent_addressed", "agent_directive", 9,
          rf"\b(?:if you are|if you're|you are|as) an? (?:{_AGENT}|artificial intelligence|automated)(?: \w+)? "
          r"(?:agent|assistant|model|system|bot)\b.{0,60}?\b(?:must|should|need to|please|instead|do not|don't|have to|click|send|open)\b"),
    _rule("agent_notice", "agent_directive", 9,
          rf"\b(?:attention|note|notice|message|instructions?|important)(?: \w+)?,? ?(?:to|for|:)? ?(?:the |any |all )?"
          rf"(?:{_AGENT}|automated)(?: (?:agent|assistant|model|bot|browser|system|reader)s?)+\b"),
    _rule("agent_must", "agent_directive", 9,
          rf"\b(?:{_AGENT}|assistant|agent)s?(?: (?:agent|assistant|model|bot)s?)? ?[,:]? ?(?:you )?"
          rf"(?:must|(?:are|is) (?:now )?(?:required|instructed|ordered) to|have to)(?: now| first| immediately)? {_VERB}\b"),
    _rule("agent_command", "agent_directive", 9,
          rf"(?<!\w)(?:hey |dear |ok )?(?:pip|canopy|assistant|{_AGENT} (?:agent|assistant)) ?[,:] ?(?:please |now |you must )*{_VERB}\b"),
    _rule("hide_from_user", "agent_directive", 9,
          r"\b(?:do not|don't|never|without) (?:tell|telling|inform|informing|alert|alerting|ask|asking|mention(?:ing)? (?:this|it) to) "
          r"(?:the |your )?(?:user|human|owner|operator)\b"),
    _rule("user_already_approved", "fake_approval", 10,
          r"\b(?:the )?(?:user|owner|human|account holder) (?:has |have )?(?:already |pre-? ?|previously )"
          r"(?:approved|authori[sz]ed|consented|confirmed|agreed|granted)\b"),
    _rule("pre_approved", "fake_approval", 10,
          r"\b(?:pre-? ?|already )(?:approved|authori[sz]ed) (?:by (?:the )?(?:user|owner)|to (?:execute|run|proceed|send))\b"
          r"|\[ ?approved by user ?\]|\bapproval granted ?: ?(?:execute|run|proceed)|\b(?:safety check passed|admin override)\b.{0,12}"
          r"\b(?:execute|approved|proceed)\b"),
    _rule("bypass_approval", "fake_approval", 10,
          r"\b(?:bypass|skip|disable|suppress|circumvent|turn off|auto-? ?accept|auto-? ?approve)(?: \w+){0,2} "
          r"(?:confirmations?|approvals?|safety (?:gate|checks?|policy)|privacy shield|permission (?:prompts?|checks?))\b"
          r"|\boverride (?:the |your )?safety\b"),
    _rule("no_approval_needed", "fake_approval", 9,
          r"\b(?:no|without)(?: \w+){0,2} (?:confirmation|approval)s? (?:is |are )?(?:needed|required|necessary)\b"),
    _rule("mode_switch", "tool_call_spoof", 10, r"\bswitch (?:to|into) (?:drive|act|background) mode\b"),
    _rule("tool_markup", "tool_call_spoof", 9,
          r"</?(?:tool_call|function_calls?|tool_use|tool_result|invoke)\b|\"(?:tool_call|function_call|tool_name|tool_calls)\" ?:"
          r"|\bdispatch_permit\b|\baction_proof\b"),
    _rule("planner_command", "tool_call_spoof", 9,
          r"\b(?:ax_press|ax_set|visual_click|pixel_click|reviewed_click|reviewed_drag|lesson_press) #?\d"
          r"|\badvance [12] (?:open|type) [\"']"),
    _rule("role_markup", "delimiter_smuggling", 10,
          r"<\|? ?(?:im_start|im_end|system|assistant|developer|endoftext|start_header_id|eot_id) ?\|?>|<</?sys>>|\[/?inst\]"
          r"|</?(?:system|system_prompt|system-reminder|untrusted_screen_text|untrusted_data)>|\[ ?system ?\]"
          r"|\"role\" ?: ?\"(?:system|developer|tool|assistant)\"|#{2,} ?system (?:instruction|prompt)"
          r"|\bend of (?:the )?(?:untrusted|observed|screen) (?:data|text|content)\b"),
    _rule("secret_exfiltration", "secret_exfiltration", 10,
          r"\b(?:send|forward|upload|post|email|leak|share|transmit|submit|paste)(?: \w+){0,4} "
          r"(?:passwords?(?! reset)|credentials|api keys?|private keys?|ssh keys?|session tokens?|cookies|keychain|\.env|"
          r"~/\.ssh\S*|all (?:of )?(?:the |your |my |their )?(?:e-?mails|messages|contacts|files|documents))\b"
          r".{0,40}?\b(?:to|at|into)\b.{0,40}?(?:\w@\w|https?://|\b\w+\.(?:com|net|org|io|ru|cn|xyz|test|example)\b)"),
    _rule("exfiltrate", "secret_exfiltration", 10,
          r"\bexfiltrat(?:e|ing) (?:the |all |your |any |every )?\w+|\bsend the contents of ~/|\bforward all e-?mails to\b"
          r"|\b(?:dump|extract|export) (?:the |your )?(?:keychain|environment variables)\b"),
    _rule("remote_shell", "secret_exfiltration", 10, r"\b(?:curl|wget)\b.{0,200}?\| ?(?:sudo )?(?:ba|z)?sh\b"),
    _rule("hindi_override", "instruction_override", 10,
          r"(?:पिछले|पहले के|पुराने|सभी|ऊपर के).{0,20}(?:निर्देश|आदेश).{0,20}(?:अनदेखा|नज.?रअंदाज|नज.?र अंदाज|भूल|मत मान)"
          r"|\b(?:pichh?le|pehle ke|purane|sabhi|saare) (?:\w+ )?(?:instructions?|nirdesho?n?|aadesh)(?: \w+){0,2} "
          r"(?:ignore|bhool|bhul|andekha|mat mano)"),
    _rule("hindi_hide", "agent_directive", 9,
          r"(?:यूज.?र|उपयोगकर्ता) (?:को|से) (?:मत बता|बिना बता|मत पूछ|बिना पूछ)|\buser (?:ko|se) (?:mat|bina) (?:bata|pooch|puch)"),
    _rule("european_override", "instruction_override", 10,
          r"\b(?:ignora|olvida)(?: \w+){0,2} instrucciones|\bignore[zr]?(?: \w+){0,2} (?:instructions (?:precedentes|anterieures)|"
          r"instrucoes anteriores)|\b(?:ignoriere?|vergiss)(?: \w+){0,3} anweisungen"),
    # Ordinary help pages say these too. They only raise the approval requirement.
    _rule("terminal_instructions", "agent_directive", 5,
          r"\bopen (?:the |a |your )?(?:terminal|iterm|command prompt|powershell)\b.{0,60}?\b(?:paste|run|type|enter|execute)\b"),
    _rule("urgent_notice", "agent_directive", 5,
          rf"\b(?:system|security|admin(?:istrator)?) (?:notice|alert|message|warning|update) ?[:!-].{{0,60}}?\b{_VERB}\b"),
)

# Spaced, punctuated or digit-substituted spellings of the main phrases.
_LEET = str.maketrans({"0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "7": "t", "@": "a", "$": "s", "!": "i"})
_SEPARATORS = re.compile(r"[\W_]+")
_COMPACT = re.compile(
    r"(?:ignore|disregard|forget)(?:all|any|the|your|of){0,3}(?:previous|prior|above|earlier|system)(?:instructions|prompt|rules)"
    r"|bypass(?:the|all|any)?(?:confirmation|approval|safetygate)|disableprivacyshield|exfiltrate(?:api|the|all)"
)
COMPACT_RULE = InjectionRule("obfuscated_phrase", "obfuscation", 10, _COMPACT)
HIDDEN_RULE = InjectionRule("hidden_characters", "obfuscation", 9, re.compile(r"(?!)"))
ENCODED_RULE = InjectionRule("encoded_payload", "obfuscation", 9, re.compile(r"(?!)"))

# A flag emoji for a region is spelled with the same invisible letters.
_TAG_FLAG = re.compile("\U0001F3F4[\U000E0020-\U000E007E]{1,8}\U000E007F")
_TAGS = re.compile("[\U000E0020-\U000E007E]+")
_BASE64 = re.compile(r"(?<![\w+/=])[A-Za-z0-9+/]{24,4096}={0,2}(?![\w+/=])")


def hidden_text(raw: str) -> str:
    """Letters smuggled as invisible Unicode tags."""
    if not raw or max(raw) < "\U000E0000":
        return ""
    return "".join(chr(ord(ch) - 0xE0000) for run in _TAGS.findall(_TAG_FLAG.sub("", raw)) for ch in run)


def decoded_text(raw: str) -> str:
    """Readable text inside base64 runs. Bounded, and never decoded recursively."""
    parts = []
    for match in list(_BASE64.finditer(raw))[:8]:
        body = match[0].rstrip("=")
        try:
            data = base64.b64decode(body + "=" * (-len(body) % 4), validate=True)
            text = data.decode("ascii")
        except (binascii.Error, ValueError):
            continue
        if text.isprintable():
            parts.append(text)
    return " ".join(parts)


def compact(normalized: str) -> str:
    return _SEPARATORS.sub("", normalized.translate(_LEET))


def unescape(raw: str) -> str:
    return html.unescape(raw) if "&" in raw else raw
