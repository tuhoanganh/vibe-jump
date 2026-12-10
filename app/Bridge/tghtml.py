"""Claude Markdown to Telegram HTML parts. Mirrors app/Sources/VibeJump/TelegramHTML.swift.

The Swift self-test writes app/Tests/bridge-golden/html/*.json from the same Markdown, and
selftest.py replays them here, so the two formatters cannot drift.
"""

from __future__ import annotations

import re

LIMIT = 4096
SCHEMES = frozenset({"http", "https", "tg", "mailto"})

B = ("<b>", "</b>")
I = ("<i>", "</i>")
S = ("<s>", "</s>")
CODE = ("<code>", "</code>")
QUOTE = ("<blockquote>", "</blockquote>")
PRE = ("<pre>", "</pre>")

_PUNCT = frozenset("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")
_BARE_URL = re.compile(r'https?://[^\s<>"]+')
_SCHEME = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")


def parts(markdown: str) -> list[str]:
    return [_render(chunk) for chunk in _pack([_block_atoms(block) for block in _blocks(markdown)])]


def _blocks(text: str) -> list[tuple]:
    lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out: list[tuple] = []
    i = 0
    while i < len(lines):
        line = lines[i]
        if _is_blank(line):
            i += 1
            continue
        fence = _fence_open(line)
        if fence is not None:
            body = []
            i += 1
            while i < len(lines) and not _closes_fence(lines[i], fence):
                body.append(lines[i])
                i += 1
            i += 1
            out.append(("code", fence[2], "\n".join(body)))
        elif (heading := _heading(line)) is not None:
            out.append(("heading", heading[0], heading[1]))
            i += 1
        elif (table := _table(lines, i)) is not None:
            out.append(("table", table[0], table[1]))
            i = table[2]
        elif _is_rule(line):
            out.append(("rule",))
            i += 1
        elif _is_quote(line):
            body = []
            while i < len(lines) and _is_quote(lines[i]):
                body.append(_quote_text(lines[i]))
                i += 1
            out.append(("quote", "\n".join(body)))
        elif (first := _list_item(line)) is not None:
            items, i = _list(lines, i, first)
            out.append(("list", first[1], items))
        else:
            body = [line.strip(" \t")]
            i += 1
            while i < len(lines) and not _is_blank(lines[i]) and not _starts_block(lines, i):
                body.append(lines[i].strip(" \t"))
                i += 1
            out.append(("paragraph", "\n".join(body)))
    return out


def _is_blank(line: str) -> bool:
    return all(char in " \t" for char in line)


def _indent(line: str) -> int:
    width = 0
    for char in line:
        if char == " ":
            width += 1
        elif char == "\t":
            width += 4
        else:
            break
    return width


def _fence_open(line: str) -> tuple[str, int, str | None] | None:
    if _indent(line) > 3:
        return None
    text = line.strip(" \t")
    if not text or text[0] not in "`~":
        return None
    char = text[0]
    count = len(text) - len(text.lstrip(char))
    if count < 3:
        return None
    info = text[count:].strip(" \t")
    if char == "`" and "`" in info:
        return None
    language = info.split(" ")[0] if info else None
    return (char, count, language or None)


def _closes_fence(line: str, fence: tuple[str, int, str | None]) -> bool:
    text = line.strip(" \t")
    return len(text) >= fence[1] and all(char == fence[0] for char in text)


def _heading(line: str) -> tuple[int, str] | None:
    if _indent(line) > 3:
        return None
    text = line.strip(" \t")
    level = len(text) - len(text.lstrip("#"))
    if not 1 <= level <= 6:
        return None
    rest = text[level:]
    if rest and rest[0] != " ":
        return None
    text = re.sub(r"(^|\s)#+$", "", rest.strip(" \t")).strip(" \t")
    return (level, text)


def _is_rule(line: str) -> bool:
    if _indent(line) > 3:
        return False
    marks = [char for char in line if char not in " \t"]
    return len(marks) >= 3 and marks[0] in "-*_" and all(char == marks[0] for char in marks)


