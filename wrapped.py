#!/usr/bin/env python3
"""Braincell Wrapped: totals up your own Claude Code use, for the group's end-of-year video.

It reads Claude Code's session logs and prompt history on this computer and writes one small file to
your home folder. It sends nothing: you look at the file, then pass it on yourself.

In the file:      your first name and twin; tokens by day and model; when Claude was working, in
                  10-minute blocks; how many prompts, edits, commits, errors and so on; which common
                  tools, programs and languages came up (git, Python...); how often some set words,
                  phrases and emoji did ("please", swearing, "you're absolutely right"); a few
                  records, such as your latest night; when you started using it.
Only if you say:  names for your projects, up to four of your prompts (you see each one first), and
                  your answers to a few silly questions. Return skips any of them.
Never in it:      anything else you or Claude wrote, code, full commands, file names, paths,
                  accounts, or your pairing code.
"""
import bisect, calendar, collections, datetime, json, os, re, subprocess, sys, time

HOME = os.path.expanduser("~")
SYSTEM = {"darwin": "mac", "win32": "windows"}.get(sys.platform, "linux")      # (Linux includes WSL, inside Windows)
GAP = 300              # quiet for longer than this (seconds) means Claude had stopped
LONG = 300             # words: a longer prompt was mostly pasted in, so its words aren't counted as yours
SLOT = 600             # the blocks used to see who works at the same time
Count = collections.Counter

LANGUAGES = {"py": "Python", "ipynb": "Notebooks", "ts": "TypeScript", "tsx": "TypeScript", "js": "JavaScript",
    "jsx": "JavaScript", "mjs": "JavaScript", "cjs": "JavaScript", "swift": "Swift", "html": "HTML", "css": "CSS",
    "scss": "CSS", "md": "Markdown", "mdx": "Markdown", "json": "JSON", "go": "Go", "rs": "Rust", "java": "Java",
    "kt": "Kotlin", "c": "C/C++", "h": "C/C++", "cpp": "C/C++", "cc": "C/C++", "hpp": "C/C++", "m": "Objective-C",
    "cs": "C#", "rb": "Ruby", "php": "PHP", "sh": "Shell", "bash": "Shell", "zsh": "Shell", "sql": "SQL",
    "tf": "Terraform", "yml": "YAML", "yaml": "YAML", "toml": "TOML", "tex": "LaTeX", "r": "R", "rmd": "R",
    "jl": "Julia", "lua": "Lua", "gd": "GDScript", "dart": "Dart", "vue": "Vue", "svelte": "Svelte", "csv": "CSV",
    "txt": "Text", "ps1": "PowerShell", "bat": "Batch", "cmd": "Batch", "svg": "SVG", "glsl": "Shaders", "metal": "Shaders"}
# Everything else is only counted as "other", so nothing private can slip in through a name.
PROGRAMS = set("""git gh npm npx pnpm yarn bun node deno python python3 pip pip3 uv pytest ruff cargo go swift swiftc
    xcodebuild xcrun make cmake docker kubectl terraform aws gcloud curl wget ssh scp rsync grep rg find fd ls cat
    head tail sed awk jq cp mv rm mkdir touch chmod echo printf sleep kill open ffmpeg sqlite3 psql ruby bundle java
    gradle mvn Rscript brew wc sort diff date ps tar unzip osascript test
    py dotnet cmd powershell pwsh winget Get-ChildItem Get-Content Set-Content Select-String Select-Object Remove-Item New-Item Copy-Item
    Move-Item Test-Path Start-Process Invoke-WebRequest Start-Sleep Write-Output Write-Host""".split())
TOOLS = set("""Bash PowerShell Read Edit Write MultiEdit NotebookEdit Grep Glob LS Agent Task TodoWrite TaskCreate TaskUpdate
    WebSearch WebFetch Skill Workflow Monitor AskUserQuestion ExitPlanMode EnterPlanMode ToolSearch SendMessage
    Artifact ScheduleWakeup CronCreate BashOutput KillShell TaskOutput TaskStop""".split())
