"""Pane asks: Telegram messages for the permission and question dialogs on this Remote Machine, answered from their buttons.

Mirrors the Local Machine's TelegramAsks (TelegramAsk.swift) on a pane route, and app/Tests/bridge-golden/asks holds the
text, the buttons, the confirm step, the question flow, and the endings to the Swift output. A permission is one
message. A question set is one message per question, answered once every question has a choice, by one answer.py
key script for the whole set. A press spends its keyboard's token, so a repeat or stale tap never runs answer.py
twice.

A press keys only the dialog its ask was raised for. Probes look for that dialog from the moment the
PermissionRequest arrives, and the first one that finds the ask's request on screen records the dialog's screen
id, which answer.py checks before it sends a key. core applies a probe after the spool records read with it,
so a newer PermissionRequest, a subagent's included, has already covered the ask and nothing is recorded: a
dialog on screen was always requested before it was drawn. Until an ask has its screen id, a press sends nothing.

An ask ends one of four ways: answer.py's notice names who answered ("Answered in VibeJump: Allow Once"), the
bridge's own answer.py run reports a cleared dialog ("Answered in Telegram: Deny"), the dialog leaves with no
notice inside NOTICE_GRACE_S or two probes miss it ("Answered in Terminal (Remote Machine)"), or its session or
pane ends ("No longer pending"). Pure and in memory: core sends the ops and runs the jobs, and a restart forgets
every ask.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import unicodedata
from dataclasses import dataclass, field
from typing import Callable

from model import (AnswerOutcome, AnswerRefused, AnswerSent, AnswerSource, AnswerUnknown, EditAsk, Machine, Ok,
                   PaneAnswer, PaneId, PostAsk, PostAskPrompt, ProbeJob, SessionId, ToolCall, answer_label)

LIMIT = 1000
# A notice comes from answer.py within about a second of its key; a dialog that leaves without one waits this
# long before it reads "Answered in Terminal (Remote Machine)".
NOTICE_GRACE_S = 3.0
PROBE_S = 15.0
PROBE_MISSES = 2
# Claude draws the dialog right after its PermissionRequest hook returns.
SEEK_S = 0.5
PRESS_TTL_S = 10.0
EDIT_TRIES = 3

ANSWERS = (PaneAnswer.DENY, PaneAnswer.ALLOW_ONCE, PaneAnswer.ALWAYS_ALLOW, PaneAnswer.AUTO_MODE)
ANSWER_BUTTONS = tuple(("answer", answer) for answer in ANSWERS)
LABELS = {
    PaneAnswer.DENY: "Deny",
    PaneAnswer.ALLOW_ONCE: "Allow Once",
    PaneAnswer.ALWAYS_ALLOW: "Always Allow",
    PaneAnswer.AUTO_MODE: "Auto Mode",
}
PRIMARY = {"Bash": "command", "Edit": "file_path", "Write": "file_path", "Read": "file_path",
           "NotebookEdit": "file_path", "WebFetch": "url", "Grep": "pattern", "Glob": "pattern"}
FILE_TOOLS = frozenset({"Edit", "Write", "NotebookEdit", "Read"})
STILL_SHOWN = "The key was sent, but Claude still shows the prompt."
NOT_SEEN = "Claude's prompt isn't on screen yet, so nothing was sent."
UNKNOWN = "No word from the answer. Check the terminal."

# AskText's limits: a button shows 32 characters of its option, a picked answer 200.
BUTTON_LIMIT = 32
ANSWER_LIMIT = 200
# answer.py pastes a typed answer as one line of at most this many characters.
TEXT_LIMIT = 500
PICK_ONE = "Pick at least one first"
SUBMITTED = "Submitted"
REPLY_PROMPT = "Reply to the prompt with your answer"
AS_TEXT = "Send your answer as text"
NO_COMMAND = "An answer can't start with / or !"
TOO_LONG = f"Keep your answer under {TEXT_LIMIT} characters"

# The bridge runs on the Remote Machine its sessions run on, so every terminal it names is the remote one.
MACHINE = Machine.REMOTE
TERMINAL = "Answered in " + answer_label(AnswerSource.TERMINAL, MACHINE)
GONE = "No longer pending"


def _input(tool: ToolCall) -> dict:
    return tool.input if isinstance(tool.input, dict) else {}


def _text(tool: ToolCall, key: str) -> str | None:
    value = _input(tool).get(key)
    if not isinstance(value, str):
        return None
    trimmed = value.strip()
    return trimmed or None


def tool_line(tool: ToolCall) -> str:
    """ToolPreview.line: the tool's main string field, else its first string field by key, on one line."""
    fields = _input(tool)
    key = PRIMARY.get(tool.name)
    value = fields.get(key) if key is not None else None
    if not isinstance(value, str):
        value = next((fields[name] for name in sorted(fields) if isinstance(fields[name], str)), "")
    return " ".join(value.split())[:400]


