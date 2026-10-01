#!/usr/bin/env python3
"""Install/enable the bridge without editing extension binaries or chat history."""
import argparse
import datetime
import json
import os
from pathlib import Path
import sys
import tempfile


def clean_jsonc(source):
    chars = list(source)
    i = 0
    quoted = False
    while i < len(chars):
        c = chars[i]
        if quoted:
            if c == "\\":
                i += 2
                continue
            if c == '"':
                quoted = False
        elif c == '"':
            quoted = True
        elif source.startswith("//", i):
            end = source.find("\n", i)
            end = len(chars) if end < 0 else end
            chars[i:end] = " " * (end - i)
            i = end
            continue
        elif source.startswith("/*", i):
            end = source.find("*/", i + 2)
            if end < 0:
                raise ValueError("Unterminated settings comment")
            end += 2
            chars[i:end] = ["\n" if x == "\n" else " " for x in chars[i:end]]
            i = end
            continue
        i += 1
    return "".join(chars)


def spans(source):
    """Find top-level property value spans while preserving comments and formatting."""
    clean = clean_jsonc(source)
    decoder = json.JSONDecoder()
    i = clean.index("{") + 1
    result = {}
    while True:
        while i < len(clean) and (clean[i].isspace() or clean[i] == ','):
            i += 1
        if i >= len(clean):
            raise ValueError("Unterminated settings object")
        if clean[i] == '}':
            if clean[i + 1:].strip():
                raise ValueError("Unexpected text after settings")
            return result, i, clean
        key, i = decoder.raw_decode(clean, i)
        if not isinstance(key, str) or key in result:
            raise ValueError("Settings contain invalid/duplicate top-level keys")
        while clean[i].isspace():
            i += 1
        if clean[i] != ':':
            raise ValueError("Invalid settings property")
        i += 1
        while clean[i].isspace():
            i += 1
        start = i
        # Skip the complete value, including nested JSONC arrays/objects.
        depth = 0
        quoted = False
        while i < len(clean):
            c = clean[i]
            if quoted:
                if c == '\\':
                    i += 2
                    continue
                if c == '"':
                    quoted = False
            elif c == '"':
                quoted = True
            elif c in '[{':
                depth += 1
            elif c in ']}':
                if depth == 0:
                    break
                depth -= 1
            elif c == ',' and depth == 0:
                break
            i += 1
        end = i
        while end > start and clean[end - 1].isspace():
            end -= 1
        result[key] = (start, end)


def set_properties(source, values):
    locations, close, clean = spans(source)
    replacements = [(locations[k][0], locations[k][1], json.dumps(v))
                    for k, v in values.items() if k in locations]
    missing = {k: v for k, v in values.items() if k not in locations}
    if missing:
        before = clean[:close].rstrip()
        comma = "" if before.endswith(("{", ",")) else ","
        addition = comma + "\n" + ",\n".join("    " + json.dumps(k) + ": " + json.dumps(v)
                                               for k, v in missing.items()) + "\n"
        replacements.append((close, close, addition))
    for start, end, value in sorted(replacements, reverse=True):
        source = source[:start] + value + source[end:]
    spans(source)  # Validate before writing anything.
    return source


def remove_property(source, key):
    locations, _, clean = spans(source)
    if key not in locations:
        return source
    value_start, end = locations[key]
    start = clean.rfind(json.dumps(key), 0, value_start)
    if start < 0:
        raise ValueError("Cannot locate settings property " + key)
    cursor = end
    while cursor < len(clean) and clean[cursor].isspace():
        cursor += 1
    if cursor < len(clean) and clean[cursor] == ',':
        source = source[:start] + source[end:cursor] + source[cursor + 1:]
    else:
        cursor = start - 1
        while cursor >= 0 and clean[cursor].isspace():
            cursor -= 1
        if cursor >= 0 and clean[cursor] == ',':
            source = source[:cursor] + source[cursor + 1:start] + source[end:]
        else:
            source = source[:start] + source[end:]
    spans(source)
    return source


