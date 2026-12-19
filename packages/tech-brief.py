"""Collect a bounded candidate list for Latest news."""

import argparse
import concurrent.futures
import html
import ipaddress
import json
import re
import socket
import subprocess
import urllib.request
from datetime import UTC, datetime, timedelta
from functools import partial
from pathlib import Path
from urllib.parse import urlsplit

import feedparser

REPO = r"[A-Za-z0-9-]+/[A-Za-z0-9_.-]+"
RELEASE_LIMIT = 12
MAX_DOWNLOAD = 2_000_000
DEFAULT_DIR = Path.home() / ".local/share/tech-brief"


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "tech-brief/1.0"})
    with urllib.request.urlopen(request, timeout=8) as response:
        body = response.read(MAX_DOWNLOAD + 1)
    if len(body) > MAX_DOWNLOAD:
        raise ValueError("response exceeds 2 MB")
    return body


def compact(text, limit):
    return " ".join(text.split())[:limit]


def public_feed(url):
    # Pin curl to a validated public address and require the final feed URL.
    # This avoids fetching an internal destination through DNS changes or redirects.
    parsed = urlsplit(url)
    host = parsed.hostname
    if (
        candidate_url(url) is None
        or parsed.scheme != "https"
        or parsed.port not in (None, 443)
        or not host
        or not re.fullmatch(r"[a-z0-9.-]+", host)
    ):
        raise ValueError("expected a public HTTPS feed URL")
    addresses = {
        ipaddress.ip_address(info[4][0])
        for info in socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
    }
    if not addresses or any(
        not addr.is_global or addr.is_multicast for addr in addresses
    ):
        raise ValueError("feed hostname must resolve to public addresses")
    resolved = ",".join(
        f"[{addr}]" if addr.version == 6 else str(addr)
        for addr in sorted(addresses, key=lambda a: (a.version, int(a)))
    )
    response = subprocess.run(
        [
            "curl",
            "--disable",
            "--silent",
            "--globoff",
            "--show-error",
            "--fail",
            "--noproxy",
            "*",
            "--proto",
            "=https",
            "--max-time",
            "8",
            "--max-filesize",
            str(MAX_DOWNLOAD),
            "--resolve",
            f"{host}:443:{resolved}",
            "--",
            url,
        ],
        check=False,
        capture_output=True,
        timeout=10,
    )
    if response.returncode != 0:
        raise ValueError(f"feed fetch failed (curl {response.returncode})")
    return response.stdout


def read_feed(url, fetch_feed=fetch):
    document = feedparser.parse(
        fetch_feed(url),
        response_headers={"content-location": url, "content-type": "application/xml"},
    )
    if document.bozo or not document.version:
        raise ValueError("invalid RSS or Atom feed")
    return document


def feed_items(url, reason="", since=None, fetch_feed=fetch):
    document = read_feed(url, fetch_feed)
    items = []
    for entry in document.entries:
        item = {"title": entry.get("title", ""), "url": entry.get("link", "")}
        if since is not None:
            published = entry.get("published_parsed") or entry.get("updated_parsed")
            if published and datetime(*published[:6], tzinfo=UTC) < since:
                continue
            item["reason"] = reason
            item["excerpt"] = excerpt(entry.get("summary", ""))
        items.append(item)
    return items


def excerpt(content):
    return compact(html.unescape(re.sub(r"<[^>]+>", " ", content)), 360)


