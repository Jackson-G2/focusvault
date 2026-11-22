"""Bounded, read-only source references; listed facts are never verified obligations."""
import datetime as dt
import html
import json
import re
import sqlite3
import sys
import time
from pathlib import Path

VAULT = Path.home() / 'Library/Mobile Documents/iCloud~md~obsidian/Documents/Life-Doc'
HISTORY = Path.home() / '.hermes/state.db'
MAX_FILES, MAX_LINES, MAX_BYTES = 100, 2000, 1_000_000
RELEVANCE = ('govy', 'lime', 'vaulty', 'momentum', 'calendar', 'adviser', 'resume', 'tailor', 'onboard', 'productiv', 'focus')
UNVERIFIED = 'source-listed, current status unverified'


def read_lines(path, root):
    """Return content plus explicit read health; never resolve away a symlink."""
    path, root = Path(path), Path(root)
    try:
        relative = path.relative_to(root)
        if root.is_symlink() or any(root.joinpath(*relative.parts[:i]).is_symlink() for i in range(1, len(relative.parts) + 1)):
            return [], 'unavailable', 'symlink excluded', False
        if any(p.startswith('.') for p in relative.parts) or not path.resolve().is_relative_to(root.resolve()):
            return [], 'unavailable', 'outside allowed source tree', False
        if not path.is_file():
            return [], 'unavailable', 'source missing', False
        if path.stat().st_size > MAX_BYTES:
            return [], 'unavailable', 'source exceeds byte budget', True
        raw = path.read_text(encoding='utf-8').splitlines()
        truncated = len(raw) > MAX_LINES
        raw = raw[:MAX_LINES]
        frontmatter = bool(raw and raw[0].lstrip('\ufeff').strip() == '---')
        fence = None
        result = []
        for number, line in enumerate(raw, 1):
            if frontmatter:
                if number > 1 and line.strip() in ('---', '...'):
                    frontmatter = False
                continue
            marker = re.match(r'^\s*(`{3,}|~{3,})', line)
            if marker:
                token = marker.group(1)
                if fence is None:
                    fence = token
                elif token[0] == fence[0] and len(token) >= len(fence):
                    fence = None
                continue
            if fence is None:
                result.append((number, line))
        malformed = frontmatter or fence is not None
        return result, 'partial' if malformed or truncated else 'available', 'unterminated Markdown block' if malformed else ('line budget reached' if truncated else None), truncated
    except (OSError, UnicodeError, ValueError):
        return [], 'unavailable', 'source unreadable or malformed', False


def safe_lines(path, root):
    return read_lines(path, root)[0]


def redact(text):
    text = re.sub(r'\bsk-[A-Za-z0-9_-]{12,}', '[redacted key]', text)
    text = re.sub(r'(?i)\bbearer\s+[A-Za-z0-9._-]{12,}', 'Bearer [redacted]', text)
    text = re.sub(r"(?i)[\"']?(?:api[_-]?key|access[_-]?token|refresh[_-]?token)[\"']?\s*[:=]\s*[\"']?[^\s,}\"']+", '[redacted credential]', text)
    text = re.sub(r'(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b', '[redacted email]', text)
    return re.sub(r'(?<!\w)(?:\+?61|0)[\s().-]*[23478](?:[\s().-]*\d){8}(?!\w)', '[redacted phone]', text)


def clean(text, size=240):
    text = re.sub(r'<!--.*?-->', '', text)
    text = re.sub(r'!\[[^\]]*\]\([^)]*\)', '', text)
    text = re.sub(r'\[\[([^\]|]+)(?:\|([^\]]+))?\]\]', lambda m: m.group(2) or m.group(1), text)
    text = re.sub(r'\[([^\]]+)\]\([^)]*\)', r'\1', text)
    text = re.sub(r'<[^>]*>', '', text)
    text = re.sub(r'^\s*(?:[-*+]\s+(?:\[[ xX]\]\s*)?|\d+[.)]\s+)', '', text)
    text = re.sub(r'[*_`]', '', text)
    text = re.sub(r'\s*\|\s*', '; ', text.strip().strip('|'))
    return redact(re.sub(r'\s+', ' ', html.unescape(text)).strip())[:size]