def expect(tool: ToolCall) -> str:
    """What answer.py must find in the dialog: the whole command, or a file's name, which the dialog shows
    relative."""
    if tool.name == "Bash":
        command = _text(tool, "command")
        if command is not None:
            return " ".join(command.split())
    path = _text(tool, "file_path") if tool.name in FILE_TOOLS else None
    return _last_component(path) if path is not None else tool_line(tool)


def _last_component(path: str) -> str:
    stripped = path.rstrip("/")
    if not stripped:
        return "/"
    return stripped.rsplit("/", 1)[-1]


def excerpt(tool: ToolCall) -> str | None:
    fields = _input(tool)

    def lines(key: str, mark: str) -> list[str]:
        value = fields.get(key)
        return [mark + line for line in value.split("\n")] if isinstance(value, str) else []

    if tool.name == "Edit":
        diff = lines("old_string", "- ") + lines("new_string", "+ ")
    elif tool.name == "Write":
        diff = lines("content", "+ ")
    else:
        diff = []
    return "\n".join(diff) if diff else None


def html(tool: ToolCall) -> str:
    """The tool title, its code line, and for Edit and Write a diff excerpt, cut to LIMIT visible characters."""
    left = LIMIT

    def take(text: str) -> str:
        nonlocal left
        kept = text if len(text) <= left else text[:left - 1] + "…"
        left -= len(kept) + 1
        return kept

    out = "<b>" + escape(take("🔐 " + (_text(tool, "description") or tool.name))) + "</b>"
    for block in (tool_line(tool), excerpt(tool)):
        if block and left > 1:
            out += "\n<pre>" + escape(take(block)) + "</pre>"
    return out


def escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def cut(text: str, limit: int) -> str:
    return text if len(text) <= limit else text[:limit - 1] + "…"


def closing(text: str, outcome: str) -> str:
    return text + "\n\n" + escape(outcome)


def answered(source: AnswerSource, answer: PaneAnswer) -> str:
    return f"{answered_in(source)}: {LABELS[answer]}"


def answered_in(source: AnswerSource) -> str:
    return "Answered in " + answer_label(source, MACHINE)


def fingerprint(request: str) -> str:
    """answer.py's notice names its request by this value, never by its text."""
    key = re.sub(r"\s+", "", request)[:160]
    return hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]


@dataclass(frozen=True)
class Asked:
    """One question of an AskUserQuestion call, as AskedQuestion in SessionState.swift. options holds
    (label, description) pairs."""
    question: str
    header: str | None
    options: tuple[tuple[str, str | None], ...]
    multi: bool

    @property
    def labels(self) -> list[str]:
        return [label for label, _ in self.options]


def asked_questions(tool: ToolCall) -> tuple[Asked, ...] | None:
    """QuestionAsk(tool:): every question item that parses, or None when none does."""
    items = _input(tool).get("questions")
    if tool.name != "AskUserQuestion" or not isinstance(items, list):
        return None
    parsed = []
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get("question"), str):
            continue
        raw = item.get("options")
        options = tuple((option["label"], option.get("description") if isinstance(option.get("description"), str)
                         else None)
                        for option in (raw if isinstance(raw, list) else [])
                        if isinstance(option, dict) and isinstance(option.get("label"), str))
        header = item.get("header")
        multi = item.get("multiSelect")
        parsed.append(Asked(item["question"], header if isinstance(header, str) else None, options,
                            multi if isinstance(multi, bool) else False))
    return tuple(parsed) or None