def watchlist(path):
    repositories, feeds = {}, {}
    warnings = []
    sections = set()
    section = None
    fence = None
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = line.strip()
        marker = re.match(r"(`{3,}|~{3,})(.*)", line)
        if fence:
            if marker and marker[1].startswith(fence[0]) and not marker[2].strip():
                fence = None
            continue
        if marker:
            fence = (marker[1], number)
            continue
        if re.match(r"#{1,2}\s", line):
            heading = re.fullmatch(
                r"##\s+(Manual|Inferred)(?:\s+#+)?", line, re.IGNORECASE
            )
            section = heading[1].lower() if heading else None
            if section:
                sections.add(section)
            continue
        if not line or line.startswith("###"):
            continue
        if not section and not re.match(r"[-*+]\s+", line):
            continue
        entry = re.fullmatch(
            r"(?:(?:[-*+])\s+)?(`[^`]+`|[^`\s]+)(?:\s+(?:(?:—|–|-)\s+)?(.+))?",
            line,
        )
        if not entry:
            if not section:
                continue
            warnings.append(
                {
                    "line": number,
                    "error": "expected a repository or feed, optionally followed by a dash and reason",
                }
            )
            continue
        target = entry[1].strip("`")
        reason = entry[2] or ""
        if re.fullmatch(REPO, target):
            if not section:
                warnings.append(
                    {
                        "line": number,
                        "error": "repositories belong under Manual or Inferred",
                    }
                )
                continue
            if section == "inferred":
                reason = re.sub(
                    r"(?:^|\s)\[\[[^]]+\]\](?:\s+\[\[[^]]+\]\])*$", "", reason
                )
            repositories.setdefault(target.lower(), compact(reason, 180))
        elif target.startswith("https://") and candidate_url(target):
            if section == "manual":
                feeds.setdefault(target, compact(reason, 180))
            else:
                warnings.append(
                    {"line": number, "error": "feed URLs belong under Manual"}
                )
        elif section:
            warnings.append(
                {
                    "line": number,
                    "error": "expected GitHub owner/repo or a public HTTPS feed URL",
                }
            )
    if fence:
        warnings.append({"line": fence[1], "error": "unclosed Markdown code fence"})
    for missing in ("manual", "inferred"):
        if missing not in sections:
            warnings.append({"error": f"missing the ## {missing.title()} section"})
    return repositories, feeds, warnings


def releases(repo, reason, previous, checked_at):
    document = read_feed(f"https://github.com/{repo}/releases.atom")
    canonical = document.feed.get("link", "")
    canonical_repo = re.fullmatch(
        r"https://github\.com/(" + REPO + r")/releases", canonical
    )
    release_prefix = f"https://github.com/{canonical_repo[1] if canonical_repo else repo}/releases/tag/"
    candidates = []
    for entry in document.entries:
        updated = entry.get("updated")
        url = entry.get("link", "")
        if not updated or not url.lower().startswith(release_prefix.lower()):
            raise ValueError("unexpected release entry")
        timestamp = datetime.fromisoformat(updated).astimezone(UTC).isoformat()
        if (timestamp, url) <= previous or timestamp >= checked_at:
            continue
        candidates.append(
            {
                "title": f"{repo}: {entry.get('title', '')}",
                "url": url,
                "updated": timestamp,
                "reason": reason,
                "excerpt": excerpt(entry.get("summary", "")),
            }
        )
    return candidates


def candidate_url(url):
    if not isinstance(url, str) or len(url) > 512 or any(c.isspace() for c in url):
        return None
    try:
        parsed = urlsplit(url)
        if (
            parsed.scheme in ("http", "https")
            and parsed.hostname
            and parsed.username is None
        ):
            return url.rstrip("/")
    except ValueError:
        pass
    return None


def collect(sources, seen, max_per_source=None):
    results = []
    errors = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        jobs = {name: pool.submit(fetch_items) for name, fetch_items in sources.items()}
        for name, job in jobs.items():
            try:
                items = job.result()
            except (
                OSError,
                ValueError,
                KeyError,
                TypeError,
                subprocess.TimeoutExpired,
            ) as exc:
                errors.append({"source": name, "error": compact(str(exc), 160)})
                continue
            added = 0
            for item in items:
                url = candidate_url(item["url"])
                if url is None or url in seen or not isinstance(item["title"], str):
                    continue
                seen.add(url)
                item["title"] = compact(item["title"], 160)
                results.append({"source": name, **item})
                added += 1
                if added == max_per_source:
                    break
    return results, errors


def release_key(item):
    return item["updated"], item["url"]