def atomic_write(path, text, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink():
        raise ValueError("Refusing to replace symlink: " + str(path))
    fd, name = tempfile.mkstemp(prefix=".ramcleaner-", dir=path.parent)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w") as target:
            target.write(text)
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def install(home, enable=False):
    folder = home / "Library/Application Support/RamCleaner/AgentBridge"
    settings = home / "Library/Application Support/Code/User/settings.json"
    source = settings.read_text() if settings.exists() else "{}\n"
    locations, _, clean = spans(source)
    current = {key: json.loads(clean[start:end]) for key, (start, end) in locations.items()
               if key in ("chatgpt.cliExecutable", "claudeCode.claudeProcessWrapper")}
    extensions = home / ".vscode/extensions"
    codex = list(extensions.glob("openai.chatgpt-*/bin/macos-aarch64/codex"))
    claude = list(extensions.glob("anthropic.claude-code-*/resources/native-binary/claude"))
    values = {}
    config = {}
    if codex:
        configured = current.get("chatgpt.cliExecutable")
        ours = str(folder / "codex-bridge")
        if configured and configured != ours:
            if not Path(configured).is_file():
                raise ValueError("Configured Codex executable is missing")
            config["codexBinary"] = configured
            config["bundledCodex"] = False
        elif configured == ours and (folder / "config.json").exists():
            config = json.loads((folder / "config.json").read_text())
        else:
            config["codexBinary"] = str(max(codex, key=lambda p: p.stat().st_mtime))
            config["bundledCodex"] = True
        values["chatgpt.cliExecutable"] = ours
    if claude:
        ours = str(folder / "claude-bridge")
        configured = current.get("claudeCode.claudeProcessWrapper")
        if configured and configured != ours:
            raise ValueError("An existing Claude process wrapper is configured; leave it in place and configure the bridge manually")
        values["claudeCode.claudeProcessWrapper"] = ours
    if not values:
        raise ValueError("No local Apple Silicon VS Code Codex/Claude extension binaries found")
    changed = set_properties(source, values)
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    if folder.is_symlink() or folder.stat().st_uid != os.getuid():
        raise ValueError("Untrusted bridge directory")
    folder.chmod(0o700)
    bridge = (Path(__file__).resolve().parent / "bridge.py").read_text()
    atomic_write(folder / "bridge.py", bridge, 0o700)
    atomic_write(folder / "config.json", json.dumps(config) + "\n")
    for provider in ("codex", "claude"):
        # Launchers use the exact tested Python executable, independent of VS Code's PATH.
        script = ('#!' + sys.executable + '\nimport sys\nsys.path.insert(0, '
                  + repr(str(folder)) + ')\nfrom bridge import main\nmain(' + repr(provider) + ')\n')
        atomic_write(folder / (provider + "-bridge"), script, 0o700)
    # Record original property values for a targeted uninstall, without overwriting them on reinstall.
    restore = folder / "previous-settings.json"
    if enable:
        previous = json.loads(restore.read_text()) if restore.exists() else {}
        for key in values:
            if key not in previous:
                previous[key] = {"present": key in current, "value": current.get(key)}
        recorded = json.dumps(previous) + "\n"
        if not restore.exists() or restore.read_text() != recorded:
            atomic_write(restore, recorded)
    if enable and changed != source:
        if settings.exists():
            stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f")
            backup = folder / ("settings-backup-" + stamp + ".jsonc")
            atomic_write(backup, source)
        atomic_write(settings, changed, settings.stat().st_mode & 0o777 if settings.exists() else 0o600)
    return values, folder


def disable(home):
    folder = home / "Library/Application Support/RamCleaner/AgentBridge"
    settings = home / "Library/Application Support/Code/User/settings.json"
    restore = folder / "previous-settings.json"
    if not restore.exists():
        return
    previous = json.loads(restore.read_text())
    if settings.exists():
        source = settings.read_text()
        locations, _, clean = spans(source)
        values = {}
        remove = []
        for key, saved in previous.items():
            if key in locations:
                start, end = locations[key]
                if json.loads(clean[start:end]) == str(folder / ("codex-bridge" if key.startswith("chatgpt") else "claude-bridge")):
                    if saved["present"]:
                        values[key] = saved["value"]
                    else:
                        remove.append(key)
        restored = set_properties(source, values)
        for key in remove:
            restored = remove_property(restored, key)
        if restored != source:
            atomic_write(settings, restored, settings.stat().st_mode & 0o777)
    restore.unlink()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--enable", action="store_true", help="Enable wrappers in VS Code user settings")
    parser.add_argument("--disable", action="store_true", help="Restore prior bridge settings without changing other preferences")
    args = parser.parse_args()
    home = Path.home()
    if args.disable:
        disable(home)
        print("AI chat bridge disabled. Reopen chats or reload VS Code when your current work is finished.")
    else:
        values, folder = install(home, args.enable)
        if args.enable:
            print("AI chat bridge enabled. Existing chats are unchanged. Reopen chats or reload VS Code when current work is finished. Claude's wrapper mode may use Manual permission mode unless an explicit mode is selected. Previous settings were backed up.")
        else:
            print(json.dumps(values, indent=2))


if __name__ == "__main__":
    main()