MINE = {     # phrases counted in what you typed
    "please": r"\b(please|pls|plz)\b", "thanks": r"\b(thanks|thank you|thx|ty)\b", "sorry": r"\b(sorry|apologies)\b",
    "swears": r"\b(fuck\w*|wtf|shit\w*|bullshit|damn\w*|goddamn\w*|crap\w*|ass|asshole|bitch\w*|hell)\b",
    "insults": r"\b(stupid|idiot\w*|dumb\w*|useless|terrible|awful|horrible)\b",
    "praise": r"\b((good|great|nice|amazing|excellent) (job|work|one)|well done|nailed it)\b",
    "love": r"\b(love|amazing|awesome|perfect|beautiful|brilliant)\b", "i_love_you": r"\b(love (you|u)|ily)\b",
    "laughs": r"\b(lol|lmao|(ha){2,}\w*|rofl)\b", "sighs": r"\b(ugh+|sigh|omg|a+rgh+|oof|bruh|smh)\b",
    "hello": r"\b(hi|hey|hello|good (morning|evening|afternoon))\b", "goodbye": r"\b(good ?night|bye|see you|see ya)\b",
    "actually": r"\b(actually|wait|never ?mind|nvm)\b", "undo": r"\b(undo|revert|roll ?back|put it back|change it back)\b",
    "still_broken": r"\bstill (not|broken|doesn'?t|don'?t|isn'?t|won'?t|can'?t|wrong|failing|fails|the same|no)\b",
    "it_works": r"\b((it|that|this) work(s|ed)|works now|fixed it)\b", "try_again": r"\b(try again|one more time|once more|do it again|redo)\b",
    "are_you_sure": r"\b(are )?you (really |absolutely |100% )?sure\b", "told_you": r"\b((as|like) i said|i (already )?(told you|said|asked))\b",
    "one_last_thing": r"\b(one (last|more|final|other) (small |tiny |quick |little )?(thing|change|tweak|request|question|fix|edit)|(last|final) (thing|change|tweak|edit|fix))\b",
    "no_mistakes": r"\b(no|without|don'?t make( any)?) (mistakes|errors|bugs)\b", "hurry": r"\b(hurry|asap|right now|quick(ly)?)\b",
    "make_it_pop": r"\bmake (it|this|that|them) (\w+ )?(pop|better|nicer|cooler|prettier|cleaner|sexier|look \w+)\b",
    "your_call": r"\b(up to you|your call|you decide|whatever you think|surprise me|work freely)\b",
    "keep_going": r"\b(keep going|continue|go on|carry on|go ahead)\b", "looks_good": r"\b((looks?|sounds?) (good|great|nice|amazing)|lgtm)\b",
    "confused": r"\b(huh|confus\w+|i don'?t (get|understand)|what does (that|this|it) mean)\b", "why_did_you": r"\bwhy (did|would|are|do|is) (you|it|this|that)\b",
    "ultrathink": r"\bultra(think|code)\b", "ellipses": r"\.\.\.|\u2026", "marks_in_a_row": r"[!?]{2,}",
    "typos": r"\b(teh|taht|waht|recieve\w*|definately|seperate\w*|adn|hte|thier|wierd|bec(uase|asue)|beacuse|occured|untill|alot|(sh|w|c)oudl|jsut|liek|tihs|thsi|yuo|nto|wiht|chnage|chagne|dose?nt)\b",
    "missing_apostrophes": r"\b(dont|cant|wont|didnt|doesnt|isnt|im|ive|thats|whats|youre|wasnt|shouldnt|couldnt)\b"}
CLAUDES = {  # and in what Claude wrote back to you
    "absolutely_right": r"\babsolutely right\b", "youre_right": r"\byou(\'re| are|\'re \w+) right\b", "good_catch": r"\b(good|great|nice) (catch|eye|spot)\b",
    "great_question": r"\b(great|good|excellent|fair) (question|point)\b", "sorry": r"\b(sorry|apologi[sz]e|my (mistake|bad|error|fault))\b",
    "i_was_wrong": r"\bi (was|got (it|that|this)) wrong\b", "perfect": r"\bperfect[!.]", "honestly": r"\bhonest(ly)?\b", "actually": r"\bactually\b",
    "smoking_gun": r"\bsmoking gun\b", "load_bearing": r"\bload-bearing\b", "found_it": r"\bfound (it|the (bug|problem|issue|cause|culprit))\b",
    "the_real_problem": r"\bthe (real|actual|root|true) (issue|problem|cause|bug|culprit)\b", "now_i_see": r"\bnow i (see|understand|have|know)\b",
    "should_work": r"\bshould (now )?work\b", "tests_pass": r"\btests (all )?pass(ed)?\b", "done": r"(?m)^\W*(all )?(done|fixed)\b", "let_me": r"\blet me\b",
    "want_me_to": r"\b(want me to|would you like me to|shall i)\b", "worth_noting": r"\bworth (noting|knowing|flagging|mentioning)\b",
    "unfortunately": r"\bunfortunately\b", "interesting": r"\binteresting(ly)?\b", "robust": r"\brobust\b", "comprehensive": r"\bcomprehensive\b",
    "elegant": r"\belegant(ly)?\b", "production_ready": r"\bproduction[- ]ready\b", "not_just": r"\bnot just\b", "quietly": r"\bquietly\b",
    "exclamation_marks": r"!(?=\s|$)", "em_dashes": "\u2014"}
MINE, CLAUDES = ({k: re.compile(p, re.I) for k, p in d.items()} for d in (MINE, CLAUDES))
MOODS = ("please", "thanks", "swears", "still_broken", "love")       # these ones by hour and by month too
# Which of these words you lean on more than your friends do. A word that isn't listed is never written down.
WORDS = set("""a actually again ah also always amazing and any anyway anything ask awesome bad bed beer best bestie better big
    boring bro broken bruh buddy bug but can change check chief clean cleaner clearly claude coffee cool could crazy cute
    definitely delete different do does dude dumb easy error everything exactly explain fancy faster feel finally find fine
    first fix food fun funny genius get give go going gonna good great guess hate have hello help hey hi hmm hopefully how
    human hungry i i'd i'll i'm insane instead is it it's just keep kinda king know less let let's like literally little look
    looks love lunch magic make maybe mate max maximum me minimal modern more move my need never new next nice no nope now
    obviously oh ok okay one only pal perfect pizza please pretty probably put quick quickly quite random read really redo
    remove right robot run same sexy should show simple simply sleek sleep slightly slow smart smaller some somehow something
    sorry start still stop stuff subtle super sure sweet take tell test than thank thanks that the then there thing things
    think this tiny tired too totally try ugh ugly um update use very vibe vibes wait wanna want way we we're weird well what
    whatever when where which who why wild wish with wonderful work works would wow write wrong yeah yep yes yo you your""".split())