def release_batch(items, repositories, errors, checks, checked_at):
    # Process older releases first so a busy project cannot strand an older release.
    items.sort(key=release_key)
    candidates = items[:RELEASE_LIMIT]
    deferred = {item["source"] for item in items[RELEASE_LIMIT:]}
    failed = {error["source"] for error in errors}
    checkpoints = dict(checks)
    for repo in repositories.keys() - failed - deferred:
        checkpoints[repo] = (checked_at, "")
    for item in candidates:
        if item["source"] in deferred:
            checkpoints[item["source"]] = release_key(item)
    return candidates[::-1], checkpoints


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--watchlist",
        type=Path,
        default=Path.home() / "basic-memory/notes/release-watchlist.md",
    )
    parser.add_argument("--seen", type=Path, default=DEFAULT_DIR / "seen.txt")
    parser.add_argument(
        "--since",
        type=datetime.fromisoformat,
        default=datetime.now(UTC) - timedelta(days=1),
    )
    parser.add_argument(
        "--checkpoints", type=Path, default=DEFAULT_DIR / "release-checkpoints.json"
    )
    args = parser.parse_args()
    if args.since.tzinfo is None:
        parser.error("--since must include a UTC offset")
    checked_at = datetime.now(UTC).isoformat()
    seen = set()
    if args.seen.exists():
        seen = {
            line.rsplit("\t", 1)[-1].rstrip("/")
            for line in args.seen.read_text().splitlines()
        }

    custom_feeds = {}
    watchlist_warnings = []
    source = "watchlist"
    try:
        repositories, custom_feeds, watchlist_warnings = watchlist(args.watchlist)
        source = "release checkpoints"
        saved_checks = (
            json.loads(args.checkpoints.read_text())
            if args.checkpoints.exists()
            else {}
        )
        if not isinstance(saved_checks, dict) or any(
            not isinstance(value, list)
            or len(value) != 2
            or not all(isinstance(part, str) for part in value)
            for value in saved_checks.values()
        ):
            raise ValueError("expected per-repository release checkpoints")
    except (OSError, ValueError) as exc:
        release_items = []
        release_errors = [{"source": source, "error": compact(str(exc), 160)}]
        checkpoints = None
    else:
        initial = (args.since.astimezone(UTC).isoformat(), "")
        checks = {repo: tuple(saved_checks.get(repo, initial)) for repo in repositories}
        release_sources = {
            repo: partial(releases, repo, reason, checks[repo], checked_at)
            for repo, reason in repositories.items()
        }
        release_items, release_errors = collect(release_sources, seen)
        release_items, checkpoints = release_batch(
            release_items, repositories, release_errors, checks, checked_at
        )
        if watchlist_warnings or release_errors:
            # A skipped repo may be a typo. Advance healthy feeds and keep the rest.
            checkpoints = saved_checks | checkpoints
    discovery_sources = {
        "Hacker News": partial(feed_items, "https://news.ycombinator.com/rss"),
        "Show HN": partial(feed_items, "https://news.ycombinator.com/showrss"),
        "Lobsters": partial(feed_items, "https://lobste.rs/rss"),
        "GitHub Trending daily": partial(
            feed_items,
            "https://mshibanami.github.io/GitHubTrendingRSS/daily/all.xml",
            fetch_feed=public_feed,
        ),
        "GitHub Trending weekly": partial(
            feed_items,
            "https://mshibanami.github.io/GitHubTrendingRSS/weekly/all.xml",
            fetch_feed=public_feed,
        ),
    }
    manual_sources = {
        url: partial(feed_items, url, reason, args.since, fetch_feed=public_feed)
        for url, reason in custom_feeds.items()
    }
    manual_items, manual_errors = collect(manual_sources, seen.copy(), 3)
    manual_items = manual_items[:12]
    seen.update(item["url"].rstrip("/") for item in manual_items)
    discovery_items, discovery_errors = collect(discovery_sources, seen, 5)
    print(
        json.dumps(
            {
                "release_checkpoints": checkpoints,
                "releases": release_items,
                "discovery": manual_items + discovery_items,
                "release_errors": release_errors[:8],
                "watchlist_warnings": watchlist_warnings[:8],
                "discovery_errors": discovery_errors + manual_errors[:8],
            },
            ensure_ascii=False,
        )
    )


if __name__ == "__main__":
    main()
