#!/usr/bin/env python3
"""Check writer launches, parent edits and worker agent-config edits in Claude Code, Codex and Antigravity."""

import getpass
import glob
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
import posixpath
import re
import sys
import time

CODEX = sys.argv[1:] == ["--runtime", "codex"]
ANTIGRAVITY = sys.argv[1:] == ["--runtime", "antigravity"]
ROOT_VAR = "PLUGIN_ROOT" if CODEX else "CLAUDE_PLUGIN_ROOT"
# Antigravity is rooted relative to this script, so inherited root variables cannot redirect it.
PLUGIN_ROOT = Path((None if ANTIGRAVITY else os.environ.get(ROOT_VAR)) or Path(__file__).resolve().parents[1])
SURFACE_SCRIPT = PLUGIN_ROOT / "skills" / "odd-flow" / "scripts" / "surface.py"
EDIT_PATH_FIELDS = {"Edit": "file_path", "Write": "file_path", "NotebookEdit": "notebook_path"}
LAUNCHES = {"task-create", "worker-start"}
EVAL_COMMANDS = {"eval", "invoke-expression", "iex"}
POSIX_SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
POWERSHELLS = {"powershell", "pwsh"}
NESTED_SHELLS = POWERSHELLS | {"cmd"} | POSIX_SHELLS | EVAL_COMMANDS
SHELL_COMMAND_OPTIONS = {"-c", "-command", "/c"}
POWERSHELL_COMMAND_OPTION = re.compile(
    r"-(?:cwa|c(?:o(?:m(?:m(?:a(?:n(?:d(?:w(?:i(?:t(?:h(?:a(?:r(?:g(?:s)?)?)?)?)?)?)?)?)?)?)?)?)?)?)"
    r"(?:[:=].*)?", re.IGNORECASE | re.DOTALL,
)
POWERSHELL_FILE_OPTION = re.compile(r"-f(?:i(?:l(?:e)?)?)?(?:[:=].*)?", re.IGNORECASE | re.DOTALL)
ORCA_BATCH_PROGRAMS = {"orca.cmd", "orca.bat"}
# A batch suffix that an expansion or quote separates from the rest of its name, as in ${p%/}.cmd.
SPLIT_BATCH_SUFFIX = re.compile(r"""(?:\$\w+|[})'"`])\.(?:cmd|bat)\b""")
CMD_METACHARACTERS = '^%!"&|<>\r\n'
POWERSHELL_UNICODE_DASHES = ("\u2013", "\u2014", "\u2015")
POWERSHELL_VALUE_OPTIONS = {
    "-executionpolicy", "-workingdirectory", "-windowstyle", "-inputformat", "-outputformat",
    "-configurationname", "-settingsfile", "-custompipename",
}
DIRECTORY_CHANGES = {"cd", "set-location", "push-location", "pop-location", "pushd", "popd", "sl", "chdir"}
POSIX_PREFIXES = {"{", "!", "if", "then", "do", "else", "elif", "while", "until", "time", "function", "coproc"}
COMMAND_WRAPPERS = {"env", "command", "exec", "builtin", "nohup", "nice", "timeout"}
WRAPPER_VALUE_OPTIONS = {
    "env": {"-u", "--unset", "-C", "--chdir", "-P", "-S", "--split-string"},
    "exec": {"-a"},
    "nice": {"-n", "--adjustment"},
    "timeout": {"-k", "--kill-after", "-s", "--signal"},
}
RAW_LAUNCH = re.compile(r"(?<![\w-])orchestration(?:\s|\\\n)+(?:task-create|worker-start)(?![\w-])")
ORCHESTRATION_ARG = re.compile(r"(?<![\w-])orchestration(?![\w-])", re.IGNORECASE)
# Spellings of the launch words that start no launch: a directory segment that starts with them, or
# the whole statement that prints the skill. A segment holds only the listed ASCII characters, so no
# expansion, escape or shell delimiter (cmd.exe also splits words on , and =) is masked. Nothing may
# precede the word, because an escape such as \n or \040 would pass as a segment prefix. Only / bounds
# a segment: shells drop or expand a backslash, as in \orca or \orchestration\040, and a segment
# without a closing / can name the program.
PATH_SEGMENT_CHAR = r"[A-Za-z0-9._-]"
# The skill statement may carry redirections but must not feed another command. Their targets are
# limited so that no quote, escape or expansion can hide a pipe behind a false statement end.
# PowerShell continues a pipeline when a later line starts with |, even after comment lines.
REDIRECT_CHAR = r"(?:[A-Za-z0-9._/:~$-]|\\(?=[A-Za-z0-9._$-]))"
REDIRECT_TARGET = rf"""(?:{REDIRECT_CHAR}+|"(?:{REDIRECT_CHAR}| )+"|'(?:{REDIRECT_CHAR}| )+')"""
REDIRECTION = rf"(?:(?:[ \t]+[0-9*](?=>))?[ \t]*(?:>&[0-9]|(?:>>?|<)[ \t]*{REDIRECT_TARGET}))"
LEADING_PIPE = r"(?:\s|#[^\r\n]*(?![^\r\n])|<#(?:[^#]|#(?!>))*#>)*\|(?!\|)"
ORCHESTRATION_DECOY = re.compile(
    # The a flag keeps case folding from matching non-ASCII lookalikes such as the long s.
    rf"(?<=/)(?ai:orca|orchestration){PATH_SEGMENT_CHAR}*(?=/)|"
    r"(?:\A|(?<=[;\n])|(?<=&&)|(?<=\|\|))[ \t]*orca skills get orchestration"
    rf"(?={REDIRECTION}*[ \t]*(?:\Z|;|&&|\|\||\r?\n(?!{LEADING_PIPE})))"
)
SHELL_QUOTING = str.maketrans("", "", "'\"`\\^$")
NESTED_LAUNCH_ARG = re.compile(r"(?<![\w-])(?:orca|task-create|worker-start|--spec(?:-file)?)(?![\w-])",
                               re.IGNORECASE)
SPEC_FLAGS = {"--spec", "--spec-file", "--task"}
VALUE_FLAGS = {
    "--agent", "--base-branch", "--comment", "--deps", "--display-name", "--effort",
    "--environment", "--for", "--from", "--item", "--model", "--name", "--on", "--on-client",
    "--pairing-code", "--parent", "--repo", "--retry-of", "--retry-request", "--run",
    "--setup", "--task-title", "--terminal", "--timeout-ms", "--worktree",
}

# Tokenize the literal launch forms, not the evaluated shell program. Keep quoted
# operators and newlines inside their words, and never run a command to find a spec.
ANSI_C_QUOTE = r"\$'(?:\\[\s\S]|[^'\\])*'"
ANSI_C_QUOTE_RE = re.compile(ANSI_C_QUOTE)
SINGLE_QUOTE_RE = re.compile(r"'[^']*'")
WORD_FRAGMENT = re.compile(rf"""(?:\$\$|{ANSI_C_QUOTE}|'[^']*'|\\[\s\S]|\$(?!\()|[^\s;&|()<>'"`\\$])+|\$\(|""" r'["`]')
POSIX_WORD_FRAGMENT = re.compile(
    rf"""(?:\$\$|{ANSI_C_QUOTE}|'[^']*'|\\[\s\S]|\$(?![(\[{{])|[^\s;&|()<>'"`\\$])+|\$[({{[]|""" r'["`]'
)
SHELL_TOKEN = re.compile(
    r"""(?P<space>[ \t]+|\\\n)|(?P<comment>\#[^\n]*)|"""
    r"""(?P<redirect>[0-9]*(?:<<<|<<-?|<>|>>|>&|<&|>\||[<>]))|"""
    r"""(?P<operator>;;&|;;|;&|&&|\|\||\|&|[\n;&|()])|"""
    rf"(?P<word>{WORD_FRAGMENT.pattern})"
)
WORD_PART = re.compile(rf"""\$\$|{ANSI_C_QUOTE}|'[^']*'|"(?:\\[\s\S]|[^"\\])*"|\\[\s\S]|(?:[^'"\\$]|\$(?!['$]))+""")
DOUBLE_QUOTE_PART = re.compile(r"\\[$`\"\\\n]|(?P<expansion>[$`])")
QUOTED_FRAGMENT = re.compile(r'\\[\s\S]|\$\(|["`]|[^"`\\$]+|\$')
POSIX_QUOTED_FRAGMENT = re.compile(r'\\[\s\S]|\$[({[]|["`]|[^"`\\$]+|\$')
BACKTICK_BODY = re.compile(r'((?:\\[\s\S]|[^\\`])*)`')
POWERSHELL_TOKEN = re.compile(
    r"(?P<space>[ \t]+)|(?P<separator>\r?\n|&&|\|\||[;|])|"
    r"""(?:(?P<single>'(?:[^'"&|<>\r\n]|'')+')|(?P<double>"[^"$`&|<>\r\n]+")|"""
    r"""(?P<bare>[^\s;|&'"$`@{}()#<>,]+))(?=[ \t\r\n;|&]|\Z)"""
)
POWERSHELL_UNSUPPORTED = re.compile(r"[%^!\x00\u2018-\u201e]|[^\S \t\r\n]|\r(?!\n)")
LAUNCH_ARGUMENTS_ERROR = "cannot parse the orchestration launch arguments"
PARSE_HINT = 'Write the launch as a plain command or in an unquoted $() substitution.'
FILE_TOOL_HINT = ("write files with the file tool instead of a heredoc or Set-Content, "
                  "and run the orca command on its own")
NESTED_SHELL_ERROR = ("cannot parse the orchestration launch inside a nested shell; "
                      f"run orca orchestration directly without a nested shell; {FILE_TOOL_HINT}")
DYNAMIC_VERB_HINT = "write the literal orchestration verb instead of an expansion or substitution"
try:
    sys.dont_write_bytecode = True
    _surface_path = (
        SURFACE_SCRIPT if SURFACE_SCRIPT.is_file()
        else Path(__file__).resolve().parents[1] / "skills" / "odd-flow" / "scripts" / "surface.py"
    )
    _surface_spec = importlib.util.spec_from_file_location("odd_flow_surface", _surface_path)
    _surface_mod = importlib.util.module_from_spec(_surface_spec)
    _surface_spec.loader.exec_module(_surface_mod)
    AGENT_CONFIG = _surface_mod.AGENT_CONFIG
except Exception:
    # Fail closed if surface.py cannot be loaded so protected paths remain denied.
    AGENT_CONFIG = re.compile(r"")
PATCH_HEADER = re.compile(r"\*\*\* (Add|Delete|Update) File: (.+)", re.DOTALL)
# Match Rust str::trim, not Python's extra ASCII record separators.
PATCH_WHITESPACE = " \t\n\r\v\f\x85\xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000"
GIT_ENV_OVERRIDES = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")
GIT_OPERATION_FILES = ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD")
GIT_OPERATION_DIRS = ("rebase-merge", "rebase-apply")
CONFLICT_CHECK_BUDGET_SECONDS = 3.0
UNMERGED_RECORD_HEADER = re.compile(r"[0-7]+ [0-9a-fA-F]+ [123]\Z")


class LaunchError(ValueError):
    """A literal Orca launch could not be checked."""


class LaunchScan:
    # Shared by substitutions and their enclosing scan so hazards also apply
    # when the direct launch appears earlier or in a different segment.
    def __init__(self, *, mentions_orca_batch=False):
        self.nested_script = False
        self.literal_nonlaunches = 0
        self.mentions_orca_batch = mentions_orca_batch


def shell_word(raw):
    """Return the literal spelling and whether shell expansion may change it."""
    parts = []
    dynamic = False
    for part in WORD_PART.findall(raw):
        if part.startswith("$'"):
            inner = part[2:-1]
            dynamic |= any(char not in "'\\" for char in re.findall(r"\\([\s\S])", inner))
            parts.append(re.sub(r"\\(['\\])", r"\1", inner))
        elif part.startswith("'"):
            parts.append(part[1:-1])
        elif part.startswith('"'):
            inner = part[1:-1]
            dynamic |= any(m.lastgroup == "expansion" for m in DOUBLE_QUOTE_PART.finditer(inner))
            parts.append(re.sub(r'\\([$\`"\\\n])', lambda m: m[1].replace("\n", ""), inner))
        elif part.startswith("\\"):
            parts.append(part[1:].replace("\n", ""))
        else:
            dynamic |= any(char in part for char in "$`*?[{~")
            parts.append(part)
    return "".join(parts), dynamic


def launch(words, *, posix=False, start=0):
    normalize = (lambda word: word) if posix else str.casefold

    def operand(index):
        uncertain = False
        while index < len(words):
            word, dynamic = words[index]
            if word == "--" or not word.startswith("-") or dynamic:
                break
            key, equal, _ = normalize(word).partition("=")
            index += 1
            if key in VALUE_FLAGS | SPEC_FLAGS and not equal:
                if index < len(words) and not words[index][0].startswith("-"):
                    index += 1
            elif not equal and key != "--json":
                uncertain = True
        return index, uncertain

    orca = start < len(words) and (program_name(words[start][0]) == "orca" or words[start][1])
    scope_index = operand(start + 1)[0] if orca else -1
    for i in range(len(words) - 1):
        scope = words[i][0]
        if i == scope_index and normalize(scope) == "orchestration":
            index, uncertain = operand(i + 1)
            if index < len(words):
                verb, dynamic = words[index]
                if posix and i == start + 1 and dynamic:
                    raise LaunchError(DYNAMIC_VERB_HINT)
                if normalize(verb) in LAUNCHES:
                    return normalize(verb), words[i + 1:index] + words[index + 1:]
            for index in range(i + 1, len(words)):
                verb = normalize(words[index][0])
                if verb == "--":
                    break
                if verb in LAUNCHES:
                    if uncertain:
                        return verb, words[i + 1:index] + words[index + 1:]
                    raise LaunchError("do not put the bare verb task-create or worker-start in an argument")
        elif scope == "orchestration" and words[i + 1][0] in LAUNCHES:
            return words[i + 1][0], words[i + 2:]
    return None


def program_basename(word):
    return re.split(r"[/\\]", word)[-1].casefold()


def program_name(word):
    return program_basename(word).removesuffix(".exe").removesuffix(".cmd").removesuffix(".bat")


def normalize_powershell_dash(word):
    return "-" + word[1:] if word.startswith(POWERSHELL_UNICODE_DASHES) else word


def uncontinued_word(raw_word):
    """Drop unquoted line continuations without dequoting shell syntax."""
    if "\\\n" not in raw_word:
        return raw_word
    return WORD_PART.sub(lambda part: "" if part[0] == "\\\n" else part[0], raw_word)


def posix_prefix_end(raw_words, start=0):
    """Skip shell syntax prefixes, not assignments or executable wrappers."""
    while start < len(raw_words) and (word := uncontinued_word(raw_words[start])) in POSIX_PREFIXES:
        start += 1
        if word == "time":
            if start < len(raw_words) and uncontinued_word(raw_words[start]) == "-p":
                start += 1
            if start < len(raw_words) and uncontinued_word(raw_words[start]) == "--":
                start += 1
        elif word == "function":
            start += 1  # Skip the function name, not the body.
        elif (word == "coproc" and start + 1 < len(raw_words)
              and re.fullmatch(r"[a-zA-Z_]\w*", uncontinued_word(raw_words[start]))
              and uncontinued_word(raw_words[start + 1]) in {"{", "if", "while", "until", "for", "case"}):
            start += 1
    return start


def command_start(words, *, posix, raw_words=None):
    """Locate the invoked program and collect wrapper cwd and re-parsing effects."""
    start = 0
    changes_cwd = reparses = False
    shell_assignment, env_assignment = posix, False
    if posix and raw_words is None:
        raw_words = [word for word, _ in words]
    while start < len(words):
        if posix:
            start = posix_prefix_end(raw_words, start)
            if start >= len(words):
                break
        word = words[start][0]
        # A shell assignment needs a bare name and equals sign, but its value may be quoted.
        # env instead interprets the dequoted arguments it receives.
        if ((shell_assignment and re.match(r"[a-zA-Z_]\w*=", raw_words[start]))
                or (env_assignment and re.match(r"[a-zA-Z_]\w*=", word))):
            start += 1
            continue
        wrapper = program_name(word)
        if wrapper not in COMMAND_WRAPPERS:
            break
        start += 1
        while start < len(words) and words[start][0].startswith("-"):
            option = words[start][0]
            start += 1
            if option == "--":
                break
            takes_value = WRAPPER_VALUE_OPTIONS.get(wrapper, ())
            if option.startswith("--"):
                option, attached, _ = option.partition("=")
            else:
                # The first value-taking flag owns the rest of a short bundle.
                for i, flag in enumerate(option[1:], 2):
                    if "-" + flag in takes_value:
                        option, attached = "-" + flag, option[i:]
                        break
                else:
                    continue
            if wrapper == "env":
                changes_cwd |= option in {"-C", "--chdir"}
                reparses |= option in {"-S", "--split-string"}
            if option in takes_value and not attached:
                start += 1
        if wrapper == "timeout":
            start += 1  # Skip the duration before unwrapping the command.
        shell_assignment, env_assignment = False, wrapper == "env"
    return start, changes_cwd, reparses


