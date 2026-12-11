#!/usr/bin/env python3
"""
Extract all links from a webpage, or crawl a whole site (same domain).

Uses only the Python standard library (no pip installs needed).

Single page:
    python3 extract_links.py https://training.plm.automation.siemens.com/index.cfm
    python3 extract_links.py URL --internal            # same-domain links only
    python3 extract_links.py URL --external            # off-site links only
    python3 extract_links.py URL --all-tags            # also img/script/link/iframe/form srcs
    python3 extract_links.py URL --format csv -o links.csv

Crawl (follow same-domain links to child pages):
    python3 extract_links.py URL --crawl
    python3 extract_links.py URL --crawl --depth 3 --max-pages 500 --delay 2
    python3 extract_links.py URL --crawl --cookie "CFID=...; CFTOKEN=..."   # crawl as logged-in user
    python3 extract_links.py URL --crawl --format csv -o site_map.csv
"""

import argparse
import csv
import json
import re
import sys
import time
import urllib.error
import urllib.request
import urllib.robotparser
from collections import deque
from html.parser import HTMLParser
from urllib.parse import urljoin, urldefrag, urlparse

USER_AGENT = "Mozilla/5.0 (Macintosh; Intel Mac OS X) link-extractor/1.0"

# Attributes that carry URLs, per tag
ANCHOR_TAGS = {"a": "href", "area": "href"}
RESOURCE_TAGS = {
    "link": "href",
    "img": "src",
    "script": "src",
    "iframe": "src",
    "frame": "src",
    "source": "src",
    "video": "src",
    "audio": "src",
    "embed": "src",
    "form": "action",
}
SKIP_SCHEMES = ("javascript:", "mailto:", "tel:", "data:", "#")

# URLs the crawler will list but never fetch, because visiting them can
# change state (log you out, delete things) when crawling while logged in.
DEFAULT_SKIP = r"logout|log_out|signout|sign_out|sign-out|delete|remove|unsubscribe|cancel|cmd="


class LinkParser(HTMLParser):
    def __init__(self, base_url, tags):
        super().__init__(convert_charrefs=True)
        self.base_url = base_url
        self.tags = tags
        self.links = []           # list of dicts: url, tag, text
        self._open_anchor = None  # collects text inside <a>

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "base" and attrs.get("href"):
            self.base_url = urljoin(self.base_url, attrs["href"])
            return
        attr = self.tags.get(tag)
        if not attr:
            return
        raw = (attrs.get(attr) or "").strip()
        if not raw:
            return
        entry = {"url": raw, "tag": tag, "text": attrs.get("title") or attrs.get("alt") or ""}
        self.links.append(entry)
        if tag == "a":
            self._open_anchor = entry

    def handle_data(self, data):
        if self._open_anchor is not None:
            self._open_anchor["text"] += data

    def handle_endtag(self, tag):
        if tag == "a":
            self._open_anchor = None


def fetch(url, timeout, cookie=None):
    """Return (html or None, final_url, status). html is None for non-HTML responses."""
    headers = {"User-Agent": USER_AGENT, "Accept": "text/html,application/xhtml+xml"}
    if cookie:
        headers["Cookie"] = cookie
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        final_url = resp.geturl()  # after redirects
        ctype = resp.headers.get_content_type()
        if ctype not in ("text/html", "application/xhtml+xml"):
            return None, final_url, resp.status
        charset = resp.headers.get_content_charset() or "utf-8"
        return resp.read().decode(charset, errors="replace"), final_url, resp.status


def parse_links(html, page_url, all_tags=False, keep_special=False):
    """Return unique absolute links found in html, in page order."""
    tags = dict(ANCHOR_TAGS)
    if all_tags:
        tags.update(RESOURCE_TAGS)
    parser = LinkParser(page_url, tags)
    parser.feed(html)

    results, seen = [], set()
    for link in parser.links:
        raw = link["url"]
        if not keep_special and raw.lower().startswith(SKIP_SCHEMES):
            continue
        absolute, _ = urldefrag(urljoin(parser.base_url, raw))
        if absolute in seen:
            continue
        seen.add(absolute)
        results.append({
            "url": absolute,
            "tag": link["tag"],
            "text": " ".join(link["text"].split()),
        })
    return results


def extract_links(url, all_tags=False, keep_special=False, timeout=30, cookie=None):
    html, final_url, _ = fetch(url, timeout, cookie)
    if html is None:
        return [], final_url
    return parse_links(html, final_url, all_tags, keep_special), final_url