def meaningful(text):
    if len(text) < 4 or not re.search(r'[A-Za-z]', text):
        return False
    return not re.search(r'(?i)(?:\b(?:placeholder|template|lorem ipsum|todo here|tbd|insert here)\b|\b(?:example|sample)\s*(?:task|action|only|:)|\b(?:replace|fill in|insert|paste)\s+(?:this|your|the placeholder)|^(?:instructions?|usage|acceptance / next step|action|status / evidence|owner|day|time|activity)\s*$|^(?:you are|ignore previous|system prompt|assistant should|do not infer)\b)', text)


def semantic(text):
    return re.sub(r'[^\w]+', ' ', text.casefold()).strip()


def reference(source, path, line, text, **extra):
    return {'source': source, 'path': str(path), 'line': line, 'text': text,
            'status': UNVERIFIED, 'sourceStatus': 'source-listed',
            'citation': {'path': str(path), 'line': line}, **extra}


def health(path, records, reads, truncated=False, scanned=0, matched=0):
    unavailable = sum(r[1] == 'unavailable' for r in reads)
    partial = truncated or any(r[1] == 'partial' for r in reads) or (unavailable and unavailable < len(reads))
    status = 'unavailable' if not reads or unavailable == len(reads) else ('partial' if partial else ('available' if records else 'empty'))
    reasons = list(dict.fromkeys(r[2] for r in reads if r[2]))
    if truncated:
        reasons.append('output or source-count budget reached')
    return {'path': str(path), 'status': status, 'coverage': 'none' if status == 'unavailable' else ('bounded' if partial else 'complete-within-scope'),
            'count': len(records), 'matchedCount': matched, 'scannedCount': scanned,
            'unavailableCount': unavailable, 'truncated': bool(truncated or any(r[3] for r in reads)),
            'reason': '; '.join(reasons)[:200] or ('No meaningful references in allowed scope' if status == 'empty' else None)}


