"""Restricted GitHub HTTP access: requests, rate limits, ETag cache and web resources."""

import contextlib
import json
import math
import re
import time
from collections.abc import Callable
from http.client import HTTPException, HTTPMessage
from pathlib import Path
from threading import Event, Lock
from typing import IO, Any
from urllib.error import HTTPError, URLError
from urllib.parse import quote, unquote, urlsplit
from urllib.request import HTTPRedirectHandler, OpenerDirector, Request, build_opener

from appglider import APP_VERSION
from appglider.core.catalog import App
from appglider.core.catalogfile import MAX_BYTES
from appglider.core.storage import atomic_bytes, atomic_json
from appglider.github import status as github_status
from appglider.github.versions import check_cancel, release_version

RETRY_DELAYS = (0.5, 1.5)


RETRY_STATUSES = (500, 502, 503, 504)


_RETRY_AFTER: dict[str, float] = {}


_RETRY_LOCK = Lock()


ETAG_ENTRIES = 200


ETAG_BODY_LIMIT = 512 * 1024


_ETAG_LOCK = Lock()


_ETAG_FILE: Path | None = None


_ETAG_CACHE: tuple[Path, tuple[int, int, int] | None, dict[str, Any], dict[str, int]] | None = None


MAX_METADATA = 4 * 1024 * 1024


class MissingResource(ValueError):
    """A GitHub resource returned HTTP 404."""


class MetadataTooLarge(ValueError):
    """An answer larger than AppGlider reads; asking for less may fit."""


def valid_url(url: str) -> bool:
    parsed = urlsplit(url)
    return (
        parsed.scheme == "https"
        and parsed.netloc
        in {
            "api.github.com",
            "github.com",
            "raw.githubusercontent.com",
            "release-assets.githubusercontent.com",
            "objects.githubusercontent.com",
            "github-releases.githubusercontent.com",
        }
        and not parsed.username
        and not parsed.password
    )


class GitHubRedirect(HTTPRedirectHandler):
    def redirect_request(
        self, req: Request, fp: IO[bytes], code: int, msg: str, headers: HTTPMessage, newurl: str
    ) -> Request | None:
        if not valid_url(newurl):
            raise ValueError("GitHub redirected to an untrusted download location.")
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new is not None and urlsplit(req.full_url).netloc != urlsplit(newurl).netloc:
            # Credentials and cache validators belong to the host they were meant for.
            for name in list(new.headers):
                if name.lower() in ("authorization", "if-none-match"):
                    del new.headers[name]
        return new


class NoRedirect(HTTPRedirectHandler):
    """Report a redirect instead of following it, so its destination can be read."""

    def redirect_request(
        self, req: Request, fp: IO[bytes], code: int, msg: str, headers: HTTPMessage, newurl: str
    ) -> Request | None:
        return None


class RateLimited(ValueError):
    def __init__(self, host: str, retry_at: float) -> None:
        self.host = host
        self.retry_at = retry_at
        minutes = max(1, math.ceil((retry_at - time.time()) / 60))
        unit = "minute" if minutes == 1 else "minutes"
        super().__init__(
            f"GitHub's request limit was reached. Try again in about {minutes} {unit}. "
            "Apps you have installed keep working."
        )


UNREACHABLE = "Could not reach GitHub. Check your connection and try again."


class Unreachable(ValueError):
    """GitHub could not be reached at all; the text is `UNREACHABLE`."""

    def __init__(self) -> None:
        super().__init__(UNREACHABLE)


class ServerError(ValueError):
    """GitHub failed on its side (HTTP 5xx)."""

    def __init__(self, code: int) -> None:
        self.code = code
        super().__init__(status_text(code))


def status_text(code: int) -> str:
    """A plain sentence for an HTTP error status from GitHub."""
    if code >= 500:
        return (
            f"GitHub is having a problem on its side (HTTP {code}). "
            "Nothing is wrong with your setup; try again later."
        )
    return f"GitHub answered HTTP {code}."


def timed_out(error: Exception) -> bool:
    reason = error.reason if isinstance(error, URLError) else error
    return isinstance(reason, TimeoutError)


def _pause(seconds: float, cancel: Event | None) -> None:
    """Wait before a retry; a cancel request ends the wait at once."""
    if cancel is None:
        time.sleep(seconds)
        return
    cancel.wait(seconds)
    check_cancel(cancel)