def mentions_orchestration(raw, words):
    return bool(ORCHESTRATION_ARG.search(raw)) or any(ORCHESTRATION_ARG.search(word) for word, _ in words)


def command_locations(words, *, posix, raw_words):
    location = command_start(words, posix=posix, raw_words=raw_words)
    yield location
    if posix and raw_words != (dequoted := [word for word, _ in words]):
        # Keep the conservative scan of dequoted prefixes as a denial backstop.
        conservative = command_start(words, posix=True, raw_words=dequoted)
        if conservative != location:
            yield conservative


def command_launch(words, raw, directory_changed, scan, *, posix=False,
                   stdin_script=False, pipeline_mentions_orchestration=False, scope_positions=(), raw_words=None):
    """Classify a literal command without evaluating shell input."""

    def classify(where, state, scopes):
        return resolved_command_launch(
            words, raw, directory_changed, state, where, posix=posix, stdin_script=stdin_script,
            pipeline_mentions_orchestration=pipeline_mentions_orchestration, scope_positions=scopes,
        )

    locations = command_locations(words, posix=posix, raw_words=raw_words)
    current, changed = classify(next(locations), scan, scope_positions)
    for conservative in locations:
        # Do not use speculative commands to account for non-launches.
        hazards = LaunchScan(mentions_orca_batch=scan.mentions_orca_batch)
        alternate, alternate_changed = classify(conservative, hazards, ())
        scan.nested_script |= hazards.nested_script
        if alternate and (not current or alternate[2]):
            current = alternate
        changed |= alternate_changed
    return current, changed


def resolved_command_launch(words, raw, directory_changed, scan, location, *,
                            posix, stdin_script, pipeline_mentions_orchestration, scope_positions):
    start, wrapper_cwd, reparses = location
    program = program_name(words[start][0]) if start < len(words) else ""
    windows_git_bash = posix and sys.platform == "win32" and not (CODEX or ANTIGRAVITY)
    if windows_git_bash and start < len(words):
        executable, dynamic = words[start]
        # A nested shell can receive the batch name and its metacharacters as arguments.
        wrapped = (scan.mentions_orca_batch and program in NESTED_SHELLS
                   and any(char in word for word, _ in words[start + 1:] for char in CMD_METACHARACTERS))
        if (program_basename(executable) in ORCA_BATCH_PROGRAMS or (dynamic and scan.mentions_orca_batch)
                or wrapped):
            if any(char in raw for char in CMD_METACHARACTERS):
                raise LaunchError('invoke orca directly instead of orca.cmd or orca.bat, or '
                                  'run the launch without cmd.exe metacharacters (^ % ! " & | < > or newlines)')
    nested_script = (reparses or program in EVAL_COMMANDS
                     or (start < len(words) and words[start][0] == ".")
                     or (posix and start < len(words) and words[start][0] == "source"))
    nested_launch = False
    if program in NESTED_SHELLS:
        args = [word for word, _ in words[start + 1:]]
        command_line = " ".join(args)
        nested_script |= stdin_script
        if program in POSIX_SHELLS:
            options = iter(words[start + 1:])
            for arg, dynamic in options:
                if dynamic:
                    nested_script = True
                    break
                if arg == "--":
                    nested_script |= next(options, None) is not None
                    break
                if arg in {"-", "+"} or not arg.startswith(("-", "+")):
                    nested_script = True
                    break
                if arg.startswith("--"):
                    if program == "bash" and arg.partition("=")[0] in {"--rcfile", "--init-file"}:
                        nested_script = True
                        break
                    continue
                for index, flag in enumerate(arg[1:], 2):
                    if flag == "o" or (program == "bash" and flag == "O"):
                        # An attached option name must not consume the script operand.
                        if program in {"zsh", "ksh", "dash", "sh"} and index < len(arg):
                            break
                        opt_value = next(options, None)
                        if opt_value and opt_value[1]:
                            nested_script = True
                            break
                    if arg[0] == "-" and flag == "c":
                        nested_script = True
                        break
                if nested_script:
                    break
        elif program in POWERSHELLS:
            options = iter(args)
            for arg in options:
                option = normalize_powershell_dash(arg).casefold()
                if (POWERSHELL_COMMAND_OPTION.fullmatch(option) or POWERSHELL_FILE_OPTION.fullmatch(option)
                        or not option.startswith("-")):
                    nested_script = True
                    break
                if option in POWERSHELL_VALUE_OPTIONS:
                    next(options, None)
        else:
            nested_script |= any(arg.casefold() in SHELL_COMMAND_OPTIONS for arg in args)
        nested_launch = bool(ORCHESTRATION_ARG.search(command_line) and NESTED_LAUNCH_ARG.search(command_line))
    if nested_script:
        scan.nested_script = True
        nested_launch |= pipeline_mentions_orchestration or mentions_orchestration(raw, words)
    current = None if nested_launch else launch(words, posix=posix, start=start)
    if (windows_git_bash and len(words) > start + 2 and (program == "orca" or words[start][1])
            and words[start + 1][0] == "orchestration"):
        verb = words[start + 2][0]
        if any(char in verb for char in "^%!") or (
                verb in LAUNCHES and any(char in raw for char in "^%!")):
            raise LaunchError("Windows Git Bash may reinterpret ^, %, or ! through cmd.exe; "
                              "run the launch without those characters")
    if nested_launch or ((current or RAW_LAUNCH.search(raw)) and any(
        words[i][0] == "orchestration" and program_name(words[i - 1][0]) in NESTED_SHELLS
        for i in range(1, len(words))
    )):
        raise LaunchError(NESTED_SHELL_ERROR)
    if (not current and program == "orca" and len(words) > start + 2
            and (not posix or start + 1 in scope_positions)):
        (_, executable_dynamic), (scope, scope_dynamic), (verb, verb_dynamic) = words[start:start + 3]
        if not posix:
            scope, verb = scope.casefold(), verb.casefold()
        if (not (executable_dynamic or scope_dynamic or verb_dynamic) and scope == "orchestration"
                and verb and verb not in LAUNCHES):
            scan.literal_nonlaunches += 1
    directory_changed |= program in DIRECTORY_CHANGES
    if not posix and start < len(words):
        directory_changed |= words[start][0].casefold() in {"cd..", "cd\\"}
    return ((*current, directory_changed or wrapper_cwd) if current else None), directory_changed


def backtick_launches(command, pos, directory_changed, scan, *, quoted=False):
    """Check a legacy substitution and return the offset after its closing backtick."""
    body = BACKTICK_BODY.match(command, pos)
    if body is None:
        return None
    # The outer shell removes only escapes special to backtick substitution.
    escapes = r'\\([$`"\\\n])' if quoted else r'\\([$`\\\n])'
    inner = re.sub(escapes, lambda m: m[1].replace("\n", ""), body[1])
    for current in bash_launches(inner, directory_changed=directory_changed, scan=scan):
        if quoted:
            # Quoted legacy launch substitutions are not a supported literal form.
            raise LaunchError("cannot parse the orchestration launch inside double-quoted backticks")
        yield current
    return body.end()


def launch_word(command, pos, directory_changed, scan):
    """Read one shell word and yield launches inside its substitutions."""
    parts = []
    # Keep the substitution dynamic without letting a following quote form $'...'.
    substitution_part = '"$"'
    while fragment := WORD_FRAGMENT.match(command, pos):
        pos = fragment.end()
        if fragment[0] == "$(":
            pos = yield from bash_launches(command, pos, substitution=True,
                                           directory_changed=directory_changed, scan=scan)
            parts.append(substitution_part)
            continue
        if fragment[0] == "`":
            end = yield from backtick_launches(command, pos, directory_changed, scan)
            if end is None:
                return None, pos
            pos = end
            parts.append(substitution_part)
            continue
        if fragment[0] != '"':
            parts.append(fragment[0])
            continue
        parts.append('"')
        while quoted := QUOTED_FRAGMENT.match(command, pos):
            pos = quoted.end()
            if quoted[0] == "$(":
                pos = yield from bash_launches(command, pos, substitution=True,
                                               directory_changed=directory_changed, scan=scan)
                parts.append("$")  # Keep the resulting word dynamic without evaluating it.
            elif quoted[0] == "`":
                end = yield from backtick_launches(command, pos, directory_changed, scan, quoted=True)
                if end is None:
                    return None, pos
                pos = end
                parts.append("$")
            else:
                parts.append(quoted[0])
                if quoted[0] == '"':
                    break
        else:
            return None, pos
    return shell_word("".join(parts)), pos


def bash_launches(command, pos=0, *, scan, substitution=False, directory_changed=False):
    """Yield direct launches, including each command in a parallel batch."""
    words = []
    raw_words = []
    scope_positions = set()
    depth = int(substitution)
    redirected = False
    seen_redirection = False
    stdin_redirect = stdin_pipe = False
    pipe_orchestration = False
    cases = []
    start = pos

    def has_launch():
        return any(launch(words, posix=True, start=location[0])
                   for location in command_locations(words, posix=True, raw_words=raw_words))

    def append_word(word, raw_word):
        # Only a scope spelt contiguously can account for a counted occurrence.
        if word[0] == "orchestration" and "orchestration" in raw_word:
            scope_positions.add(len(words))
        words.append(word)
        raw_words.append(raw_word)

    while pos < len(command):
        token = SHELL_TOKEN.match(command, pos)
        if token is None:
            if has_launch() or substitution:
                raise LaunchError("cannot parse the orchestration launch arguments")
            # An unrelated malformed shell command is for Bash to handle.
            return
        pos = token.end()
        kind, value = token.lastgroup, token[0]
        # Pattern delimiters are not subshell parentheses or pipelines.
        if cases and cases[-1] == "pattern_word":
            if kind == "operator" and value == "|":
                cases[-1] = "pattern_alt"
                continue
            if kind == "operator" and value == ")":
                cases[-1] = "body"
                start = pos
                seen_redirection = False
                continue
            if kind in {"word", "operator", "redirect"}:
                # An alternative is one word; recover the command on invalid syntax.
                cases.pop()
                saved_word, saved_raw_word, start = pattern_word
                append_word(saved_word, saved_raw_word)
        if kind == "redirect":
            if cases and cases[-1] in {"subject", "in", "pattern", "pattern_alt"}:
                if cases.pop() in {"subject", "in"} and substitution:
                    raise LaunchError("cannot parse the orchestration launch after a redirection in a case header")
            redirected = True
            seen_redirection = True
            stdin_redirect |= value.startswith(("<", "0<"))
        elif kind == "word":
            word, pos = yield from launch_word(command, token.start(), directory_changed, scan)
            if word is None:
                if has_launch() or substitution:
                    raise LaunchError("cannot parse the orchestration launch arguments")
                return
            raw_word = command[token.start():pos]
            keyword = uncontinued_word(raw_word)
            if not redirected and cases and cases[-1] == "in" and keyword != "in":
                # An invalid case header must not consume later commands.
                cases.pop()
            if redirected:
                redirected = False
            elif cases and cases[-1] == "subject":
                cases[-1] = "in"
            elif cases and cases[-1] == "in":
                cases[-1] = "pattern"
                words = []
                raw_words.clear()
                scope_positions.clear()
                seen_redirection = False
            elif (keyword == "esac" and not words and not seen_redirection
                  and cases and cases[-1] in {"pattern", "body"}):
                cases.pop()
            elif cases and cases[-1] in {"pattern", "pattern_alt"}:
                cases[-1] = "pattern_word"
                pattern_word = word, raw_word, token.start()
            else:
                if keyword == "case" and not seen_redirection:
                    prefixes = [uncontinued_word(w) for w in raw_words]
                    if all(w in POSIX_PREFIXES for w in prefixes):
                        cases.append("subject")
                    elif substitution:
                        end = 0
                        time_with_options = False
                        while end < len(prefixes) and (prefix := prefixes[end]) in POSIX_PREFIXES:
                            end += 1
                            if prefix == "time":
                                while end < len(prefixes) and prefixes[end].startswith("-"):
                                    time_with_options = True
                                    end += 1
                            elif (prefix == "coproc" and end == len(prefixes) - 1
                                  and re.fullmatch(r"[a-zA-Z_]\w*", prefixes[end])):
                                raise LaunchError("cannot parse the orchestration launch inside a named coproc case substitution")
                        if end == len(prefixes) and time_with_options:
                            raise LaunchError("cannot parse the orchestration launch inside a time case substitution with options")
                append_word(word, raw_word)
        elif kind == "operator":
            if cases and cases[-1] in {"subject", "in"} and value != "\n":
                cases.pop()
            if cases and cases[-1] in {"pattern", "pattern_alt"}:
                if value == "(":
                    cases[-1] = "pattern_alt"
                    continue
                if value == "\n":
                    continue
                cases.pop()
            if value == "\n" and stdin_pipe and not words and not stdin_redirect:
                continue  # A newline after a pipe continues the pipeline.
            segment = command[start:token.start()]
            current, directory_changed = command_launch(
                words, segment, directory_changed, scan,
                posix=True, stdin_script=stdin_redirect or stdin_pipe,
                pipeline_mentions_orchestration=pipe_orchestration, scope_positions=scope_positions,
                raw_words=raw_words,
            )
            if current:
                if redirected:
                    raise LaunchError("cannot parse the orchestration launch redirection")
                yield current
            # An output process substitution, >( ), feeds its commands like a pipe.
            stdin_pipe = value in {"|", "|&"} or (
                value == "(" and redirected and command[token.start() - 1] == ">")
            pipe_orchestration = bool(stdin_pipe and (pipe_orchestration or mentions_orchestration(segment, words)))
            words = []
            raw_words.clear()
            scope_positions.clear()
            start = pos
            redirected = False
            seen_redirection = False
            stdin_redirect = False
            if cases and value in {";;", ";&", ";;&"}:
                cases[-1] = "pattern"
            if substitution:
                if value == "(":
                    depth += 1
                elif value == ")":
                    depth -= 1
                    if depth == 0:
                        return pos
    if substitution:
        raise LaunchError("cannot parse the orchestration launch substitution")
    current, _ = command_launch(
        words, command[start:], directory_changed, scan, posix=True, stdin_script=stdin_redirect or stdin_pipe,
        pipeline_mentions_orchestration=pipe_orchestration, scope_positions=scope_positions, raw_words=raw_words,
    )
    if current:
        if redirected:
            raise LaunchError("cannot parse the orchestration launch redirection")
        yield current


class PowerShellParseError(LaunchError):
    """The strict reader could not tokenize the command."""


