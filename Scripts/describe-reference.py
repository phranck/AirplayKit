#!/usr/bin/env python3
"""
Gives every page of the generated reference its own search metadata, and writes the sitemap.

Swift-DocC-Render delivers the same head for every page and fills in the title
with a script. A service that previews a link runs no script, so it would see
one page called "Documentation" everywhere. This writes the title, the
description and the address of each page into its HTML. They come from the data
file that DocC writes for the page.

Usage: describe-reference.py <site-directory> <site-address>
"""

import json
import sys
from html import escape
from pathlib import Path
from urllib.parse import quote

GENERIC_TITLE = "<title>Documentation</title>"
"""The title that every page of the reference is delivered with."""

PREVIEW_PICTURE = "images/social-preview.png"
SITE_NAME = "AirplayKit"
DESCRIPTION_LIMIT = 160
"""Search engines cut a description off at about this many characters."""


def plain_text(parts: list, references: dict) -> str:
    """Returns DocC's inline content as text without markup."""
    words = []
    for part in parts:
        if part["type"] == "reference":
            words.append(references.get(part["identifier"], {}).get("title", ""))
        elif "inlineContent" in part:
            words.append(plain_text(part["inlineContent"], references))
        else:
            words.append(part.get("text", part.get("code", "")))
    return "".join(words)


def shorten(text: str) -> str:
    """Returns the text, cut at a word where it is longer than a search result shows."""
    text = " ".join(text.split())
    if len(text) <= DESCRIPTION_LIMIT:
        return text
    return text[: DESCRIPTION_LIMIT - 3].rsplit(" ", 1)[0].rstrip(",;:.") + "..."


def full_name(data: dict) -> str:
    """Returns the page's name, with its type in front where the name alone does not say it."""
    name = data["metadata"]["title"]
    paths = data.get("hierarchy", {}).get("paths", [])
    if not paths or data["metadata"].get("role") == "article":
        return name

    owners = [data["references"][step]["title"] for step in paths[0] if step in data["references"]]
    owners = [owner for owner in owners if owner != SITE_NAME and not owner.endswith("Implementations")]
    if not owners or name.startswith(f"{owners[-1]}."):
        return name
    return f"{owners[-1]} {name}" if name.endswith("Implementations") else f"{owners[-1]}.{name}"


def describe(data: dict) -> tuple[str, str]:
    """Returns the title and the description of a page from its data file."""
    name = full_name(data)
    kind = data["metadata"].get("roleHeading", "Article")
    title = f"{SITE_NAME} API reference" if name == SITE_NAME else f"{name} | {SITE_NAME} API reference"
    summary = plain_text(data.get("abstract", []), data.get("references", {}))
    return title, shorten(summary or f"{name}: {kind} in the {SITE_NAME} API reference.")


def head(title: str, description: str, address: str, picture: str) -> str:
    """Returns the elements that describe one page to search engines and social networks."""
    title, description, address = escape(title), escape(description), escape(address)
    return (
        f"<title>{title}</title>"
        f'<meta name="description" content="{description}">'
        f'<link rel="canonical" href="{address}">'
        '<meta property="og:type" content="article">'
        f'<meta property="og:site_name" content="{SITE_NAME}">'
        f'<meta property="og:title" content="{title}">'
        f'<meta property="og:description" content="{description}">'
        f'<meta property="og:url" content="{address}">'
        f'<meta property="og:image" content="{picture}">'
        '<meta name="twitter:card" content="summary_large_image">'
    )


def main() -> int:
    """Describes every page and lists it in the sitemap, and fails where a page has no data or an unknown head."""
    if len(sys.argv) != 3:
        print(__doc__.strip(), file=sys.stderr)
        return 2

    site, address = Path(sys.argv[1]), sys.argv[2].rstrip("/")
    addresses = [f"{address}/"]

    for page in sorted((site / "docs" / "documentation").rglob("index.html")):
        path = page.parent.relative_to(site / "docs")
        data_file = site / "docs" / "data" / f"{path}.json"
        text = page.read_text(encoding="utf-8")
        if GENERIC_TITLE not in text or not data_file.exists():
            print(f"{page} has no data file or not the head this script expects", file=sys.stderr)
            return 1

        title, description = describe(json.loads(data_file.read_text(encoding="utf-8")))
        page_address = f"{address}/docs/{quote(path.as_posix())}/"
        page.write_text(
            text.replace(GENERIC_TITLE, head(title, description, page_address, f"{address}/{PREVIEW_PICTURE}"), 1),
            encoding="utf-8",
        )
        addresses.append(page_address)

    entries = "".join(f"  <url><loc>{escape(entry)}</loc></url>\n" for entry in addresses)
    (site / "sitemap.xml").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        f'<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n{entries}</urlset>\n',
        encoding="utf-8",
    )
    print(f"metadata added to {len(addresses) - 1} page(s), sitemap lists {len(addresses)}")

    return 0 if len(addresses) > 1 else 1


if __name__ == "__main__":
    sys.exit(main())