def request(url: str, *, method: str = "GET", etag: str = "", cancel: Event | None = None) -> Any:
    if not valid_url(url):
        raise ValueError("Refusing an untrusted download location.")
    host = urlsplit(url).netloc
    with _RETRY_LOCK:
        retry_at = _RETRY_AFTER.get(host, 0)
    if retry_at > time.time():
        raise RateLimited(host, retry_at)
    headers = {"User-Agent": f"AppGlider/{APP_VERSION}"}
    if etag:
        headers["If-None-Match"] = etag
    req = Request(url, headers=headers, method=method)
    for attempt in range(len(RETRY_DELAYS) + 1):
        if cancel is not None:
            check_cancel(cancel)
        try:
            return _open(req, host)
        except HTTPError as error:
            if error.code in RETRY_STATUSES and attempt < len(RETRY_DELAYS):
                error.close()
                _pause(RETRY_DELAYS[attempt], cancel)
                continue
            if error.code >= 500:
                code = error.code
                error.close()
                raise ServerError(code) from error
            raise
        except (URLError, OSError, HTTPException) as error:
            if timed_out(error) and attempt < len(RETRY_DELAYS):
                _pause(RETRY_DELAYS[attempt], cancel)
                continue
            raise Unreachable from error
    raise AssertionError("unreachable")  # pragma: no cover


_OPENERS: dict[type[HTTPRedirectHandler], tuple[Callable[..., OpenerDirector], OpenerDirector]] = {}


def _opener(handler: type[HTTPRedirectHandler] | None = None) -> OpenerDirector:
    """Share one stateless opener per redirect rule; rebuild if the factory is replaced."""
    kind = handler or GitHubRedirect
    cached = _OPENERS.get(kind)
    if cached is None or cached[0] is not build_opener:
        cached = (build_opener, build_opener(kind()))
        _OPENERS[kind] = cached
    return cached[1]


def _open(req: Request, host: str) -> Any:
    try:
        response = _opener().open(req, timeout=20)
        if host == "api.github.com":
            github_status.observe_headers(dict(response.headers.items()))
        return response
    except HTTPError as error:
        if host == "api.github.com":
            github_status.observe_headers(dict(error.headers.items()))
        if error.code in (403, 429):
            limited = (
                error.code == 429
                or error.headers.get("X-RateLimit-Remaining") == "0"
                or error.headers.get("Retry-After") is not None
            )
            if not limited:
                limited = b"rate limit" in error.read(4096).lower()
            if limited:
                now = time.time()
                retry_at = now + 60
                with contextlib.suppress(ValueError, TypeError):
                    retry_at = max(retry_at, float(error.headers.get("X-RateLimit-Reset", 0)))
                with contextlib.suppress(ValueError, TypeError):
                    retry_at = max(retry_at, now + float(error.headers.get("Retry-After", 0)))
                retry_at = min(retry_at, now + 24 * 60 * 60)
                with _RETRY_LOCK:
                    _RETRY_AFTER[host] = retry_at
                error.close()
                raise RateLimited(host, retry_at) from error
            error.close()
            raise ValueError(
                "GitHub refused this request (HTTP 403). The repository may be private or "
                "removed, or your network may be blocked. Check the address, then try again later."
            ) from error
        if error.code == 404:
            error.close()
            raise MissingResource("No published release was found in this repository.") from error
        raise


def redirect_location(url: str) -> str | None:
    """Where a github.com page redirects to, or None; never counts against the API allowance."""
    if not valid_url(url) or urlsplit(url).netloc != "github.com":
        return None
    req = Request(url, headers={"User-Agent": f"AppGlider/{APP_VERSION}"}, method="HEAD")
    try:
        _opener(NoRedirect).open(req, timeout=10).close()
    except HTTPError as error:
        location = error.headers.get("Location", "") if error.code in (301, 302, 303) else ""
        error.close()
        return location or None
    except (URLError, OSError, HTTPException, ValueError):
        return None
    return None


REPOSITORY_PATH = re.compile(r"/([A-Za-z0-9][A-Za-z0-9-]{0,38})/([A-Za-z0-9_.-]{1,100})/?")


class RepositoryMoved(ValueError):
    """GitHub redirects the repository to a new owner/name (a rename or a transfer)."""

    def __init__(self, old: str, new: str) -> None:
        self.old = old
        self.new = new
        super().__init__(f"{old} moved to {new} on GitHub.")


