"""Assemble the self-contained Bash installer and its two embedded scripts."""
from pathlib import Path
import re
import sys

root = Path(__file__).resolve().parent


def render(name):
    source = (root / "src" / (name + ".sh")).read_text(encoding="utf-8")
    return re.sub(r"^# include: ([a-z_]+)$", lambda m: render(m[1]).rstrip(), source, flags=re.M)


output = root / "install.sh"
data = render("installer").encode()
if "--check" in sys.argv:
    if output.read_bytes() != data:
        sys.exit("Run python3 build.py and commit install.sh")
else:
    output.write_bytes(data)