def question_html(asked: Asked, number: int, count: int) -> str:
    """AskText.question: the header, the question, and every option numbered as its button is."""
    out = "<b>❓ " + escape(cut(asked.header or "Question", 60)) + "</b>"
    if count > 1:
        out += f" ({number} of {count})"
    out += "\n" + escape(cut(asked.question, LIMIT)) + "\n"
    for index, (label, description) in enumerate(asked.options):
        out += f"\n{index + 1}. <b>{escape(cut(label, ANSWER_LIMIT))}</b>"
        if description:
            out += "\n" + escape(cut(description, 300))
    if asked.multi:
        out += "\n\nPick any, then Submit."
    return out


def prompt_html(asked: Asked, number: int, count: int) -> str:
    """AskText.prompt, Other…'s ForceReply text."""
    which = f" to question {number}" if count > 1 else ""
    return f"✏️ Reply to this message with your answer{which}.\n<i>{escape(cut(asked.question, ANSWER_LIMIT))}</i>"


def question_buttons(asked: Asked) -> tuple:
    options = range(len(asked.options))
    if asked.multi:
        return tuple(("toggle", (index, False)) for index in options) + (("other", None), ("submit", None))
    return tuple(("option", index) for index in options) + (("other", None),)


def wire_questions(questions: tuple[Asked, ...]) -> list[dict]:
    return [{"question": asked.question, "header": asked.header or "", "options": asked.labels,
             "multiSelect": asked.multi} for asked in questions]


def questions_key(questions: tuple[Asked, ...]) -> str:
    """What a probe gives answer.py on stdin. answer.py's notice names the set by this text's fingerprint."""
    return json.dumps({"questions": wire_questions(questions)}, sort_keys=True, ensure_ascii=False,
                      separators=(",", ":"))


def question_request(questions: tuple[Asked, ...], choices: list[dict]) -> str:
    """answer.py's stdin for the key script, the same request `vibe-jump --answer-question` sends for the panel."""
    return json.dumps({"questions": wire_questions(questions), "answers": choices}, ensure_ascii=False)


def picked(asked: Asked, choice: dict) -> str:
    """The question's answer as Claude reads it: picked labels in option order, or the typed text."""
    if "text" in choice:
        return cut(choice["text"], ANSWER_LIMIT)
    return cut(", ".join(asked.labels[index] for index in sorted(choice["options"])), ANSWER_LIMIT)


def free_text(raw: str) -> str | None:
    """answer.py's free_text: one line with control and format characters as spaces. None when empty, too long,
    or starting with / or !, which answer.py refuses."""
    text = " ".join("".join(" " if unicodedata.category(c) in ("Cc", "Cf", "Cs", "Zl", "Zp") else c for c in raw).split())
    if not text or len(text) > TEXT_LIMIT or text[0] in "/!":
        return None
    return text


@dataclass(frozen=True)
class Grant:
    """The keyboard on screen. Each button is (kind, value): ("answer" | "confirm", PaneAnswer), ("back", None),
    ("option", index), ("toggle", (index, on)), ("other", None), or ("submit", None). labels name them."""
    token: str
    buttons: tuple
    labels: tuple

    def keyboard(self) -> tuple:
        """An option gets a row of its own, the other buttons go two to a row."""
        rows: list = []
        pair: list = []
        for index, (button, label) in enumerate(zip(self.buttons, self.labels)):
            key = (label, f"ask:{self.token}:{index}")
            if button[0] in ("option", "toggle"):
                rows.append((key,))
                continue
            pair.append(key)
            if len(pair) == 2:
                rows.append(tuple(pair))
                pair = []
        return tuple(rows + ([tuple(pair)] if pair else []))

    def toggled(self) -> list[int]:
        return [value[0] for kind, value in self.buttons if kind == "toggle" and value[1]]


def _label(button: tuple, asked: Asked | None) -> str:
    kind, value = button
    if kind == "back":
        return "Back"
    if kind in ("answer", "confirm"):
        return ("Confirm " if kind == "confirm" else "") + LABELS[value]
    if kind == "other":
        return "Other…"
    if kind == "submit":
        return "Submit"
    index, on = (value, False) if kind == "option" else value
    return ("✓ " if on else "") + f"{index + 1}. " + cut(asked.labels[index], BUTTON_LIMIT)


@dataclass(frozen=True)
class Open:
    pass


@dataclass(frozen=True)
class Answering:
    """A press or reply runs answer.py. answer is None for a question set."""
    answer: PaneAnswer | None