def moved_to(repo: str) -> str | None:
    """The owner/name GitHub now sends `repo` to, or None when it has not moved.

    Only someone who controls a repository can rename or transfer it, and GitHub keeps the
    old address redirecting until the name is taken again. Reading the redirect uses none
    of the API allowance.
    """
    location = redirect_location(f"https://github.com/{repo}")
    if not location:
        return None
    parsed = urlsplit(location)
    if (
        parsed.scheme not in ("", "https")
        or parsed.netloc not in ("", "github.com")
        or parsed.query
        or parsed.fragment
    ):
        return None
    match = REPOSITORY_PATH.fullmatch(parsed.path)
    if match is None or match[2] in (".", ".."):
        return None
    new = f"{match[1]}/{match[2]}"
    return new if new.casefold() != repo.casefold() else None


MAX_LISTING = 3 * 1024 * 1024


MAX_FEED = 8 * 1024 * 1024


FEED_LINK = re.compile(r'<link[^>]*rel="alternate"[^>]*href="([^"]+)"')


def _incomplete(response: Any, body: bytes) -> bool:
    """True when the response declared more bytes than arrived before EOF."""
    remaining = getattr(response, "length", None)
    if type(remaining) is int and remaining > 0:
        return True
    headers = getattr(response, "headers", None)
    length = headers.get("Content-Length") if headers is not None else None
    if isinstance(length, str):
        try:
            return int(length) != len(body)
        except ValueError:
            return True
    return False


def _fetch(url: str, headers: dict[str, str], limit: int) -> tuple[bytes, str]:
    """Read a small GitHub web resource without the API.

    Redirects (a renamed or moved repository) are followed only to GitHub's own trusted hosts.
    Returns the body and the address it finally came from.
    """
    if not valid_url(url):
        raise ValueError("Refusing an untrusted download location.")
    req = Request(url, headers={"User-Agent": f"AppGlider/{APP_VERSION}", **headers})
    try:
        with _opener().open(req, timeout=20) as reply:
            body: bytes = reply.read(limit + 1)
            incomplete = len(body) <= limit and _incomplete(reply, body)
            final: str = reply.geturl()
    except HTTPError as error:
        code = error.code
        error.close()
        if code >= 500:
            raise ServerError(code) from error
        raise ValueError(status_text(code)) from error
    except (URLError, OSError, HTTPException) as error:
        raise Unreachable from error
    if len(body) > limit:
        raise ValueError("The file is larger than the allowed size.")
    if incomplete:
        raise Unreachable
    return body, final


def raw_bytes(repo: str, path: str, limit: int, cancel: Event) -> bytes:
    """A file of the default branch from raw.githubusercontent.com (no API request)."""
    check_cancel(cancel)
    return _fetch(f"https://raw.githubusercontent.com/{repo}/HEAD/{quote(path)}", {}, limit)[0]


def catalog_bytes(url: str, cancel: Event) -> bytes:
    """A catalog file from raw.githubusercontent.com (no API request)."""
    check_cancel(cancel)
    try:
        return _fetch(url, {}, MAX_BYTES)[0]
    except ValueError as error:
        if isinstance(error.__cause__, HTTPError) and error.__cause__.code == 404:
            raise ValueError("No catalog file was found there.") from error
        raise


def web_listing(repo: str, path: str, cancel: Event) -> tuple[list[dict[str, str]], str]:
    """One folder of the default branch as GitHub's file browser reports it (no API request).

    Each item has `name`, `path` and `contentType` ("file" or "directory"). Also returns the
    repository's current `owner/name`, which differs from `repo` when it was renamed or moved,
    so later requests can go straight to it. The page is an undocumented interface of
    github.com, so any surprise is reported as a ValueError.
    """
    check_cancel(cancel)
    url = f"https://github.com/{repo}/tree/HEAD/{quote(path)}".rstrip("/")
    body, final = _fetch(url, {"Accept": "application/json"}, MAX_LISTING)
    parts = urlsplit(final).path.split("/")
    current = "/".join(parts[1:3]) if len(parts) > 3 and parts[3] == "tree" else repo
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]{1,100}", current):
        current = repo
    try:
        items = json.loads(body)["payload"]["codeViewTreeRoute"]["tree"]["items"]
    except (ValueError, KeyError, TypeError) as error:
        raise ValueError("GitHub's file listing was not in the expected form.") from error
    result: list[dict[str, str]] = []
    for item in items if isinstance(items, list) else []:
        if (
            isinstance(item, dict)
            and isinstance(item.get("name"), str)
            and isinstance(item.get("path"), str)
            and item.get("contentType") in ("file", "directory")
            and len(item["path"]) <= 512
            and not any(ord(c) < 32 or ord(c) == 127 for c in item["path"])
            and not any(part in {"", ".", ".."} for part in item["path"].split("/"))
        ):
            result.append(
                {"name": item["name"], "path": item["path"], "contentType": item["contentType"]}
            )
    return result, current


