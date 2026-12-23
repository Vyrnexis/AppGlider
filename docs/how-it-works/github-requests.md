# GitHub requests

How many requests AppGlider makes to GitHub, and how it keeps them within GitHub's free allowance. You do not need a GitHub account or token. Release checks themselves are described in [Release checks](release-checks.md).

## The request allowance

AppGlider needs no GitHub account or token. It uses GitHub's public API, which allows
60 requests per hour per network address without signing in. If the environment it starts in
has `APPGLIDER_GITHUB_TOKEN` or `GITHUB_TOKEN` set, that token is sent to `api.github.com` and
to no other host, including after a redirect.

AppGlider makes these requests with its own small HTTP client, over https only and only to
`github.com`, `api.github.com`, `raw.githubusercontent.com` and the three hosts GitHub serves
release files from. See [Security](security.md#network-access).

- A full API check takes two metadata requests per repository (the latest stable release
  and a listing of recent releases). Checksums can need more. [Cheap checks](release-checks.md) avoid
  these for apps that have not changed.
- The listing asks for the newest 20 releases. A repository that attaches many files to
  every release (VSCodium has 180) makes that answer larger than AppGlider reads (4 MB), so
  it asks again for 5, then 1. The size that fitted is remembered until AppGlider closes, so
  later checks of that repository cost the usual two requests.
- API answers are stored with their ETag (at most 200 answers of up to 512 KiB, in
  `etags.json`), so repeat requests are conditional and an unchanged answer (HTTP 304) is
  reused. For anonymous requests a 304 still counts against the allowance.
- A request times out after 20 seconds (10 for a `HEAD` request). Timeouts and HTTP 500, 502,
  503 and 504 are retried twice, after half a second and a second and a half. When GitHub
  reports a rate limit, AppGlider leaves that host alone until the stated time, at most a day,
  and remembers this across restarts.
- A scheduled check is skipped while GitHub last reported fewer than 30 requests left,
  while a download or another check is running, and when nothing is installed.
- When the allowance runs out, AppGlider falls back to GitHub's public release pages (up to
  three pages of the release list), applying the same selection rules.
- The **GitHub** line in the sidebar's status block shows the last reported allowance.
  Clicking it shows the reset time, active retry countdowns and the most recent successful
  result with its repository, source (GitHub API, release page, release feed, public pages or
  cached) and time. None of this makes network requests. Counts come from earlier GitHub
  responses and can also be affected by other programs on your network. After a request window
  expires the count becomes unknown until the next response; AppGlider does not assume the
  full allowance is available.

## Icon search

- Looking up a repository on **Add app** also looks for likely icon files in it and offers the
  candidates. On an app's page, **Find on GitHub** searches again and, clicked once more,
  steps through the other candidates; **Choose file…** takes a local image and **Reset** goes
  back to the default. Selected icons are saved locally and keep working offline.
- Adding a repository without choosing an icon looks for one in the repository.
- After an install, an app that still has the default icon gets the one inside its AppImage,
  read without a request. Only if there is none does AppGlider look in the repository.
  **Settings → Catalogs → Fetch missing icons** does that search for every repository app that
  still has the default icon, and stops while the allowance is low. Release checks never
  search for icons.
- Images are limited to 2 MiB and 4096 pixels per side and are saved as a PNG of at most 512
  pixels per side. Icons found in a repository must be PNG or SVG; a file you choose may also
  be JPEG, GIF, WebP, BMP or ICO. SVGs that reference external resources, or declare anything
  beyond a standard `<!DOCTYPE svg …>` line, are rejected; that standard line is accepted.
- Only a bounded set of likely repository files is examined, so some projects need a manual
  choice. A missing icon or a quota error never stops a valid repository from being added.
- The images themselves are always read from `raw.githubusercontent.com`, which does not use
  the API allowance. To find *which* files to read, AppGlider uses one of two ways: unless
  GitHub last reported fewer than 30 requests left, it asks the API for the repository's file
  list, which is **one API request**. When the allowance is low, that request fails, or the
  repository is too big for the listing, it **browses the repository's web pages** instead
  (`github.com/<owner>/<repo>/tree/HEAD/<folder>`, which returns a folder's contents as JSON),
  using **no API requests**.
- The web walk opens every top-level and second-level folder, then deeper folders only when
  their path looks like artwork (whole words such as `icons`, `brand`, `assets`, `hicolor`,
  `packaging`), most promising first. It skips dependency, test, documentation and
  platform-specific folders, and looks at only the two largest sizes inside `hicolor`-style
  folders. It stops early: once a strong candidate (a file named after the project, or one in
  a `hicolor` folder) has been seen on page N, it opens at least six more pages (or N more,
  if that is larger) and then finishes. Otherwise it stops after 40 pages or 60 seconds.
  GitHub's folder JSON is an undocumented part of its website, so if it ever changes the walk
  simply finds nothing and you can still choose an image yourself.
- A PNG or SVG is a candidate if its path contains `icon`, `logo` or `brand/`, if it is the
  icon named in the project's `.desktop` file, or if its file name contains the project's name
  (for example `OrcaSlicer_192px.png`; names under four characters do not count). Files whose
  names carry a variant word (`mac`, `win`, `about`, `title`, `gradient`, `grayscale`,
  `splash`, `badge`, `banner`, `screenshot`...) are skipped.
- Candidates are ranked: the icon named in the project's `.desktop` file first (including
  names like `com.example.app`), then files named after the project, then files under
  `linux` or `hicolor`, then PNG before SVG, then larger sizes before smaller (read from
  folders like `512x512` or names like `icon_192px`). Candidates that look like a preview or
  nightly build (a path word such as `insiders`, `nightly`, `beta` or `preview`) come after
  the real icon, and so does artwork that is far from square (page corners, wide logos). Up to
  four are offered.
- Repositories that were renamed or moved are followed: redirects are accepted only to
  GitHub's own hosts, and the new name is used for the remaining pages. A file list too
  large for the API (some big projects) simply uses the web walk instead.
- The apps in the ArtCraft example catalog use icons bundled with AppGlider.