@dataclass(frozen=True)
class Cleared:
    """The dialog left the pane and no notice has said who answered."""
    since: float


@dataclass(frozen=True)
class Ended:
    """picked: each question's message adds its own answer, as an answer from Telegram does."""
    outcome: str
    picked: bool = False


@dataclass
class Part:
    """One Telegram message of an ask. grant is its keyboard while it takes presses. A question's message
    loses its grant once it has its choice, which answer.py's request carries."""
    html: str
    grant: Grant | None
    asked: Asked | None = None
    choice: dict | None = None
    message_id: int | None = None
    posting: bool = False
    editing: bool = False
    dead: bool = False
    shown: tuple | None = None
    edit_failures: int = 0
    # Its Other… prompt is owed, posting, or posted, so a repeat tap posts no second one.
    prompted: bool = False


@dataclass
class Ask:
    id: int
    session_id: SessionId
    pane: PaneId
    # What answer.py looks for: a permission's request text, or the question set's questions_key.
    expect: str
    parts: list[Part]
    state: Open | Answering | Cleared | Ended
    raised: float
    questions: tuple[Asked, ...] | None = None
    # The screen id of this ask's dialog, and whether a newer PermissionRequest came before it was recorded.
    screen: str | None = None
    covered: bool = False
    misses: int = 0
    next_probe: float = 0.0
    probing: bool = False

    def seeking(self, now: float) -> bool:
        """Still looking for its dialog, which may not be drawn yet, so a miss doesn't count."""
        return self.screen is None and not self.covered and now < self.raised + PROBE_S


@dataclass(frozen=True)
class PressReply:
    text: str
    # The ask a press was refused for because no probe has bound its dialog's screen id yet.
    unbound: int | None = None


@dataclass(frozen=True)
class PressRun:
    ask: int
    pane: PaneId
    answer: PaneAnswer
    expect: str
    screen: str


@dataclass(frozen=True)
class PressQuestions:
    """Every question has its choice: run the key script. reply is the press's callback text once it lands."""
    ask: int
    session_id: SessionId
    pane: PaneId
    request: str
    screen: str
    reply: str