def feed_request(repo: str, etag: str) -> tuple[int, bytes, str] | None:
    """Fetch a repository's public release feed, conditionally; None on any failure."""
    url = f"https://github.com/{repo}/releases.atom"
    if not valid_url(url):
        return None
    headers = {"User-Agent": f"AppGlider/{APP_VERSION}"}
    if etag:
        headers["If-None-Match"] = etag
    try:
        with _opener(NoRedirect).open(Request(url, headers=headers), timeout=20) as reply:
            body = reply.read(MAX_FEED + 1)
            if len(body) > MAX_FEED:
                return None
            if _incomplete(reply, body):
                raise Unreachable
            return 200, body, reply.headers.get("ETag", "")
    except HTTPError as error:
        code = error.code
        error.close()
        return (304, b"", etag) if code == 304 and etag else None
    except (URLError, OSError, HTTPException, ValueError):
        return None


def feed_tags(app: App, cache_dir: Path, cancel: Event) -> list[str] | None:
    """Tags of the repository's recent releases, read from its public feed without the API.

    The feed's ETag and tags are remembered per app, so an unchanged feed is a cheap 304 that
    does not download the release notes again. None means "unknown": callers use the API.
    """
    check_cancel(cancel)
    path = cache_dir / f"{app.id}-feed.json"
    saved_etag, saved_tags = "", None
    with contextlib.suppress(OSError, ValueError, TypeError):
        if path.stat().st_size <= MAX_METADATA:
            data = json.loads(path.read_text(encoding="utf-8"))
            if (
                isinstance(data, dict)
                and isinstance(data.get("etag"), str)
                and isinstance(data.get("tags"), list)
                and all(isinstance(tag, str) for tag in data["tags"])
            ):
                saved_etag, saved_tags = data["etag"], data["tags"]
    result = feed_request(app.repo, saved_etag if saved_tags is not None else "")
    if result is None:
        return None
    status, body, etag = result
    if status == 304:
        return saved_tags
    prefix = f"https://github.com/{app.repo}/releases/tag/".casefold()
    tags: list[str] = []
    for link in FEED_LINK.findall(body.decode("utf-8", "replace")):
        if link.casefold().startswith(prefix):
            tag = unquote(link[len(prefix) :])
            if release_version(tag) is not None and tag not in tags:
                tags.append(tag)
        if len(tags) >= 50:
            break
    with contextlib.suppress(OSError):
        atomic_json(path, {"etag": etag, "tags": tags})
    return tags


def latest_tag(repo: str, cancel: Event) -> str | None:
    """The tag GitHub's "Latest" release page points to, read without using the API.

    Returns None whenever the answer is not clearly a release tag of this repository, so
    callers fall back to the API.
    """
    check_cancel(cancel)
    location = redirect_location(f"https://github.com/{repo}/releases/latest")
    if not location:
        return None
    parsed = urlsplit(location)
    if parsed.scheme not in ("", "https") or parsed.netloc not in ("", "github.com"):
        return None
    prefix = f"/{repo}/releases/tag/".casefold()
    if not parsed.path.casefold().startswith(prefix):
        return None
    tag = unquote(parsed.path[len(prefix) :])
    return tag if release_version(tag) is not None else None


def _entry_size(url: str, value: Any) -> int:
    return len(json.dumps(url)) + len(json.dumps(value)) + 4


def _etag_entries() -> tuple[dict[str, Any], dict[str, int]]:
    """The saved API bodies and their serialised sizes; call with `_ETAG_LOCK` held.

    The parsed file is kept and read again only when the file itself has changed.
    """
    global _ETAG_CACHE
    if _ETAG_FILE is None:
        return {}, {}
    stamp = file_stamp(_ETAG_FILE)
    cached = _ETAG_CACHE
    if cached is not None and cached[0] == _ETAG_FILE and cached[1] == stamp:
        return cached[2], cached[3]
    _ETAG_CACHE = None
    try:
        if _ETAG_FILE.stat().st_size > MAX_METADATA:
            return {}, {}
        data = json.loads(_ETAG_FILE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}, {}
    if not isinstance(data, dict):
        return {}, {}
    sizes = {url: _entry_size(url, value) for url, value in data.items()}
    _ETAG_CACHE = (_ETAG_FILE, stamp, data, sizes)
    return data, sizes


