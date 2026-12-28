"""Build standalone installers, the embedded panel/relay and the panel updater."""
import json
from pathlib import Path
import re
import shlex
import sys

ROOT = Path(__file__).resolve().parent
LOCALES = ("zh_TW", "ja", "en")
ENTRY_POINTS = {"installer", "panel", "relay", "updater"}
INCLUDE = re.compile(r"^# include: ([a-z_]+)$", re.M)
CHINESE = re.compile(r"[\u3400-\u9fff]")
TRANSLATIONS = {
    code: json.loads((ROOT / "locales" / (code + ".json")).read_text(encoding="utf-8"))
    for code in LOCALES
}
KEYS = set(TRANSLATIONS["en"])
for code, table in TRANSLATIONS.items():
    if set(table) != KEYS:
        sys.exit(f"{code} catalog differs: {set(table) ^ KEYS}")
    if any(not value or "\n" in value for value in table.values()):
        sys.exit(f"Empty or multiline translation in {code}")

# The Chinese UI text is the lookup key. Prefer full prompts over shorter
# labels. Substitutions only refer to data, never to translated shell code.
MESSAGES = re.compile("|".join(map(re.escape, sorted(KEYS, key=lambda k: (-len(k), k)))))
used = set()


def source(name):
    return (ROOT / "src" / (name + ".sh")).read_text(encoding="utf-8")


def render(entry, prompt=False):
    messages = {}
    nested = {}

    def expand(name):
        def include(match):
            child = match[1]
            if child in ENTRY_POINTS:
                nested[child] = render(child).rstrip()
                return "# embedded: " + child
            if child == "language":
                return "# runtime: language"
            return expand(child).rstrip()

        return INCLUDE.sub(include, source(name))

    def lookup(match):
        key = match[0]
        used.add(key)
        return "${SB_TEXT[%d]}" % messages.setdefault(key, len(messages))

    lines = []
    for line in expand(entry).splitlines():
        if CHINESE.search(line) and not line.lstrip().startswith("#"):
            code, marker, comment = line.partition("  # ")
            code = MESSAGES.sub(lookup, code)
            if CHINESE.search(code):
                sys.exit(f"Missing translation in {entry}: {code}")
            line = code + marker + comment
        lines.append(line)
    body = "\n".join(lines) + "\n"
    cases = ["    case \"$LANG_CODE\" in"]
    for code in ("zh_CN", *LOCALES):
        cases.append(f"        {code}) SB_TEXT=(")
        for key in messages:
            value = key if code == "zh_CN" else TRANSLATIONS[code][key]
            cases.append("            " + shlex.quote(value))
        cases.append("        ) ;;")
    cases.append("    esac")
    runtime = source("language").replace("    # generated: messages", "\n".join(cases))
    runtime = runtime.replace("ask=0 # generated: language prompt", "ask=" + str(int(prompt)))
    body = body.replace("# runtime: language", runtime.rstrip())
    for name, script in nested.items():
        body = body.replace("# embedded: " + name, script)
    return body


def main():
    single = render("installer")
    multi = render("installer", prompt=True)
    updater = render("updater")
    if KEYS - used:
        sys.exit(f"Unused messages: {sorted(KEYS - used)}")
    for name, text in (("install.sh", single), ("install-multilingual.sh", multi),
                       ("update-menu.sh", updater)):
        path = ROOT / name
        data = text.encode()
        if "--check" in sys.argv:
            if path.read_bytes() != data:
                sys.exit(f"Run python3 build.py and commit {name}")
        else:
            path.write_bytes(data)


if __name__ == "__main__":
    main()
