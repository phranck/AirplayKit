#!/usr/bin/env python3
"""
Gives every page of the generated reference the site's stylesheet and its dark look.

Swift-DocC-Render writes one shell per page, so whatever is to apply everywhere
has to stand in each of them. There is no hook for this in docc.

The renderer reads its color scheme from the browser's storage, so a script
ahead of it writes "dark" there. The attribute on the body holds the same answer
until the renderer has started.

Usage: dress-reference.py <directory> <stylesheet-href>
"""

import sys
from pathlib import Path

SCHEME_KEY = "developer.setting.preferredColorScheme"
"""The name under which Swift-DocC-Render stores the chosen color scheme."""

SCHEME_SCRIPT = (
    '<meta name="color-scheme" content="dark">'
    f'<script>try {{ localStorage.setItem("{SCHEME_KEY}", "dark"); }} catch (error) {{}}</script>'
)
FOLLOWS_SYSTEM = '<body data-color-scheme="auto">'
ALWAYS_DARK = '<body data-color-scheme="dark">'


def dress(text: str, link: str) -> str:
    """Returns a page with the dark scheme and the stylesheet link in it."""
    return text.replace("</head>", f"{SCHEME_SCRIPT}{link}</head>", 1).replace(FOLLOWS_SYSTEM, ALWAYS_DARK, 1)


def main() -> int:
    """Dresses every page below the directory and fails where a page does not have the expected shell."""
    if len(sys.argv) != 3:
        print(__doc__.strip(), file=sys.stderr)
        return 2

    root = Path(sys.argv[1])
    link = f'<link rel="stylesheet" href="{sys.argv[2]}">'
    pages = [page for page in root.rglob("index.html") if link not in page.read_text(encoding="utf-8")]

    for page in pages:
        text = page.read_text(encoding="utf-8")
        if "</head>" not in text or FOLLOWS_SYSTEM not in text:
            print(f"{page} does not have the shell this script expects", file=sys.stderr)
            return 1

        page.write_text(dress(text, link), encoding="utf-8")

    print(f"stylesheet and dark scheme added to {len(pages)} page(s)")

    return 0 if pages else 1


if __name__ == "__main__":
    sys.exit(main())
