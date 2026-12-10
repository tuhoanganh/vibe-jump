"""Pure port of SessionPhase.after, SessionTable.apply's finish rule, TurnOrigin, PromptText.display,
and the SessionWork subset that status and finish need.

Events in, state out. No clock reads, no I/O, no logging. Held to Swift by
app/Tests/bridge-golden/reducer/*.json, which the Swift self-test writes from
hook-samples and synthesized payloads, and `vj-bridge.pyz selftest` replays (see selftest.py).

Parity surface (each string is compared byte for byte against Swift):
  phase_label(phase)   == SessionPhase.label
  status_label(live)   == CardStatus label incl. the done-with-background override
  change.finishes      == PhaseChange.finishes
  running_background() == SessionWork.runningBackground
  task_summary()       == SessionWork.taskSummary

State shape (state.json "sessions", so redacted Live survives a restart):
  {"phase": {"kind": <starting|working|thinking|waiting|compacting|failed|permission|question|done|ended>, ...},
   "origin": "user|handBack|system", "deferred": bool,
   "work": {"subagents": [{"agent_id","call_id","type","background","ended"}],
            "tasks": [[id, "pending|inProgress|completed"]], "jobs": [id]},
   "cwd": str, "transcript": str}
  Compacting carries "resume", Failed "error", permission "tool", question "tool" and
  "questions":[{"text","header","options":[labels],"multi"}], done "message", ended "reason".
  A ToolCall is {"name","use_id","input"}; a redacted input is the string "redacted".

What it deliberately does not port: activity line, subagent descriptions and
models, prune(), dropDead, answer outcomes (`after(_:of:)`). The bridge never
feeds a Telegram answer into the reducer; core keeps that in an overlay when
S1.7b lands, so the reducer's output depends on hooks alone, which is the only
input the golden files can pin.
"""
from __future__ import annotations

import json
from dataclasses import replace

from model import (
    AgentOrigin,
    AnsweringQuestion,
    BackgroundTasks,
    Compacting,
    Done,
    Ended,
    EventKind,
    Failed,
    HookEvent,
    Live,
    NeedsPermission,
    Phase,
    PhaseChange,
    Question,
    REDACTED,
    SessionId,
    Starting,
    SubagentRun,
    TaskState,
    Thinking,
    ToolCall,
    TurnOrigin,
    WaitingInput,
    Work,
    Working,
)

ASK_USER_QUESTION = "AskUserQuestion"
PLAN_TOOL = "ExitPlanMode"

_MAX_TASKS = 50
_MAX_SUBAGENTS = 20
_MAX_TEXT = 120


class _Invalid(Exception):
    pass


def decode(body: bytes | dict) -> HookEvent | None:
    """Parse one hook payload with HookEvent.swift's required fields per kind.

    None for invalid JSON, a missing required field, or an unknown hook_event_name
    (Swift's .unrecognized, which SessionTable.apply ignores). Never raises.

    The body may be a bare hook payload or a whole hook-samples HTTP fixture
    ({"method","path","headers","body":...}); a real payload always carries
    "hook_event_name", so the fixture wrapper is unwrapped only when it is absent.
    """
    try:
        return _decode(body)
    except Exception:
        return None