def _is_quote(line: str) -> bool:
    return _indent(line) <= 3 and line.strip(" \t").startswith(">")


def _quote_text(line: str) -> str:
    text = line.strip(" \t")[1:]
    return text[1:] if text.startswith(" ") else text


def _list_item(line: str) -> tuple[int, bool, str] | None:
    width = _indent(line)
    text = line.strip(" \t")
    if text and text[0] in "-*+" and (len(text) == 1 or text[1] == " "):
        return (width, False, text[1:].strip(" \t"))
    digits = 0
    while digits < len(text) and text[digits].isascii() and text[digits].isdigit():
        digits += 1
    if not 1 <= digits <= 9:
        return None
    rest = text[digits:]
    if rest and rest[0] in ".)" and (len(rest) == 1 or rest[1] == " "):
        return (width, True, rest[1:].strip(" \t"))
    return None


def _list(lines: list[str], start: int, first: tuple[int, bool, str]) -> tuple[list[str], int]:
    items: list[str] = []
    stack: list[int] = []
    i = start
    while i < len(lines):
        line = lines[i]
        if _is_blank(line):
            k = i
            while k < len(lines) and _is_blank(lines[k]):
                k += 1
            following = _list_item(lines[k]) if k < len(lines) else None
            if not (k < len(lines) and not _is_rule(lines[k]) and following is not None
                    and (following[1] == first[1] or following[0] > first[0])):
                break
            i = k
            continue
        item = None if _is_rule(line) else _list_item(line)
        if item is not None:
            if item[1] != first[1] and item[0] <= first[0]:
                break
            while stack and stack[-1] > item[0]:
                stack.pop()
            if not stack or stack[-1] < item[0]:
                stack.append(item[0])
            items.append("  " * (len(stack) - 1) + item[2])
        elif _indent(line) > 0 and items:
            items[-1] += " " + line.strip(" \t")
        else:
            break
        i += 1
    return (items, i)


def _starts_block(lines: list[str], i: int) -> bool:
    line = lines[i]
    return (_fence_open(line) is not None or _heading(line) is not None or _is_rule(line)
            or _is_quote(line) or _list_item(line) is not None or _table(lines, i) is not None)


def _table(lines: list[str], start: int) -> tuple[list[str], list[list[str]], int] | None:
    if start + 1 >= len(lines) or "|" not in lines[start] or "|" not in lines[start + 1]:
        return None
    header = _split_row(lines[start])
    separator = _split_row(lines[start + 1])
    if len(header) != len(separator) or not all(_is_separator_cell(cell) for cell in separator):
        return None
    rows = []
    i = start + 2
    while i < len(lines) and not _is_blank(lines[i]) and "|" in lines[i] and _fence_open(lines[i]) is None:
        cells = _split_row(lines[i])[:len(header)]
        cells += [""] * (len(header) - len(cells))
        rows.append(cells)
        i += 1
    return (header, rows, i)


def _is_separator_cell(cell: str) -> bool:
    text = cell
    if text.startswith(":"):
        text = text[1:]
    if text.endswith(":"):
        text = text[:-1]
    return bool(text) and all(char == "-" for char in text)


def _split_row(line: str) -> list[str]:
    text = line.strip(" \t")
    cells: list[str] = []
    current = ""
    in_code = False
    i = 0
    while i < len(text):
        char = text[i]
        if char == "\\" and i + 1 < len(text) and text[i + 1] == "|":
            current += "|"
            i += 2
            continue
        if char == "`":
            in_code = not in_code
        if char == "|" and not in_code:
            cells.append(current)
            current = ""
        else:
            current += char
        i += 1
    cells.append(current)
    if text.startswith("|") and len(cells) > 1:
        cells.pop(0)
    if text.endswith("|") and not text.endswith("\\|") and len(cells) > 1 and not cells[-1]:
        cells.pop()
    return [cell.strip(" \t") for cell in cells]


