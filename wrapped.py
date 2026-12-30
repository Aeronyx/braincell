#!/usr/bin/env python3
"""Braincell Wrapped: totals up your own Claude Code use, for the group's end-of-year video.

It reads Claude Code's session logs on this Mac and writes one small file of numbers to your home
folder. It sends nothing: you look at the file, then pass it on yourself.

In the file:      your first name and twin; tokens by day and model; when Claude was working, in
                  10-minute blocks; how many prompts, words, edits, commits and so on; which common
                  tools, programs and languages came up (git, Python...); how often a few set phrases
                  did ("please", swearing, "you're absolutely right"); when you started using it.
Never in it:      what you or Claude wrote, code, full commands, file names, paths, accounts, or
                  your pairing code. Projects are "Project A, B, C" unless you type a name for one.
"""
import bisect, calendar, collections, datetime, glob, json, os, re, subprocess, sys, time

HOME = os.path.expanduser("~")
GAP = 300              # quiet for longer than this (seconds) means Claude had stopped
SLOT = 600             # the blocks used to see who works at the same time
Count = collections.Counter

LANGUAGES = {"py": "Python", "ipynb": "Notebooks", "ts": "TypeScript", "tsx": "TypeScript", "js": "JavaScript",
    "jsx": "JavaScript", "mjs": "JavaScript", "cjs": "JavaScript", "swift": "Swift", "html": "HTML", "css": "CSS",
    "scss": "CSS", "md": "Markdown", "mdx": "Markdown", "json": "JSON", "go": "Go", "rs": "Rust", "java": "Java",
    "kt": "Kotlin", "c": "C/C++", "h": "C/C++", "cpp": "C/C++", "cc": "C/C++", "hpp": "C/C++", "m": "Objective-C",
    "cs": "C#", "rb": "Ruby", "php": "PHP", "sh": "Shell", "bash": "Shell", "zsh": "Shell", "sql": "SQL",
    "tf": "Terraform", "yml": "YAML", "yaml": "YAML", "toml": "TOML", "tex": "LaTeX", "r": "R", "rmd": "R",
    "jl": "Julia", "lua": "Lua", "gd": "GDScript", "dart": "Dart", "vue": "Vue", "svelte": "Svelte", "csv": "CSV",
    "txt": "Text", "svg": "SVG", "glsl": "Shaders", "metal": "Shaders"}
# Everything else is only counted as "other", so nothing private can slip in through a name.
PROGRAMS = set("""git gh npm npx pnpm yarn bun node deno python python3 pip pip3 uv pytest ruff cargo go swift swiftc
    xcodebuild xcrun make cmake docker kubectl terraform aws gcloud curl wget ssh scp rsync grep rg find fd ls cat
    head tail sed awk jq cp mv rm mkdir touch chmod echo printf sleep kill open ffmpeg sqlite3 psql ruby bundle java
    gradle mvn Rscript brew wc sort diff date ps tar unzip osascript test""".split())
TOOLS = set("""Bash Read Edit Write MultiEdit NotebookEdit Grep Glob LS Agent Task TodoWrite TaskCreate TaskUpdate
    WebSearch WebFetch Skill Workflow Monitor AskUserQuestion ExitPlanMode EnterPlanMode ToolSearch SendMessage
    Artifact ScheduleWakeup CronCreate BashOutput KillShell TaskOutput TaskStop""".split())
MINE = {     # phrases counted in what you typed
    "please": r"\b(please|pls|plz)\b", "thanks": r"\b(thanks|thank you|thx|ty)\b", "sorry": r"\b(sorry|apologies)\b",
    "swears": r"\b(fuck\w*|wtf|shit\w*|bullshit|damn\w*|goddamn\w*|crap\w*|ass|asshole|bitch\w*|hell)\b",
    "laughs": r"\b(lol|lmao|haha\w*|rofl)\b", "actually": r"\b(actually|wait|never ?mind|nvm)\b",
    "undo": r"\b(undo|revert|roll ?back|put it back|change it back)\b", "ultrathink": r"\bultra(think|code)\b",
    "still_broken": r"\bstill (not|broken|doesn'?t|don'?t|isn'?t|won'?t|can'?t|wrong|failing|fails|the same|no)\b",
    "love": r"\b(love|amazing|awesome|perfect|beautiful|brilliant)\b", "why": r"\bwhy\b", "just": r"\bjust\b"}
