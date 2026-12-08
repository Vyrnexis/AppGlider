## Release discovery from GitHub's public pages when the API is unavailable:
## the `releases/latest` redirect, the `/releases` listing, the
## `expanded_assets/<tag>` fragment and a HEAD request for the exact size.

import std/[httpcore, json, sequtils, strutils, tables, unicode]
import ../core/[cancel, catalog, textutil]
import ./[assets, htmlscan, http, versions]

export textutil.unquoteText

const
  ReleasePages* = 3  ## listing pages read when previews are wanted
  MaxPageFallbacks* = 5  ## maximum releases checked on public pages when newer ones lack an AppImage
  githubBase = "https://github.com"
  digestLabel = "Copy to clipboard digest for "

# ----------------------------------------------------------- URL helpers

proc runeOffset(s: string, count: int): int =
  ## The byte index after `count` characters of `s` (or the end).
  var i = 0
  var n = 0
  while i < s.len and n < count:
    inc i
    while i < s.len and (s[i].ord and 0xc0) == 0x80: inc i
    inc n
  i

proc joinGithub*(href: string): string =
  ## Python's `urljoin("https://github.com", href)`.
  if href.len == 0: return githubBase
  var u = href
  var start = 0
  while start < u.len and u[start] <= ' ': inc start
  u = u[start .. ^1].multiReplace(("\t", ""), ("\r", ""), ("\n", ""))
  let parts = urlSplit(u)
  if ('[' in parts.netloc) != (']' in parts.netloc):
    raise newException(ValueError, "Invalid IPv6 URL")
  if parts.scheme.len > 0 and parts.scheme != "https": return href
  let path = parts.path
  if parts.netloc.len > 0:
    result = "https://" & parts.netloc & (if path.len > 0 and path[0] != '/': "/" & path else: path)
  elif path.len == 0:
    result = githubBase
  else:
    var segments = path.split('/')
    if path[0] != '/':
      # A relative path resolves against the empty base path; empty segments inside go.
      var middle: seq[string]
      for seg in segments[0 ..< segments.high]:
        if seg.len > 0: middle.add seg
      segments = @[""] & middle & @[segments[^1]]
    var resolved: seq[string]
    for seg in segments:
      if seg == "..":
        if resolved.len > 0: resolved.setLen(resolved.len - 1)
      elif seg != ".": resolved.add seg
    if segments[^1] in [".", ".."]: resolved.add ""
    var joined = resolved.join("/")
    if joined.len == 0 or joined[0] != '/': joined = "/" & joined
    result = githubBase & joined
  if parts.hasQuery: result.add "?" & parts.query
  if parts.hasFragment: result.add "#" & parts.fragment

proc hasPrefixNoCase(text, prefix: string): bool =
  text.toLower.startsWith(prefix.toLower)



# ----------------------------------------------------------- release list

type
  ReleaseListParser* = object
    ## Reads release headers from a `/releases` page, leaving out labels and
    ## links in the release notes.
    tagPrefix: string
    entries*: seq[JsonNode]  ## tag_name, prerelease, is_latest, draft
    nextPage*: bool          ## whether the page links to a following one
    current: JsonNode
    sectionDepth: int
    header, label, ownedTag: bool

proc newReleaseListParser*(app: App): ReleaseListParser =
  ReleaseListParser(tagPrefix: app.sourceUrl & "/releases/tag/")

proc setFlag(entry: JsonNode, text: string) =
  case unicode.strip(text)
  of "Pre-release": entry["prerelease"] = %true
  of "Latest": entry["is_latest"] = %true
  of "Draft": entry["draft"] = %true
  else: discard

proc feed*(p: var ReleaseListParser, text: string) =
  ## Reads more of the page; state carries over between calls.
  for e in scanHtml(text):
    case e.kind
    of hkData:
      if p.current != nil and p.header and p.label: p.current.setFlag(e.text)
    of hkComment: discard
    of hkEnd:
      if e.name == "span": p.label = false
      if e.name == "section" and p.current != nil:
        dec p.sectionDepth
        if p.sectionDepth == 0:
          if p.ownedTag: p.entries.add p.current
          p.current = nil
          p.label = false
    of hkStart:
      if e.name == "a" and e.attrs.attrValue("rel") == "next": p.nextPage = true
      if e.name == "section":
        let anchor = e.attrs.attrValue("data-release-anchor")
        if p.current != nil:
          inc p.sectionDepth
        elif anchor.startsWith("release-"):
          p.current = %*{"tag_name": anchor[8 .. ^1], "prerelease": false,
                         "is_latest": false, "draft": false}
          p.sectionDepth = 1
          p.header = true
          p.ownedTag = false
      if p.current == nil or not p.header: continue
      let classes = unicode.splitWhitespace(e.attrs.attrValue("class"))
      if "markdown-body" in classes: p.header = false
      if e.name == "a":
        let url = joinGithub(e.attrs.attrValue("href"))
        if url.hasPrefixNoCase(p.tagPrefix):
          let rest = url[runeOffset(url, p.tagPrefix.runeLen) .. ^1]
          p.ownedTag = p.ownedTag or unquoteText(rest) == p.current["tag_name"].getStr
      if e.name == "span" and "Label" in classes: p.label = true