def load_robots(start_url, timeout):
    parts = urlparse(start_url)
    rp = urllib.robotparser.RobotFileParser()
    robots_url = f"{parts.scheme}://{parts.netloc}/robots.txt"
    try:
        req = urllib.request.Request(robots_url, headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            rp.parse(resp.read().decode("utf-8", errors="replace").splitlines())
    except urllib.error.HTTPError as e:
        # 4xx = no robots rules (allow all); 5xx = be safe and allow nothing
        rp.parse([] if e.code < 500 else ["User-agent: *", "Disallow: /"])
    except Exception:
        rp.parse([])
    return rp


def crawl(start_url, depth=2, max_pages=200, delay=1.0, all_tags=False, keep_special=False,
          timeout=30, cookie=None, skip=DEFAULT_SKIP, ignore_robots=False, verbose=True):
    """
    Breadth-first crawl of same-domain pages starting at start_url.

    Returns (links, host) where links is a list of dicts:
        url, tag, text, depth, found_on, status
    status is the HTTP status for pages that were fetched, or a reason it wasn't
    ("not fetched: depth", "not fetched: max-pages", "skipped: pattern", "blocked: robots.txt",
    "external", or an error message).
    """
    skip_re = re.compile(skip, re.I) if skip else None
    host = urlparse(start_url).netloc.lower()
    robots = None if ignore_robots else load_robots(start_url, timeout)

    found = {}  # url -> record (first time seen)
    queue = deque([(start_url, 0)])
    found[start_url] = {"url": start_url, "tag": "start", "text": "", "depth": 0,
                        "found_on": "", "status": "queued"}
    fetched = 0

    while queue:
        url, d = queue.popleft()
        rec = found[url]

        if fetched >= max_pages:
            rec["status"] = "not fetched: max-pages"
            continue
        if robots and not robots.can_fetch(USER_AGENT, url):
            rec["status"] = "blocked: robots.txt"
            continue

        if fetched and delay:
            time.sleep(delay)
        fetched += 1
        try:
            html, final_url, status = fetch(url, timeout, cookie)
            rec["status"] = status
            if final_url != url:
                rec["status"] = f"{status} -> {final_url}"
        except urllib.error.HTTPError as e:
            rec["status"] = e.code
            html = None
        except Exception as e:
            rec["status"] = f"error: {e}"
            html = None
        if verbose:
            print(f"[{fetched}/{max_pages}] depth {d}  {rec['status']}  {url}", file=sys.stderr)

        # Redirected off-site (e.g. to an SSO login page): don't harvest its links
        if html is None or urlparse(final_url).netloc.lower() != host:
            continue

        for link in parse_links(html, final_url, all_tags, keep_special):
            u = link["url"]
            if u in found:
                continue
            child = dict(link, depth=d + 1, found_on=url, status="")
            found[u] = child
            parsed = urlparse(u)
            if parsed.scheme not in ("http", "https") or parsed.netloc.lower() != host:
                child["status"] = "external"
            elif link["tag"] not in ANCHOR_TAGS:
                child["status"] = "resource"          # img/script/css: listed, not crawled
            elif skip_re and skip_re.search(u):
                child["status"] = "skipped: pattern"
            elif d + 1 > depth:
                child["status"] = "not fetched: depth"
            else:
                child["status"] = "queued"
                queue.append((u, d + 1))

    return list(found.values()), host


def main():
    ap = argparse.ArgumentParser(description="Extract all links from a webpage, or crawl a site.")
    ap.add_argument("url", help="Page URL to scan (start page when crawling)")
    scope = ap.add_mutually_exclusive_group()
    scope.add_argument("--internal", action="store_true", help="Only output links on the same domain")
    scope.add_argument("--external", action="store_true", help="Only output links to other domains")
    ap.add_argument("--all-tags", action="store_true",
                    help="Include img/script/css/iframe/form URLs, not just <a> links")
    ap.add_argument("--keep-special", action="store_true",
                    help="Keep mailto:, tel:, javascript: and #anchor links")
    ap.add_argument("--format", choices=["text", "csv", "json"], default="text")
    ap.add_argument("-o", "--output", help="Write to file instead of stdout")
    ap.add_argument("--timeout", type=int, default=30)
    ap.add_argument("--cookie", help='Cookie header to send, e.g. "CFID=123; CFTOKEN=abc" '
                                     "(copy from your browser to crawl as a logged-in user)")

    c = ap.add_argument_group("crawl options")
    c.add_argument("--crawl", action="store_true",
                   help="Follow same-domain links to child pages (breadth-first)")
    c.add_argument("--depth", type=int, default=2, help="How many clicks deep to follow (default 2)")
    c.add_argument("--max-pages", type=int, default=200, help="Stop after fetching this many pages (default 200)")
    c.add_argument("--delay", type=float, default=1.0, help="Seconds to wait between requests (default 1)")
    c.add_argument("--skip", default=DEFAULT_SKIP,
                   help=f"Regex of URLs never to fetch (default: {DEFAULT_SKIP!r}); pass '' to disable")
    c.add_argument("--ignore-robots", action="store_true", help="Don't obey robots.txt")
    c.add_argument("--quiet", action="store_true", help="Don't print crawl progress")
    args = ap.parse_args()

    try:
        if args.crawl:
            links, host = crawl(args.url, args.depth, args.max_pages, args.delay, args.all_tags,
                                args.keep_special, args.timeout, args.cookie, args.skip,
                                args.ignore_robots, verbose=not args.quiet)
            fields = ["url", "depth", "found_on", "status", "tag", "text"]
        else:
            links, final_url = extract_links(args.url, args.all_tags, args.keep_special,
                                             args.timeout, args.cookie)
            host = urlparse(final_url).netloc.lower()
            fields = ["url", "tag", "text"]
    except KeyboardInterrupt:
        sys.exit("Interrupted.")
    except Exception as e:
        sys.exit(f"Error fetching {args.url}: {e}")

    if args.internal:
        links = [l for l in links if urlparse(l["url"]).netloc.lower() == host]
    elif args.external:
        links = [l for l in links if urlparse(l["url"]).netloc.lower() not in ("", host)]

    out = open(args.output, "w", newline="", encoding="utf-8") if args.output else sys.stdout
    try:
        if args.format == "json":
            json.dump(links, out, indent=2)
            out.write("\n")
        elif args.format == "csv":
            w = csv.DictWriter(out, fieldnames=fields, extrasaction="ignore")
            w.writeheader()
            w.writerows(links)
        else:
            for l in links:
                out.write(l["url"] + "\n")
    finally:
        if args.output:
            out.close()

    if args.crawl:
        pages = sum(1 for l in links if isinstance(l["status"], int) or str(l["status"])[:1].isdigit())
        print(f"Crawled {pages} page(s); found {len(links)} unique link(s) from {args.url}", file=sys.stderr)
    else:
        print(f"Found {len(links)} unique link(s) on {args.url}", file=sys.stderr)


if __name__ == "__main__":
    main()