EMOJI = re.compile("[\U0001F300-\U0001FAFF\u2600-\u27BF]")
MARKS = re.compile(r"\[(Pasted text|Image|\.\.\.Truncated text) #\d+[^\]]*\]")        # where a paste or picture went
GIT = re.compile(r"\s*(?:\w+=\S*\s+)*git(?:\s+-[cC]\s+\S+|\s+-\S+)*\s+(commit|push)(?![\w-])(?!.*--dry-run)")
WRAPPED = re.compile(r"<(system-reminder|pasted_content|ide_\w+|local-command-\w+)\b.*?</\1[^>]*>", re.S)     # not typed by you


# --- Reading the logs ---------------------------------------------------------------------------

def folders():
    """Where Claude Code keeps its logs: ~/.claude, unless you've moved it."""
    spots = [os.environ.get("CLAUDE_CONFIG_DIR") or "", HOME + "/.claude", HOME + "/.config/claude"]
    return list(dict.fromkeys(os.path.realpath(s) for s in spots if s and os.path.isdir(s + "/projects")))

def logs(spot):
    """Every session log in there, with the name of the project folder it's under."""
    top = os.path.join(spot, "projects")
    if SYSTEM == "windows" and re.match(r"[A-Za-z]:", top): top = "\\\\?\\" + top       # Windows only opens very long paths when asked this way
    for here, _, names in os.walk(top):
        for name in names:
            if name.endswith(".jsonl"): yield os.path.join(here, name), here[len(top):].replace("\\", "/").strip("/").split("/")[0]

def size_of(path):
    try: return os.path.getsize(path)
    except OSError: return 0

minutes = {}
def seconds(stamp):
    """2026-12-30T16:08:05.046Z as a whole number of seconds."""
    key = stamp[:16]
    if key not in minutes:
        minutes[key] = calendar.timegm(time.strptime(key, "%Y-%m-%dT%H:%M"))
    return sane(minutes[key] + int(stamp[17:19]))

def sane(t):
    if not 1.7e9 < t < time.time() + 86400: raise ValueError("not a time Claude Code was around")
    return t

def number(v): return v if isinstance(v, int) and not isinstance(v, bool) and 0 <= v < 1e9 else 0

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
    text = MARKS.sub(" ", WRAPPED.sub(" ", text_of(content))).strip()
    if text.startswith(("<", "[Request interrupted", "[Your previous", "[Image", "Caveat:", "This session is being continued")): return None
    return text or None

def project_root(path):
    """A worktree belongs to its project, and temporary folders all count as one."""
    if re.match(r"[A-Za-z]:[\\/]", path): path = path[0].upper() + path[1:].replace("\\", "/")    # Windows: C:/Users/... whichever way it was written
    path = re.split(r"/\.claude/worktrees/|/\.claude-worktrees/", path)[0]
    return "" if path.startswith(("/private/", "/tmp", "/var/")) or re.search("scratch|/appdata/local/temp", path.lower()) else path.rstrip("/")

def plain(text, most):
    """Safe to show in a terminal and short enough for a video: one line, no control characters."""
    text = " ".join("".join(c if c.isprintable() else " " for c in text).split())
    return text if len(text) <= most else text[:most - 1].rstrip() + "\u2026"

def shouting(text):
    """WHY IS IT BLUE, not a constant or a pasted table heading."""
    words = re.findall(r"[A-Z]{2,}", text)
    return text.isupper() and len(words) > 1 and any(w.lower() in WORDS for w in words) and not re.search(r"[_=|/\\<>{}\d]", text)

def lines_in(s): return len(s.splitlines()) if isinstance(s, str) else 0

def language(path): return LANGUAGES.get(os.path.splitext(path)[1][1:].lower(), "Other")