# ------------------------------------------------------------ asset list

type
  ReleaseAssetsParser* = object
    ## Reads GitHub's asset links and the filename-labelled digest controls.
    downloadPrefix: string
    assets*: OrderedTable[string, string]  ## file name to download URL
    digests*: Table[string, string]        ## file name to "sha256:<hex>", lower case

proc newReleaseAssetsParser*(downloadPrefix: string): ReleaseAssetsParser =
  ReleaseAssetsParser(downloadPrefix: downloadPrefix)

proc isSha256Digest(text: string): bool =
  text.len == 71 and text.startsWith("sha256:") and
    text.toOpenArray(7, 70).allIt(it in HexDigits)

proc feed*(p: var ReleaseAssetsParser, text: string) =
  ## Reads more of the page. Raises `ValueError` for conflicting links or digests.
  for e in scanHtml(text):
    if e.kind != hkStart: continue
    if e.name == "a":
      let url = joinGithub(e.attrs.attrValue("href"))
      # Compare decoded paths so a tag containing "/" matches whether GitHub links it
      # as "app/v1" or "app%2Fv1".
      let decoded = unquoteText(url)
      let prefix = unquoteText(p.downloadPrefix)
      if decoded.hasPrefixNoCase(prefix):
        let name = decoded[runeOffset(decoded, prefix.runeLen) .. ^1]
        if name in p.assets and p.assets[name] != url:
          raise newException(ValueError, "GitHub returned conflicting asset download links.")
        # GitHub displays rounded sizes; HEAD supplies the exact size after selection.
        p.assets[name] = url
    if e.name == "clipboard-copy":
      let label = e.attrs.attrValue("aria-label")
      let digest = e.attrs.attrValue("value")
      if label.startsWith(digestLabel) and digest.isSha256Digest:
        let name = label[digestLabel.len .. ^1]
        if name in p.digests and p.digests[name] != digest.toLowerAscii:
          raise newException(ValueError, "GitHub returned conflicting SHA-256 digests for an asset.")
        p.digests[name] = digest.toLowerAscii

# ------------------------------------------------------------- discovery

proc pageText(c: GitHubClient, url: string, cancel: CancelToken): string =
  ## A public page as text; `ValueError` when it is not UTF-8.
  result = c.readMetadata(url, cancel)
  if validateUtf8(result) != -1:
    raise newException(ValueError, "GitHub returned a page that is not valid UTF-8.")

proc throwIfMoved(c: GitHubClient, app: App) =
  ## Raises `RepositoryMoved` when GitHub sends this repository elsewhere.
  let moved = c.movedTo(app.repo)
  if moved.len > 0: raise newRepositoryMoved(app.repo, moved)

proc invalidTag(tag, location: string): bool =
  if tag.runeLen > 128: return true
  for r in tag.runes:
    if r.int < 32 or r.isWhiteSpace: return true
  let hash = location.find('#')
  let beforeHash = if hash >= 0: location[0 ..< hash] else: location
  let mark = beforeHash.find('?')
  (mark >= 0 and mark + 1 < beforeHash.len) or (hash >= 0 and hash + 1 < location.len)

proc pageListingEntries(c: GitHubClient, app: App, cancel: CancelToken): seq[JsonNode] =
  for page in 1 .. ReleasePages:
    checkCancel(cancel)
    var parser = newReleaseListParser(app)
    let url = app.sourceUrl & "/releases" & (if page > 1: "?page=" & $page else: "")
    parser.feed(pageText(c, url, cancel))
    if parser.entries.len == 0:
      throwIfMoved(c, app)
      raise newException(ValueError, "Could not read GitHub's public release listing; retry later.")
    result.add parser.entries
    if not parser.nextPage: break