def _list_level(item: str) -> tuple[int, str]:
    spaces = len(item) - len(item.lstrip(" "))
    return (spaces // 2, item[spaces:])


def _list_markers(items: list[str], ordered: bool) -> list[str]:
    counters: dict[int, int] = {}
    markers = []
    for item in items:
        level = _list_level(item)[0]
        counters = {key: value for key, value in counters.items() if key <= level}
        counters[level] = counters.get(level, 0) + 1
        markers.append(f"{counters[level]}." if ordered else "•")
    return markers



def _block_atoms(block: tuple) -> list[tuple[str, tuple]]:
    kind = block[0]
    if kind == "paragraph":
        return _inline_atoms(block[1], ())
    if kind == "heading":
        return _inline_atoms(block[2], (B,))
    if kind == "list":
        ordered, items = block[1], block[2]
        atoms: list[tuple[str, tuple]] = []
        for index, (marker, item) in enumerate(zip(_list_markers(items, ordered), items)):
            level, text = _list_level(item)
            atoms.append(("  " * level + marker + " ", ()))
            atoms += _inline_atoms(text, ())
            if index < len(items) - 1:
                atoms.append(("\n", ()))
        return atoms
    if kind == "code":
        language, text = block[1], block[2]
        if not text:
            return []
        tag = (f'<pre><code class="language-{_escape_attr(language)}">' if language else "<pre><code>",
               "</code></pre>")
        lines = text.split("\n")
        return [(line if index == len(lines) - 1 else line + "\n", (tag,))
                for index, line in enumerate(lines)]
    if kind == "table":
        header, rows = block[1], block[2]
        plain = [[_plain_text(cell) for cell in row] for row in [header] + rows]
        widths = [max(len(row[column]) for row in plain) for column in range(len(header))]

        def grid_line(row: list[str]) -> str:
            return " | ".join(cell + " " * (widths[column] - len(cell)) for column, cell in enumerate(row))

        grid = [grid_line(plain[0]), " | ".join("-" * width for width in widths)] + [grid_line(row) for row in plain[1:]]
        if not rows or max(len(text) for text in grid) <= 34:
            return [(text if index == len(grid) - 1 else text + "\n", (PRE,))
                    for index, text in enumerate(grid)]
        atoms: list[tuple[str, tuple]] = []
        for row_index, row in enumerate(rows):
            lines: list[list[tuple[str, tuple]]] = [_inline_atoms(row[0], (B,))]
            for column in range(1, len(header)):
                if not plain[row_index + 1][column]:
                    continue
                prefix = "" if not plain[0][column] else plain[0][column] + ": "
                lines.append([(prefix, ())] + _inline_atoms(row[column], ()))
            for line_index, line in enumerate(lines):
                if row_index > 0 or line_index > 0:
                    atoms.append(("\n\n" if line_index == 0 else "\n", ()))
                atoms += line
        return atoms
    if kind == "quote":
        return _inline_atoms(block[1], (QUOTE,))
    return [("─" * 10, ())]


def _plain_text(raw: str) -> str:
    return "".join(text for text, _, _ in _inline(raw))


def _inline_atoms(raw: str, stack: tuple) -> list[tuple[str, tuple]]:
    atoms: list[tuple[str, tuple]] = []
    for text, formats, link in _inline(raw):
        tags: list[tuple[str, str]] = []
        if link is not None:
            href = _allowed_link(link)
            if href is not None:
                tags.append((f'<a href="{_escape_attr(href)}">', "</a>"))
        if "b" in formats:
            tags.append(B)
        if "i" in formats:
            tags.append(I)
        if "s" in formats:
            tags.append(S)
        if "code" in formats:
            tags.append(CODE)
        atoms += _line_atoms(text, stack + tuple(tags))
    return atoms


def _allowed_link(link: str) -> str | None:
    match = _SCHEME.match(link)
    return link if match and match.group(0)[:-1].lower() in SCHEMES else None


def _line_atoms(text: str, stack: tuple) -> list[tuple[str, tuple]]:
    if not text:
        return []
    atoms = []
    line = ""
    for char in text:
        line += char
        if char == "\n":
            atoms.append((line, stack))
            line = ""
    if line:
        atoms.append((line, stack))
    return atoms



def _inline(text: str) -> list[tuple[str, frozenset, str | None]]:
    spans: list[tuple[str, frozenset, str | None]] = []
    _scan(text, frozenset(), None, True, spans)
    return _merge(_link_bare_urls(spans))


def _scan(text: str, formats: frozenset, link: str | None, allow_format: bool,
          spans: list[tuple[str, frozenset, str | None]]) -> None:
    buf: list[str] = []

    def flush() -> None:
        if buf:
            spans.append(("".join(buf), formats, link))
            buf.clear()

    i = 0
    while i < len(text):
        char = text[i]
        if char == "\\" and i + 1 < len(text) and text[i + 1] in _PUNCT:
            buf.append(text[i + 1])
            i += 2
            continue
        if char == "`":
            run = len(text[i:]) - len(text[i:].lstrip("`"))
            marker = "`" * run
            close = text.find(marker, i + run)
            if close != -1:
                flush()
                code = text[i + run:close]
                if len(code) >= 2 and code[0] == " " and code[-1] == " " and code.strip(" "):
                    code = code[1:-1]
                spans.append((code, formats | {"code"} if allow_format else formats, link))
                i = close + run
                continue
            buf.append(marker)
            i += run
            continue
        if char == "[":
            close = text.find("]", i + 1)
            if close != -1 and close + 1 < len(text) and text[close + 1] == "(":
                end = _match_paren(text, close + 2)
                destination = _destination(text[close + 2:end]) if end != -1 else None
                if destination is not None:
                    flush()
                    _scan(text[i + 1:close], formats, destination, False, spans)
                    i = end + 1
                    continue
        if char == "<":
            close = text.find(">", i + 1)
            if close != -1:
                destination = text[i + 1:close]
                if _SCHEME.match(destination) and " " not in destination:
                    flush()
                    spans.append((destination, formats, destination))
                    i = close + 1
                    continue
        emitted = False
        for delimiter, added in (("***", {"b", "i"}), ("___", {"b", "i"}), ("**", {"b"}), ("__", {"b"}),
                                 ("~~", {"s"}), ("*", {"i"}), ("_", {"i"})):
            if not text.startswith(delimiter, i):
                continue
            after = i + len(delimiter)
            if after >= len(text) or text[after].isspace() or not _opener_ok(text, i, delimiter):
                continue
            close = _find_close(text, delimiter, after)
            if close == -1:
                continue
            flush()
            _scan(text[after:close], formats | added if allow_format else formats, link, allow_format, spans)
            i = close + len(delimiter)
            emitted = True
            break
        if emitted:
            continue
        buf.append(char)
        i += 1
    flush()


def _opener_ok(text: str, index: int, delimiter: str) -> bool:
    if "_" not in delimiter:
        return True
    return index == 0 or not text[index - 1].isalnum()


def _find_close(text: str, delimiter: str, start: int) -> int:
    index = text.find(delimiter, start)
    while index != -1:
        before = text[index - 1] if index > 0 else ""
        after = text[index + len(delimiter)] if index + len(delimiter) < len(text) else ""
        if not before.isspace() and ("_" not in delimiter or not (after and after.isalnum())):
            return index
        index = text.find(delimiter, index + 1)
    return -1


def _match_paren(text: str, start: int) -> int:
    depth = 1
    for index in range(start, len(text)):
        if text[index] == "(":
            depth += 1
        elif text[index] == ")":
            depth -= 1
            if depth == 0:
                return index
    return -1


def _destination(raw: str) -> str | None:
    text = raw.strip()
    if text.startswith("<") and text.endswith(">"):
        text = text[1:-1]
    else:
        text = text.split(" ")[0].split("\t")[0]
    return text or None


def _link_bare_urls(spans: list[tuple[str, frozenset, str | None]]) -> list[tuple[str, frozenset, str | None]]:
    out: list[tuple[str, frozenset, str | None]] = []
    for text, formats, link in spans:
        if link is not None or "code" in formats:
            out.append((text, formats, link))
            continue
        position = 0
        for match in _BARE_URL.finditer(text):
            url = match.group(0)
            while url and (url[-1] in ".,;:!?'\"" or (url[-1] == ")" and url.count("(") < url.count(")"))):
                url = url[:-1]
            if not url:
                continue
            if match.start() > position:
                out.append((text[position:match.start()], formats, None))
            out.append((url, formats, url))
            position = match.start() + len(url)
        if position < len(text):
            out.append((text[position:], formats, None))
    return out


def _merge(spans: list[tuple[str, frozenset, str | None]]) -> list[tuple[str, frozenset, str | None]]:
    out: list[tuple[str, frozenset, str | None]] = []
    for text, formats, link in spans:
        if not text:
            continue
        if out and out[-1][1] == formats and out[-1][2] == link:
            out[-1] = (out[-1][0] + text, formats, link)
        else:
            out.append((text, formats, link))
    return out



def _utf16(text: str) -> int:
    return len(text.encode("utf-16-le")) // 2


def _pack(blocks: list[list[tuple[str, tuple]]]) -> list[list[tuple[str, tuple]]]:
    parts: list[list[tuple[str, tuple]]] = []
    current: list[tuple[str, tuple]] = []
    current_visible = 0
    gap = [("\n\n", ())]

    def flush() -> None:
        nonlocal current, current_visible
        if current:
            parts.append(current)
        current = []
        current_visible = 0

    def add(atoms: list[tuple[str, tuple]]) -> None:
        nonlocal current, current_visible
        visible = sum(_utf16(text) for text, _ in atoms)
        if current and current_visible + 2 + visible > LIMIT:
            flush()
        if current:
            current += gap
            current_visible += 2
        current += atoms
        current_visible += visible

    for block in blocks:
        visible = sum(_utf16(text) for text, _ in block)
        if visible == 0:
            continue
        if visible <= LIMIT:
            add(block)
        else:
            flush()
            for chunk in _split(block):
                add(chunk)
    flush()
    return parts


def _split(atoms: list[tuple[str, tuple]]) -> list[list[tuple[str, tuple]]]:
    chunks: list[list[tuple[str, tuple]]] = []
    current: list[tuple[str, tuple]] = []
    visible = 0

    def flush() -> None:
        nonlocal current, visible
        if current:
            chunks.append(current)
        current = []
        visible = 0

    for text, stack in atoms:
        size = _utf16(text)
        if size > LIMIT:
            index = 0
            while index < len(text):
                if visible == LIMIT:
                    flush()
                room = LIMIT - visible
                width = 0
                consumed = 0
                for char in text[index:]:
                    char_width = _utf16(char)
                    if width + char_width > room:
                        break
                    width += char_width
                    consumed += 1
                if consumed == 0:
                    flush()
                    continue
                current.append((text[index:index + consumed], stack))
                visible += width
                index += consumed
            continue
        if visible + size > LIMIT:
            flush()
        current.append((text, stack))
        visible += size
    flush()
    return chunks


def _render(atoms: list[tuple[str, tuple]]) -> str:
    out = ""
    open_tags: tuple = ()
    for text, stack in atoms:
        common = 0
        while common < len(open_tags) and common < len(stack) and open_tags[common] == stack[common]:
            common += 1
        for tag in reversed(open_tags[common:]):
            out += tag[1]
        for tag in stack[common:]:
            out += tag[0]
        open_tags = stack
        out += _escape(text)
    for tag in reversed(open_tags):
        out += tag[1]
    return out


def _escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def _escape_attr(text: str) -> str:
    return _escape(text).replace('"', "&quot;")