def _valid_json(body: bytes) -> str | None:
    try:
        text = body.decode("utf-8")
        json.loads(text)
    except ValueError:
        return None
    return text


def _remember_etag(url: str, etag: str | None, body: bytes) -> None:
    """Keep API bodies by ETag so a later 304 (free of rate limit) can reuse them."""
    global _ETAG_CACHE
    with _ETAG_LOCK:
        path = _ETAG_FILE
        if path is None:
            return
        entries, sizes = _etag_entries()
        can_store = bool(etag and len(etag) <= 256 and len(body) <= ETAG_BODY_LIMIT)
        if not can_store and url not in entries:
            return
        text = _valid_json(body)
        if text is None:
            return
        entries.pop(url, None)
        sizes.pop(url, None)
        if can_store:
            assert etag is not None
            entries[url] = {"etag": etag, "body": text}
            sizes[url] = _entry_size(url, entries[url])
        total = sum(sizes.values())
        while len(entries) > ETAG_ENTRIES or total > MAX_METADATA:
            oldest = next(iter(entries))
            del entries[oldest]
            total -= sizes.pop(oldest)
        try:
            # Compact, as _entry_size counts it, so a full cache still fits MAX_METADATA.
            atomic_bytes(path, json.dumps(entries).encode("utf-8"))
        except OSError:
            _ETAG_CACHE = None
        else:
            _ETAG_CACHE = (path, file_stamp(path), entries, sizes)


def read_metadata(url: str, cancel: Event | None = None) -> bytes:
    stored: Any = None
    if urlsplit(url).netloc == "api.github.com":
        with _ETAG_LOCK:
            stored = _etag_entries()[0].get(url)
        if not (
            isinstance(stored, dict)
            and isinstance(stored.get("etag"), str)
            and isinstance(stored.get("body"), str)
        ):
            stored = None
        elif _valid_json(stored["body"].encode("utf-8")) is None:
            stored = None
    try:
        with request(url, etag=stored["etag"] if stored else "", cancel=cancel) as response:
            data: bytes = response.read(MAX_METADATA + 1)
            incomplete = len(data) <= MAX_METADATA and _incomplete(response, data)
            etag = response.headers.get("ETag") if hasattr(response, "headers") else None
    except HTTPError as error:
        if error.code == 304 and stored:
            error.close()
            return str(stored["body"]).encode()
        code = error.code
        error.close()
        if code >= 500:
            raise ServerError(code) from error
        raise ValueError(status_text(code)) from error
    except (OSError, HTTPException) as error:
        raise Unreachable from error
    if len(data) > MAX_METADATA:
        raise MetadataTooLarge("The release metadata is too large.")
    if incomplete:
        raise Unreachable
    if urlsplit(url).netloc == "api.github.com":
        _remember_etag(url, etag, data)
    return data


def file_stamp(path: Path) -> tuple[int, int, int] | None:
    """Identify a file's current contents cheaply; None when it cannot be read."""
    try:
        info = path.stat()
    except OSError:
        return None
    return info.st_mtime_ns, info.st_size, info.st_ino


def restore_rate_limits(cache_dir: Path) -> None:
    # Also marks where API ETags are kept, since every discovery path calls this first.
    global _ETAG_FILE
    with _ETAG_LOCK:
        _ETAG_FILE = cache_dir / "etags.json"
    try:
        limits_path = cache_dir / "limits.json"
        if limits_path.stat().st_size <= MAX_METADATA:
            limits = json.loads(limits_path.read_text(encoding="utf-8"))
            if isinstance(limits, dict):
                for host, until in limits.items():
                    if (
                        valid_url(f"https://{host}/")
                        and type(until) in (int, float)
                        and 0 < until - time.time() <= 24 * 60 * 60
                    ):
                        with _RETRY_LOCK:
                            _RETRY_AFTER[host] = max(_RETRY_AFTER.get(host, 0), until)
    except (OSError, ValueError, TypeError):
        pass


def save_rate_limits(cache_dir: Path) -> None:
    with _RETRY_LOCK:
        limits = dict(_RETRY_AFTER)
    with contextlib.suppress(OSError):
        atomic_json(cache_dir / "limits.json", limits)


def github_request_status() -> tuple[str, str, bool]:
    with _RETRY_LOCK:
        api_retry = _RETRY_AFTER.get("api.github.com", 0)
        public_retry = _RETRY_AFTER.get("github.com", 0)
    return github_status.describe(api_retry=api_retry, public_retry=public_retry)