CLAUDES = {  # and in what Claude wrote back to you
    "absolutely_right": r"\babsolutely right\b", "youre_right": r"\byou'?re (\w+ )?right\b",
    "great_question": r"\b(great|good|excellent) question\b", "sorry": r"\b(sorry|apologi[sz]e|my mistake)\b",
    "perfect": r"\bperfect[!.]", "honestly": r"\bhonest(ly)?\b", "smoking_gun": r"\bsmoking gun\b",
    "load_bearing": r"\bload-bearing\b", "found_it": r"\bfound (it|the (bug|problem|issue|cause|culprit))\b",
    "should_work": r"\bshould (now )?work\b", "em_dashes": "\u2014"}
MINE, CLAUDES = ({k: re.compile(p, re.I) for k, p in d.items()} for d in (MINE, CLAUDES))
GIT = re.compile(r"\s*(?:\w+=\S*\s+)*git(?:\s+-[cC]\s+\S+|\s+-\S+)*\s+(commit|push)(?![\w-])(?!.*--dry-run)")
WRAPPED = re.compile(r"<(system-reminder|pasted_content|ide_\w+)\b.*?</\1[^>]*>", re.S)     # not typed by you


# --- Reading the logs ---------------------------------------------------------------------------

def folders():
    """Where Claude Code keeps its logs: ~/.claude, unless you've moved it."""
    spots = [os.environ.get("CLAUDE_CONFIG_DIR") or "", HOME + "/.claude", HOME + "/.config/claude"]
    return list(dict.fromkeys(os.path.realpath(s) for s in spots if s and os.path.isdir(s + "/projects")))

minutes = {}
def seconds(stamp):
    """2026-12-30T16:08:05.046Z as a whole number of seconds."""
    key = stamp[:16]
    if key not in minutes:
        minutes[key] = calendar.timegm(time.strptime(key, "%Y-%m-%dT%H:%M"))
    return minutes[key] + int(stamp[17:19])

def text_of(content):
    if isinstance(content, str): return content
    return "\n".join(b.get("text") or "" for b in content or [] if isinstance(b, dict) and b.get("type") == "text")

def typed(o, content):
    """What you typed, or None if this line is Claude Code talking to itself."""
    origin = o.get("origin")
    origin = origin.get("kind") if isinstance(origin, dict) else origin
    if o.get("isSidechain") or o.get("isMeta") or o.get("isCompactSummary"): return None
    if origin not in (None, "human") or o.get("promptSource") == "system": return None
    if o.get("turnOrigin") not in (None, "human") or str(o.get("entrypoint")).startswith("sdk"): return None
    text = WRAPPED.sub(" ", text_of(content)).strip()
    if text.startswith(("<", "[Request interrupted", "[Your previous", "[Image", "Caveat:", "This session is being continued")): return None
    return text or None

def project_root(path):
    """A worktree belongs to its project, and temporary folders all count as one."""
    path = re.split(r"/\.claude/worktrees/|/\.claude-worktrees/", path)[0]
    return "" if path.startswith(("/private/", "/tmp", "/var/")) or "scratch" in path.lower() else path.rstrip("/")

def lines_in(s): return len(s.splitlines()) if isinstance(s, str) else 0