def powershell_parse_denial(command):
    """Allow only non-launch wording when the strict reader cannot tokenize it."""
    carriers = NESTED_SHELLS | {
        "invoke-command", "start-job", "start-threadjob", "start-process", "start", "saps",
        "set-alias", "new-alias", "sal", "nal", "invokescript",
    }
    if (carriers.intersection(re.findall(r"[\w-]+", command.casefold()))
            or re.search(r"\[scriptblock\]|scriptblock\]::create\b|\.invoke\(|"
                         r"(?:^|[;\r\n|&])[ \t]*(?:&|\.(?=\s|['\"]))|{",
                         command, re.IGNORECASE)):
        return ("run the orca orchestration command on its own line "
                "without a nested shell, alias, script block or Invoke-Expression")
    if any(verb in command.casefold() for verb in LAUNCHES):
        return "keep launch verbs out of the line, or run the launch as its own plain command with the spec path inline"
    plain = ("put the orca orchestration command on its own line with literal arguments and the spec path inline; "
             f"{FILE_TOOL_HINT}")

    # Accept only whole literal tokens, so PowerShell cannot build a command name or verb
    # from escapes, glued quotes, operators or expressions that the checks below cannot see.
    # Like the strict reader, refuse % (which also covers a quoted --% stop-parsing token) and ^,
    # which cmd.exe expands when orca resolves to orca.cmd.
    if "`" in command or POWERSHELL_UNSUPPORTED.search(command):
        return plain
    name = r"(?!_(?![A-Za-z0-9_]))[A-Za-z_][A-Za-z0-9_]*"
    token = rf"""[A-Za-z0-9_.:/\\=-]+|'(?:[^'"\u2018-\u201e]|'')*'|"[^"$\u2018-\u201e]*"|\$(?:[Ee][Nn][Vv]:)?{name}"""
    items = re.compile(
        rf"[ \t]+|(?P<separator>\r?\n|[;|])|(?P<merge>2>&1)|(?P<redirect>>>|[2*]?>)|"
        rf"(?P<token>{token})(?=[ \t\r\n;|]|\Z)"
    )
    statements = [[]]
    pos = 0
    while pos < len(command):
        item = items.match(command, pos)
        if item is None:
            return plain
        pos = item.end()
        if item.lastgroup == "separator":
            statements.append([])
        elif item.lastgroup:
            # As in the strict reader: native binding can drop an empty quoted argument, and
            # Windows PowerShell 5.1 merges the next ones into a spaced value that ends in \.
            value = item[0][1:-1]
            if item[0][0] in "'\"" and (not value or value.endswith("\\") and any(c.isspace() for c in value)):
                return plain
            statements[-1].append(item)
    orca_word = re.compile(r"\borca\b", re.IGNORECASE)
    scope_word = re.compile(r"\borchestration\b", re.IGNORECASE)
    literal_word = re.compile(r"""[a-zA-Z0-9_.:/\\=-]+|'[^'"$`(){}@\[\],;|&<>\u2013-\u2015\u2018-\u201e]*'""")
    piece = re.compile(r"""'[^']*'(?=\s|$)|\S+""")
    for statement in filter(None, statements):
        words = [item[0] for item in statement]
        kinds = "".join(item.lastgroup[0] for item in statement)
        assignment = kinds == "ttt" and words[1] == "=" and re.fullmatch(rf"\${name}", words[0])
        # The argument passing mode changes which quoted arguments reach a native program.
        if assignment and words[0].casefold() == "$psnativecommandargumentpassing":
            return plain
        command_word = re.fullmatch(r"[A-Za-z0-9_:/\\=-][A-Za-z0-9_.:/\\=-]*", words[0])
        if not (assignment or command_word and re.fullmatch(r"t(?:t|rt|m)*", kinds)):
            return plain
        # A $name or double-quoted token can carry the orca scope or verb, so everything up to
        # the verb must be literal (None marks a token that is not). Multi-word quoted text
        # naming orca is left to the scope check below.
        values = [None if item[0].startswith(("$", '"')) else item[0].strip("'").casefold()
                  for item in statement if item.lastgroup == "token"]
        if any(orca_word.search(item[0]) for item in statement
               if not (item[0][0] in "'\"" and re.search(r"\s", item[0]))):
            end = len(values)
            if "orchestration" in values:
                scope = end = values.index("orchestration") + 1
                if values[scope - 4:scope - 1] != ["orca", "skills", "get"]:
                    need_value = False
                    for end, value in enumerate(values[scope:], scope + 1):
                        if value is None or not (need_value or value.startswith("-")):
                            break
                        key, equal, _ = value.partition("=")
                        need_value = not need_value and key in VALUE_FLAGS and not equal
            if None in values[:end]:
                return plain

    if not orca_word.search(command):
        # An alias or function can stand in for orca, so the words after orchestration must be literal.
        for statement in statements:
            words = [item[0] for item in statement if item.lastgroup == "token"]
            for index, word in enumerate(words):
                for occurrence in scope_word.finditer(word):
                    if word[0] in "'\"" and word[1:-1].casefold() != "orchestration":
                        tail = piece.findall(word[occurrence.end():-1])
                    else:
                        tail = words[index + 1:]
                    if not all(literal_word.fullmatch(token) for token in tail):
                        return plain
        return None

    boundaries = re.compile(r"""'(?:[^']|'')*'|"(?:[^"`]|`[\s\S]|"")*"|`[\s\S]|[;\r\n|&]""")
    skill_lookup = re.compile(
        r"(?:^|[ \t;\r\n|&])(?:orca|'orca')[ \t]+(?:skills|'skills')[ \t]+(?:get|'get')[ \t]+$",
        re.IGNORECASE,
    )
    verb_word = re.compile(r"[a-z][a-z0-9-]*", re.IGNORECASE | re.ASCII)

    def has_literal_verb(tail):
        if not tail or not tail[0].isspace():
            return False
        need_value = False
        for token in piece.findall(tail):
            if not literal_word.fullmatch(token):
                return False
            word = token.strip("'").casefold()
            if need_value:
                need_value = False
            elif not word.startswith("-"):
                return bool(verb_word.fullmatch(word))
            else:
                key, equal, _ = word.partition("=")
                if key in VALUE_FLAGS:
                    need_value = not equal
                elif key != "--json":
                    return False
        return False

    # Keep separators inside quotes from ending a statement.
    separators = []
    quotes = []
    for boundary in boundaries.finditer(command):
        if boundary[0][0] in "'\"":
            quotes.append(boundary)
        elif not boundary[0].startswith("`"):
            separators.append(boundary.start())
    for occurrence in scope_word.finditer(command):
        start, end = occurrence.span()
        quote = next((match for match in quotes if match.start() < start < match.end()), None)
        if quote is None:
            statement_end = next((pos for pos in separators if pos >= end), len(command))
            tail = command[end:statement_end]
            before, after = command[:start], command[end:end + 1]
        else:
            tail = command[end:quote.end() - 1]
            before = (command[:quote.start()] if quote[0] == f"'{occurrence[0]}'" else "")
            after = command[quote.end():quote.end() + 1]
        if skill_lookup.search(before) and (not after or after in " \t\r\n;|&><"):
            continue
        if not has_literal_verb(tail):
            return plain
    return None


def powershell_launches(command, *, scan):
    """Read the literal PowerShell subset before checking any launch in the command."""
    error = LAUNCH_ARGUMENTS_ERROR
    if unsupported := POWERSHELL_UNSUPPORTED.search(command):
        if unsupported[0] == "!":
            raise LaunchError(f"{error}: run the launch without ! to avoid cmd.exe delayed expansion")
        raise PowerShellParseError(error)
    launches = []
    words = []
    pos = 0
    start = 0
    directory_changed = False
    stdin_script = False
    pipe_orchestration = False
    while pos < len(command):
        token = POWERSHELL_TOKEN.match(command, pos)
        if token is None:
            raise PowerShellParseError(error)
        pos = token.end()
        kind, raw = token.lastgroup, token[0]
        if kind == "space":
            continue
        if kind == "separator":
            if raw.endswith("\n") and stdin_script and not words:
                continue
            segment = command[start:token.start()]
            current, directory_changed = command_launch(
                words, segment, directory_changed, scan, stdin_script=stdin_script,
                pipeline_mentions_orchestration=pipe_orchestration,
            )
            if current:
                launches.append(current)
            stdin_script = raw == "|"
            pipe_orchestration = bool(stdin_script and (pipe_orchestration or mentions_orchestration(segment, words)))
            words = []
            start = pos
            continue
        value = raw if kind == "bare" else raw[1:-1]
        if kind == "single":
            value = value.replace("''", "'")
        # Native binding honors even a quoted stop-parsing token.
        if value == "--%" or (kind == "bare" and value.startswith("~")):
            raise PowerShellParseError(error)
        if kind == "bare" and "." in value:
            option = normalize_powershell_dash(value)
            if option.startswith("-") and not value.startswith("--"):
                program, _, _ = command_start(words, posix=False)
                if (program >= len(words) or program_name(words[program][0]) not in POWERSHELLS
                        or not POWERSHELL_FILE_OPTION.fullmatch(option)):
                    raise LaunchError(f"{error}: quote dotted arguments that start with a dash")
        if value.endswith("\\") and any(char.isspace() for char in value):
            raise PowerShellParseError(error)
        words.append((value, False))
    current, _ = command_launch(
        words, command[start:], directory_changed, scan, stdin_script=stdin_script,
        pipeline_mentions_orchestration=pipe_orchestration,
    )
    if current:
        launches.append(current)
    return launches


def launch_spec(verb, args):
    """Find the spec-or-task option, or return None for a help request."""
    selected = None
    has_retry_of = False
    retry_empty = False
    i = 0
    while i < len(args):
        word, dynamic = args[i]
        key, equal, value = word.partition("=")
        i += 1
        if key == "--":
            break
        if word in {"--help", "-h"}:
            return None
        if key not in SPEC_FLAGS | VALUE_FLAGS:
            continue
        if not equal:
            if i == len(args) or args[i][0].startswith("--"):
                raise LaunchError(f"cannot parse {verb} arguments: {key} needs a value")
            value, dynamic = args[i]
            i += 1
        if key == "--retry-of":
            has_retry_of = True
            retry_empty |= not value
        if key in SPEC_FLAGS:
            if selected is not None or not value:
                raise LaunchError(f"cannot parse {verb} arguments: expected exactly one non-empty spec or task option")
            selected = key, value, dynamic
    if has_retry_of:
        if verb != "worker-start":
            raise LaunchError(f"cannot parse {verb} arguments: --retry-of is only valid on worker-start")
        if selected is None:
            raise LaunchError(
                f"cannot parse {verb} arguments: --retry-of requires --task; add --task <task_id> naming the failed Task"
            )
        if selected[0] != "--task":
            raise LaunchError(f"cannot parse {verb} arguments: --retry-of cannot be combined with {selected[0]}")
        if retry_empty:
            raise LaunchError(f"cannot parse {verb} arguments: --retry-of needs a non-empty value")
    if selected is None or (selected[0] == "--task" and verb != "worker-start"):
        raise LaunchError(f"cannot parse {verb} arguments: expected a spec file or inline spec")
    return selected


def load_surface():
    sys.dont_write_bytecode = True
    module_spec = importlib.util.spec_from_file_location("odd_flow_surface", SURFACE_SCRIPT)
    module = importlib.util.module_from_spec(module_spec)
    module_spec.loader.exec_module(module)
    return module