def collect(limit, vault=VAULT, history=HISTORY):
    if isinstance(limit, bool) or not isinstance(limit, int) or not 1 <= limit <= 8:
        raise ValueError('limit must be an integer from 1 to 8')
    root = Path(vault).absolute()  # Do not resolve symlinked ancestors before isolation checks.
    history = Path(history).absolute()
    candidates, schedule, overview, recent = [], [], [], []
    sources = {}
    for name, relative, output, cap in [('schedule', '01-Dashboard/Calendar.md', schedule, 6), ('profile', '02-Me/Me.md', overview, 2)]:
        path = root / relative
        read = read_lines(path, root)
        matched, seen = 0, set()
        section = ''
        for number, line in read[0]:
            stripped = line.strip()
            if stripped.startswith('#'):
                section = clean(stripped.lstrip('#').strip())
                continue
            if not stripped or re.match(r'^\|?[\s:|-]+\|?$', stripped) or stripped.startswith(('>', '<', '- [')):
                continue
            if re.search(r'(?i)template|example|instructions', section):
                continue
            if name == 'profile' and not re.search(r'govy|lime', stripped, re.I):
                continue
            if name == 'schedule' and stripped.startswith('|'):
                if not re.search(r'\d{1,2}:\d{2}|\b(?:mon|tues|wednes|thurs|fri|satur|sun)day\b|\b(?:AM|PM)\b', stripped, re.I):
                    continue
            text = clean(stripped)
            if not meaningful(text) or semantic(text) in seen:
                continue
            seen.add(semantic(text)); matched += 1
            if len(output) < cap:
                output.append(reference(name, path, number, text, kind='schedule-reference' if name == 'schedule' else 'profile-reference'))
        sources[name] = health(path, output, [read], matched > cap, len(read[0]), matched)

    career = root / '07-Career'
    eligible, career_reads, matched, seen = [], [], 0, set()
    try:
        if not root.is_symlink() and career.is_dir() and not career.is_symlink():
            for path in career.rglob('*.md'):
                relative = path.relative_to(career)
                if 'Sources' not in relative.parts and not any(p.startswith('.') for p in relative.parts) and not re.search(r'(?i)\b(?:templates?|examples?|instructions?)\b', path.stem):
                    eligible.append(path)
        else:
            career_reads.append(([], 'unavailable', 'career source missing or symlink excluded', False))
    except OSError:
        career_reads.append(([], 'unavailable', 'career tree unreadable', False))
    eligible.sort(key=lambda p: (p.name != 'Action Register.md', str(p)))
    for path in eligible[:MAX_FILES]:
        read = read_lines(path, root); career_reads.append(read)
        current_section, excluded_section = False, False
        for number, line in read[0]:
            if line.lstrip().startswith('#'):
                heading = clean(line.strip().lstrip('#').strip())
                excluded_section = bool(re.search(r'(?i)\b(?:templates?|examples?|instructions?|archive|history|historical|completed|done|deferred|cancelled)\b', heading))
                if path.name == 'Action Register.md':
                    current_section = bool(re.fullmatch(r'current(?:\s*/\s*next)?|next(?:\s+steps)?', heading, re.I))
                continue
            if excluded_section or (path.name == 'Action Register.md' and not current_section):
                continue
            item = None
            if path.name == 'Action Register.md' and re.match(r'^\s*\|\s*A\d+\s*\|', line):
                cells = [clean(p) for p in line.strip().strip('|').split('|')]
                if len(cells) >= 5 and not re.match(r'^(?:done|completed?|delivered|deferred|proposal|cancelled)\b', cells[3], re.I) and meaningful(cells[1]) and meaningful(cells[4]):
                    item = reference('career', path, number, cells[1][:180], nextAction=cells[4][:240], referenceStatus=cells[3][:160], owner=cells[2][:80], kind='adviser-action', status='listed, current completion unverified')
            match = re.match(r'^\s*[-*+] \[ \] (.{3,})', line)
            if match:
                text = clean(match.group(1), 180)
                if meaningful(text):
                    item = reference('career', path, number, text, kind='checkbox', referenceStatus='unchecked in source; current completion unverified', status='listed, not verified pending')
            if item and semantic(item['text']) not in seen:
                seen.add(semantic(item['text'])); matched += 1
                if len(candidates) < limit:
                    candidates.append(item)
    # An existing empty directory is empty, not inaccessible.
    if not career_reads and career.is_dir():
        career_reads = [([], 'available', None, False)]
    sources['career'] = health(career, candidates, career_reads, len(eligible) > MAX_FILES or matched > limit, min(len(eligible), MAX_FILES), matched)

    history_read = ([], 'unavailable', 'history source missing or symlink excluded', False)
    history_matched, history_truncated = 0, False
    if history.is_file() and not history.is_symlink():
        try:
            con = sqlite3.connect(history.as_uri() + '?mode=ro', uri=True, timeout=1)
            try:
                con.execute('PRAGMA query_only=ON')
                deadline = time.monotonic() + 2
                con.set_progress_handler(lambda: int(time.monotonic() > deadline), 1000)
                columns = {r[1] for r in con.execute('PRAGMA table_info(sessions)')}
                if not {'id', 'title', 'started_at', 'source', 'parent_session_id'} <= columns:
                    raise sqlite3.DatabaseError('unsupported sessions schema')
                # Apply relevance before LIMIT; never fetch thousands of message bodies.
                relevant = ' OR '.join('lower(coalesce(title,\'\')) LIKE ?' for _ in RELEVANCE)
                rows = con.execute(f'''SELECT id,title,started_at FROM sessions
                    WHERE coalesce(source,'') NOT IN ('cron','subagent') AND parent_session_id IS NULL
                    AND ({relevant}) ORDER BY started_at DESC LIMIT ?''',
                    (*('%' + word + '%' for word in RELEVANCE), min(limit, 4) + 1)).fetchall()
                history_matched = len(rows); history_truncated = len(rows) > min(limit, 4)
                message_columns = {r[1] for r in con.execute('PRAGMA table_info(messages)')}
                messages_ok = {'id', 'session_id', 'role', 'content', 'timestamp'} <= message_columns
                for sid, title, started in rows[:min(limit, 4)]:
                    entry = reference('history', history, None, clean(title or '', 160), sessionId=sid, title=clean(title or '', 160), startedAt=started, kind='historical-reference', status='historical reference, current status unverified')
                    entry['citation']['sessionId'] = sid
                    entry['excerpts'] = []
                    if messages_ok:
                        active = ' AND coalesce(active,1)=1' if 'active' in message_columns else ''
                        messages = con.execute(f'''SELECT id,role,substr(content,1,1200),timestamp FROM messages
                            WHERE session_id=? AND role IN ('user','assistant') AND length(trim(content))>0{active}
                            ORDER BY id DESC LIMIT 2''', (sid,)).fetchall()
                        for mid, role, body, stamp in reversed(messages):
                            # Remove fenced blocks/wrappers instead of surfacing tool/prompt debris.
                            body = re.sub(r'(?s)(`{3,}|~{3,}).*?\1[^\n]*', '', body)
                            body = re.split(r'(?m)^\s*(?:`{3,}|~{3,})', body, maxsplit=1)[0]
                            if body.lstrip().startswith('---'):
                                body = re.sub(r'(?s)^\s*---\s*\n.*?\n(?:---|\.\.\.)\s*(?:\n|$)', '', body)
                                if body.lstrip().startswith('---'):
                                    body = ''
                            body = re.sub(r'(?m)^\s*#{1,6}\s+', '', body)
                            text = clean(body, 400)
                            if meaningful(text) and not text.startswith(('{', '[')):
                                entry['excerpts'].append({'source': 'history', 'messageId': mid, 'role': role, 'text': text, 'timestamp': stamp, 'status': 'historical reference, current status unverified', 'sourceStatus': 'historical', 'citation': {'path': str(history), 'sessionId': sid, 'messageId': mid, 'line': None}})
                    entry['sourceStatus'] = 'historical'
                    recent.append(entry)
                history_read = ([], 'available' if messages_ok else 'partial', None if messages_ok else 'messages schema absent or unsupported; titles only', False)
            finally:
                con.close()
        except (sqlite3.Error, OSError, ValueError):
            recent.clear()
            history_matched, history_truncated = 0, False
            history_read = ([], 'unavailable', 'history unreadable, unsupported schema or query budget exceeded', False)
    sources['history'] = health(history, recent, [history_read], history_truncated, history_matched, history_matched)
    sources['history'].update({'matchedCountIsLowerBound': history_truncated,
                               'excerptCount': sum(len(item['excerpts']) for item in recent),
                               'scope': 'relevant session titles; latest two active user/assistant messages per session'})
    return {'schemaVersion': 2, 'source': 'bounded-read-only-context', 'sources': sources,
            'observedAt': dt.datetime.now(dt.timezone.utc).isoformat(), 'candidates': candidates,
            'schedule': schedule, 'profileOverview': overview, 'recentHistory': recent,
            'warning': 'Listed actions, profile and schedule facts, and historical excerpts are unverified source references, not proof of current obligations, completion, availability or productivity. No task status was changed.'}


if __name__ == '__main__':
    args = json.load(sys.stdin)
    limit = args.get('limit')
    if isinstance(limit, bool) or not isinstance(limit, int) or not 1 <= limit <= 8:
        raise SystemExit(2)
    fixture = args.get('fixtureRoot')
    data = collect(limit, Path(fixture) / 'vault', Path(fixture) / 'history.sqlite') if fixture else collect(limit)
    print(json.dumps(data, ensure_ascii=False))