class Tally:
    def __init__(self):
        self.replies = {}                                  # each reply once: (time, project, model, tokens, subagent?)
        self.times = collections.defaultdict(set)          # (project, session) -> when anything happened
        self.agents = collections.defaultdict(set)         # the same for each subagent
        self.prompts = {}                                  # (time, words) -> [project, session, text], kept in memory only
        self.seen = set()
        self.tools, self.programs, self.langs, self.n = Count(), Count(), Count(), Count()
        self.claudes, self.claude_emoji, self.effort, self.files = Count(), Count(), Count(), Count()
        self.failing, self.records = Count(), Count()
        self.roots, self.apps = {}, {}
        self.length = Count()                              # characters in each reply, to spot token counts that were cut short

    def read(self, path, folder):
        with open(path, "rb") as f:
            for line in f:
                if b'"type":"assistant"' not in line and b'"type":"user"' not in line and b'"compact_boundary"' not in line: continue
                try: self.line(json.loads(line), folder)
                except (ValueError, TypeError, KeyError, AttributeError, IndexError, OverflowError): self.n["skipped_lines"] += 1    # cut short, or a shape I don't know

    def line(self, o, folder):
        kind, stamp = o.get("type"), o.get("timestamp")
        if kind not in ("assistant", "user", "system") or not isinstance(stamp, str): return
        at, session, helper = seconds(stamp), str(o.get("sessionId")), o.get("isSidechain")
        self.times[folder, session].add(at)
        if o.get("agentId") and helper: self.agents[str(o["agentId"])].add(at)
        if o.get("cwd") and folder not in self.roots and not helper: self.roots[folder] = project_root(o["cwd"])
        if o.get("entrypoint"): self.apps[session] = o["entrypoint"] if o["entrypoint"] in ("cli", "claude-desktop", "claude-vscode") else "other"
        if kind == "system":
            if o.get("subtype") == "compact_boundary": self.once("compactions", stamp)
            return
        (self.reply if kind == "assistant" else self.said)(o, o.get("message") or {}, at, folder, session)

    def most(self, what, amount): self.records[what] = max(self.records[what], amount)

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
        written, split = number(u.get("cache_creation_input_tokens")), u.get("cache_creation") or {}
        hour = min(number(split.get("ephemeral_1h_input_tokens")), written)
        tokens = [number(u.get("input_tokens")), number(u.get("output_tokens")), number(u.get("cache_read_input_tokens")), written - hour, hour]
        if message.get("model") != "<synthetic>":          # one reply spans several lines, each repeating its tokens
            old = self.replies.get(key)
            if not old and o.get("effort") in ("low", "medium", "high", "xhigh", "max"): self.effort[o["effort"]] += 1
            self.replies[key] = (old[0] if old else at, folder, model, [max(p) for p in zip(old[3], tokens)] if old else tokens, bool(o.get("isSidechain")))
        thought = number(o.get("thinkingDurationMs"))
        if thought and self.once("timed_thoughts", o.get("uuid")):
            self.n["thinking_seconds"] += thought / 1000; self.most("longest_thought_seconds", round(thought / 1000))
        for b in message.get("content") or []:
            if not isinstance(b, dict): continue
            self.length[key] += len(b.get("text") or b.get("thinking") or str(b.get("input") or ""))
            if b.get("type") == "tool_use" and self.once("tool_calls", b.get("id")): self.tool(b.get("name") or "", b.get("input") or {}, folder)
            if b.get("type") == "text" and not o.get("isSidechain") and self.once("claude_messages", o.get("uuid")):
                text = (b.get("text") or "").replace("\u2019", "'")
                self.n["claude_words"] += len(text.split())
                self.most("claudes_longest_message_words", len(text.split()))
                self.claude_emoji.update(EMOJI.findall(text))
                for name, p in CLAUDES.items(): self.claudes[name] += len(p.findall(text))

    def tool(self, name, given, folder):
        self.tools["connectors" if name.startswith("mcp__") else name if name in TOOLS else "other"] += 1
        if name in ("Bash", "PowerShell"):
            command = str(given.get("command") or "")
            self.most("longest_command_lines", lines_in(command))
            for part in re.split(r"&&|\|\|?|;|\n", command):
                words = [w for w in part.split() if "=" not in w][:1]
                if words and words[0] in PROGRAMS: self.programs[words[0]] += 1
                if GIT.match(part): self.n["git_" + GIT.match(part).group(1)] += 1
                nap = re.fullmatch(r"\s*sleep\s+(\d+(?:\.\d+)?)([smh]?)\s*", part)
                snooze = re.fullmatch(r"\s*start-sleep\s+(?:-s\w*\s+)?(\d+)\s*", part, re.I)        # the same in PowerShell
                if snooze: self.n["naps"] += 1; self.n["nap_seconds"] += min(int(snooze.group(1)), 3600)
                if nap: self.n["naps"] += 1; self.n["nap_seconds"] += min(float(nap.group(1)) * {"m": 60, "h": 3600}.get(nap.group(2), 1), 3600)
        if name in ("Edit", "Write", "MultiEdit"):
            edits = given.get("edits") if isinstance(given.get("edits"), list) else [given]
            for e in edits:
                if not isinstance(e, dict): continue
                self.n["lines_added"] += lines_in(e.get("new_string") or e.get("content"))
                self.n["lines_removed"] += lines_in(e.get("old_string"))
            where = str(given.get("file_path") or "")
            self.langs[folder, language(where)] += 1; self.files[where] += 1
            if name == "Write": self.most("longest_file_written_lines", lines_in(given.get("content")))

    def said(self, o, message, at, folder, session):
        content = message.get("content")
        blocks = [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []
        if any(b.get("type") == "tool_result" for b in blocks):
            if o.get("toolDenialKind") == "user-rejected" or any("The user doesn't want to " in str(b.get("content"))[:80] for b in blocks if b.get("is_error")):
                self.once("rejections", o.get("uuid"))
            who = session, o.get("agentId")
            for b in blocks:                               # how often Claude's tools failed, and how many times running
                if not b.get("is_error"): self.failing[who] = 0
                elif self.once("tool_errors", b.get("tool_use_id")): self.failing[who] += 1; self.most("most_errors_in_a_row", self.failing[who])
            return
        if text_of(content).startswith("[Request interrupted"): self.once("interruptions", o.get("uuid"))
        if "<command-name>" in text_of(content)[:200]: self.once("slash_commands", o.get("uuid"))
        text = typed(o, content)
        if text is not None and self.prompt(at, folder, session, text):
            self.n["images_sent"] += sum(b.get("type") == "image" for b in blocks)
            self.n["pastes"] += text_of(content).count("<pasted_content")

    def prompt(self, at, folder, session, text):
        key = at, len(text.split())
        if key in self.prompts: return False
        self.prompts[key] = [folder, session, text.replace("\u2019", "'")]
        return True

    def remember(self, path):
        """Prompt history outlives the logs, and shows a prompt as you typed it, without what you pasted in."""
        logged = {session for _, session in self.times}
        when, openings = collections.defaultdict(list), Count()
        for key, (_, session, _) in self.prompts.items(): when[session].append(key)
        with open(path, "rb") as f: rows = f.readlines()
        for row in rows: openings[row[:40]] += 1
        for line in rows:
            try:
                h = json.loads(line)
                shown, at, session, folder = str(h.get("display") or ""), sane(int(h["timestamp"] / 1000)), h.get("sessionId"), str(h.get("project") or "")
                text = MARKS.sub(" ", WRAPPED.sub(" ", shown)).strip()
                if not text or re.match(r"/[\w:-]+(\s|$)|!", text): continue             # a slash command, or a shell one
                near = [k for k in when.get(session, ()) if abs(k[0] - at) <= 10]
                if near:
                    old = self.prompts[near[0]]
                    if "[Pasted text" in shown: old[2] = text; self.n["pastes"] += shown.count("[Pasted text")
                elif len(text.split()) > (40 if openings[line[:40]] > 2 else LONG): continue      # written by a script, or pasted
                elif session not in logged and (session or not any(abs(k[0] - at) <= 10 for k in self.prompts)):
                    if self.prompt(at, "history " + folder, session, text):
                        self.roots["history " + folder] = project_root(folder); self.n["prompts_only_in_history"] += 1
            except (ValueError, TypeError, KeyError, AttributeError, OverflowError): self.n["skipped_lines"] += 1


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

def day(t): return local(t).strftime("%Y-%m-%d")
def clock(t): return local(t).strftime("%H:%M")

def voice(t):
    """How you talk to Claude. Only counts come out of here."""
    n, said, words, openers, emoji, by_month = Count(), Count(), Count(), Count(), Count(), {}
    by_hour, lengths = {k: [0] * 24 for k in MOODS}, [0] * 8
    for (at, _), (_, _, text) in t.prompts.items():
        size = len(text.split())
        lengths[bisect.bisect_right([2, 5, 10, 20, 50, 100, 250], size - 1)] += 1      # 1-2 words, 3-5, 6-10 ... over 250
        if size > LONG: n["long_prompts_not_counted_in_words"] += 1; continue
        tokens = re.findall(r"[a-z][a-z']*", text.lower())
        found = {k: len(p.findall(text)) for k, p in MINE.items()}
        said.update(found); words.update(w for w in tokens if w in WORDS); emoji.update(EMOJI.findall(text))
        openers[tokens[0] if tokens and tokens[0] in WORDS else "other"] += 1
        month = by_month.setdefault(day(at)[:7], dict.fromkeys(("prompts",) + MOODS, 0)); month["prompts"] += 1
        for k in MOODS: by_hour[k][local(at).hour] += found[k]; month[k] += found[k]
        n["words_typed"] += size; n["characters_typed"] += len(text)
        n["one_or_two_word_prompts"] += size <= 2
        n["questions"] += "?" in text; n["exclamation_marks"] += text.count("!")
        n["shouted_prompts"] += shouting(text)
        n["all_lowercase_prompts"] += size > 2 and text == text.lower() and bool(tokens)
        n["prompts_without_a_full_stop"] += size > 2 and text[-1] not in ".!?\u2026"
    return n, {
        "you_said": {k: said[k] for k in MINE}, "claude_said": {k: t.claudes[k] for k in CLAUDES},
        "your_words": dict(words.most_common()), "your_openers": dict(openers.most_common()),
        "your_emoji": dict(emoji.most_common(8)), "claudes_emoji": dict(t.claude_emoji.most_common(8)),
        "prompt_lengths": dict(zip(("1-2", "3-5", "6-10", "11-20", "21-50", "51-100", "101-250", "251+"), lengths)),
        "moods_by_hour": by_hour, "moods_by_month": dict(sorted(by_month.items()))}

def habits(t, work):
    """Records and rhythms: how long Claude worked alone, and how long you left it on read."""
    asked = collections.defaultdict(list)
    for key, (_, session, _) in sorted(t.prompts.items()): asked[session].append(key)
    size = {k: len(v[2].split()) for k, v in t.prompts.items()}
    alone, waits, best = 0, [], (0, None)
    for (folder, session), stretches in work.items():
        keys = [k for k in asked[session] if t.prompts[k][0] == folder]
        starts, moments = [k[0] for k in keys], sorted(t.times[folder, session])
        for a, b in stretches:
            i, j = bisect.bisect_left(starts, a), bisect.bisect_right(starts, b)
            marks = [a] + starts[i:j] + [b]
            alone = max([alone] + [y - x for x, y in zip(marks, marks[1:])])
            for key, x, y in zip(keys[i:j], marks[1:], marks[2:]):
                if size[key] <= 12: best = max(best, (y - x, key), key=lambda v: v[0])
        for x in starts:
            i = bisect.bisect_left(moments, x)
            if i: waits.append(x - moments[i - 1])
    replies = sorted(w for w in waits if 3 <= w <= 4 * 3600)
    typed_at = sorted(at for at, _ in t.prompts)
    sittings = []                                          # prompts no more than half an hour apart
    for at in typed_at:
        if sittings and at - sittings[-1][1] <= 1800: sittings[-1][1] = at
        else: sittings.append([at, at])
    sat = max(sittings, key=lambda s: s[1] - s[0], default=None)
    small, early = [at for at in typed_at if local(at).hour < 5], [at for at in typed_at if local(at).hour >= 5]
    ages = [max(v) - min(v) for v in t.times.values()]
    file, edits = (t.files.most_common(1) or [("", 0)])[0]
    late, first = max(small, key=clock, default=None), min(early, key=clock, default=None)
    return {
        "longest_solo_run_minutes": round(alone / 60),
        "smallest_ask_biggest_job": {"words": size[best[1]], "minutes": round(best[0] / 60)} if best[1] else None,
        "median_reply_seconds": replies[len(replies) // 2] if replies else None,
        "replies_within_30_seconds": sum(w <= 30 for w in replies), "left_on_read_over_8_hours": sum(w > 8 * 3600 for w in waits),
        "longest_left_on_read_hours": round(max(waits, default=0) / 3600, 1),
        "longest_sitting": {"day": day(sat[0]), "minutes": round((sat[1] - sat[0]) / 60)} if sat else None,
        "latest_night": {"day": day(late), "time": clock(late)} if late else None,
        "earliest_morning": {"day": day(first), "time": clock(first)} if first else None,
        "oldest_session_days": round(max(ages, default=0) / 86400), "most_prompts_in_a_session": max(map(len, asked.values()), default=0),
        "most_edited_file": {"edits": edits, "language": language(file)} if file else None,
        "longest_prompt_words": max(size.values(), default=0), "biggest_reply_tokens": max(r[3][1] for r in t.replies.values()),
        **{k: t.records[k] for k in ("claudes_longest_message_words", "longest_thought_seconds", "longest_command_lines", "longest_file_written_lines", "most_errors_in_a_row")},
        "most_sessions_at_once": busiest(work.values()), "most_subagents_at_once": busiest(spans(v) for v in t.agents.values()),
    }, best[1], late

def keepsakes(t, best, late):
    """Prompts worth asking you about: nothing here goes in the file unless you say yes."""
    crossness = lambda x: (3 * len(MINE["swears"].findall(x)) + 3 * len(MINE["insults"].findall(x)) + 2 * len(MINE["still_broken"].findall(x))
        + 2 * len(MINE["sighs"].findall(x)) + 2 * len(MINE["marks_in_a_row"].findall(x)) + 3 * shouting(x)) / (4 + len(x.split())) ** 0.5
    real = {k: v[2] for k, v in t.prompts.items() if len(v[2]) > 8}
    lines = [(crossness(x), k, x) for k, text in real.items() for x in re.split(r"(?<=[.!?\u2026])\s+|\n+", text) if len(x.split()) > 2 and len(text.split()) <= LONG]
    cross = max(lines, key=lambda x: x[0], default=(0, None, ""))
    picks = [("Your oldest prompt here", min(real, default=None)), ("Your crossest moment", cross[1] if cross[0] else None),
        ("Your latest at night", next((k for k in real if k[0] == late), None)), ("Your smallest ask that set off the biggest job", best if best in real else None)]
    out = {}
    for kind, key in picks:
        if key and key not in out: out[key] = {"kind": kind, "day": day(key[0]), "time": clock(key[0]), "text": plain(cross[2] if "crossest" in kind else real[key], 160)}
    return list(out.values())

def report(t, name, look, config):
    work = {k: spans(v) for k, v in t.times.items()}
    everything = join([s for v in work.values() for s in v])
    days = collections.defaultdict(lambda: {"minutes": 0.0, "prompts": 0, "sessions": set(), "tokens": {}})
    week = [[0.0] * 24 for _ in range(7)]                  # minutes of work, Monday first, by hour
    for a, b in everything:
        while a < b:
            here = local(a)
            stop = min(b, a + 3600 - here.minute * 60 - here.second)
            days[day(a)]["minutes"] += (stop - a) / 60
            week[here.weekday()][here.hour] += (stop - a) / 60
            a = stop
    for (_, session), v in work.items():
        for a, _ in v: days[day(a)]["sessions"].add(session)
    typed_at = [[0] * 24 for _ in range(7)]
    for at, _ in t.prompts: days[day(at)]["prompts"] += 1; typed_at[local(at).weekday()][local(at).hour] += 1
    from_agents = 0
    for at, _, model, tokens, agent in t.replies.values():
        row = days[day(at)]["tokens"].setdefault(model, [0] * 5)
        row[:] = map(sum, zip(row, tokens))
        from_agents += agent * tokens[1]

    projects = collections.defaultdict(lambda: {"spans": [], "prompts": 0, "out": 0, "sessions": set(), "langs": Count(), "days": set()})
    root = lambda folder: t.roots.get(folder, "")
    for (folder, session), v in work.items():
        p = projects[root(folder)]; p["spans"] += v; p["sessions"].add(session); p["days"].update(day(a) for a, _ in v)
    for (at, _), (folder, _, _) in t.prompts.items(): projects[root(folder)]["prompts"] += 1; projects[root(folder)]["days"].add(day(at))
    for _, folder, _, tokens, _ in t.replies.values(): projects[root(folder)]["out"] += tokens[1]
    for (folder, lang), c in t.langs.items(): projects[root(folder)]["langs"][lang] += c
    ranked = sorted(((r, p) for r, p in projects.items() if r and r != project_root(HOME)), key=lambda x: -total(join(x[1]["spans"])))

    n, style = voice(t)
    records, best, late = habits(t, work)
    langs = Count()
    for (_, lang), c in t.langs.items(): langs[lang] += c
    month_ago = day(time.time() - 30 * 86400)
    slots = collections.defaultdict(int)                   # a bit for each 10 minutes of the (UTC) day
    for a, b in everything:
        for s in range(a // SLOT, b // SLOT + 1): slots[s // 144] |= 1 << (s % 144)

    return {
        "braincell_wrapped": 2, "name": name, "twin": look, "computer": SYSTEM,
        "made": time.strftime("%Y-%m-%d"), "first_day": min(days), "last_day": max(days),
        "logs_kept_days": config.get("cleanupPeriodDays", 30), "joined_claude_code": config.get("joined"), "joined_braincell": config.get("paired"),
        "first_day_in_logs": day(min(map(min, t.times.values()))),
        "sessions_by_app": dict(Count(t.apps.values())),
        "totals": {
            "hours": round(total(everything) / 3600, 1), "active_days": sum(d["minutes"] > 0 for d in days.values()),
            "sessions": len({s for _, s in work}), "prompts": len(t.prompts), "replies": len(t.replies),
            "subagents": len(t.agents), "subagent_output_tokens": from_agents,
            # some versions of Claude Code never logged the final count for a subagent's reply, so its output reads low
            "replies_with_output_undercounted": sum(t.length[k] > 8 * r[3][1] for k, r in t.replies.items()),
            **{k: n[k] for k in ("words_typed", "characters_typed", "long_prompts_not_counted_in_words", "one_or_two_word_prompts", "questions", "exclamation_marks", "shouted_prompts",
               "all_lowercase_prompts", "prompts_without_a_full_stop")},
            **{k: round(t.n[k]) for k in ("claude_messages", "claude_words", "images_sent", "pastes", "slash_commands", "interruptions", "rejections",
               "compactions", "limit_hits", "api_errors", "tool_calls", "tool_errors", "lines_added", "lines_removed", "git_commit", "git_push",
               "naps", "nap_seconds", "timed_thoughts", "thinking_seconds", "prompts_only_in_history", "skipped_lines")},
            "prompts_queued_while_claude_worked": config.get("queued"), "times_opened_in_terminal": config.get("opened")},
        "records": records, **style, "effort": dict(t.effort.most_common()),
        "tools": dict(t.tools.most_common()), "programs": dict(t.programs.most_common(15)), "languages": dict(langs.most_common()),
        "minutes_by_weekday_and_hour": [[round(m) for m in day] for day in week], "prompts_by_weekday_and_hour": typed_at,
        "days": {d: {"minutes": round(v["minutes"]), "prompts": v["prompts"], "sessions": len(v["sessions"]), "tokens": v["tokens"]} for d, v in sorted(days.items())},
        "token_columns": ["input", "output", "cache_read", "cache_write_5m", "cache_write_1h"],
        "ten_minute_blocks_utc": {time.strftime("%Y-%m-%d", time.gmtime(d * 86400)): "%x" % bits for d, bits in sorted(slots.items())},
        "project_count": len(ranked), "projects_dropped_after_one_day": sum(len(p["days"]) == 1 for _, p in ranked),
        "projects_untouched_for_a_month": sum(max(p["days"], default="") < month_ago for _, p in ranked),
        "projects": [{"name": None, "hours": round(total(join(p["spans"])) / 3600, 1), "sessions": len(p["sessions"]), "prompts": p["prompts"], "output_tokens": p["out"],
                      "first_day": min(p["days"], default=None), "last_day": max(p["days"], default=None), "active_days": len(p["days"]),
                      "languages": [lang for lang, _ in p["langs"].most_common(2)]} for _, p in ranked[:10]],
    }, [r for r, _ in ranked[:10]], keepsakes(t, best, late)


# --- Bits kept elsewhere ------------------------------------------------------------------------

def load(path):
    try:
        with open(path, encoding="utf-8") as f: o = json.load(f)
        return o if isinstance(o, dict) else {}
    except (OSError, ValueError): return {}

def older(spots):
    """Claude Code's own running totals, which outlive its logs: numbers by day and by model, nothing else."""
    counted = lambda v: isinstance(v, (int, float)) and not isinstance(v, bool)
    for spot in spots:
        s = load(spot + "/stats-cache.json")
        if not s: continue
        rows = lambda key: [r for r in s.get(key) or [] if isinstance(r, dict) and re.fullmatch(r"\d{4}-\d\d-\d\d", str(r.get("date")))]
        models = lambda d: {k: v for k, v in (d or {}).items() if re.fullmatch(r"claude-[a-z0-9-]+", k)}
        return {
            "activity": {r["date"]: {k: v for k, v in r.items() if k in ("messageCount", "sessionCount", "toolCallCount") and counted(v)} for r in rows("dailyActivity")},
            "tokens": {r["date"]: {k: v for k, v in models(r.get("tokensByModel")).items() if counted(v)} for r in rows("dailyModelTokens")},
            "models": {m: {k: v for k, v in u.items() if k.endswith("Tokens") and counted(v)} for m, u in models(s.get("modelUsage")).items() if isinstance(u, dict)},
        }
    return None

def ask(question, most=60):
    try: return plain(input(question), most)
    except (EOFError, UnicodeError): return ""

QUESTIONS = (("most_tokens_guess", "Who in the group do you think used the most tokens?"),
    ("silliest_ask", "The silliest thing you've asked Claude for?"),
    ("three_words", "Your year with Claude in three words?"),
    ("twin_says", "Your twin gets one speech bubble in the video. What does it say?"))

def show(path):
    """Points at the file in Finder or File Explorer, ready to send."""
    try:
        if SYSTEM == "mac": subprocess.run(["open", "-R", path], check=False)
        elif SYSTEM == "windows": subprocess.run('explorer /select,"%s"' % os.path.normpath(path), check=False)
        else:
            seen = subprocess.run(["wslpath", "-w", path], stdout=subprocess.PIPE, universal_newlines=True, check=False).stdout.strip()
            subprocess.run(["explorer.exe", "/select," + seen], check=False)
    except OSError: pass

def main():
    if hasattr(sys.stdout, "reconfigure"): sys.stdout.reconfigure(errors="replace")
    spots = folders()
    files = sorted({f for s in spots for f in logs(s)})
    if not files: sys.exit("No Claude Code logs on this computer (looked in %s). Is this the one you use it on?%s" % (os.path.join(HOME, ".claude", "projects"),
        "\nIf you use Claude Code inside WSL, run the Mac command in your WSL terminal instead." if SYSTEM == "windows" else ""))
    size, done, shown, t = sum(size_of(f) for f, _ in files) or 1, 0, 0, Tally()
    print("\nBraincell Wrapped: counting on this computer only. Nothing is sent anywhere.\n")
    for path, folder in files:
        done += size_of(path)
        try: t.read(path, folder)
        except OSError: continue
        if sys.stdout.isatty() and time.time() - shown > 0.2: shown = time.time(); print("\r  Reading… %d%%" % (100 * done / size), end="", flush=True)
    for s in spots:
        if os.path.isfile(s + "/history.jsonl"): t.remember(s + "/history.jsonl")
    if sys.stdout.isatty(): print("\r  Reading… done \n")
    if not t.replies: sys.exit("There are logs here, but no replies from Claude in them.")

    mine = load(HOME + "/.braincell/config.json")          # only your name and seat are used, never the pairing code
    config = {k: v for s in reversed(spots) for k, v in load(s + "/settings.json").items() if k == "cleanupPeriodDays" and isinstance(v, int)}
    own = load(HOME + "/.claude.json")
    for key, theirs in (("queued", "promptQueueUseCount"), ("opened", "numStartups")): config[key] = own[theirs] if isinstance(own.get(theirs), int) else None
    if os.path.exists(HOME + "/.braincell/paired"): config["paired"] = day(os.path.getmtime(HOME + "/.braincell/paired"))
    began = [str(own.get(k))[:10] for k in ("claudeCodeFirstTokenDate", "firstStartTime")]
    config["joined"] = min([d for d in began if re.fullmatch(r"\d{4}-\d\d-\d\d", d)], default=None)
    look = ""
    try:
        with open(HOME + "/.braincell/look") as f: look = (f.read().split() or [""])[0]
    except OSError: pass
    look = "grump" if mine.get("role") == "big" else look if look in ("devil", "tooth", "sprout", "unicorn", "grump", "plain") else None
    talk = sys.stdin.isatty() and sys.stdout.isatty()
    name = str(mine.get("name") or "")[:16] or (ask("Your first name: ")[:16] if talk else "") or "Someone"

    result, roots, quotes = report(t, name, look, config)
    result["older_totals"], result["quotes"], result["answers"] = older(spots), [], {}
    if talk: print("A few quick questions for the video. Press Return to skip any of them.\n")
    if talk and roots:
        print("Your top projects. Only you can see these names: in the file they're just Project A, B, C.")
        print("To show one, type any name for it (or y for the name here).\n")
        for r, p in list(zip(roots, result["projects"]))[:3]:
            real = plain(os.path.basename(r), 40)
            said = ask("  %s (%s hours): " % (real, p["hours"]))
            p["name"] = (real if said.lower() in ("y", "yes") else None if said.lower() in ("n", "no") else said[:40]) or None
        print()
    if talk and quotes:
        print("Some of your own prompts. One only goes in the file if you type y.\n")
        for q in quotes:
            if ask("  %s (%s, %s):\n    \"%s\"\n  Share it? (y/N) " % (q["kind"], q["day"], q["time"], q["text"])).lower() in ("y", "yes"): result["quotes"].append(q)
            print()
    if talk:
        print("And four silly ones.\n")
        for key, question in QUESTIONS: result["answers"][key] = ask("  %s\n  > " % question, 140) or None
        print()
    for letter, p in zip("ABCDEFGHIJ", result["projects"]): p["name"] = p["name"] or "Project " + letter

    path = os.path.join(HOME, "braincell-wrapped-%s%s.json" % (re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") or "me", "" if SYSTEM == "mac" else "-" + SYSTEM))
    body = json.dumps(result, indent=1, ensure_ascii=False)
    body = re.sub(r"\[[^\[\]{}\"]*\]", lambda m: re.sub(r"\s+", " ", m.group()), body)       # short lists on one line
    with open(path, "w", encoding="utf-8", errors="replace") as f: f.write(body + "\n")
    n = result["totals"]
    print("  %s hours with Claude over %s days, %s prompts, %s tokens written for you." % (
        n["hours"], n["active_days"], format(n["prompts"], ","), format(sum(r[3][1] for r in t.replies.values()), ",")))
    print("\nSaved to %s (%d KB). Have a look inside, then send it over." % (path.replace(HOME, "~"), len(body) // 1024 + 1))
    if talk: show(path)

if __name__ == "__main__":
    try: main()
    except KeyboardInterrupt: sys.exit("\nStopped. Nothing was saved.")