def load_prompt_hook():
    # The hook runs with -I, so the scripts directory is not on sys.path.
    sys.dont_write_bytecode = True
    script = Path(__file__).with_name("prompt-submit.py")
    spec = importlib.util.spec_from_file_location("odd_flow_prompt_submit", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def stripped_git_env():
    return {key: value for key, value in os.environ.items() if key not in GIT_ENV_OVERRIDES}


def run_git(args, *, cwd, env, timeout):
    import subprocess

    return subprocess.run(
        ["git", "-C", str(cwd), "-c", "core.fsmonitor=false", *args],
        env=env, capture_output=True, timeout=timeout, check=False,
    )


def workspace_root(cwd, workspace_paths=()):
    git = run_git(["rev-parse", "--show-toplevel"], cwd=cwd, env=stripped_git_env(), timeout=2)
    if git.returncode == 0:
        toplevel = git.stdout.decode("utf-8").rstrip("\r\n")
        if toplevel:
            return Path(toplevel).resolve()
    if workspace_paths:
        resolved_cwd = cwd.resolve()
        roots = [Path(path).resolve() for path in workspace_paths]
        return next((root for root in roots if workspace_spelling(resolved_cwd, root).is_relative_to(root)), roots[0])
    fallback = None if CODEX or ANTIGRAVITY else os.environ.get("CLAUDE_PROJECT_DIR")
    return Path(fallback or cwd).resolve()


def env_workspace_root(cwd):
    """Return the Git top level from inherited GIT_* overrides when any is non-empty, else None."""
    if not any(os.environ.get(key) for key in GIT_ENV_OVERRIDES):
        return None
    git = run_git(["rev-parse", "--show-toplevel"], cwd=cwd, env=None, timeout=2)
    if git.returncode == 0:
        toplevel = git.stdout.decode("utf-8").rstrip("\r\n")
        if toplevel:
            return Path(toplevel).resolve()
    return None


def workspace_spelling(target, root):
    """Use the root's spelling for filesystem aliases, such as case on macOS."""
    depth = len(root.parts)
    if len(target.parts) >= depth and not target.is_relative_to(root):
        prefix = Path(*target.parts[:depth])
        try:
            if prefix.samefile(root):
                return root.joinpath(*target.parts[depth:])
        except (FileNotFoundError, NotADirectoryError):
            pass
    return target


def path_decision(target, root, temp_roots):
    """Classify a resolved target; workspace rules take precedence over temp."""
    if target.is_relative_to(root):
        if target.parent == root / "odd" / "tasks" and target.name.endswith(".md"):
            return None
        return "deny"
    if any(target.is_relative_to(temp_root) for temp_root in temp_roots):
        return None
    return "ask"


def target_decision(path, root, temp_roots, env_root=None):
    """Classify a resolved path against the stripped root, adding any env_root denial."""
    if env_root is not None and path_decision(workspace_spelling(path, env_root), env_root, temp_roots) == "deny":
        return "deny"
    return path_decision(workspace_spelling(path, root), root, temp_roots)


def system_temp_roots():
    import tempfile

    return [
        Path(path).resolve()
        for path in (tempfile.gettempdir(), os.environ.get("TMPDIR"), "/tmp", "/private/tmp")
        if path
    ]


def external_edit_reason(target):
    return (
        f"Parent edit to {target!r} outside the workspace requires confirmation. "
        "The parent writes it only after the user named the file and confirmed the exact diff."
    )


def edit_location(payload):
    """Return the directory edit targets are relative to, and Antigravity's workspace folders."""
    workspaces = payload.get("workspacePaths") if ANTIGRAVITY else None
    workspaces = workspaces if isinstance(workspaces, list) else []
    return Path(payload.get("cwd") or (workspaces[0] if workspaces else os.getcwd())), workspaces


def edit_target(cwd, target):
    # Codex PathUri::join removes dot segments before filesystem lookup.
    return Path(os.path.normpath(cwd / target)) if CODEX else cwd / target


def edit_paths(absolute):
    """Return the resolved target, followed by the link entry when the target is a symlink."""
    paths = [absolute.resolve()]
    if absolute.is_symlink():
        # Deletes, moves and replacements can affect the link entry, not just its referent.
        paths.append(absolute.parent.resolve() / absolute.name)
    return paths


def lexical_spelling(path, root):
    """Respell the shallowest ancestor that is the root, leaving the links below it unresolved."""
    for ancestor in reversed(path.parents):
        try:
            if ancestor.samefile(root):
                return root / path.relative_to(ancestor)
        except (FileNotFoundError, NotADirectoryError):
            break
    return path


def agent_config_paths(absolute, root):
    """Return the normalized path as written, followed by the paths its links lead to."""
    # An agent reads its files through links, so the written path counts even when it resolves elsewhere.
    return [lexical_spelling(Path(os.path.normpath(absolute)), root), *edit_paths(absolute)]


def agent_config_name(path, root):
    """Return the root-relative name of an agent hook or settings file, or None for any other path."""
    path = workspace_spelling(path, root)
    if path.is_relative_to(root):
        name = path.relative_to(root).as_posix()
        if AGENT_CONFIG.search(name.casefold()):
            return name
    return None


def agent_config_key(path, root):
    return str(workspace_spelling(path, root)).casefold()


def named_agent_config(prompt, payload):
    """Return keys of the agent hook and settings files that a worker spec names as exact edit surfaces."""
    cwd, workspaces = edit_location(payload)
    root = workspace_root(cwd, workspaces)
    named = set()
    for entry in load_surface().check(prompt):
        if glob.has_magic(entry) or entry.endswith(("/", "\\")):
            continue
        paths = agent_config_paths(edit_target(root, entry), root)
        lexical, resolved = paths[:2]
        # The entry must be protected as written and resolve to a non-directory inside the worktree.
        if (agent_config_name(lexical, root) and not resolved.is_dir()
                and workspace_spelling(resolved, root).is_relative_to(root)):
            named.update(agent_config_key(path, root) for path in paths)
    return sorted(named)


def agent_config_reason(target):
    return (
        f"{target!r} is an agent hook or settings file. Workers may write it only when the main session "
        "names this exact file in the writer's ## Allowed edit surfaces because the person's request "
        "covers that change. Return the path with a reason; do not retry another way."
    )


def worker_edit_denial(targets, payload, granted):
    """Deny a worker edit of an agent hook or settings file whose key is not granted."""
    targets = [target for target in targets if isinstance(target, str) and target]
    try:
        cwd, workspaces = edit_location(payload)
        root = workspace_root(cwd, workspaces)
        env_root = env_workspace_root(cwd)
        roots = [root] if env_root is None or env_root == root else [root, env_root]
        for target in targets:
            for check_root in roots:
                for path in agent_config_paths(edit_target(cwd, target), check_root):
                    name = agent_config_name(path, check_root)
                    if name and agent_config_key(path, root) not in granted:
                        return agent_config_reason(name)
    except Exception:
        # Without verified paths, deny only a target spelled like a protected file.
        for target in targets:
            if AGENT_CONFIG.search(target.replace("\\", "/").casefold()):
                return agent_config_reason(target)
    return None


def parent_edit_reason(target, unavailable=False):
    delegate = "Full delegation sends workspace changes to a bounded writer."
    suffix = " (conflict check unavailable)" if unavailable else ""
    return f"Parent edit denied for {target!r}. {delegate}{suffix}"


def conflict_check_state(budget=CONFLICT_CHECK_BUDGET_SECONDS):
    return {
        "deadline": time.monotonic() + budget,
        "rev": {},
        "toplevels": {},
        "unmerged": {},
        "unavailable": False,
    }


def run_conflict_git(args, *, cwd, env, state):
    import subprocess

    remaining = state["deadline"] - time.monotonic()
    if remaining <= 0:
        state["unavailable"] = True
        return None
    try:
        return run_git(args, cwd=cwd, env=env, timeout=remaining)
    except (OSError, subprocess.TimeoutExpired):
        state["unavailable"] = True
        return None


def cached_toplevel_for(parent, toplevels, git_env):
    if git_env.get("GIT_CEILING_DIRECTORIES") or not parent.is_dir():
        return None
    try:
        parent_dev = parent.stat().st_dev
    except OSError:
        return None
    for toplevel in sorted(toplevels, key=lambda p: len(p.parts), reverse=True):
        if not parent.is_relative_to(toplevel):
            continue
        try:
            if toplevel.stat().st_dev != parent_dev:
                continue
        except OSError:
            continue
        cur = parent
        nested = False
        while cur != toplevel:
            if cur.name == ".git" or os.path.lexists(cur / ".git"):
                nested = True
                break
            cur = cur.parent
        if not nested:
            return toplevels[toplevel]
    return None


def parse_unmerged_paths(stdout, toplevel):
    raw = stdout.decode("utf-8")
    if not raw:
        return frozenset()
    if not raw.endswith("\0"):
        raise ValueError("unterminated ls-files output")
    pure_path = PureWindowsPath if os.name == "nt" else PurePosixPath
    paths = set()
    for record in raw[:-1].split("\0"):
        header, sep, relpath = record.partition("\t")
        if not sep or not relpath or not UNMERGED_RECORD_HEADER.fullmatch(header):
            raise ValueError("unexpected ls-files record")
        pure = pure_path(relpath)
        if relpath.startswith(("/", "\\")) or pure.is_absolute() or ".." in pure.parts:
            raise ValueError("unexpected ls-files path")
        paths.add(toplevel / relpath)
    return frozenset(paths)


def conflict_resolution_allowed(path, root=None, env_root=None, *, state=None):
    """Allow a parent edit only for an unmerged non-agent-config file of an active Git operation."""
    if state is None:
        state = conflict_check_state()
    state["unavailable"] = False
    try:
        normalized = Path(os.path.normpath(path if path.is_absolute() else os.path.abspath(path)))
        if path.is_symlink() or normalized.is_symlink():
            return False
        check_roots = [r for r in dict.fromkeys((root, env_root)) if r is not None]
        if any(
            agent_config_name(candidate, check_root)
            for check_root in check_roots
            for candidate in agent_config_paths(path, check_root)
        ):
            return False
        resolved = path.resolve()
        if resolved.is_dir():
            return False
        git_env = stripped_git_env()
        parent = resolved.parent
        if parent in state["rev"]:
            repo = state["rev"][parent]
            if repo is None:
                return False
            if repo is False:
                state["unavailable"] = True
                return False
        else:
            repo = cached_toplevel_for(parent, state["toplevels"], git_env)
            if repo is not None:
                state["rev"][parent] = repo
            else:
                rev = run_conflict_git(
                    ["rev-parse", "--show-toplevel", "--absolute-git-dir"],
                    cwd=parent, env=git_env, state=state,
                )
                if rev is None:
                    state["rev"][parent] = False
                    return False
                if rev.returncode != 0:
                    state["rev"][parent] = None
                    return False
                try:
                    lines = rev.stdout.decode("utf-8").splitlines()
                except UnicodeDecodeError:
                    state["rev"][parent] = False
                    state["unavailable"] = True
                    return False
                if len(lines) != 2 or not lines[0] or not lines[1]:
                    state["rev"][parent] = False
                    state["unavailable"] = True
                    return False
                toplevel = Path(lines[0]).resolve()
                git_dir = Path(lines[1])
                repo = (toplevel, git_dir)
                state["rev"][parent] = repo
                state["toplevels"][toplevel] = repo

        toplevel, git_dir = repo
        if toplevel not in check_roots and any(
            agent_config_name(candidate, toplevel) for candidate in agent_config_paths(path, toplevel)
        ):
            return False

        unmerged_entry = state["unmerged"].get(repo)
        if unmerged_entry is None:
            if not (
                any((git_dir / name).is_file() for name in GIT_OPERATION_FILES)
                or any((git_dir / name).is_dir() for name in GIT_OPERATION_DIRS)
            ):
                unmerged_entry = (False, frozenset(), False)
            else:
                ls = run_conflict_git(["ls-files", "-u", "-z"], cwd=toplevel, env=git_env, state=state)
                if ls is None or ls.returncode != 0:
                    unmerged_entry = (False, frozenset(), True)
                else:
                    try:
                        unmerged_entry = (True, parse_unmerged_paths(ls.stdout, toplevel), False)
                    except ValueError:
                        unmerged_entry = (False, frozenset(), True)
            state["unmerged"][repo] = unmerged_entry

        active, unmerged, unavailable = unmerged_entry
        if unavailable:
            state["unavailable"] = True
            return False
        if not active:
            return False
        lexical = lexical_spelling(normalized, toplevel)
        canonical = workspace_spelling(resolved, toplevel)
        return lexical == canonical and canonical in unmerged
    except Exception:
        return False


def parent_edit_decision(payload, field):
    agent_id = payload.get("agent_id")
    session_id = payload.get("session_id")
    prompt_hook = load_prompt_hook()
    if agent_id or prompt_hook.is_worker_session(session_id):
        tool_input = payload.get("tool_input")
        target = tool_input.get(field) if isinstance(tool_input, dict) else None
        # A native subagent shares its parent's session ID and gets no exception.
        granted = set() if agent_id else prompt_hook.worker_surfaces(session_id)
        reason = worker_edit_denial([target], payload, granted)
        return ("deny" if reason else None), reason
    if prompt_hook.mode_state(session_id).get("mode") != "full-delegation":
        return None, None

    target = None
    delegate = "Full delegation sends workspace changes to a bounded writer."
    try:
        tool_input = payload.get("tool_input")
        target = tool_input.get(field) if isinstance(tool_input, dict) else None
        if not isinstance(target, str) or not target:
            return "deny", f"Missing or invalid {field}: {target!r}. {delegate}"
        cwd = Path(payload.get("cwd") or os.getcwd())
        target_path = edit_target(cwd, target)
        resolved = target_path.resolve()
        root = workspace_root(cwd)
        env_root = env_workspace_root(cwd)
        decision = target_decision(resolved, root, system_temp_roots(), env_root)
    except Exception:
        return "deny", f"Could not verify the edit target {target!r}. {delegate}"
    if decision == "deny":
        conflict_state = conflict_check_state()
        if conflict_resolution_allowed(target_path, root, env_root, state=conflict_state):
            return None, None
        return decision, parent_edit_reason(target, conflict_state["unavailable"])
    if decision == "ask":
        return decision, external_edit_reason(target)
    return None, None


def patch_targets(command):
    """Read the local Codex patch grammar for target classification, not application."""
    if not isinstance(command, str) or "\0" in command:
        raise ValueError("invalid patch command")
    lines = command.strip(PATCH_WHITESPACE).split("\n")
    if lines[0].removesuffix("\r") in {"<<EOF", "<<'EOF'", '<<"EOF"'} and lines[-1].endswith("EOF"):
        lines = lines[1:-1]
    if (
        len(lines) < 3
        or lines[0].strip(PATCH_WHITESPACE) != "*** Begin Patch"
        or lines[-1].strip(PATCH_WHITESPACE) != "*** End Patch"
    ):
        raise ValueError("missing patch boundaries or hunks")

    targets = []
    hunk = None
    moved = False
    chunk = None
    for raw in lines[1:-1]:
        line = raw.removesuffix("\r")
        tail = line.rstrip(PATCH_WHITESPACE)
        header = PATCH_HEADER.fullmatch(tail if hunk == "Update" else tail.lstrip(PATCH_WHITESPACE))
        if header:
            if hunk == "Update" and (chunk == "empty" or (chunk is None and not moved)):
                raise ValueError("empty update")
            hunk, target = header.groups()
            targets.append(target)
            moved, chunk = False, None
        elif hunk == "Add" and line.startswith("+"):
            continue
        elif hunk == "Update":
            if chunk is None and not moved and tail.startswith("*** Move to: "):
                targets.append(tail[len("*** Move to: "):])
                moved = True
            elif (tail == "@@" or tail.startswith("@@ ")) and chunk != "empty":
                chunk = "empty"
            elif tail == "*** End of File" and chunk == "body":
                chunk = "eof"
            elif chunk == "eof" and not tail:
                continue
            elif chunk != "eof" and (not line or line.startswith((" ", "+", "-"))):
                chunk = "body"
            else:
                raise ValueError("unrecognized update line")
        else:
            # An environment selector is not a host path and cannot be classified here.
            raise ValueError("unrecognized patch header or non-local environment")
    if hunk == "Update" and (chunk == "empty" or (chunk is None and not moved)):
        raise ValueError("empty update")
    return targets


def worker_patch_denial(payload, granted):
    try:
        targets = patch_targets(payload["tool_input"]["command"])
    except Exception:
        return "Could not verify the apply_patch targets against the agent hook and settings files."
    return worker_edit_denial(targets, payload, granted)


def codex_patch_denial(payload):
    delegate = "Full delegation sends workspace changes to a bounded writer."
    try:
        # The tagged runtime sets agent_id for ThreadSpawn children only.
        agent_id = payload.get("agent_id")
        native = isinstance(agent_id, str) and bool(agent_id)
        session_id = payload.get("session_id")
        prompt_hook = load_prompt_hook()
        if native or prompt_hook.is_worker_session(session_id):
            return worker_patch_denial(payload, set() if native else prompt_hook.worker_surfaces(session_id))
        mode = prompt_hook.mode_state(session_id).get("mode")
        if mode == "organic":
            return None
        if mode != "full-delegation":
            raise ValueError("unresolved mode")

        targets = patch_targets(payload["tool_input"]["command"])
        cwd = Path(payload["cwd"])
        if not cwd.is_absolute() or not cwd.is_dir():
            raise ValueError("missing local working directory")
        root = workspace_root(cwd)
        env_root = env_workspace_root(cwd)
        temp_roots = system_temp_roots()
        conflict_state = conflict_check_state()
        for target in targets:
            target_path = edit_target(cwd, target)
            for path in edit_paths(target_path):
                decision = target_decision(path, root, temp_roots, env_root)
                if decision == "deny":
                    if conflict_resolution_allowed(target_path, root, env_root, state=conflict_state):
                        continue
                    return parent_edit_reason(target, conflict_state["unavailable"])
                if decision == "ask":
                    return external_edit_reason(target)
    except Exception:
        return f"Could not verify the direct apply_patch targets or delegation mode. {delegate}"
    return None


def codex_spawn_prompt(tool_input):
    """Recover the role brief from native plaintext or v1 structured text."""
    if not isinstance(tool_input, dict):
        return None
    message = tool_input.get("message")
    if isinstance(message, str):
        return message
    items = tool_input.get("items")
    if isinstance(items, list):
        return "\n".join(
            item["text"] for item in items
            if isinstance(item, dict) and item.get("type") == "text"
            and isinstance(item.get("text"), str)
        )
    return None


def join_split_words(text):
    # Quotes, escapes and line continuations can split a word that the shell still joins, as in or\ca.
    return text.replace("\\\n", "").translate(SHELL_QUOTING)


def names_only_decoys(command):
    """Whether the line shows no launch verb, and no scope word or evaluator outside the decoys."""
    unmasked = command.casefold()
    masked = ORCHESTRATION_DECOY.sub("", command).casefold()
    unmasked_joined, masked_joined = (join_split_words(text) for text in (unmasked, masked))
    # A launch verb counts even inside a masked segment.
    return not any(verb in text for text in (unmasked, unmasked_joined) for verb in LAUNCHES) and not any(
        any(word in text for word in ("orchestration", "orca", *LAUNCHES))
        or EVAL_COMMANDS.intersection(re.findall(r"[\w-]+", text))
        for text in (masked, masked_joined)
    )


DESTRUCTIVE_GIT_SUBCOMMANDS = {
    "reset", "clean", "checkout", "switch", "restore", "rebase",
    "cherry-pick", "merge", "pull", "revert", "am", "update-ref",
}
GIT_BRANCH_DESTRUCTIVE_LONG = {"--delete", "--force", "--move"}
GIT_GLOBAL_VALUE_FLAGS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env"}
JS_PACKAGE_MANAGERS = {"npm", "pnpm", "yarn", "bun"}
JS_INSTALL_SUBCOMMANDS = {"install", "i", "add", "ci"}
ENV_EXEMPT_SUFFIXES = {"example", "sample", "template"}
SECRET_BASENAMES = {".netrc", ".npmrc", ".pypirc", "id_rsa", "id_ed25519"}
NON_READING_COMMANDS = {"echo", "printf"}
EXCLUDE_FLAGS = {"--exclude", "--exclude-dir", "--extend-exclude", "--force-exclude"}
OTHER_HOME_RE = re.compile(r"^/(?:users|home)/([^/]+)(?:/|$)", re.IGNORECASE)
OTHER_TILDE_RE = re.compile(r"^~([^/\\+-][^/\\]*)(?:/|$)")
PYTHON_PROGRAM_RE = re.compile(r"^(?:python(?:\d+(?:\.\d+)*)?|py)$", re.IGNORECASE)
PYTHON_VALUE_FLAGS = {"-W", "-X", "-c", "-m"}
NPX_VALUE_FLAGS = {"-p", "--package", "-c", "--call", "--cache", "--userconfig"}
RUNNER_VALUE_FLAGS = {
    "uv": {"--directory", "--project", "--python", "--with", "--with-editable", "--with-requirements", "--from", "-p"},
    "poetry": {"-C", "--directory", "--python"},
    "bundle": {"--gemfile"},
    "bundler": {"--gemfile"},
    "npm": {"--prefix", "-C", "--userconfig", "--cache", "--workspace", "-w"},
    "pnpm": {"--dir", "-C", "--filter"},
    "yarn": {"--cwd"},
    "bun": {"--cwd"},
}
TOOL_DIR_FLAGS = {
    "npm": {"--prefix", "-C"},
    "pnpm": {"--dir", "-C"},
    "yarn": {"--cwd"},
    "bun": {"--cwd"},
    "uv": {"--directory", "--project"},
    "poetry": {"-C", "--directory"},
    "composer": {"-d", "--working-dir"},
}
FORMATTER_VALUE_FLAGS = {
    "prettier": {
        "--config", "-c", "--ignore-path", "--plugin", "--parser", "--tab-width", "--print-width",
        "--trailing-comma", "--end-of-line", "--html-whitespace-sensitivity", "--prose-wrap",
        "--quote-props", "--arrow-parens", "--embedded-language-formatting", "--loglevel",
        "--stdin-filepath", "--config-precedence", "--cache-location", "--cache-strategy",
    },
    "eslint": {
        "-c", "--config", "--env", "--ext", "--global", "--parser", "--parser-options", "--plugin",
        "--rule", "--rulesdir", "--ignore-path", "--ignore-pattern", "--resolve-plugins-relative-to",
        "--report-unused-disable-directives-severity", "--max-warnings", "-f", "--format",
        "-o", "--output-file", "--cache-location", "--cache-strategy", "--stdin-filename", "--concurrency",
    },
    "black": {
        "-c", "--code", "-l", "--line-length", "-t", "--target-version", "--config",
        "--include", "--exclude", "--extend-exclude", "--force-exclude", "--stdin-filename",
        "-W", "--workers",
    },
    "ruff-format": {
        "--config", "--line-length", "--target-version", "--exclude", "--extend-exclude",
        "--stdin-filename", "--output-format", "--range",
    },
    "ruff-check": {
        "--config", "--select", "--extend-select", "--ignore", "--extend-ignore", "--exclude",
        "--extend-exclude", "--fixable", "--unfixable", "--output-format", "-o", "--output-file",
        "--target-version", "--stdin-filename", "--cache-dir", "--per-file-ignores",
        "--extend-per-file-ignores",
    },
    "gofmt": set(),
}


def writer_action_reason(what):
    return (
        f"writers do not run {what} on their own initiative. The spec grants it only by listing this exact "
        "command under ## Verification (a secret file: an exact entry under ## Allowed edit surfaces). "
        "Return the command with a reason; do not retry another way."
    )


def verification_commands(prompt):
    """Extract whitespace-normalized lines under ## Verification, including fenced, bulleted, or backticked lines."""
    if not isinstance(prompt, str):
        return []
    surface = load_surface()
    raw_lines = prompt.splitlines()
    fence = None
    fence_start = None
    in_fence = [False] * len(raw_lines)
    outside = list(raw_lines)
    for i, line in enumerate(raw_lines):
        match = surface.FENCE.match(line)
        if fence:
            outside[i] = ""
            if match and match[1].startswith(fence) and not match[2].strip():
                fence = None
                fence_start = None
            else:
                in_fence[i] = True
        elif match and (match[1][0] == "~" or "`" not in match[2]):
            fence = match[1]
            fence_start = i
            outside[i] = ""
    if fence is not None:
        for i in range(fence_start, len(raw_lines)):
            in_fence[i] = False

    commands = []
    in_section = False
    for i, line in enumerate(outside):
        if line.strip() == "## Verification" or surface.ATX_HEADING.match(line) or (
            line.strip() and i + 1 < len(outside) and surface.SETEXT_UNDERLINE.fullmatch(outside[i + 1])
        ):
            in_section = line.strip() == "## Verification"
            continue
        if not in_section:
            continue
        if in_fence[i]:
            entry = raw_lines[i]
        else:
            entry = re.sub(r"^[-*][ \t]+", "", line.lstrip()).strip()
            if len(entry) >= 2 and entry.startswith("`") and entry.endswith("`"):
                entry = entry[1:-1].strip()
        normalized = " ".join(entry.split())
        if normalized:
            commands.append(normalized)
    return sorted(set(commands))


def named_surface_files(prompt, payload):
    """Return keys of exact non-glob, non-directory entries under ## Allowed edit surfaces."""
    cwd, workspaces = edit_location(payload)
    root = workspace_root(cwd, workspaces)
    named = set()
    for entry in load_surface().check(prompt):
        if glob.has_magic(entry) or entry.endswith(("/", "\\")):
            continue
        paths = agent_config_paths(edit_target(root, entry), root)
        lexical, resolved = paths[:2]
        if (not resolved.is_dir()
                and workspace_spelling(lexical, root).is_relative_to(root)
                and workspace_spelling(resolved, root).is_relative_to(root)):
            named.update(agent_config_key(path, root) for path in paths)
    return sorted(named)


def worker_spec_grants(prompt, payload):
    """Snapshot Verification command grants and exact surface file grants from a writer's first prompt."""
    commands = []
    files = []
    try:
        commands = verification_commands(prompt)
    except Exception:
        pass
    try:
        files = named_surface_files(prompt, payload)
    except Exception:
        pass
    return {"commands": commands, "files": files}


def home_dir():
    home = os.environ.get("HOME") or os.environ.get("USERPROFILE")
    if home:
        return Path(home)
    try:
        return Path.home()
    except Exception:
        return None


def current_username():
    for var in ("USER", "LOGNAME", "USERNAME"):
        if value := os.environ.get(var):
            return value
    try:
        return getpass.getuser()
    except Exception:
        return None


def resolve_dir_token(target, dynamic, base_dir):
    """Resolve a literal directory token relative to base_dir, or return None when non-literal."""
    if dynamic or not target or target == "-":
        return None
    if target == "~" or target.startswith(("~/", "~\\")):
        home = home_dir()
        if home is None:
            return None
        rest = target[2:].lstrip("/\\")
        return Path(os.path.normpath(home / rest if rest else home))
    if Path(target).is_absolute():
        return Path(os.path.normpath(target))
    if base_dir is None:
        return None
    return Path(os.path.normpath(base_dir / target))


def update_directory_state(words, raw_words, current_dir, dir_stack, *, posix):
    start, _, _ = command_start(words, posix=posix, raw_words=raw_words)
    if start >= len(words):
        return current_dir
    prog = program_name(words[start][0])
    if prog not in DIRECTORY_CHANGES:
        return current_dir
    if prog in {"popd", "pop-location"}:
        return dir_stack.pop() if dir_stack else None
    target = None
    for word, dynamic in words[start + 1:]:
        if word == "--":
            continue
        if word.startswith("-") and word != "-":
            continue
        target = (word, dynamic)
        break
    if prog in {"pushd", "push-location"}:
        dir_stack.append(current_dir)
    if target is None:
        return home_dir()
    return resolve_dir_token(target[0], target[1], current_dir)


class WriterCommandParseError(ValueError):
    """A guarded writer shell command could not be parsed completely."""


def unsupported_char_error(ch):
    return WriterCommandParseError(
        f"the writer action guard cannot parse this command (unsupported character U+{ord(ch):04X}). "
        "Rewrite it without that character, or return it with a reason."
    )


def parse_fail(detail, *, strict):
    if strict:
        raise WriterCommandParseError(
            f"the writer action guard cannot parse this command ({detail}). "
            "Rewrite it cleanly, or return it with a reason."
        )
    return None


def scan_backtick_substitution(command, pos, current_dir, dir_stack, *, quoted, strict):
    """Scan a backtick command substitution starting after opening backtick; return new pos or None."""
    body = BACKTICK_BODY.match(command, pos)
    if body is None:
        return parse_fail("unclosed backtick substitution", strict=strict)
    escapes = r'\\([$`"\\\n])' if quoted else r"\\([$`\\\n])"
    inner = re.sub(escapes, lambda m: m[1].replace("\n", ""), body[1])
    yield from iter_posix_simple_commands(
        inner, 0, substitution=False, initial_dir=current_dir,
        initial_stack=list(dir_stack), strict=strict,
    )
    return body.end()


def read_posix_double_quoted(command, pos, current_dir, dir_stack, *, strict=False):
    """Read inside double quotes starting after opening '"'; return (parts, new_pos) or (None, pos)."""
    parts = ['"']
    while quoted := POSIX_QUOTED_FRAGMENT.match(command, pos):
        pos = quoted.end()
        frag = quoted[0]
        if frag == "$(":
            end = yield from iter_posix_simple_commands(
                command, pos, substitution=True, initial_dir=current_dir,
                initial_stack=list(dir_stack), strict=strict,
            )
            if end is None:
                return None, pos
            pos = end
            parts.append("$")
        elif frag in {"${", "$["}:
            end = yield from read_posix_expansion(
                command, pos, frag, current_dir, dir_stack, in_double_quote=True, strict=strict,
            )
            if end is None:
                return None, pos
            pos = end
            parts.append("$")
        elif frag == "`":
            end = yield from scan_backtick_substitution(
                command, pos, current_dir, dir_stack, quoted=True, strict=strict,
            )
            if end is None:
                return None, pos
            pos = end
            parts.append("$")
        else:
            parts.append(frag)
            if frag == '"':
                return parts, pos
    return None, pos


def read_posix_expansion(
    command, pos, opener, current_dir, dir_stack, *, in_double_quote=False, strict=False,
):
    """Scan ${...} or $[...] starting after opener; return end pos or None."""
    bracket_depth = 1 if opener == "$[" else 0
    while pos < len(command):
        ch = command[pos]
        if opener == "$[":
            if ch == "]":
                bracket_depth -= 1
                pos += 1
                if bracket_depth == 0:
                    return pos
                continue
            if ch == "[":
                bracket_depth += 1
                pos += 1
                continue
        elif ch == "}":
            return pos + 1

        if command.startswith("$(", pos):
            end = yield from iter_posix_simple_commands(
                command, pos + 2, substitution=True, initial_dir=current_dir,
                initial_stack=list(dir_stack), strict=strict,
            )
            if end is None:
                return None
            pos = end
            continue
        if command.startswith("${", pos) or command.startswith("$[", pos):
            nested = command[pos:pos + 2]
            # Inside $[ ], inner ${ } and $[ ] follow normal quoting; inside "${ }", keep double-quote context for ${ }.
            nested_dq = in_double_quote and opener == "${" and nested == "${"
            end = yield from read_posix_expansion(
                command, pos + 2, nested, current_dir, dir_stack,
                in_double_quote=nested_dq, strict=strict,
            )
            if end is None:
                return None
            pos = end
            continue
        if ch == "`":
            end = yield from scan_backtick_substitution(
                command, pos + 1, current_dir, dir_stack, quoted=in_double_quote, strict=strict,
            )
            if end is None:
                return None
            pos = end
            continue
        if ch == '"':
            if opener == "$[" and in_double_quote:
                return parse_fail("unsupported quote inside arithmetic expansion", strict=strict)
            qparts, pos = yield from read_posix_double_quoted(
                command, pos + 1, current_dir, dir_stack, strict=strict,
            )
            if qparts is None:
                return parse_fail("unclosed quote or substitution", strict=strict)
            continue
        if opener == "${":
            if command.startswith("$'", pos):
                if in_double_quote:
                    return parse_fail("ambiguous quote inside parameter expansion", strict=strict)
                match = ANSI_C_QUOTE_RE.match(command, pos)
                if match is None:
                    return parse_fail("unclosed quote or substitution", strict=strict)
                pos = match.end()
                continue
            if ch == "'":
                if in_double_quote:
                    return parse_fail("ambiguous quote inside parameter expansion", strict=strict)
                match = SINGLE_QUOTE_RE.match(command, pos)
                if match is None:
                    return parse_fail("unclosed quote or substitution", strict=strict)
                pos = match.end()
                continue
            if ch == "\\":
                if pos + 1 >= len(command):
                    return parse_fail("unclosed expansion", strict=strict)
                nxt = command[pos + 1]
                if in_double_quote:
                    if nxt in "{}":
                        return parse_fail("ambiguous escape inside parameter expansion", strict=strict)
                    pos += 2 if nxt in '$`"\\\n' else 1
                else:
                    pos += 2
                continue
            if ch == "{":
                return parse_fail("ambiguous brace inside parameter expansion", strict=strict)
        else:
            if command.startswith("$'", pos) or ch in "'#{}":
                return parse_fail("unsupported syntax inside arithmetic expansion", strict=strict)
            if ch == "\\":
                if pos + 1 < len(command) and command[pos + 1] == "\n":
                    pos += 2
                    continue
                return parse_fail("unsupported escape inside arithmetic expansion", strict=strict)
        if ch.isspace() and ch not in " \t\n":
            if strict:
                raise unsupported_char_error(ch)
            return None
        pos += 1
    return parse_fail("unclosed expansion", strict=strict)


def read_posix_word_and_subs(command, pos, current_dir, dir_stack, *, strict=False):
    """Read one POSIX shell word and yield simple commands inside its substitutions."""
    parts = []
    substitution_part = '"$"'
    while fragment := POSIX_WORD_FRAGMENT.match(command, pos):
        pos = fragment.end()
        frag = fragment[0]
        if frag == "$(":
            end = yield from iter_posix_simple_commands(
                command, pos, substitution=True, initial_dir=current_dir,
                initial_stack=list(dir_stack), strict=strict,
            )
            if end is None:
                return None, pos
            pos = end
            parts.append(substitution_part)
            continue
        if frag in {"${", "$["}:
            end = yield from read_posix_expansion(
                command, pos, frag, current_dir, dir_stack, in_double_quote=False, strict=strict,
            )
            if end is None:
                return None, pos
            pos = end
            parts.append(substitution_part)
            continue
        if frag == "`":
            end = yield from scan_backtick_substitution(
                command, pos, current_dir, dir_stack, quoted=False, strict=strict,
            )
            if end is None:
                return None, pos
            pos = end
            parts.append(substitution_part)
            continue
        if frag != '"':
            parts.append(frag)
            continue
        qparts, pos = yield from read_posix_double_quoted(
            command, pos, current_dir, dir_stack, strict=strict,
        )
        if qparts is None:
            return None, pos
        parts.extend(qparts)
    return shell_word("".join(parts)), pos


def parse_heredoc_delimiter(raw_word, word):
    """Return (delimiter, is_quoted) for a heredoc redirect target."""
    uncontinued = uncontinued_word(raw_word)
    return word[0], any(ch in uncontinued for ch in ("'", '"', "\\"))


def iter_heredoc_substitutions(body, current_dir, dir_stack, *, strict):
    """Yield simple commands inside $(...) and `...` in an unquoted heredoc body."""
    pos = 0
    while pos < len(body):
        ch = body[pos]
        if ch == "\\":
            pos += 2 if pos + 1 < len(body) and body[pos + 1] in "$`\\\n" else 1
            continue
        if body.startswith("$(", pos):
            end = yield from iter_posix_simple_commands(
                body, pos + 2, substitution=True, initial_dir=current_dir,
                initial_stack=list(dir_stack), strict=strict,
            )
            if end is None:
                return False
            pos = end
            continue
        if ch == "`":
            end = yield from scan_backtick_substitution(
                body, pos + 1, current_dir, dir_stack, quoted=False, strict=strict,
            )
            if end is None:
                return False
            pos = end
            continue
        pos += 1
    return True


def scan_shell_heredoc_body(body, strip_tabs, quoted, current_dir, dir_stack, *, strict):
    """Scan a shell-fed heredoc body as POSIX simple commands."""
    shell_body = "".join(line.lstrip("\t") for line in body.splitlines(keepends=True)) if strip_tabs else body
    if not quoted:
        shell_body = re.sub(r"\\([$`\\\n])", lambda m: m[1].replace("\n", ""), shell_body)
    yield from iter_posix_simple_commands(
        shell_body, 0, substitution=False, initial_dir=current_dir,
        initial_stack=list(dir_stack), strict=strict,
    )


def consume_heredocs(command, pos, heredocs, current_dir, dir_stack, *, strict, consumed=None):
    """Consume queued heredoc bodies starting after a newline; return new pos or None."""
    for delimiter, strip_tabs, quoted, shell_fed in heredocs:
        body_start = pos
        while True:
            if pos >= len(command):
                return parse_fail("unclosed heredoc", strict=strict)
            nl = command.find("\n", pos)
            line_end = len(command) if nl == -1 else nl
            line = command[pos:line_end]
            candidate = line.lstrip("\t") if strip_tabs else line
            next_pos = len(command) if nl == -1 else nl + 1
            if candidate == delimiter:
                body = command[body_start:pos]
                pos = next_pos
                if not quoted:
                    ok = yield from iter_heredoc_substitutions(
                        body, current_dir, dir_stack, strict=strict,
                    )
                    if not ok:
                        return None
                if shell_fed:
                    yield from scan_shell_heredoc_body(
                        body, strip_tabs, quoted, current_dir, dir_stack, strict=strict,
                    )
                elif consumed is not None:
                    consumed.append((body, strip_tabs, quoted, current_dir, list(dir_stack)))
                break
            pos = next_pos
    return pos


def iter_posix_simple_commands(
    command, pos=0, *, substitution=False, initial_dir=None, initial_stack=(), strict=False,
):
    """Yield (words, raw_words, redirects, normalized, effective_dir) for each POSIX simple command."""
    words = []
    raw_words = []
    redirects = []
    segment_parts = []
    cases = []
    heredocs = []
    pending_pipe_heredocs = []
    pipeline_heredoc_start = 0
    pipeline_has_shell = False
    redirect_op = None
    seen_redirection = False
    stdin_pipe = False
    initial_pos = pos
    depth = int(substitution)
    current_dir = initial_dir
    dir_stack = list(initial_stack)
    paren_stack = []
    arith_frames = []

    def emit(op=None):
        nonlocal current_dir, pipeline_has_shell, pipeline_heredoc_start
        if words or redirects:
            normalized = " ".join("".join(segment_parts).split())
            yield list(words), list(raw_words), list(redirects), normalized, current_dir
            if words:
                start, _, _ = command_start(words, posix=True, raw_words=raw_words)
                if start < len(words) and program_name(words[start][0]) in NESTED_SHELLS:
                    pipeline_has_shell = True
                    for entry in heredocs[pipeline_heredoc_start:]:
                        entry[3] = True
                    if pending_pipe_heredocs:
                        for body, strip_tabs, quoted, her_dir, her_stack in pending_pipe_heredocs:
                            yield from scan_shell_heredoc_body(
                                body, strip_tabs, quoted, her_dir, her_stack, strict=strict,
                            )
                        pending_pipe_heredocs.clear()
                if not arith_frames and op not in {"|", "|&"}:
                    current_dir = update_directory_state(words, raw_words, current_dir, dir_stack, posix=True)
        if op not in {"|", "|&", "(", ")"}:
            pipeline_has_shell = False
            pipeline_heredoc_start = len(heredocs)
            pending_pipe_heredocs.clear()

    def flush_heredocs():
        nonlocal pos, pipeline_heredoc_start
        if not heredocs:
            return True
        captured = [] if stdin_pipe else None
        next_pos = yield from consume_heredocs(
            command, pos, heredocs, current_dir, dir_stack, strict=strict, consumed=captured,
        )
        if next_pos is None:
            return False
        pos = next_pos
        heredocs.clear()
        pipeline_heredoc_start = 0
        if captured:
            pending_pipe_heredocs.extend(captured)
        return True

    def fail_unclosed_heredoc():
        if strict:
            raise WriterCommandParseError(
                "the writer action guard cannot parse this command (unclosed heredoc). "
                "Rewrite it cleanly, or return it with a reason."
            )
        return pos if substitution else None

    def fail_arith(detail):
        if strict:
            raise WriterCommandParseError(
                f"the writer action guard cannot parse this command ({detail}). "
                "Rewrite it cleanly, or return it with a reason."
            )
        return pos if substitution else None

    def is_arith_command_position():
        if seen_redirection or (cases and cases[-1] != "body"):
            return False
        if not raw_words:
            return True
        end = posix_prefix_end(raw_words)
        if end == len(raw_words):
            return True
        return end == len(raw_words) - 1 and uncontinued_word(raw_words[-1]) == "for"

    while pos < len(command):
        token = SHELL_TOKEN.match(command, pos)
        if token is None:
            if strict:
                raise unsupported_char_error(command[pos])
            return pos if substitution else None
        pos = token.end()
        kind, value = token.lastgroup, token[0]
        if cases and cases[-1] == "pattern_word":
            if kind == "operator" and value == "|":
                cases[-1] = "pattern_alt"
                continue
            if kind == "operator" and value == ")":
                cases[-1] = "body"
                seen_redirection = False
                continue
            if kind in {"word", "operator", "redirect"}:
                cases.pop()
                saved_word, saved_raw = pattern_word
                words.append(saved_word)
                raw_words.append(saved_raw)
        if kind == "space":
            segment_parts.append(" ")
        elif kind == "comment":
            continue
        elif kind == "redirect":
            if cases and cases[-1] in {"subject", "in", "pattern", "pattern_alt"}:
                cases.pop()
            if arith_frames and value.lstrip("0123456789") in {"<<", "<<-"}:
                arith_frames[-1][1] = True
                segment_parts.append(value)
                continue
            redirect_op = value
            seen_redirection = True
            segment_parts.append(value)
        elif kind == "word":
            word, pos = yield from read_posix_word_and_subs(
                command, token.start(), current_dir, dir_stack, strict=strict,
            )
            if word is None:
                if strict:
                    raise WriterCommandParseError(
                        "the writer action guard cannot parse this command (unclosed quote or substitution). "
                        "Rewrite it cleanly, or return it with a reason."
                    )
                return pos if substitution else None
            raw_word = command[token.start():pos]
            segment_parts.append(raw_word)
            keyword = uncontinued_word(raw_word)
            if redirect_op is None and cases and cases[-1] == "in" and keyword != "in":
                cases.pop()
            if redirect_op is not None:
                redirects.append((redirect_op, word[0], word[1]))
                bare_op = redirect_op.lstrip("0123456789")
                if bare_op in {"<<", "<<-"}:
                    delim, quoted = parse_heredoc_delimiter(raw_word, word)
                    heredocs.append([delim, bare_op == "<<-", quoted, pipeline_has_shell])
                redirect_op = None
            elif cases and cases[-1] == "subject":
                cases[-1] = "in"
            elif cases and cases[-1] == "in":
                cases[-1] = "pattern"
                words.clear()
                raw_words.clear()
                redirects.clear()
                segment_parts.clear()
                seen_redirection = False
            elif (keyword == "esac" and not words and not seen_redirection
                  and cases and cases[-1] in {"pattern", "body"}):
                cases.pop()
            elif cases and cases[-1] in {"pattern", "pattern_alt"}:
                cases[-1] = "pattern_word"
                pattern_word = word, raw_word
            else:
                if not arith_frames and keyword == "case" and not seen_redirection:
                    prefixes = [uncontinued_word(w) for w in raw_words]
                    if all(w in POSIX_PREFIXES for w in prefixes):
                        cases.append("subject")
                words.append(word)
                raw_words.append(raw_word)
        elif kind == "operator":
            if redirect_op is not None and redirect_op.lstrip("0123456789") in {"<<", "<<-"}:
                return fail_unclosed_heredoc()
            if cases and cases[-1] in {"subject", "in"} and value != "\n":
                cases.pop()
            if cases and cases[-1] in {"pattern", "pattern_alt"}:
                if value == "(":
                    cases[-1] = "pattern_alt"
                    continue
                if value == "\n":
                    if not (yield from flush_heredocs()):
                        return pos if substitution else None
                    continue
                cases.pop()
            if value == "\n" and stdin_pipe and not words and not redirects:
                if not (yield from flush_heredocs()):
                    return pos if substitution else None
                continue
            start_dollar_arith = substitution and value == "(" and token.start() == initial_pos
            start_cmd_arith = (
                not start_dollar_arith and value == "(" and not arith_frames
                and command.startswith("(", pos) and is_arith_command_position()
            )
            yield from emit(value)
            stdin_pipe = value in {"|", "|&"}
            words.clear()
            raw_words.clear()
            redirects.clear()
            segment_parts.clear()
            redirect_op = None
            seen_redirection = False
            if value == "\n" and not (yield from flush_heredocs()):
                return pos if substitution else None
            if cases and value in {";;", ";&", ";;&"}:
                cases[-1] = "pattern"
            if substitution:
                if value == "(":
                    depth += 1
                    paren_stack.append((current_dir, list(dir_stack)))
                    if start_dollar_arith:
                        arith_frames.append([len(paren_stack), False])
                    elif start_cmd_arith:
                        arith_frames.append([len(paren_stack) + 1, False])
                elif value == ")":
                    depth -= 1
                    if depth == 0:
                        if heredocs:
                            return fail_unclosed_heredoc()
                        if arith_frames:
                            return fail_arith("unclosed arithmetic expression")
                        return pos
                    if arith_frames and len(paren_stack) == arith_frames[-1][0]:
                        _, saw_shift = arith_frames.pop()
                        if saw_shift and not command.startswith(")", pos):
                            return fail_arith("ambiguous arithmetic or subshell")
                    if paren_stack:
                        current_dir, dir_stack = paren_stack.pop()
            else:
                if value == "(":
                    paren_stack.append((current_dir, list(dir_stack)))
                    if start_cmd_arith:
                        arith_frames.append([len(paren_stack) + 1, False])
                elif value == ")" and paren_stack:
                    if arith_frames and len(paren_stack) == arith_frames[-1][0]:
                        _, saw_shift = arith_frames.pop()
                        if saw_shift and not command.startswith(")", pos):
                            return fail_arith("ambiguous arithmetic or subshell")
                    current_dir, dir_stack = paren_stack.pop()
    if strict and substitution:
        raise WriterCommandParseError(
            "the writer action guard cannot parse this command (unclosed substitution). "
            "Rewrite it cleanly, or return it with a reason."
        )
    if heredocs or (redirect_op is not None and redirect_op.lstrip("0123456789") in {"<<", "<<-"}):
        return fail_unclosed_heredoc()
    if arith_frames:
        return fail_arith("unclosed arithmetic expression")
    yield from emit(None)
    return pos if substitution else None


def iter_powershell_simple_commands(command, initial_dir, *, strict=False):
    """Yield (words, raw_words, redirects, normalized, effective_dir) for PowerShell statements."""
    ps_token = re.compile(
        r"(?P<space>[ \t]+)|(?P<comment><#[\s\S]*?#>|#[^\r\n]*)|"
        r"(?P<separator>\r?\n|&&|\|\||[;|])|"
        r"(?P<redirect>[0-9*]?(?:>>|>&|[<>]))|"
        r"""(?P<single>'(?:[^']|'')*')|(?P<double>"(?:[^"`]|`[\s\S])*")|"""
        r"""(?P<bare>[^\s;|&'"<>#]+)"""
    )
    words = []
    raw_words = []
    redirects = []
    segment_parts = []
    redirect_op = None
    current_dir = initial_dir
    dir_stack = []
    pos = 0

    def emit(sep=None):
        nonlocal current_dir
        if words or redirects:
            normalized = " ".join("".join(segment_parts).split())
            yield list(words), list(raw_words), list(redirects), normalized, current_dir
            if words and sep != "|":
                current_dir = update_directory_state(words, raw_words, current_dir, dir_stack, posix=False)

    while pos < len(command):
        match = ps_token.match(command, pos)
        if match is None:
            if strict:
                raise unsupported_char_error(command[pos])
            pos += 1
            continue
        pos = match.end()
        kind, raw = match.lastgroup, match[0]
        if kind == "space":
            segment_parts.append(" ")
        elif kind == "comment":
            continue
        elif kind == "redirect":
            redirect_op = raw
            segment_parts.append(raw)
        elif kind == "separator":
            yield from emit(raw)
            words.clear()
            raw_words.clear()
            redirects.clear()
            segment_parts.clear()
            redirect_op = None
        else:
            segment_parts.append(raw)
            if kind == "single":
                value, dynamic = raw[1:-1].replace("''", "'"), False
            elif kind == "double":
                inner = raw[1:-1]
                dynamic = "$" in inner or "`" in inner
                value = inner
            else:
                dynamic = any(ch in raw for ch in "$`*?[")
                value = raw
            if redirect_op is not None:
                redirects.append((redirect_op, value, dynamic))
                redirect_op = None
            else:
                words.append((value, dynamic))
                raw_words.append(raw)
    yield from emit(None)


def is_in_workspace(directory, root):
    if directory is None:
        return False
    candidates = [Path(os.path.normpath(directory))]
    try:
        candidates.append(directory.resolve())
    except OSError:
        pass
    return any(workspace_spelling(candidate, root).is_relative_to(root) for candidate in candidates)


def env_wrapper_dir(words, raw_words, base_dir, *, posix):
    """Apply any env -C/--chdir option in command wrappers, returning (resolved_dir, is_known)."""
    start = 0
    shell_assignment, env_assignment = posix, False
    effective = base_dir
    while start < len(words):
        if posix:
            start = posix_prefix_end(raw_words, start)
            if start >= len(words):
                break
        word, _ = words[start]
        if ((shell_assignment and re.match(r"[a-zA-Z_]\w*=", raw_words[start]))
                or (env_assignment and re.match(r"[a-zA-Z_]\w*=", word))):
            start += 1
            continue
        wrapper = program_name(word)
        if wrapper not in COMMAND_WRAPPERS:
            break
        start += 1
        while start < len(words) and words[start][0].startswith("-"):
            option, opt_dyn = words[start]
            start += 1
            if option == "--":
                break
            takes_value = WRAPPER_VALUE_OPTIONS.get(wrapper, ())
            if option.startswith("--"):
                opt_key, attached, val = option.partition("=")
                val_dyn = opt_dyn
            else:
                for i, flag in enumerate(option[1:], 2):
                    if "-" + flag in takes_value:
                        opt_key, attached, val = "-" + flag, option[i:], option[i:]
                        val_dyn = opt_dyn
                        break
                else:
                    continue
            if opt_key in takes_value and not attached:
                if start < len(words):
                    val, val_dyn = words[start]
                    start += 1
                else:
                    val, val_dyn = "", True
            if wrapper == "env" and opt_key in {"-C", "--chdir"}:
                effective = resolve_dir_token(val, val_dyn, effective)
        if wrapper == "timeout":
            start += 1
        shell_assignment, env_assignment = False, wrapper == "env"
    return effective


def path_inside_any(norm_str, bases):
    candidate = Path(norm_str)
    resolved_candidate = None
    try:
        resolved_candidate = candidate.resolve()
    except OSError:
        pass
    for base in bases:
        if base is None:
            continue
        base_paths = [Path(os.path.normpath(base))]
        try:
            base_paths.append(base.resolve())
        except OSError:
            pass
        for check_base in base_paths:
            for check_target in (candidate, resolved_candidate):
                if check_target is None:
                    continue
                if check_target.is_relative_to(check_base):
                    return True
                try:
                    if workspace_spelling(check_target, check_base).is_relative_to(check_base):
                        return True
                except OSError:
                    pass
    return False


def is_secret_candidate(candidate, dynamic, current_dir, root, granted_files, current_user):
    """Return True if candidate names a secret file/directory not granted by exact surface."""
    if not candidate:
        return False
    slash = candidate.replace("\\", "/")
    stripped = slash.rstrip("/")
    base = PurePosixPath(stripped).name.casefold() if stripped else ""
    env_secret = base == ".env" or (
        base.startswith(".env.") and base.removeprefix(".env.") not in ENV_EXEMPT_SUFFIXES
    )
    home = home_dir()
    norm_slash = posixpath.normpath(slash)
    home_secret = (
        base in SECRET_BASENAMES
        or norm_slash in {"~/.ssh", "$HOME/.ssh", "${HOME}/.ssh"}
        or norm_slash.startswith(("~/.ssh/", "$HOME/.ssh/", "${HOME}/.ssh/"))
        or norm_slash in {"~/.aws/credentials", "$HOME/.aws/credentials", "${HOME}/.aws/credentials"}
        or norm_slash.startswith(("~/.aws/credentials/", "$HOME/.aws/credentials/", "${HOME}/.aws/credentials/"))
        or norm_slash in {"~/.netrc", "$HOME/.netrc", "${HOME}/.netrc"}
    )
    if not home_secret and home is not None and not dynamic:
        resolved = resolve_dir_token(candidate, dynamic, current_dir)
        if resolved is not None and (
            resolved == home / ".ssh" or resolved.is_relative_to(home / ".ssh")
            or resolved == home / ".aws" / "credentials"
            or resolved.is_relative_to(home / ".aws" / "credentials")
            or resolved == home / ".netrc"
        ):
            home_secret = True

    other_home = False
    if slash.startswith("/"):
        if not path_inside_any(norm_slash, (home, root)):
            if match := OTHER_HOME_RE.match(norm_slash):
                user = match.group(1)
                if (
                    (current_user is None or user.casefold() != current_user.casefold())
                    and not (norm_slash[:7].casefold() == "/users/" and user.casefold() == "shared")
                ):
                    other_home = True
    elif slash.startswith("~/") and home is not None:
        expanded = posixpath.normpath(f"{home.as_posix()}/{slash[2:]}")
        if not path_inside_any(expanded, (home, root)):
            if match := OTHER_HOME_RE.match(expanded):
                user = match.group(1)
                if current_user is None or user.casefold() != current_user.casefold():
                    other_home = True
    elif match := OTHER_TILDE_RE.match(slash):
        user = match.group(1)
        if current_user is None or user.casefold() != current_user.casefold():
            other_home = True

    if not (env_secret or home_secret or other_home):
        return False

    # Only workspace-relative exact surface entries can grant a secret file.
    if not dynamic and current_dir is not None and not other_home and granted_files:
        try:
            target_path = edit_target(current_dir, candidate)
            resolved = target_path.resolve()
            if (not resolved.is_dir()
                    and workspace_spelling(resolved, root).is_relative_to(root)
                    and any(agent_config_key(path, root) in granted_files
                            for path in agent_config_paths(target_path, root))):
                return False
        except Exception:
            pass
    return True


def secret_read_denial(words, start, redirects, current_dir, root, granted_files, current_user):
    candidates = []
    prog = program_name(words[start][0]) if start < len(words) else ""
    arg_words = words[start + 1:]
    if prog in NON_READING_COMMANDS:
        arg_words = []
    elif prog == "git":
        _, sub, sub_args = git_command_in_workspace(arg_words, current_dir, root)
        if sub == "check-ignore":
            arg_words = arg_words[:len(arg_words) - len(sub_args)]
    i = 0
    after_double_dash = False
    while i < len(arg_words):
        word, dynamic = arg_words[i]
        if not after_double_dash:
            if word == "--":
                after_double_dash = True
                i += 1
                continue
            key, eq, val = word.partition("=")
            if key.casefold() in EXCLUDE_FLAGS:
                i += 1 if eq else 2
                continue
            if word.startswith("-") and eq and val:
                candidates.append((val, dynamic))
        candidates.append((word, dynamic))
        i += 1
    for op, target, dynamic in redirects:
        if op in {"<", "0<", "<>"} or (op.endswith("<") and not op.endswith(("<<", "<<<"))):
            candidates.append((target, dynamic))
    for cand, dynamic in candidates:
        if is_secret_candidate(cand, dynamic, current_dir, root, granted_files, current_user):
            return writer_action_reason(f"secret read ({cand})")
    return None


def git_command_in_workspace(args, effective_dir, root):
    """Resolve git -C, --git-dir, --work-tree and return (in_workspace, subcommand, sub_args)."""
    git_dir_ctx = effective_dir
    explicit_git_dir = None
    explicit_work_tree = None
    has_explicit_git_dir = False
    has_explicit_work_tree = False
    i = 0
    subcommand = ""
    sub_args = []
    while i < len(args):
        word, dynamic = args[i]
        if not word.startswith("-"):
            subcommand = word.casefold()
            sub_args = args[i + 1:]
            break
        if word in GIT_GLOBAL_VALUE_FLAGS:
            val, val_dyn = args[i + 1] if i + 1 < len(args) else ("", True)
            if word == "-C":
                git_dir_ctx = resolve_dir_token(val, val_dyn, git_dir_ctx)
            elif word == "--git-dir":
                has_explicit_git_dir = True
                explicit_git_dir = resolve_dir_token(val, val_dyn, git_dir_ctx)
            elif word == "--work-tree":
                has_explicit_work_tree = True
                explicit_work_tree = resolve_dir_token(val, val_dyn, git_dir_ctx)
            i += 2
            continue
        if word.startswith("-C") and len(word) > 2:
            git_dir_ctx = resolve_dir_token(word[2:], dynamic, git_dir_ctx)
        elif word.startswith("--git-dir="):
            has_explicit_git_dir = True
            explicit_git_dir = resolve_dir_token(word.partition("=")[2], dynamic, git_dir_ctx)
        elif word.startswith("--work-tree="):
            has_explicit_work_tree = True
            explicit_work_tree = resolve_dir_token(word.partition("=")[2], dynamic, git_dir_ctx)
        i += 1

    if has_explicit_work_tree or has_explicit_git_dir:
        in_ws = (
            (has_explicit_work_tree and is_in_workspace(explicit_work_tree, root))
            or (has_explicit_git_dir and is_in_workspace(explicit_git_dir, root))
        )
    else:
        in_ws = is_in_workspace(git_dir_ctx, root)
    return in_ws, subcommand, sub_args


def first_positional_after(args, value_flags):
    """Return (subcommand, index_after_subcommand, overridden_dir_tuple_or_None)."""
    dir_override = None
    has_dir_override = False
    i = 0
    while i < len(args):
        word, dynamic = args[i]
        if word == "--":
            i += 1
            break
        if not word.startswith("-"):
            return word.casefold(), i + 1, (dir_override if has_dir_override else False)
        key, equal, val = word.partition("=")
        if key in value_flags:
            if not equal:
                val, dynamic = args[i + 1] if i + 1 < len(args) else ("", True)
                i += 1
            if key in {"--dir", "-C", "--prefix", "--cwd", "--directory", "--project", "-d", "--working-dir"}:
                has_dir_override = True
                dir_override = (val, dynamic)
        i += 1
    if i < len(args):
        return args[i][0].casefold(), i + 1, (dir_override if has_dir_override else False)
    return "", i, (dir_override if has_dir_override else False)


def parse_formatter_args(args, value_flags):
    """Split formatter arguments into (flags, target_tuples)."""
    flags = set()
    targets = []
    i = 0
    after_double_dash = False
    while i < len(args):
        word, dynamic = args[i]
        if after_double_dash:
            targets.append((word, dynamic))
            i += 1
            continue
        if word == "--":
            after_double_dash = True
            i += 1
            continue
        if word.startswith("-"):
            key, equal, _ = word.partition("=")
            flags.add(key)
            if key in value_flags and not equal:
                i += 2
                continue
            i += 1
            continue
        targets.append((word, dynamic))
        i += 1
    return flags, targets


def is_repo_wide_targets(targets, effective_dir, root):
    if not targets:
        return True
    for target, dynamic in targets:
        if target in {".", "./", ".\\"}:
            return True
        if not dynamic and effective_dir is not None:
            resolved = Path(os.path.normpath(effective_dir / target))
            candidates = [resolved]
            try:
                candidates.append(resolved.resolve())
            except OSError:
                pass
            if any(workspace_spelling(cand, root) == root for cand in candidates):
                return True
    return False


def unwrap_runner(prog, args, effective_dir):
    """Unwrap npx/bunx/pnpx/bundle exec/uv run/poetry run/npm exec into (prog, args, effective_dir)."""
    for _ in range(3):
        if prog in {"npx", "bunx", "pnpx"}:
            i = 0
            while i < len(args):
                word, _ = args[i]
                if word == "--":
                    i += 1
                    break
                if not word.startswith("-"):
                    break
                key, equal, _ = word.partition("=")
                i += 2 if key in NPX_VALUE_FLAGS and not equal else 1
            if i < len(args):
                prog = program_name(args[i][0])
                args = args[i + 1:]
                continue
        elif prog in {"uv", "poetry", "bundle", "bundler", *JS_PACKAGE_MANAGERS}:
            sub, sub_idx, dir_ov = first_positional_after(args, RUNNER_VALUE_FLAGS.get(prog, set()))
            expected_sub = "exec" if prog in {"bundle", "bundler", *JS_PACKAGE_MANAGERS} else "run"
            if sub == expected_sub:
                if dir_ov is not False:
                    effective_dir = resolve_dir_token(dir_ov[0], dir_ov[1], effective_dir)
                rest = args[sub_idx:]
                j = 0
                while j < len(rest) and rest[j][0].startswith("-"):
                    if rest[j][0] == "--":
                        j += 1
                        break
                    j += 1
                if j < len(rest):
                    prog = program_name(rest[j][0])
                    args = rest[j + 1:]
                    continue
        break
    return prog, args, effective_dir


def is_safe_git_branch_create(sub_args, short_flag, long_flag=None):
    """Allow git checkout -b <new> [<start>] and git switch -c <new> [<start>] without destructive flags."""
    saw_create = False
    positionals = 0
    safe_flags = {
        short_flag, "-q", "--quiet", "-t", "--track", "--no-track",
        "-l", "--guess", "--no-guess", "--progress", "--no-progress",
    }
    if long_flag:
        safe_flags.add(long_flag)
    for word, _ in sub_args:
        if word == "--":
            return False
        if word.startswith("-"):
            if word == short_flag:
                saw_create = True
                continue
            if word.startswith(short_flag) and len(word) > 2:
                saw_create = True
                positionals += 1
                continue
            if long_flag and word.startswith(long_flag + "="):
                saw_create = True
                positionals += 1
                continue
            if word in safe_flags:
                if word == long_flag:
                    saw_create = True
                continue
            return False
        positionals += 1
    return saw_create and 1 <= positionals <= 2


def is_safe_git_restore_staged(sub_args):
    """Allow git restore --staged/-S <paths> when --worktree/-W and destructive flags are absent."""
    staged = False
    has_path = False
    has_pathspec_file = False
    safe_long = {
        "--quiet", "--progress", "--no-progress", "--ignore-unmerged",
        "--ignore-skip-worktree-bits", "--overlay", "--no-overlay", "--pathspec-file-nul",
    }
    value_long = {"--source", "--pathspec-from-file"}
    i = 0
    after_double_dash = False
    while i < len(sub_args):
        word, _ = sub_args[i]
        if after_double_dash:
            has_path = True
            i += 1
            continue
        if word == "--":
            after_double_dash = True
            i += 1
            continue
        if word.startswith("--"):
            key, eq, _ = word.partition("=")
            if key == "--staged":
                staged = True
            elif key == "--worktree":
                return False
            elif key in value_long:
                if key == "--pathspec-from-file":
                    has_pathspec_file = True
                if not eq:
                    i += 1
            elif key not in safe_long:
                return False
        elif word.startswith("-") and len(word) > 1:
            for idx, ch in enumerate(word[1:], 2):
                if ch == "S":
                    staged = True
                elif ch == "s":
                    if not word[idx:]:
                        i += 1
                    break
                elif ch != "q":
                    return False
        else:
            has_path = True
        i += 1
    return staged and (has_path or has_pathspec_file)


def writer_workspace_command_denial(prog, args, effective_dir, root):
    """Check destructive git, installs, migrations, and repo-wide formatters inside workspace."""
    if prog == "git":
        in_ws, sub, sub_args = git_command_in_workspace(args, effective_dir, root)
        if not in_ws or not sub:
            return None
        if sub == "checkout" and is_safe_git_branch_create(sub_args, "-b"):
            return None
        if sub == "switch" and is_safe_git_branch_create(sub_args, "-c", "--create"):
            return None
        if sub == "restore" and is_safe_git_restore_staged(sub_args):
            return None
        if sub in DESTRUCTIVE_GIT_SUBCOMMANDS:
            return writer_action_reason(f"destructive git (git {sub})")
        if sub == "stash":
            if not sub_args or sub_args[0][0].casefold() not in {"list", "show"}:
                return writer_action_reason("destructive git (git stash)")
            return None
        if sub == "branch":
            for arg, _ in sub_args:
                if arg == "--":
                    break
                if arg in GIT_BRANCH_DESTRUCTIVE_LONG or (
                    arg.startswith("-") and not arg.startswith("--") and any(c in "dDfmM" for c in arg[1:])
                ):
                    return writer_action_reason("destructive git (git branch)")
        return None

    # Check tool directory flags before unwrapping runners so out-of-workspace installs/runs stay exempt.
    dir_flags = TOOL_DIR_FLAGS.get(prog, set())
    sub, sub_idx, dir_ov = first_positional_after(args, dir_flags | RUNNER_VALUE_FLAGS.get(prog, set()))
    check_dir = resolve_dir_token(dir_ov[0], dir_ov[1], effective_dir) if dir_ov is not False else effective_dir
    if not is_in_workspace(check_dir, root):
        return None

    # Package installs checked before unwrapping runners (e.g. uv add, poetry install, bundle install).
    if prog in JS_PACKAGE_MANAGERS and sub in JS_INSTALL_SUBCOMMANDS:
        return writer_action_reason(f"package install ({prog} {sub})")
    if prog in {"pip", "pip3"} and sub == "install":
        return writer_action_reason(f"package install ({prog} install)")
    if prog == "uv":
        if sub in {"add", "sync"}:
            return writer_action_reason(f"package install (uv {sub})")
        if sub == "pip":
            pip_sub, _, _ = first_positional_after(args[sub_idx:], {"--python"})
            if pip_sub == "install":
                return writer_action_reason("package install (uv pip install)")
    if prog == "poetry" and sub in {"add", "install"}:
        return writer_action_reason(f"package install (poetry {sub})")
    if prog == "cargo" and sub in {"add", "install"}:
        return writer_action_reason(f"package install (cargo {sub})")
    if prog == "gem" and sub == "install":
        return writer_action_reason("package install (gem install)")
    if prog in {"bundle", "bundler"} and sub == "install":
        return writer_action_reason("package install (bundle install)")
    if prog == "composer" and sub in {"install", "require"}:
        return writer_action_reason(f"package install (composer {sub})")
    if prog == "go" and sub in {"get", "install"}:
        return writer_action_reason(f"package install (go {sub})")
    if prog == "brew" and sub == "install":
        return writer_action_reason("package install (brew install)")

    # Check cargo fmt before runner unwrapping.
    if prog == "cargo" and sub == "fmt":
        rest = args[sub_idx:]
        if any(w == "--check" for w, _ in rest):
            return None
        targets = []
        if ("--", False) in [(w, False) for w, _ in rest]:
            idx = next(k for k, (w, _) in enumerate(rest) if w == "--")
            targets = [(w, d) for w, d in rest[idx + 1:] if not w.startswith("-")]
        if is_repo_wide_targets(targets, check_dir, root):
            return writer_action_reason("repository-wide formatter (cargo fmt)")
        return None

    # Unwrap runners (npx, bunx, pnpx, bundle exec, uv run, poetry run, npm/pnpm/yarn/bun exec).
    prog, args, check_dir = unwrap_runner(prog, args, check_dir)
    if not is_in_workspace(check_dir, root):
        return None

    # Handle python -m <module> and python manage.py migrate.
    if PYTHON_PROGRAM_RE.match(prog):
        i = 0
        while i < len(args):
            word, _ = args[i]
            if word == "--":
                i += 1
                break
            if word == "-m" and i + 1 < len(args):
                prog = args[i + 1][0].casefold()
                args = args[i + 2:]
                break
            if word.startswith("-m") and len(word) > 2:
                prog = word[2:].casefold()
                args = args[i + 1:]
                break
            if word.startswith("-"):
                i += 2 if word in PYTHON_VALUE_FLAGS else 1
                continue
            if program_basename(word) == "manage.py":
                sub, _, _ = first_positional_after(args[i + 1:], set())
                if sub == "migrate":
                    return writer_action_reason("database migration (manage.py migrate)")
            break
        else:
            return None
        if prog == "pip":
            sub, _, _ = first_positional_after(args, {"--python"})
            if sub == "install":
                return writer_action_reason("package install (python -m pip install)")
            return None

    # Migrations.
    if program_basename(prog) == "manage.py":
        sub, _, _ = first_positional_after(args, set())
        if sub == "migrate":
            return writer_action_reason("database migration (manage.py migrate)")
    elif prog in {"rails", "rake"}:
        for word, _ in args:
            w = word.casefold()
            if w == "db:migrate" or (w.startswith("db:migrate:") and w != "db:migrate:status"):
                return writer_action_reason(f"database migration ({prog} db:migrate)")
    elif prog == "prisma":
        sub, _, _ = first_positional_after(args, {"--schema"})
        if sub == "migrate":
            return writer_action_reason("database migration (prisma migrate)")
    elif prog == "alembic":
        sub, _, _ = first_positional_after(args, {"-c", "--config", "-n", "--name", "-x"})
        if sub in {"upgrade", "downgrade"}:
            return writer_action_reason(f"database migration (alembic {sub})")
    elif prog == "knex":
        sub, _, _ = first_positional_after(args, {"--knexfile", "--cwd", "--env"})
        if sub.startswith("migrate:"):
            return writer_action_reason(f"database migration (knex {sub})")
    elif prog in {"sequelize", "sequelize-cli"}:
        sub, _, _ = first_positional_after(args, {"--config", "--env", "--options-path"})
        if sub == "db:migrate" or (sub.startswith("db:migrate:") and sub != "db:migrate:status"):
            return writer_action_reason("database migration (sequelize db:migrate)")

    # Repository-wide formatters.
    if prog == "prettier":
        flags, targets = parse_formatter_args(args, FORMATTER_VALUE_FLAGS["prettier"])
        if ("--write" in flags or "-w" in flags) and not (flags & {"--help", "-h", "--version", "-v"}):
            if is_repo_wide_targets(targets, check_dir, root):
                return writer_action_reason("repository-wide formatter (prettier --write)")
    elif prog == "eslint":
        flags, targets = parse_formatter_args(args, FORMATTER_VALUE_FLAGS["eslint"])
        if "--fix" in flags and not (flags & {"--help", "-h", "--version", "-v"}):
            if is_repo_wide_targets(targets, check_dir, root):
                return writer_action_reason("repository-wide formatter (eslint --fix)")
    elif prog == "black":
        flags, targets = parse_formatter_args(args, FORMATTER_VALUE_FLAGS["black"])
        if not (flags & {"--check", "--diff", "--help", "-h", "--version", "-c", "--code"}) and not any(
            f.startswith("-c") for f in flags
        ):
            if is_repo_wide_targets(targets, check_dir, root):
                return writer_action_reason("repository-wide formatter (black)")
    elif prog == "ruff":
        sub, sub_idx, _ = first_positional_after(args, {"--config"})
        if sub == "format":
            flags, targets = parse_formatter_args(args[sub_idx:], FORMATTER_VALUE_FLAGS["ruff-format"])
            if not (flags & {"--check", "--diff", "--help", "-h", "--version"}):
                if is_repo_wide_targets(targets, check_dir, root):
                    return writer_action_reason("repository-wide formatter (ruff format)")
        else:
            ruff_args = args[sub_idx:] if sub == "check" else args
            flags, targets = parse_formatter_args(ruff_args, FORMATTER_VALUE_FLAGS["ruff-check"])
            if (flags & {"--fix", "--fix-only"}) and not (flags & {"--diff", "--no-fix", "--help", "-h", "--version"}):
                if is_repo_wide_targets(targets, check_dir, root):
                    return writer_action_reason("repository-wide formatter (ruff --fix)")
    elif prog == "gofmt":
        flags, targets = parse_formatter_args(args, FORMATTER_VALUE_FLAGS["gofmt"])
        if "-w" in flags and not (flags & {"-h", "--help"}):
            if is_repo_wide_targets(targets, check_dir, root):
                return writer_action_reason("repository-wide formatter (gofmt -w)")
    return None


def writer_action_denial(payload, command, *, powershell):
    """Deny disallowed writer shell actions unless granted in the worker's snapshotted spec."""
    try:
        agent_id = payload.get("agent_id")
        native = isinstance(agent_id, str) and bool(agent_id)
        session_id = payload.get("conversationId") if ANTIGRAVITY else payload.get("session_id")
        prompt_hook = load_prompt_hook()
        marked_writer = (
            prompt_hook.is_worker_session(session_id)
            and prompt_hook.worker_role(session_id) == "write"
        )
        if not (native or marked_writer):
            return None
        if native:
            granted_commands, granted_files = set(), set()
        else:
            granted_commands, granted_files = prompt_hook.worker_action_grants(session_id)
        if "\n" not in command and "\r" not in command and re.sub(r"[ \t]+", " ", command.strip(" \t")) in granted_commands:
            return None
        cwd, workspaces = edit_location(payload)
        try:
            root = workspace_root(cwd, workspaces)
        except Exception:
            root = Path(os.path.normpath(cwd))
        current_user = current_username()
        posix = not powershell
        iterator = (
            iter_powershell_simple_commands(command, cwd, strict=True)
            if powershell else iter_posix_simple_commands(command, initial_dir=cwd, strict=True)
        )
        for words, raw_words, redirects, normalized, cmd_dir in iterator:
            if normalized in granted_commands:
                continue
            start, _, _ = command_start(words, posix=posix, raw_words=raw_words)
            if reason := secret_read_denial(words, start, redirects, cmd_dir, root, granted_files, current_user):
                return reason
            if start >= len(words):
                continue
            effective_dir = env_wrapper_dir(words, raw_words, cmd_dir, posix=posix)
            prog = program_name(words[start][0])
            if reason := writer_workspace_command_denial(prog, words[start + 1:], effective_dir, root):
                return reason
    except WriterCommandParseError as exc:
        return str(exc)
    except Exception:
        return None
    return None


WRITER_LAUNCH_BUCKET = "writer-launches"
GIT_COMMIT_VALUE_LONG = {
    "--file", "--author", "--date", "--message", "--reedit-message", "--reuse-message",
    "--fixup", "--squash", "--trailer", "--template", "--cleanup", "--unified",
    "--inter-hunk-context", "--pathspec-from-file",
}
GIT_COMMIT_VALUE_SHORT = set("FmcCtU")


def is_git_commit_amend(sub_args):
    """Return True when git commit options include --amend outside option values and --."""
    i = 0
    while i < len(sub_args):
        word, _ = sub_args[i]
        if word == "--":
            break
        if word == "--amend":
            return True
        if word.startswith("--"):
            key, equal, _ = word.partition("=")
            if key in GIT_COMMIT_VALUE_LONG and not equal:
                i += 2
                continue
        elif word.startswith("-") and len(word) > 1:
            for idx, ch in enumerate(word[1:], 2):
                if ch in GIT_COMMIT_VALUE_SHORT:
                    if not word[idx:]:
                        i += 1
                    break
        i += 1
    return False


def has_non_amend_git_commit(payload, command, *, powershell):
    """Return True when command contains a literal simple non-amend git commit."""
    try:
        cwd, _ = edit_location(payload)
        posix = not powershell
        iterator = (
            iter_powershell_simple_commands(command, cwd)
            if powershell else iter_posix_simple_commands(command, initial_dir=cwd)
        )
        for words, raw_words, _redirects, _normalized, cmd_dir in iterator:
            start, _, _ = command_start(words, posix=posix, raw_words=raw_words)
            if start >= len(words) or program_name(words[start][0]) != "git":
                continue
            _, sub, sub_args = git_command_in_workspace(words[start + 1:], cmd_dir, cwd)
            if sub == "commit" and not is_git_commit_amend(sub_args):
                return True
    except Exception:
        return False
    return False


def read_writer_launch_count(record):
    if record is None:
        return 0
    try:
        data = record.read_bytes()
    except OSError:
        return 0
    if not data or data.strip(b"1"):
        return 0
    return len(data)


def append_writer_launch_count(record, launches):
    if record is None or launches <= 0:
        return
    try:
        record.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(record, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            os.write(fd, b"1" * launches)
        finally:
            os.close(fd)
    except OSError:
        pass


def reset_writer_launch_count(record):
    if record is None:
        return
    try:
        record.unlink(missing_ok=True)
    except OSError:
        try:
            record.write_bytes(b"")
        except OSError:
            pass


def seam_check_update(payload, *, writer_launches=0, committing=False):
    """Count admitted writer launches and remind the parent once before committing 2+ launches."""
    if writer_launches <= 0 and not committing:
        return None
    try:
        if payload.get("agent_id"):
            return None
        session_id = payload.get("conversationId") if ANTIGRAVITY else payload.get("session_id")
        prompt_hook = load_prompt_hook()
        if prompt_hook.is_worker_session(session_id):
            return None
        if prompt_hook.mode_state(session_id).get("mode") != "full-delegation":
            return None
        record = prompt_hook.session_marker(session_id, WRITER_LAUNCH_BUCKET)
        if committing:
            count = read_writer_launch_count(record)
            total = count + max(0, writer_launches)
            if count or writer_launches > 0:
                reset_writer_launch_count(record)
            if total >= 2:
                return (
                    f"{total} writer launches ran since the last commit. "
                    "Run the project's test suite once on the combined result if it has one, "
                    "then retry; the retry passes."
                )
            return None
        append_writer_launch_count(record, writer_launches)
    except Exception:
        return None
    return None


def denial_reason(payload, *, read_launches=bash_launches):
    tool = payload.get("tool_name")
    tool_input = payload.get("tool_input") or {}
    if (CODEX and tool == "spawn_agent") or (not CODEX and tool in {"Agent", "Task"}):
        prompt = codex_spawn_prompt(tool_input) if CODEX else tool_input.get("prompt")
        # Mirror surface.is_writer without loading the parser on the fast path.
        if not isinstance(prompt, str) or next(
            (line.strip().casefold() for line in prompt.lstrip("\ufeff").splitlines() if line.strip()), ""
        ) != "# role: write":
            return None
        try:
            surface = load_surface()
            try:
                surface.check(prompt)
            except surface.SurfaceError as exc:
                return str(exc)
        except Exception:
            return "internal error while checking the writer launch; verify the edit-surface guard before retrying."
        return seam_check_update(payload, writer_launches=1)
    elif tool == "Bash" or (tool == "PowerShell" and not (CODEX or ANTIGRAVITY)):
        command = tool_input.get("command")
        if not isinstance(command, str):
            return None
        if tool == "PowerShell" or (CODEX and sys.platform == "win32"):
            read_launches = powershell_launches
        git_bash = tool == "Bash" and sys.platform == "win32" and not (CODEX or ANTIGRAVITY)
        if git_bash:
            # Git Bash reads CR LF as LF, so a backslash before it continues the line.
            command = command.replace("\r\n", "\n")
        powershell = read_launches is powershell_launches
        if reason := writer_action_denial(payload, command, powershell=powershell):
            return reason
        command_text = command.casefold() if powershell else command
        orchestration_count = join_split_words(command_text).count("orchestration")
        lowered = command.casefold()
        mentions_orca_batch = git_bash and (
            any(name in lowered for name in ORCA_BATCH_PROGRAMS)
            or ("orca" in lowered and bool(SPLIT_BATCH_SUFFIX.search(lowered))))
        writer_launches = 0
        if mentions_orca_batch or (orchestration_count and not names_only_decoys(command)):
            surface = None
            launches = []
            try:
                scan = LaunchScan(mentions_orca_batch=mentions_orca_batch)
                try:
                    launches.extend(read_launches(command, scan=scan))
                except PowerShellParseError:
                    if reason := powershell_parse_denial(command):
                        raise LaunchError(f"{LAUNCH_ARGUMENTS_ERROR}: {reason}") from None
                if scan.nested_script and (launches or orchestration_count > scan.literal_nonlaunches):
                    raise LaunchError(NESTED_SHELL_ERROR)
                for verb, args, directory_changed in launches:
                    selected = launch_spec(verb, args)
                    if selected is None:
                        continue
                    key, value, dynamic = selected
                    if key == "--task":
                        continue
                    source = "inline spec"
                    if surface is None:
                        surface = load_surface()
                    try:
                        if key == "--spec-file":
                            if dynamic or any(c in value for c in "$`") or glob.has_magic(value) or value == "-":
                                raise LaunchError(f"{value!r} is not a literal spec path")
                            path_type = PureWindowsPath if powershell else Path
                            if directory_changed and not path_type(value).is_absolute():
                                raise LaunchError("pass an absolute --spec-file path or run the launch "
                                                  "without changing directory")
                            source = f"spec file {value!r}"
                            cwd = payload.get("cwd") or os.getcwd()
                            spec = surface.read_spec(Path(cwd) / value)
                        else:
                            if dynamic:
                                raise LaunchError("cannot parse the expanded inline spec")
                            spec = value
                        if surface.is_writer(spec):
                            surface.check(spec)
                            writer_launches += 1
                    except surface.SurfaceError as exc:
                        raise LaunchError(f"{source}: {exc}") from exc
                if len(RAW_LAUNCH.findall(command)) > len(launches):
                    raise LaunchError(f"{LAUNCH_ARGUMENTS_ERROR}: keep launch verbs out of quoted text "
                                      "in the same command, or run the launch as its own plain command")
            except LaunchError as exc:
                msg = str(exc)
                if "--retry-of" in msg:
                    return f"{msg}."
                hint = f" {PARSE_HINT}" if msg.startswith("cannot parse the orchestration launch") else ""
                return f"{msg}.{hint} Pass a readable file with a literal spec path to --spec-file, and fix the spec before launching."
            except Exception:
                writer_launches = 0
                if launches or RAW_LAUNCH.search(command):
                    return "internal error while checking the orchestration launch; verify the edit-surface guard before retrying."
        committing = has_non_amend_git_commit(payload, command, powershell=powershell)
        return seam_check_update(payload, writer_launches=writer_launches, committing=committing)
    return None


ANTIGRAVITY_EDIT_TOOLS = {
    "write_file", "edit_file", "write_to_file", "replace_file_content", "multi_replace_file_content",
}


def antigravity_edit_decision(payload, args):
    """Classify a parent edit; returns (decision, reason) with decision None to allow."""
    conversation = payload.get("conversationId")
    delegate = "Full delegation sends workspace changes to a bounded writer."
    target = None
    try:
        agent_id = payload.get("agent_id")
        native = isinstance(agent_id, str) and bool(agent_id)
        prompt_hook = load_prompt_hook()
        worker = prompt_hook.is_worker_session(conversation)
        if native or worker:
            granted = set() if native else prompt_hook.worker_surfaces(conversation)
            reason = worker_edit_denial([args.get("Path"), args.get("TargetFile")], payload, granted)
            if reason:
                return "deny", reason
        # agent_id only adds the agent-config check; it does not exempt a call from the parent guard.
        if worker:
            return None, None
        mode = prompt_hook.mode_state(conversation).get("mode")
        if mode == "organic":
            return None, None
        if mode != "full-delegation":
            raise ValueError("unresolved mode")
        target = next((args[f] for f in ("Path", "TargetFile") if isinstance(args.get(f), str) and args[f]), None)
        if target is None:
            return "deny", f"Missing or invalid edit target. {delegate}"
        cwd, workspaces = edit_location(payload)
        target_path = edit_target(cwd, target)
        paths = edit_paths(target_path)
        root = workspace_root(cwd, workspaces)
        env_root = env_workspace_root(cwd)
        temp_roots = system_temp_roots()
        decisions = [target_decision(path, root, temp_roots, env_root) for path in paths]
    except Exception:
        return "deny", f"Could not verify the edit target {target!r} or delegation mode. {delegate}"
    if "deny" in decisions:
        conflict_state = conflict_check_state()
        if not conflict_resolution_allowed(target_path, root, env_root, state=conflict_state):
            return "deny", parent_edit_reason(target, conflict_state["unavailable"])
    if "ask" in decisions:
        return "force_ask", external_edit_reason(target)
    return None, None


def antigravity_main():
    decision, reason = None, None
    try:
        payload = json.loads(sys.stdin.buffer.read().decode("utf-8"))
        call = payload.get("toolCall")
        name = call.get("name")
        args = call.get("args")
        args = args if isinstance(args, dict) else {}
        if name in ANTIGRAVITY_EDIT_TOOLS:
            decision, reason = antigravity_edit_decision(payload, args)
        elif name in {"run_command", "invoke_subagent"}:
            workspaces = payload.get("workspacePaths")
            normalized = {
                "cwd": payload.get("cwd") or (workspaces[0] if isinstance(workspaces, list) and workspaces else None),
                "conversationId": payload.get("conversationId"),
                "agent_id": payload.get("agent_id"),
            }
            if name == "run_command":
                normalized |= {
                    "tool_name": "Bash",
                    "tool_input": {"command": args.get("CommandLine")},
                    "workspacePaths": workspaces,
                }
            else:
                normalized |= {"tool_name": "Agent", "tool_input": {"prompt": args.get("Prompt")}}
            if name == "run_command" and sys.platform == "win32":
                reason = denial_reason(normalized, read_launches=powershell_launches)
            else:
                reason = denial_reason(normalized)
            decision = "deny" if reason else None
    except UnicodeDecodeError:
        decision, reason = "deny", "Hook input is not valid UTF-8."
    except Exception:  # Internal errors must not block an unrelated tool call.
        decision, reason = None, None
    output = {"decision": decision or "allow"}
    if reason:
        output["reason"] = f"odd-flow: {reason}"
    print(json.dumps(output))


def main():
    if ANTIGRAVITY:
        return antigravity_main()
    payload = json.loads(sys.stdin.buffer.read().decode("utf-8"))
    field = EDIT_PATH_FIELDS.get(payload.get("tool_name"))
    if CODEX and payload.get("tool_name") == "apply_patch":
        decision, reason = "deny", codex_patch_denial(payload)
    elif not CODEX and field:
        decision, reason = parent_edit_decision(payload, field)
    else:
        decision, reason = "deny", denial_reason(payload)
    if reason:
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": decision,
            "permissionDecisionReason": f"odd-flow: {reason}",
        }}))


if __name__ == "__main__":
    try:
        main()
    except UnicodeDecodeError:
        print("odd-flow: hook input is not valid UTF-8.", file=sys.stderr)
        sys.exit(2)
    except Exception:  # Internal errors must not block an unrelated tool call.
        if ANTIGRAVITY:
            print(json.dumps({"decision": "allow"}))
        sys.exit(0)