@dataclass
class Asks:
    token: Callable[[], str] = field(default=lambda: os.urandom(8).hex())
    asks: dict[int, Ask] = field(default_factory=dict)
    next_id: int = 1
    spent: set[str] = field(default_factory=set)
    # Sessions whose newest ask was answered, while the reducer may still say it waits (a deny leaves
    # the phase until the next prompt).
    answered_sessions: set[SessionId] = field(default_factory=set)
    # The ask for each session's newest PermissionRequest, absent when that request raised none.
    newest: dict[SessionId, int] = field(default_factory=dict)
    # Other… prompts by message id, (ask, part). A reply to one answers that question while it waits.
    prompts: dict[int, tuple[int, int]] = field(default_factory=dict)
    owed_prompts: list[tuple[int, int, int]] = field(default_factory=list)
    prompt_sequence: int = 0

    def raise_ask(self, session_id: SessionId, pane: PaneId, tool: ToolCall, now: float) -> Ask:
        """A new dialog means any older one of the session was answered somewhere."""
        return self._raise(session_id, pane, expect(tool), [Part(html(tool), self._grant(ANSWER_BUTTONS))], now)

    def raise_questions(self, session_id: SessionId, pane: PaneId, tool: ToolCall, now: float) -> Ask | None:
        """A question set the bridge cannot read raises nothing, though it still ends the older dialogs."""
        self.left(session_id, now)
        questions = asked_questions(tool)
        if questions is None:
            return None
        parts = [Part(question_html(asked, number, len(questions)), self._grant(question_buttons(asked), asked),
                      asked)
                 for number, asked in enumerate(questions, 1)]
        ask = self._raise(session_id, pane, questions_key(questions), parts, now)
        ask.questions = questions
        return ask

    def _raise(self, session_id: SessionId, pane: PaneId, expected: str, parts: list[Part], now: float) -> Ask:
        self.left(session_id, now)
        ask = Ask(self.next_id, session_id, pane, expected, parts, Open(), raised=now, next_probe=now)
        self.asks[ask.id] = ask
        self.newest[session_id] = ask.id
        self.next_id += 1
        return ask

    def covered(self, session_id: SessionId) -> None:
        """Any PermissionRequest, a subagent's, a question, or a plan too, may draw a dialog over the session's
        asks, so none of them can record a screen id after it."""
        self.newest.pop(session_id, None)
        for ask in self._of(session_id):
            ask.covered = True

    def requested(self, session_id: SessionId) -> None:
        """The main thread's new PermissionRequest waits until something answers it."""
        self.answered_sessions.discard(session_id)

    def left(self, session_id: SessionId, now: float) -> None:
        for ask in self._of(session_id):
            if isinstance(ask.state, Open):
                ask.state = Cleared(now)

    def gone(self, session_id: SessionId) -> None:
        self.newest.pop(session_id, None)
        for ask in self._of(session_id):
            if not isinstance(ask.state, Ended):
                ask.state = Ended(GONE)

    def waiting(self, session_id: SessionId) -> bool:
        """The session's newest dialog has an unended ask, whose message stands in for its waiting line."""
        ask = self.asks.get(self.newest.get(session_id, 0))
        return ask is not None and not isinstance(ask.state, Ended)

    def notice(self, pane: PaneId, answer: PaneAnswer | None, by: AnswerSource, request: str) -> Ask | None:
        """answer.py's notice ends the newest ask on that pane whose request matches, preferring one whose
        dialog the bridge still thinks is up over one already cleared. answer is None for a question set."""
        matches = [ask for ask in self.asks.values()
                   if ask.pane == pane and not isinstance(ask.state, Ended) and fingerprint(ask.expect) == request
                   and (ask.questions is None) == (answer is not None)]
        if not matches:
            return None
        ask = min(matches, key=lambda a: (isinstance(a.state, Cleared), -a.id))
        if answer is None:
            self._end(ask, Ended(answered_in(by), picked=by is AnswerSource.TELEGRAM))
        else:
            self._end(ask, Ended(answered(by, answer)))
        return ask

    def press(self, token: str, index: int) -> PressReply | PressRun | PressQuestions:
        if token in self.spent:
            return PressReply("already answered")
        found = next(((ask, part) for ask in self.asks.values() if isinstance(ask.state, Open)
                      for part in ask.parts if part.grant is not None and part.grant.token == token), None)
        if found is None or not 0 <= index < len(found[1].grant.buttons):
            return PressReply("expired")
        ask, part = found
        if ask.questions is not None:
            return self._press_question(ask, part, index)
        kind, answer = part.grant.buttons[index]
        if kind == "answer" and answer is PaneAnswer.AUTO_MODE:
            self.spent.add(token)
            part.grant = self._grant((("confirm", answer), ("back", None)))
            return PressReply(f"Tap Confirm to {LABELS[answer]}")
        if kind == "back":
            self.spent.add(token)
            part.grant = self._grant(ANSWER_BUTTONS)
            return PressReply("")
        if ask.screen is None:
            return PressReply(NOT_SEEN, unbound=ask.id)
        self.spent.add(token)
        ask.state = Answering(answer)
        return PressRun(ask.id, ask.pane, answer, ask.expect, ask.screen)

    def _press_question(self, ask: Ask, part: Part, index: int) -> PressReply | PressQuestions:
        grant = part.grant
        kind, value = grant.buttons[index]
        if kind == "option":
            return self._pick(ask, part, {"options": [value]}, cut(part.asked.labels[value], ANSWER_LIMIT))
        if kind == "toggle":
            buttons = list(grant.buttons)
            buttons[index] = ("toggle", (value[0], not value[1]))
            part.grant = Grant(grant.token, tuple(buttons), tuple(_label(b, part.asked) for b in buttons))
            return PressReply("")
        if kind == "submit":
            if not grant.toggled():
                return PressReply(PICK_ONE)
            return self._pick(ask, part, {"options": grant.toggled()}, SUBMITTED)
        if part.message_id is None:
            return PressReply("expired")
        if part.prompted:
            return PressReply(REPLY_PROMPT)
        part.prompted = True
        self.prompt_sequence += 1
        self.owed_prompts.append((ask.id, ask.parts.index(part), self.prompt_sequence))
        return PressReply(REPLY_PROMPT)

    def reply(self, message_id: int, text: str) -> PressReply | PressQuestions | None:
        """An Other… reply, or None when message_id is no Other… prompt. The parser admits only allowlisted
        senders."""
        target = self.prompts.get(message_id)
        if target is None:
            return None
        ask = self.asks.get(target[0])
        if ask is None or not isinstance(ask.state, Open):
            return PressReply("expired")
        part = ask.parts[target[1]]
        if part.grant is None:
            return PressReply("already answered")
        if not text.strip():
            return PressReply(AS_TEXT)
        typed = free_text(text)
        if typed is None:
            return PressReply(NO_COMMAND if text.strip()[0] in "/!" else TOO_LONG)
        return self._pick(ask, part, {"text": typed}, "")

    def _pick(self, ask: Ask, part: Part, choice: dict, reply: str) -> PressReply | PressQuestions:
        """Records a question's choice. The last one runs the key script, so it needs the dialog's screen id."""
        last = all(other.choice is not None for other in ask.parts if other is not part)
        if last and ask.screen is None:
            return PressReply(NOT_SEEN, unbound=ask.id)
        self.spent.add(part.grant.token)
        part.grant = None
        part.choice = choice
        if not last:
            return PressReply(reply)
        ask.state = Answering(None)
        request = question_request(ask.questions, [p.choice for p in ask.parts])
        return PressQuestions(ask.id, ask.session_id, ask.pane, request, ask.screen, reply)

    def answered(self, ask_id: int, answer: PaneAnswer | None, outcome: AnswerOutcome, now: float,
                 reply: str = "") -> str:
        """Applies the bridge's own answer.py run and returns the press's callback text. Only a run that
        surely sent no key while the dialog stays up gives the ask fresh buttons, and a question set's
        choices start over."""
        ask = self.asks.get(ask_id)
        waiting = ask is not None and isinstance(ask.state, Answering)
        if isinstance(outcome, AnswerSent) and outcome.cleared:
            if ask is not None and not isinstance(ask.state, Ended):
                self._end(ask, Ended(answered(AnswerSource.TELEGRAM, answer)) if answer is not None
                          else Ended(answered_in(AnswerSource.TELEGRAM), picked=True))
            return LABELS[answer] if answer is not None else reply
        if isinstance(outcome, AnswerUnknown) or (isinstance(outcome, AnswerRefused) and not outcome.dialog):
            if waiting:
                ask.state = Cleared(now)
            return UNKNOWN if isinstance(outcome, AnswerUnknown) else outcome.error
        if waiting:
            ask.state = Open()
            for part in ask.parts:
                part.choice = None
                part.grant = self._grant(question_buttons(part.asked), part.asked) if part.asked is not None \
                    else self._grant(ANSWER_BUTTONS)
        return STILL_SHOWN if isinstance(outcome, AnswerSent) else outcome.error

    def probes(self, now: float) -> list[ProbeJob]:
        """While an ask seeks its dialog it probes every SEEK_S, then every PROBE_S once posted."""
        jobs = []
        for ask in self.asks.values():
            if not isinstance(ask.state, Open) or ask.probing or ask.next_probe > now:
                continue
            seeking = ask.seeking(now)
            if not seeking and all(part.message_id is None for part in ask.parts):
                continue
            ask.probing = True
            ask.next_probe = now + (SEEK_S if seeking else PROBE_S)
            jobs.append(ProbeJob(ask.id, ask.pane, ask.expect, ask.questions is not None))
        return jobs

    def probed(self, ask_id: int, present: bool | None, screen: str | None, now: float) -> bool:
        """Applies a probe. True when it recorded the ask's screen id."""
        ask = self.asks.get(ask_id)
        if ask is None:
            return False
        ask.probing = False
        if present is None or not isinstance(ask.state, Open):
            return False
        seen = screen is not None and ask.screen is None and not ask.covered
        if seen:
            ask.screen = screen
            ask.next_probe = now + PROBE_S
        if ask.seeking(now):
            return seen
        ask.misses = 0 if present else ask.misses + 1
        if ask.misses >= PROBE_MISSES:
            self._end(ask, Ended(TERMINAL))
        return seen

    def expire(self, now: float) -> None:
        for ask in self.asks.values():
            if isinstance(ask.state, Cleared) and ask.state.since + NOTICE_GRACE_S <= now:
                self._end(ask, Ended(TERMINAL))

    def ops(self, thread_of: Callable[[SessionId], int | None]) -> list:
        """The posts, edits, and Other… prompts the asks owe. A message that ended before its post goes
        unposted, and an ask whose every message settled its final edit is forgotten."""
        ops: list = []
        for ask_id in sorted(self.asks):
            ask = self.asks[ask_id]
            settled = True
            for index, part in enumerate(ask.parts):
                if part.posting or part.editing:
                    settled = False
                    continue
                if part.message_id is None:
                    if isinstance(ask.state, Ended) or part.dead:
                        continue
                    settled = False
                    thread = thread_of(ask.session_id)
                    if not isinstance(ask.state, Open) or thread is None:
                        continue
                    part.posting = True
                    text, keyboard = self._view(ask, part)
                    ops.append(PostAsk(ask.session_id, thread, ask.id, text, keyboard, index))
                    continue
                view = self._view(ask, part)
                if view == part.shown:
                    settled = settled and isinstance(ask.state, Ended)
                    continue
                settled = False
                text, keyboard = view
                part.editing = True
                ops.append(EditAsk(ask.session_id, part.message_id, ask.id,
                                   None if part.shown is not None and part.shown[0] == text else text, keyboard,
                                   index))
            if settled:
                del self.asks[ask_id]
        owed = []
        for ask_id, index, sequence in self.owed_prompts:
            ask = self.asks.get(ask_id)
            if ask is None or not isinstance(ask.state, Open) or ask.parts[index].grant is None:
                continue
            thread = thread_of(ask.session_id)
            if thread is None:
                owed.append((ask_id, index, sequence))
                continue
            ops.append(PostAskPrompt(ask.session_id, thread, ask_id, index,
                                     prompt_html(ask.parts[index].asked, index + 1, len(ask.parts)), sequence))
        self.owed_prompts = owed
        return ops

    def settled(self, op: PostAsk | EditAsk | PostAskPrompt, reply: Ok | None, accepted: bool,
                gone: bool = False) -> None:
        if isinstance(op, PostAskPrompt):
            if accepted and reply is not None and reply.message_id is not None:
                self.prompts[reply.message_id] = (op.ask, op.part)
            elif op.ask in self.asks and 0 <= op.part < len(self.asks[op.ask].parts):
                self.asks[op.ask].parts[op.part].prompted = False
            return
        ask = self.asks.get(op.ask)
        if ask is None or not 0 <= op.part < len(ask.parts):
            return
        part = ask.parts[op.part]
        if isinstance(op, PostAsk):
            part.posting = False
            if gone:
                return
            if accepted and reply is not None and reply.message_id is not None:
                part.message_id = reply.message_id
                part.shown = (op.text, op.keyboard)
            else:
                part.dead = True
            return
        part.editing = False
        if not (accepted or gone):
            part.edit_failures += 1
            if part.edit_failures < EDIT_TRIES:
                return
        part.edit_failures = 0
        text = op.text if op.text is not None else (part.shown[0] if part.shown else part.html)
        part.shown = (text, op.keyboard)

    def owed(self) -> frozenset:
        """Sessions with an ask message still to post or settle, so their topic closes after it."""
        return frozenset(ask.session_id for ask in self.asks.values() if not all(part.dead for part in ask.parts))

    def _view(self, ask: Ask, part: Part) -> tuple:
        if isinstance(ask.state, Ended):
            outcome = ask.state.outcome
            if ask.state.picked and part.choice is not None:
                outcome += ": " + picked(part.asked, part.choice)
            return closing(part.html, outcome), ()
        if isinstance(ask.state, Open):
            if part.grant is not None:
                return part.html, part.grant.keyboard()
            return closing(part.html, "Picked: " + picked(part.asked, part.choice)), ()
        return part.shown if part.shown is not None else (part.html, ())

    def _end(self, ask: Ask, ended: Ended) -> None:
        ask.state = ended
        if ended.outcome != GONE:
            self.answered_sessions.add(ask.session_id)

    def _of(self, session_id: SessionId) -> list[Ask]:
        return [ask for ask in self.asks.values() if ask.session_id == session_id]

    def _grant(self, buttons: tuple, asked: Asked | None = None) -> Grant:
        return Grant(self.token(), buttons, tuple(_label(button, asked) for button in buttons))