proc pageEntries*(c: GitHubClient, app: App, cancel: CancelToken = nil): seq[JsonNode] =
  ## Public release URLs remain usable when the REST API quota is exhausted.
  checkCancel(cancel)
  var location = ""
  try:
    location = c.request("https://github.com/" & app.repo & "/releases/latest",
                         HttpHead, cancel = cancel).url
  except MissingResource:
    discard
  if location.strip(leading = false, chars = {'/'}).toLower == (app.sourceUrl & "/releases").toLower:
    location = ""
  let prefix = "https://github.com/" & app.repo & "/releases/tag/"
  if location.len > 0 and not location.hasPrefixNoCase(prefix):
    throwIfMoved(c, app)
    raise newException(ValueError, "GitHub did not identify a stable release for this repository.")
  let tag = if location.len > 0: unquoteText(location[runeOffset(location, prefix.runeLen) .. ^1])
            else: ""
  if tag.len > 0 and invalidTag(tag, location):
    raise newException(ValueError, "GitHub returned an invalid release tag.")
  let data = %*{"tag_name": tag, "prerelease": false, "is_latest": true}
  if not (app.includePrereleases or tag.len == 0):
    return @[data]
  result = pageListingEntries(c, app, cancel)
  if tag.len > 0: result.add data

proc pageReleaseAsset*(c: GitHubClient, app: App, data: JsonNode,
                       cancel: CancelToken = nil, arch = ""): Release =
  ## The release `data` names, read from its public asset listing; the exact
  ## size comes from a HEAD request. `arch` defaults to this machine's CPU.
  let tag = data["tag_name"].getStr
  let downloadPrefix = "https://github.com/" & app.repo & "/releases/download/" &
    quoteComponent(tag) & "/"
  checkCancel(cancel)
  var parser = newReleaseAssetsParser(downloadPrefix)
  parser.feed(pageText(c, "https://github.com/" & app.repo & "/releases/expanded_assets/" &
                          quoteComponent(tag), cancel))
  if parser.assets.len == 0:
    # A moved repository's listing links to the new address, which the parser rejects.
    throwIfMoved(c, app)
    raise newException(ValueError,
                       "Could not read GitHub's public asset listing; retry discovery later.")
  var listing = newJArray()
  for name, url in parser.assets:
    listing.add %*{"name": name, "browser_download_url": url, "size": 1,
                   "digest": parser.digests.getOrDefault(name, "")}
  var withAssets = data.copy()
  withAssets["assets"] = listing
  var release = selectRelease(app, withAssets, if arch.len > 0: arch else: architecture())
  release = c.withChecksum(app, tag, release, cancel)
  checkCancel(cancel)
  let head = c.request(release.url, HttpHead, cancel = cancel)
  let sizeValues = seq[string](head.headers.getOrDefault("Content-Length"))
  var sizeText: string = ""
  if sizeValues.len > 0: sizeText = sizeValues[0]
  if sizeText.len == 0 or sizeText.len > 12 or not sizeText.allIt(it in Digits):
    raise newException(ValueError, "GitHub did not provide the AppImage's download size.")
  let size: int64 = int64(parseBiggestInt(sizeText))
  if size <= 0 or size > MaxDownload:
    raise newException(ValueError, "The AppImage has an invalid download size.")
  release.size = size
  release

proc pageRelease*(c: GitHubClient, app: App, cancel: CancelToken = nil,
                  arch = ""): Release =
  ## The newest release the public pages show for `app`, falling back to an earlier
  ## release when the newest has no matching AppImage.
  let initial = c.pageEntries(app, cancel)
  var ordered = orderedReleases(initial, app.includePrereleases)
  var fetchedListing = app.includePrereleases or initial.len != 1
  var firstMissing: ref NoAppImageError = nil
  var tried = 0
  var idx = 0
  while idx < ordered.len and tried < MaxPageFallbacks:
    let data = ordered[idx]
    inc idx
    inc tried
    try:
      return c.pageReleaseAsset(app, data, cancel, arch)
    except NoAppImageError as missing:
      if firstMissing == nil:
        firstMissing = missing
      if not fetchedListing:
        fetchedListing = true
        let failedTag = data["tag_name"].getStr
        var listing: seq[JsonNode]
        try:
          for item in pageListingEntries(c, app, cancel):
            if item.getOrDefault("tag_name").getStr != failedTag:
              listing.add item
        except ValueError:
          discard
        if listing.len > 0:
          try:
            ordered = orderedReleases(listing, app.includePrereleases)
            idx = 0
          except ValueError:
            discard
  if firstMissing != nil:
    raise firstMissing
  raise newException(ValueError, "No published release with a supported version was found.")