def _decode(body: object) -> HookEvent:
    if isinstance(body, (bytes, bytearray)):
        try:
            body = json.loads(bytes(body).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            raise _Invalid("json") from None
    if not isinstance(body, dict):
        raise _Invalid("object")
    if "hook_event_name" not in body:
        inner = body.get("body")
        if isinstance(inner, dict):
            body = inner
    name = body.get("hook_event_name")
    if not isinstance(name, str):
        raise _Invalid("hook_event_name")
    try:
        kind = EventKind(name)
    except ValueError:
        raise _Invalid("hook_event_name") from None
    session = body.get("session_id")
    cwd = body.get("cwd")
    transcript = body.get("transcript_path")
    if not isinstance(session, str) or not isinstance(cwd, str) or not isinstance(transcript, str):
        raise _Invalid("common")
    prompt = tool = response = message = notification_type = reason = error = source = task_id = None
    if kind is EventKind.USER_PROMPT_SUBMIT:
        prompt = _string(body, "prompt")
    elif kind in (EventKind.PRE_TOOL_USE, EventKind.PERMISSION_REQUEST, EventKind.POST_TOOL_USE):
        tool = _tool(body)
        if kind is EventKind.POST_TOOL_USE:
            response = _field(body, "tool_response")
    elif kind is EventKind.NOTIFICATION:
        message = _string(body, "message")
        notification_type = _string(body, "notification_type")
    elif kind is EventKind.STOP:
        message = _opt_string(body, "last_assistant_message")
    elif kind is EventKind.SESSION_END:
        reason = _string(body, "reason")
    elif kind is EventKind.STOP_FAILURE:
        error = _opt_string(body, "error")
    elif kind is EventKind.SESSION_START:
        source = _opt_string(body, "source")
    elif kind in (EventKind.TASK_CREATED, EventKind.TASK_COMPLETED):
        task_id = _string(body, "task_id")
        _string(body, "task_subject")
    elif kind in (EventKind.SUBAGENT_START, EventKind.SUBAGENT_STOP):
        _string(body, "agent_id")
        _string(body, "agent_type")
    agent = _agent(body)
    effort = None
    if agent is None:
        raw_effort = body.get("effort")
        if isinstance(raw_effort, dict) and isinstance(raw_effort.get("level"), str):
            effort = raw_effort["level"]
    background = None
    if kind in (EventKind.STOP, EventKind.STOP_FAILURE):
        raw_background = body.get("background_tasks")
        if isinstance(raw_background, list):
            agents: set[str] = set()
            jobs: set[str] = set()
            for task in raw_background:
                if not isinstance(task, dict):
                    continue
                if task.get("status") == "running" and isinstance(task.get("id"), str):
                    (agents if task.get("type") == "subagent" else jobs).add(task["id"])
            background = BackgroundTasks(frozenset(agents), frozenset(jobs))
    agent_transcript = _opt_string(body, "agent_transcript_path") if kind is EventKind.SUBAGENT_STOP else None
    return HookEvent(
        kind=kind,
        session_id=SessionId(session),
        cwd=cwd,
        transcript_path=transcript,
        agent=agent,
        effort=effort,
        background=background,
        prompt=prompt,
        tool=tool,
        response=response,
        message=message,
        notification_type=notification_type,
        reason=reason,
        error=error,
        source=source,
        task_id=task_id,
        agent_transcript_path=agent_transcript,
    )


def _field(obj: dict, key: str) -> object:
    if key not in obj:
        raise _Invalid(key)
    return obj[key]


def _string(obj: dict, key: str) -> str:
    value = _field(obj, key)
    if not isinstance(value, str):
        raise _Invalid(key)
    return value


def _opt_string(obj: dict, key: str) -> str | None:
    value = obj.get(key)
    return value if isinstance(value, str) else None


def _tool(obj: dict) -> ToolCall:
    return ToolCall(_string(obj, "tool_name"), _opt_string(obj, "tool_use_id"), _field(obj, "tool_input"))


def _agent(obj: dict) -> AgentOrigin | None:
    agent_id = _opt_string(obj, "agent_id")
    agent_type = _opt_string(obj, "agent_type")
    if agent_id is not None and agent_type is not None:
        return AgentOrigin(agent_id, agent_type)
    return None


def fresh(ev: HookEvent) -> Live:
    """The record SessionTable.apply creates for an unseen key: phase starting, origin system, empty work."""
    return Live(Starting(), TurnOrigin.SYSTEM, False, Work(), ev.cwd, ev.transcript_path)


def apply(live: Live, ev: HookEvent) -> tuple[Live, PhaseChange | None]:
    """SessionTable.apply for one session. Returns the new state and the change, or None when the phase is unchanged."""
    old = live.phase
    phase = old if ev.agent is not None else after(old, ev)
    work = apply_work(live.work, ev)
    if ev.kind is EventKind.USER_PROMPT_SUBMIT and ev.agent is None and ev.prompt is not None:
        origin = turn_origin(ev.prompt)
    else:
        origin = live.turn_origin
    deferred = live.deferred_finish
    finishes = False
    if old != phase and isinstance(phase, Done):
        running = running_background(work)
        claims = origin != TurnOrigin.SYSTEM or deferred
        finishes = running == 0 and claims
        if running > 0 and origin != TurnOrigin.SYSTEM:
            deferred = True
        if finishes:
            deferred = False
    new = Live(phase, origin, deferred, work, ev.cwd, ev.transcript_path)
    change = None if old == phase else PhaseChange(old, phase, finishes)
    return new, change


def after(phase: Phase, ev: HookEvent) -> Phase:
    """SessionPhase.after(kind). SessionStart -> starting even from ended; ended absorbs everything else."""
    kind = ev.kind
    if kind is EventKind.SESSION_START:
        return Starting()
    if isinstance(phase, Ended):
        return phase
    if kind is EventKind.USER_PROMPT_SUBMIT:
        return Thinking()
    if kind is EventKind.PRE_TOOL_USE:
        return phase if _pending_tool(phase) is not None else Working()
    if kind is EventKind.PERMISSION_REQUEST:
        question = _question_ask(ev.tool)
        return question if question is not None else NeedsPermission(ev.tool)
    if kind is EventKind.POST_TOOL_USE:
        pending = _pending_tool(phase)
        return phase if pending is not None and pending != ev.tool.name else Thinking()
    if kind is EventKind.NOTIFICATION:
        if ev.notification_type == "idle_prompt" and isinstance(phase, (Starting, Working, Thinking)):
            return WaitingInput()
        return phase
    if kind is EventKind.STOP:
        return Done(ev.message)
    if kind is EventKind.SESSION_END:
        return Ended(ev.reason)
    if kind is EventKind.PRE_COMPACT:
        return phase if isinstance(phase, Compacting) else Compacting(phase)
    if kind is EventKind.POST_COMPACT:
        return phase.resume if isinstance(phase, Compacting) else phase
    if kind is EventKind.STOP_FAILURE:
        return Failed(ev.error if ev.error is not None else "unknown")
    return phase


def _pending_tool(phase: Phase) -> str | None:
    if isinstance(phase, (NeedsPermission, AnsweringQuestion)):
        return phase.tool.name
    return None


def _question_ask(tool: ToolCall | None) -> AnsweringQuestion | None:
    if tool is None or tool.name != ASK_USER_QUESTION or not isinstance(tool.input, dict):
        return None
    items = tool.input.get("questions")
    if not isinstance(items, list):
        return None
    questions = tuple(q for q in (_parse_question(item) for item in items) if q is not None)
    return AnsweringQuestion(tool, questions) if questions else None


def _parse_question(value: object) -> Question | None:
    if not isinstance(value, dict):
        return None
    text = value.get("question")
    if not isinstance(text, str):
        return None
    options: list[str] = []
    raw_options = value.get("options")
    if isinstance(raw_options, list):
        for item in raw_options:
            if isinstance(item, dict) and isinstance(item.get("label"), str):
                options.append(item["label"])
    multi_select = value.get("multiSelect")
    header = value.get("header")
    return Question(text, header if isinstance(header, str) else "",
                    tuple(options), multi_select if isinstance(multi_select, bool) else False)


def apply_work(work: Work, ev: HookEvent) -> Work:
    """SessionWork.apply, subagent binding and background survival included (SessionWork.swift)."""
    kind = ev.kind
    subs = list(work.subagents)
    tasks = list(work.tasks)
    jobs = set(work.background_jobs)
    if kind is EventKind.USER_PROMPT_SUBMIT:
        if ev.prompt is not None and display_prompt(ev.prompt) is not None:
            subs = [run for run in subs if not run.ended]
    elif kind is EventKind.PRE_TOOL_USE:
        if ev.agent is not None:
            subs = _touch(subs, ev.agent)
        elif ev.tool is not None and ev.tool.name == "Agent":
            subs = _launch(subs, ev.tool)
    elif kind is EventKind.POST_TOOL_USE:
        if ev.agent is not None:
            subs = _touch(subs, ev.agent)
        else:
            subs, tasks = _finish(subs, tasks, ev.tool, ev.response)
    elif kind is EventKind.SUBAGENT_START:
        if ev.agent is not None:
            subs = _start(subs, ev.agent)
    elif kind is EventKind.SUBAGENT_STOP:
        if ev.agent is not None:
            subs = _end(subs, ev.agent)
    elif kind is EventKind.TASK_CREATED:
        if ev.task_id is not None:
            tasks = _upsert(tasks, ev.task_id, TaskState.PENDING, False)
    elif kind is EventKind.TASK_COMPLETED:
        if ev.task_id is not None:
            tasks = _upsert(tasks, ev.task_id, TaskState.COMPLETED, True)
    elif kind in (EventKind.STOP, EventKind.STOP_FAILURE):
        if ev.background is not None:
            jobs = set(ev.background.jobs)
        subs = _end_running(subs, True, ev.background)
    elif kind is EventKind.SESSION_END:
        jobs = set()
        subs = _end_running(subs, False, None)
    elif kind is EventKind.SESSION_START:
        if ev.source is None or ev.source in ("startup", "clear"):
            return Work()
    return Work(tuple(subs), tuple(tasks), frozenset(jobs))


def _touch(subs: list[SubagentRun], agent: AgentOrigin) -> list[SubagentRun]:
    if not any(run.agent_id == agent.id for run in subs):
        subs = _append(subs, SubagentRun(agent.id, None, _capped(agent.type), False, False))
    return subs


def _launch(subs: list[SubagentRun], call: ToolCall) -> list[SubagentRun]:
    if not isinstance(call.input, dict):
        return subs
    fields = call.input
    sub_type = fields.get("subagent_type")
    if not isinstance(sub_type, str) or sub_type == "":
        sub_type = "agent"
    background = fields.get("run_in_background")
    if not isinstance(background, bool):
        background = False
    return _append(subs, SubagentRun(None, call.use_id, _capped(sub_type), background, False))


def _start(subs: list[SubagentRun], agent: AgentOrigin) -> list[SubagentRun]:
    if any(run.agent_id == agent.id for run in subs):
        return subs
    for index, run in enumerate(subs):
        if run.agent_id is None and run.type == agent.type:
            subs = list(subs)
            subs[index] = replace(run, agent_id=agent.id)
            return subs
    return _append(subs, SubagentRun(agent.id, None, _capped(agent.type), False, False))


def _end(subs: list[SubagentRun], agent: AgentOrigin) -> list[SubagentRun]:
    for index, run in enumerate(subs):
        if run.agent_id == agent.id:
            if not run.ended:
                subs = list(subs)
                subs[index] = replace(run, ended=True)
            return subs
    return subs


def _finish(subs: list[SubagentRun], tasks: list[tuple[str, TaskState]],
            call: ToolCall | None, response: object) -> tuple[list[SubagentRun], list[tuple[str, TaskState]]]:
    if call is None:
        return subs, tasks
    if call.name == "Agent":
        return _launched(subs, call, response), tasks
    if call.name == "TaskCreate":
        return subs, _created(tasks, response)
    if call.name == "TaskUpdate":
        return subs, _updated(tasks, call)
    if call.name == "TodoWrite":
        return subs, _replace_todos(tasks, call)
    return subs, tasks


def _launched(subs: list[SubagentRun], call: ToolCall, response: object) -> list[SubagentRun]:
    if not isinstance(response, dict):
        return subs
    agent_id = response.get("agentId")
    if not isinstance(agent_id, str):
        return subs
    index = None
    if call.use_id is not None:
        index = next((i for i, run in enumerate(subs) if run.call_id is not None and run.call_id == call.use_id), None)
    if index is None:
        index = next((i for i, run in enumerate(subs) if run.agent_id == agent_id), None)
    if index is None:
        return subs
    subs = list(subs)
    if subs[index].agent_id != agent_id:
        other = next((i for i, run in enumerate(subs) if i != index and run.agent_id == agent_id), None)
        if other is not None:
            subs[other] = replace(subs[other], agent_id=subs[index].agent_id)
        subs[index] = replace(subs[index], agent_id=agent_id)
    status = response.get("status")
    if status == "async_launched":
        subs[index] = replace(subs[index], background=True)
    elif status == "completed" and not subs[index].ended:
        subs[index] = replace(subs[index], ended=True)
    return subs


def _created(tasks: list[tuple[str, TaskState]], response: object) -> list[tuple[str, TaskState]]:
    if not isinstance(response, dict):
        return tasks
    task = response.get("task")
    if not isinstance(task, dict):
        return tasks
    task_id = _task_id(task.get("id"))
    return tasks if task_id is None else _upsert(tasks, task_id, TaskState.PENDING, False)


def _updated(tasks: list[tuple[str, TaskState]], call: ToolCall) -> list[tuple[str, TaskState]]:
    if not isinstance(call.input, dict):
        return tasks
    task_id = _task_id(call.input.get("taskId"))
    if task_id is None:
        return tasks
    status = call.input.get("status")
    if status == "deleted":
        return [item for item in tasks if item[0] != task_id]
    for index, (existing, _) in enumerate(tasks):
        if existing == task_id:
            named = _named(status)
            if named is not None:
                tasks = list(tasks)
                tasks[index] = (task_id, named)
            return tasks
    return tasks


def _replace_todos(tasks: list[tuple[str, TaskState]], call: ToolCall) -> list[tuple[str, TaskState]]:
    if not isinstance(call.input, dict):
        return tasks
    todos = call.input.get("todos")
    if not isinstance(todos, list):
        return tasks
    out: list[tuple[str, TaskState]] = []
    for index, item in enumerate(todos[:_MAX_TASKS]):
        if not isinstance(item, dict):
            continue
        content = item.get("content")
        if not isinstance(content, str) or content == "":
            continue
        out.append((f"todo-{index}", _named(item.get("status")) or TaskState.PENDING))
    return out


def _upsert(tasks: list[tuple[str, TaskState]], task_id: str, state: TaskState,
            overwrite_state: bool) -> list[tuple[str, TaskState]]:
    for index, (existing, _) in enumerate(tasks):
        if existing == task_id:
            if overwrite_state:
                tasks = list(tasks)
                tasks[index] = (task_id, state)
            return tasks
    tasks = list(tasks) + [(task_id, state)]
    if len(tasks) > _MAX_TASKS:
        tasks = tasks[1:]
    return tasks


def _end_running(subs: list[SubagentRun], keeping_background: bool,
                 reported: BackgroundTasks | None) -> list[SubagentRun]:
    out = list(subs)
    for index, run in enumerate(out):
        if run.ended:
            continue
        if reported is not None:
            still_running = run.agent_id in reported.agents if run.agent_id is not None else bool(reported.agents)
        else:
            still_running = True
        if keeping_background and run.background and still_running:
            continue
        out[index] = replace(run, ended=True)
    return out


def _append(subs: list[SubagentRun], run: SubagentRun) -> list[SubagentRun]:
    out = list(subs) + [run]
    if len(out) > _MAX_SUBAGENTS:
        index = next((i for i, item in enumerate(out) if not item.ended), 0)
        del out[index]
    return out


_TASK_STATES = {"pending": TaskState.PENDING, "in_progress": TaskState.IN_PROGRESS,
                "completed": TaskState.COMPLETED}


def _named(raw: object) -> TaskState | None:
    return _TASK_STATES.get(raw) if isinstance(raw, str) else None


def _task_id(value: object) -> str | None:
    if isinstance(value, str):
        return value or None
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    return None


def _capped(text: str) -> str:
    flat = " ".join(text.split())
    return flat if len(flat) <= _MAX_TEXT else flat[:_MAX_TEXT - 1] + "…"


def turn_origin(prompt: str) -> TurnOrigin:
    """TurnOrigin.init: `<agent-message from=` is handBack, display(prompt) is None is system, else user."""
    if prompt.strip().startswith("<agent-message from="):
        return TurnOrigin.HAND_BACK
    return TurnOrigin.USER if display_prompt(prompt) is not None else TurnOrigin.SYSTEM


def display_prompt(raw: str) -> str | None:
    """PromptText.display. Used for turn_origin and the user-prompt check."""
    text = raw.strip()
    if not text:
        return None
    if text.startswith("<task-notification>") or text.startswith("<system-reminder>") \
            or text.startswith("<agent-message from="):
        return None
    name = _tag_body("command-name", text)
    if name is not None:
        if not name:
            return None
        args = _tag_body("command-args", text) or ""
        return name if not args else f"{name} {args}"
    command = _tag_body("bash-input", text)
    if command is not None:
        return f"! {command}" if command else None
    return text


def _tag_body(tag: str, text: str) -> str | None:
    open_tag = f"<{tag}>"
    close_tag = f"</{tag}>"
    start = text.find(open_tag)
    if start < 0:
        return None
    body_start = start + len(open_tag)
    end = text.find(close_tag, body_start)
    if end < 0:
        return None
    return text[body_start:end].strip()


def running_background(work: Work) -> int:
    return sum(1 for run in work.subagents if not run.ended) + len(work.background_jobs)


def task_summary(work: Work) -> str | None:
    if not work.tasks:
        return None
    counts = [
        (sum(1 for _, state in work.tasks if state is TaskState.COMPLETED), "done"),
        (sum(1 for _, state in work.tasks if state is TaskState.IN_PROGRESS), "in progress"),
        (sum(1 for _, state in work.tasks if state is TaskState.PENDING), "open"),
    ]
    return ", ".join(f"{count} {label}" for count, label in counts if count > 0)


def phase_label(phase: Phase) -> str:
    """SessionPhase.label, e.g. `needsPermission(Bash)`, `compacting(thinking)`, `answeringQuestion(3)`."""
    if isinstance(phase, Starting):
        return "starting"
    if isinstance(phase, Working):
        return "working"
    if isinstance(phase, Thinking):
        return "thinking"
    if isinstance(phase, Compacting):
        return f"compacting({phase_label(phase.resume)})"
    if isinstance(phase, Failed):
        return f"failed({phase.error})"
    if isinstance(phase, WaitingInput):
        return "waitingInput"
    if isinstance(phase, NeedsPermission):
        return f"needsPermission({phase.tool.name})"
    if isinstance(phase, AnsweringQuestion):
        return f"answeringQuestion({len(phase.questions)})"
    if isinstance(phase, Done):
        return "done"
    return f"ended({phase.reason})"


def status_label(live: Live) -> str:
    """CardStatus label: starting, working, thinking, compacting, rate-limited, `error · <kind>`,
    waiting for you, `needs approval · <Tool>`, `plan ready for review` for ExitPlanMode, asking
    a question, done, ended. Done with running background work reads as working (LiveSession.status)."""
    phase = live.phase
    if isinstance(phase, Done) and running_background(live.work) > 0:
        return "working"
    if isinstance(phase, Starting):
        return "starting"
    if isinstance(phase, Working):
        return "working"
    if isinstance(phase, Thinking):
        return "thinking"
    if isinstance(phase, Compacting):
        return "compacting"
    if isinstance(phase, Failed):
        return "rate-limited" if phase.error == "rate_limit" else "error · " + phase.error.replace("_", " ")
    if isinstance(phase, WaitingInput):
        return "waiting for you"
    if isinstance(phase, NeedsPermission):
        if phase.tool.name == PLAN_TOOL:
            return "plan ready for review"
        return f"needs approval · {phase.tool.name}"
    if isinstance(phase, AnsweringQuestion):
        return "asking a question"
    if isinstance(phase, Done):
        return "done"
    return "ended"


def pending_ask(live: Live) -> bool:
    """True in needsPermission or answeringQuestion at the top level only.

    Swift's pendingCall reads only the top-level phase, so a session in
    compacting(resume: needsPermission) has no pending ask. Mirror that."""
    return isinstance(live.phase, (NeedsPermission, AnsweringQuestion))


def redact(live: Live) -> Live:
    """The form state.json stores: Done.last_message -> None, ToolCall.input -> REDACTED,
    Failed.error kept (it is the error kind, not text). Applied by core.snapshot()."""
    return replace(live, phase=_redact_phase(live.phase))


def _redact_phase(phase: Phase) -> Phase:
    if isinstance(phase, Done):
        return Done(None)
    if isinstance(phase, NeedsPermission):
        return NeedsPermission(_redact_tool(phase.tool))
    if isinstance(phase, AnsweringQuestion):
        return AnsweringQuestion(_redact_tool(phase.tool), phase.questions)
    if isinstance(phase, Compacting):
        return Compacting(_redact_phase(phase.resume))
    return phase


def _redact_tool(tool: ToolCall) -> ToolCall:
    return ToolCall(tool.name, tool.use_id, REDACTED)


def phase_kind(phase: Phase) -> str:
    if isinstance(phase, Starting):
        return "starting"
    if isinstance(phase, Working):
        return "working"
    if isinstance(phase, Thinking):
        return "thinking"
    if isinstance(phase, WaitingInput):
        return "waiting"
    if isinstance(phase, Compacting):
        return "compacting"
    if isinstance(phase, Failed):
        return "failed"
    if isinstance(phase, NeedsPermission):
        return "permission"
    if isinstance(phase, AnsweringQuestion):
        return "question"
    if isinstance(phase, Done):
        return "done"
    return "ended"


def to_state(live: Live) -> dict:
    return {
        "phase": _phase_state(live.phase),
        "origin": live.turn_origin.value,
        "deferred": live.deferred_finish,
        "work": {
            "subagents": [
                {"agent_id": run.agent_id, "call_id": run.call_id, "type": run.type,
                 "background": run.background, "ended": run.ended}
                for run in live.work.subagents
            ],
            "tasks": [[task_id, state.value] for task_id, state in live.work.tasks],
            "jobs": sorted(live.work.background_jobs),
        },
        "cwd": live.cwd,
        "transcript": live.transcript_path,
    }


def _phase_state(phase: Phase) -> dict:
    if isinstance(phase, Starting):
        return {"kind": "starting"}
    if isinstance(phase, Working):
        return {"kind": "working"}
    if isinstance(phase, Thinking):
        return {"kind": "thinking"}
    if isinstance(phase, WaitingInput):
        return {"kind": "waiting"}
    if isinstance(phase, Compacting):
        return {"kind": "compacting", "resume": _phase_state(phase.resume)}
    if isinstance(phase, Failed):
        return {"kind": "failed", "error": phase.error}
    if isinstance(phase, NeedsPermission):
        return {"kind": "permission", "tool": _tool_state(phase.tool)}
    if isinstance(phase, AnsweringQuestion):
        return {"kind": "question", "tool": _tool_state(phase.tool),
                "questions": [{"text": q.text, "header": q.header,
                               "options": list(q.options), "multi": q.multi}
                              for q in phase.questions]}
    if isinstance(phase, Done):
        return {"kind": "done", "message": phase.last_message}
    return {"kind": "ended", "reason": phase.reason}


def _tool_state(tool: ToolCall) -> dict:
    return {"name": tool.name, "use_id": tool.use_id,
            "input": "redacted" if tool.input is REDACTED else tool.input}


def from_state(obj: object) -> Live | None:
    try:
        return _from_state(obj)
    except Exception:
        return None


def _from_state(obj: object) -> Live:
    if not isinstance(obj, dict):
        raise _Invalid("live")
    phase = _phase_from(obj.get("phase"))
    if phase is None:
        raise _Invalid("phase")
    origin = _origin_from(obj.get("origin"))
    if origin is None:
        raise _Invalid("origin")
    deferred = obj.get("deferred")
    if not isinstance(deferred, bool):
        raise _Invalid("deferred")
    work = _work_from(obj.get("work"))
    if work is None:
        raise _Invalid("work")
    cwd = obj.get("cwd")
    transcript = obj.get("transcript")
    if not isinstance(cwd, str) or not isinstance(transcript, str):
        raise _Invalid("paths")
    return Live(phase, origin, deferred, work, cwd, transcript)


def _origin_from(raw: object) -> TurnOrigin | None:
    if not isinstance(raw, str):
        return None
    try:
        return TurnOrigin(raw)
    except ValueError:
        return None


def _work_from(obj: object) -> Work | None:
    if not isinstance(obj, dict):
        return None
    raw_subs = obj.get("subagents")
    if not isinstance(raw_subs, list):
        return None
    subs = tuple(_subagent_from(item) for item in raw_subs)
    if any(run is None for run in subs):
        return None
    raw_tasks = obj.get("tasks")
    if not isinstance(raw_tasks, list):
        return None
    tasks = tuple(_task_from(item) for item in raw_tasks)
    if any(task is None for task in tasks):
        return None
    raw_jobs = obj.get("jobs")
    if not isinstance(raw_jobs, list) or any(not isinstance(job, str) for job in raw_jobs):
        return None
    return Work(subs, tasks, frozenset(raw_jobs))


def _subagent_from(obj: object) -> SubagentRun | None:
    if not isinstance(obj, dict):
        return None
    agent_id = obj.get("agent_id")
    call_id = obj.get("call_id")
    run_type = obj.get("type")
    background = obj.get("background")
    ended = obj.get("ended")
    if agent_id is not None and not isinstance(agent_id, str):
        return None
    if call_id is not None and not isinstance(call_id, str):
        return None
    if not isinstance(run_type, str) or not isinstance(background, bool) or not isinstance(ended, bool):
        return None
    return SubagentRun(agent_id, call_id, run_type, background, ended)


def _task_from(obj: object) -> tuple[str, TaskState] | None:
    if not isinstance(obj, list) or len(obj) != 2:
        return None
    task_id, raw_state = obj
    if not isinstance(task_id, str) or not isinstance(raw_state, str):
        return None
    try:
        return task_id, TaskState(raw_state)
    except ValueError:
        return None


def _phase_from(obj: object) -> Phase | None:
    if not isinstance(obj, dict):
        return None
    kind = obj.get("kind")
    if kind == "starting":
        return Starting()
    if kind == "working":
        return Working()
    if kind == "thinking":
        return Thinking()
    if kind == "waiting":
        return WaitingInput()
    if kind == "compacting":
        resume = _phase_from(obj.get("resume"))
        return None if resume is None else Compacting(resume)
    if kind == "failed":
        error = obj.get("error")
        return Failed(error) if isinstance(error, str) else None
    if kind == "permission":
        tool = _tool_from(obj.get("tool"))
        return None if tool is None else NeedsPermission(tool)
    if kind == "question":
        tool = _tool_from(obj.get("tool"))
        raw_questions = obj.get("questions")
        if tool is None or not isinstance(raw_questions, list):
            return None
        questions = tuple(_question_from(item) for item in raw_questions)
        if any(question is None for question in questions):
            return None
        return AnsweringQuestion(tool, questions)
    if kind == "done":
        message = obj.get("message")
        if message is not None and not isinstance(message, str):
            return None
        return Done(message)
    if kind == "ended":
        reason = obj.get("reason")
        return Ended(reason) if isinstance(reason, str) else None
    return None


def _tool_from(obj: object) -> ToolCall | None:
    if not isinstance(obj, dict):
        return None
    name = obj.get("name")
    use_id = obj.get("use_id")
    if not isinstance(name, str) or (use_id is not None and not isinstance(use_id, str)):
        return None
    raw_input = obj.get("input")
    return ToolCall(name, use_id, REDACTED if raw_input == "redacted" else raw_input)


def _question_from(obj: object) -> Question | None:
    if not isinstance(obj, dict):
        return None
    text = obj.get("text")
    header = obj.get("header")
    options = obj.get("options")
    multi = obj.get("multi")
    if not isinstance(text, str) or not isinstance(header, str) or not isinstance(multi, bool):
        return None
    if not isinstance(options, list) or any(not isinstance(item, str) for item in options):
        return None
    return Question(text, header, tuple(options), multi)