class Tally:
    def __init__(self):
        self.replies = {}                                  # each reply once: (time, project, model, tokens, subagent?)
        self.times = collections.defaultdict(set)          # (project, session) -> when anything happened
        self.agents = collections.defaultdict(set)         # the same for each subagent
        self.prompts = {}                                  # (time, words) -> (project, session, text's numbers)
        self.seen = set()
        self.tools, self.programs, self.langs, self.n = Count(), Count(), Count(), Count()
        self.mine, self.claudes = Count(), Count()
        self.roots, self.apps = {}, {}
        self.length = Count()                              # characters in each reply, to spot token counts that were cut short

    def read(self, path, folder):
        with open(path, "rb") as f:
            for line in f:
                if b'"type":"assistant"' not in line and b'"type":"user"' not in line and b'"compact_boundary"' not in line: continue
                try: o = json.loads(line)
                except ValueError: continue                # a line cut short, or still being written
                kind, stamp = o.get("type"), o.get("timestamp")
                if kind not in ("assistant", "user", "system") or not isinstance(stamp, str): continue
                at, session = seconds(stamp), str(o.get("sessionId"))
                self.times[folder, session].add(at)
                if o.get("agentId") and o.get("isSidechain"): self.agents[o["agentId"]].add(at)
                if o.get("cwd") and folder not in self.roots and not o.get("isSidechain"): self.roots[folder] = project_root(o["cwd"])
                if o.get("entrypoint"): self.apps[session] = o["entrypoint"] if o["entrypoint"] in ("cli", "claude-desktop", "claude-vscode") else "other"
                if kind == "system":
                    if o.get("subtype") == "compact_boundary": self.once("compactions", stamp)
                    continue
                message = o.get("message") or {}
                (self.reply if kind == "assistant" else self.said)(o, message, at, folder, session)

    def once(self, what, key):
        if (what, key) in self.seen: return False          # a resumed or forked session repeats old lines
        self.seen.add((what, key)); self.n[what] += 1
        return True

    def reply(self, o, message, at, folder, session):
        if o.get("isApiErrorMessage"):
            if o.get("error") == "rate_limit" or o.get("apiErrorStatus") == 429: self.once("limit_hits", (session, at // 3600))
            else: self.once("api_errors", o.get("uuid"))
            return
        found = re.search(r"claude-[a-z0-9-]+", str(message.get("model")))
        model = re.sub(r"-\d{8}.*", "", found.group()) if found else "other"
        u, key = message.get("usage") or {}, message.get("id") or o.get("uuid")
        written, split = u.get("cache_creation_input_tokens") or 0, u.get("cache_creation") or {}
        hour = min(split.get("ephemeral_1h_input_tokens") or 0, written)
        tokens = [u.get("input_tokens") or 0, u.get("output_tokens") or 0, u.get("cache_read_input_tokens") or 0, written - hour, hour]
        if message.get("model") != "<synthetic>":          # one reply spans several lines, each repeating its tokens
            old = self.replies.get(key)
            self.replies[key] = (old[0] if old else at, folder, model, [max(p) for p in zip(old[3], tokens)] if old else tokens, bool(o.get("isSidechain")))
        for b in message.get("content") or []:
            if not isinstance(b, dict): continue
            self.length[key] += len(b.get("text") or b.get("thinking") or str(b.get("input") or ""))
            if b.get("type") == "tool_use" and self.once("tool_calls", b.get("id")): self.tool(b.get("name") or "", b.get("input") or {})
            if b.get("type") == "text" and not o.get("isSidechain") and self.once("claude_messages", o.get("uuid")):
                text = b.get("text") or ""
                self.n["claude_words"] += len(text.split())
                for name, p in CLAUDES.items(): self.claudes[name] += len(p.findall(text))

    def tool(self, name, given):
        self.tools["connectors" if name.startswith("mcp__") else name if name in TOOLS else "other"] += 1
        if name == "Bash":
            command = str(given.get("command") or "")
            for part in re.split(r"&&|\|\|?|;|\n", command):
                words = [w for w in part.split() if "=" not in w][:1]
                if words and words[0] in PROGRAMS: self.programs[words[0]] += 1
                if GIT.match(part): self.n["git_" + GIT.match(part).group(1)] += 1
        if name in ("Edit", "Write", "MultiEdit"):
            edits = given.get("edits") if isinstance(given.get("edits"), list) else [given]
            for e in edits:
                if not isinstance(e, dict): continue
                self.n["lines_added"] += lines_in(e.get("new_string") or e.get("content"))
                self.n["lines_removed"] += lines_in(e.get("old_string"))
            ending = os.path.splitext(str(given.get("file_path") or ""))[1][1:].lower()
            self.langs[LANGUAGES.get(ending, "Other")] += 1

    def said(self, o, message, at, folder, session):
        content = message.get("content")
        blocks = [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []
        if any(b.get("type") == "tool_result" for b in blocks):
            if o.get("toolDenialKind") == "user-rejected" or any("The user doesn't want to " in str(b.get("content"))[:80] for b in blocks if b.get("is_error")):
                self.once("rejections", o.get("uuid"))
            return
        if text_of(content).startswith("[Request interrupted"): self.once("interruptions", o.get("uuid"))
        if "<command-name>" in text_of(content)[:200]: self.once("slash_commands", o.get("uuid"))
        text = typed(o, content)
        if text is None: return
        words = text.split()
        if (at, len(words)) in self.prompts: return
        self.prompts[at, len(words)] = (folder, session)
        self.n["words_typed"] += len(words)
        self.n["one_or_two_word_prompts"] += len(words) <= 2
        self.n["questions"] += "?" in text
        self.n["exclamation_marks"] += text.count("!")
        self.n["shouted_prompts"] += len(text) > 6 and text.isupper()
        self.n["images_sent"] += sum(b.get("type") == "image" for b in blocks)
        for name, p in MINE.items(): self.mine[name] += len(p.findall(text))


# --- Making sense of them -----------------------------------------------------------------------

def spans(times):
    """Moments joined into stretches of work: (start, end)."""
    out = []
    for t in sorted(times):
        if out and t - out[-1][1] <= GAP: out[-1][1] = t
        else: out.append([t, t])
    return out

def join(all_spans):
    out = []
    for a, b in sorted(all_spans):
        if out and a <= out[-1][1]: out[-1][1] = max(out[-1][1], b)
        else: out.append([a, b])
    return out

def total(s): return sum(b - a for a, b in s)

def busiest(groups):
    """The most of them ever going at once."""
    edges = sorted(e for g in groups for a, b in g if b > a for e in ((a, 1), (b, -1)))
    now = best = 0
    for _, step in edges: now += step; best = max(best, now)
    return best

def local(t): return datetime.datetime.fromtimestamp(t)

def report(t, name, look, config):
    work = {k: spans(v) for k, v in t.times.items()}
    everything = join([s for v in work.values() for s in v])
    days = collections.defaultdict(lambda: {"minutes": 0.0, "prompts": 0, "sessions": set(), "tokens": {}})
    week = [[0.0] * 24 for _ in range(7)]                  # minutes of work, Monday first, by hour
    for a, b in everything:
        while a < b:
            here = local(a)
            stop = min(b, a + 3600 - here.minute * 60 - here.second)
            days[here.strftime("%F")]["minutes"] += (stop - a) / 60
            week[here.weekday()][here.hour] += (stop - a) / 60
            a = stop
    for (_, session), v in work.items():
        for a, _ in v: days[local(a).strftime("%F")]["sessions"].add(session)
    typed_at = [0] * 24
    for at, _ in t.prompts:
        days[local(at).strftime("%F")]["prompts"] += 1; typed_at[local(at).hour] += 1
    from_agents = 0
    for at, _, model, tokens, agent in t.replies.values():
        row = days[local(at).strftime("%F")]["tokens"].setdefault(model, [0] * 5)
        row[:] = map(sum, zip(row, tokens))
        from_agents += agent * tokens[1]

    projects = collections.defaultdict(lambda: {"spans": [], "prompts": 0, "out": 0, "sessions": set()})
    root = lambda folder: t.roots.get(folder, "")
    for (folder, session), v in work.items(): projects[root(folder)]["spans"] += v; projects[root(folder)]["sessions"].add(session)
    for folder, _ in t.prompts.values(): projects[root(folder)]["prompts"] += 1
    for _, folder, _, tokens, _ in t.replies.values(): projects[root(folder)]["out"] += tokens[1]
    ranked = sorted(((r, p) for r, p in projects.items() if r and r != HOME), key=lambda x: -total(join(x[1]["spans"])))

    by_session = collections.defaultdict(list)             # the longest Claude went without hearing from you
    for (at, _), (_, session) in t.prompts.items(): by_session[session].append(at)
    alone = 0
    for (_, session), v in work.items():
        asked = sorted(by_session[session])
        for a, b in v:
            marks = [a] + asked[bisect.bisect_left(asked, a):bisect.bisect_right(asked, b)] + [b]
            alone = max([alone] + [y - x for x, y in zip(marks, marks[1:])])
    small = [at for at, _ in t.prompts if local(at).hour < 5]
    early = [at for at, _ in t.prompts if local(at).hour >= 5]
    clock = lambda at: local(at).strftime("%H:%M")
    slots = collections.defaultdict(int)                   # a bit for each 10 minutes of the (UTC) day
    for a, b in everything:
        for s in range(a // SLOT, b // SLOT + 1): slots[s // 144] |= 1 << (s % 144)

    return {
        "braincell_wrapped": 1, "name": name, "twin": look,
        "made": time.strftime("%F"), "first_day": min(days), "last_day": max(days),
        "logs_kept_days": config.get("cleanupPeriodDays", 30), "joined_claude_code": config.get("joined"),
        "sessions_by_app": dict(Count(t.apps.values())),
        "totals": {
            "hours": round(total(everything) / 3600, 1), "active_days": sum(d["minutes"] > 0 for d in days.values()),
            "sessions": len({s for _, s in work}), "prompts": len(t.prompts), "replies": len(t.replies),
            "longest_prompt_words": max([w for _, w in t.prompts] or [0]),
            "longest_solo_run_minutes": round(alone / 60), "most_sessions_at_once": busiest(work.values()),
            "subagents": len(t.agents), "most_subagents_at_once": busiest(spans(v) for v in t.agents.values()),
            "subagent_output_tokens": from_agents,
            # some versions of Claude Code never logged the final count for a subagent's reply, so its output reads low
            "replies_with_output_undercounted": sum(t.length[k] > 8 * r[3][1] for k, r in t.replies.items()),
            "latest_night": clock(max(small, key=clock)) if small else None, "earliest_morning": clock(min(early, key=clock)) if early else None,
            **{k: t.n[k] for k in ("claude_messages", "claude_words", "words_typed", "one_or_two_word_prompts", "questions",
               "exclamation_marks", "shouted_prompts", "images_sent", "slash_commands", "interruptions", "rejections", "compactions",
               "limit_hits", "api_errors", "tool_calls", "lines_added", "lines_removed", "git_commit", "git_push")}},
        "you_said": {k: t.mine[k] for k in MINE}, "claude_said": {k: t.claudes[k] for k in CLAUDES},
        "tools": dict(t.tools.most_common()), "programs": dict(t.programs.most_common(15)), "languages": dict(t.langs.most_common()),
        "minutes_by_weekday_and_hour": [[round(m) for m in day] for day in week], "prompts_by_hour": typed_at,
        "days": {d: {"minutes": round(v["minutes"]), "prompts": v["prompts"], "sessions": len(v["sessions"]), "tokens": v["tokens"]} for d, v in sorted(days.items())},
        "token_columns": ["input", "output", "cache_read", "cache_write_5m", "cache_write_1h"],
        "ten_minute_blocks_utc": {time.strftime("%F", time.gmtime(d * 86400)): "%x" % bits for d, bits in sorted(slots.items())},
        "project_count": len(ranked),
        "projects": [{"name": None, "hours": round(total(join(p["spans"])) / 3600, 1), "sessions": len(p["sessions"]), "prompts": p["prompts"], "output_tokens": p["out"]} for _, p in ranked[:10]],
    }, [r for r, _ in ranked[:10]]


# --- Bits kept elsewhere ------------------------------------------------------------------------

def load(path):
    try:
        with open(path, encoding="utf-8") as f: o = json.load(f)
        return o if isinstance(o, dict) else {}
    except (OSError, ValueError): return {}

def older(spots):
    """Claude Code's own running totals, which outlive its logs: numbers by day and by model, nothing else."""
    number = lambda v: isinstance(v, (int, float)) and not isinstance(v, bool)
    for spot in spots:
        s = load(spot + "/stats-cache.json")
        if not s: continue
        rows = lambda key: [r for r in s.get(key) or [] if isinstance(r, dict) and re.fullmatch(r"\d{4}-\d\d-\d\d", str(r.get("date")))]
        models = lambda d: {k: v for k, v in (d or {}).items() if re.fullmatch(r"claude-[a-z0-9-]+", k)}
        return {
            "activity": {r["date"]: {k: v for k, v in r.items() if k in ("messageCount", "sessionCount", "toolCallCount") and number(v)} for r in rows("dailyActivity")},
            "tokens": {r["date"]: {k: v for k, v in models(r.get("tokensByModel")).items() if number(v)} for r in rows("dailyModelTokens")},
            "models": {m: {k: v for k, v in u.items() if k.endswith("Tokens") and number(v)} for m, u in models(s.get("modelUsage")).items() if isinstance(u, dict)},
        }
    return None

def ask(question):
    try: return input(question).strip()
    except EOFError: return ""

def main():
    spots = folders()
    files = sorted({f for s in spots for f in glob.glob(s + "/projects/**/*.jsonl", recursive=True)})
    if not files: sys.exit("No Claude Code logs on this Mac (looked in ~/.claude/projects). Is this the one you use it on?")
    size, done, shown, t = sum(map(os.path.getsize, files)) or 1, 0, 0, Tally()
    print("\nBraincell Wrapped: counting on this Mac only. Nothing is sent anywhere.\n")
    for path in files:
        top = next(s for s in spots if path.startswith(s + "/projects/")) + "/projects/"
        try: t.read(path, path[len(top):].split("/")[0]); done += os.path.getsize(path)
        except OSError: continue
        if sys.stdout.isatty() and time.time() - shown > 0.2: shown = time.time(); print("\r  Reading… %d%%" % (100 * done / size), end="", flush=True)
    if sys.stdout.isatty(): print("\r  Reading… done \n")
    if not t.replies: sys.exit("There are logs here, but no replies from Claude in them.")

    mine = load(HOME + "/.braincell/config.json")          # only your name and seat are used, never the pairing code
    config = {k: v for s in reversed(spots) for k, v in load(s + "/settings.json").items() if k == "cleanupPeriodDays" and isinstance(v, int)}
    began = [str(load(HOME + "/.claude.json").get(k))[:10] for k in ("claudeCodeFirstTokenDate", "firstStartTime")]
    config["joined"] = min([d for d in began if re.fullmatch(r"\d{4}-\d\d-\d\d", d)], default=None)
    look = ""
    try:
        with open(HOME + "/.braincell/look") as f: look = (f.read().split() or [""])[0]
    except OSError: pass
    look = "grump" if mine.get("role") == "big" else look if look in ("devil", "tooth", "sprout", "unicorn", "grump", "plain") else None
    talk = sys.stdin.isatty() and sys.stdout.isatty()
    name = str(mine.get("name") or "")[:16] or (ask("Your first name: ")[:16] if talk else "") or "Someone"

    result, roots = report(t, name, look, config)
    result["older_totals"] = older(spots)
    if talk and roots:
        print("Your top projects. Only you can see these names: in the file they're just Project A, B, C.")
        print("To show one in the video, type any name for it (or y for the name here). Return keeps it secret.\n")
        for r, p in list(zip(roots, result["projects"]))[:5]:
            real = os.path.basename(r)
            said = ask("  %s (%s hours): " % (real, p["hours"]))
            p["name"] = (real if said.lower() in ("y", "yes") else None if said.lower() in ("n", "no") else said[:40]) or None
        print()
    for letter, p in zip("ABCDEFGHIJ", result["projects"]): p["name"] = p["name"] or "Project " + letter

    path = "%s/braincell-wrapped-%s.json" % (HOME, re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") or "me")
    body = json.dumps(result, indent=1, ensure_ascii=False)
    body = re.sub(r"\[[^\[\]{}\"]*\]", lambda m: re.sub(r"\s+", " ", m.group()), body)       # short lists on one line
    with open(path, "w", encoding="utf-8") as f: f.write(body + "\n")
    n = result["totals"]
    print("  %s hours with Claude over %s days, %s prompts, %s tokens written for you." % (
        n["hours"], n["active_days"], format(n["prompts"], ","), format(sum(r[3][1] for r in t.replies.values()), ",")))
    print("\nSaved to %s (%d KB). Have a look inside, then send it over." % (path.replace(HOME, "~"), len(body) // 1024 + 1))
    if talk: subprocess.run(["open", "-R", path], check=False)         # shows it in Finder

if __name__ == "__main__":
    try: main()
    except KeyboardInterrupt: sys.exit("\nStopped. Nothing was saved.")
