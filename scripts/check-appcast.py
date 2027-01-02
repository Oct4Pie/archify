#!/usr/bin/env python3
"""Check that a new update feed adds exactly one release, the expected one,
and changes nothing else.

Prints the archive's signature from the feed, for sign_update to verify."""
import argparse
import os
import xml.etree.ElementTree as ElementTree

SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def contents(element):
    """Everything an element says, so that any change shows."""
    return (
        element.tag,
        element.attrib,
        (element.text or "").strip(),
        [contents(child) for child in element],
    )


def read_feed(path):
    """The feed's releases by build, and what it says about itself."""
    channel = ElementTree.parse(path).getroot().find("channel")
    if channel is None:
        raise SystemExit(f"{path}: not an update feed")
    items = {}
    for item in channel.iter("item"):
        build = item.findtext(f"{SPARKLE}version", "")
        if not build.isdigit() or int(build) in items:
            raise SystemExit(f"{path}: bad or repeated build {build!r}")
        items[int(build)] = item
    about = [contents(child) for child in channel if child.tag != "item"]
    return items, about


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name, meaning in (
        ("feed", "the new feed"),
        ("published", "the feed people have now"),
        ("archive", "the new release's archive"),
        ("version", "its version"),
        ("build", "its build number"),
        ("url", "where the archive will be downloaded from"),
        ("link", "the new release's page"),
    ):
        parser.add_argument(f"--{name}", required=True, help=meaning)
    args = parser.parse_args()

    feed, about = read_feed(args.feed)
    published, published_about = read_feed(args.published)
    build = int(args.build)
    if published and build <= max(published):
        raise SystemExit(f"Build {build} is not newer than the published ones.")
    new = feed.pop(build, None)
    if new is None:
        raise SystemExit(f"The feed has no build {build}.")
    if feed.keys() != published.keys():
        raise SystemExit("The feed adds or removes other releases.")
    for old, item in published.items():
        if contents(feed[old]) != contents(item):
            raise SystemExit(f"The feed changes published build {old}.")
    if about != published_about:
        raise SystemExit("The feed changes its own title, link or description.")

    enclosures = new.findall("enclosure")
    if len(enclosures) != 1:
        raise SystemExit("The new release needs exactly one archive.")
    enclosure = enclosures[0]
    for name, found, expected in (
        ("version", new.findtext(f"{SPARKLE}shortVersionString"), args.version),
        (
            "minimum macOS",
            new.findtext(f"{SPARKLE}minimumSystemVersion"),
            "12.0",
        ),
        ("link", new.findtext("link"), args.link),
        ("url", enclosure.get("url"), args.url),
        ("length", enclosure.get("length"), str(os.path.getsize(args.archive))),
    ):
        if found != expected:
            raise SystemExit(
                f"The new release has {name} {found!r}, expected {expected!r}."
            )

    # Release notes are optional, but may not be those of another release.
    downloads = args.url.rpartition("/")[0] + "/"
    for name in ("releaseNotesLink", "fullReleaseNotesLink"):
        for notes in new.findall(f"{SPARKLE}{name}"):
            address = (notes.text or "").strip()
            if address != args.link and not address.startswith(downloads):
                raise SystemExit(
                    f"The new release's {name} is for another release: "
                    f"{address!r}"
                )
    signature = enclosure.get(f"{SPARKLE}edSignature")
    if not signature:
        raise SystemExit("The new release has no signature.")
    print(signature)


if __name__ == "__main__":
    main()
