## The Add app page's repository form, without a window: what a GitHub lookup does and
## reports, what it found, and what the page says and allows at each moment. As 1.x's
## `AddPage`. Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[options, os, strutils]
import ../core/[cancel, catalog]
import ../github/[assets, http, icons, releaseinfo, versions]
import ../install/library
import ./[actionrules, appstatus, pagedetails, selfrules]

const
  AddNote* = "Enter a public GitHub URL or owner/repository."
  AddPrompt* = "Look up an app, or choose a file, before adding it."
  RepositoryHint* = "A GitHub address or owner/name"
  RepositoryPlaceholder* = "https://github.com/owner/application"
  NameHint* = "Shown in your library"
  NamePlaceholder* = "Optional display name"
  ChannelHint* = "Previews may be less reliable. Stable releases stay eligible either way."
  BuildHint* = "Choose the build for your system. It is remembered for updates."
  ChooseBuildItem* = "Choose a build…"
  DefaultIconItem* = "AppGlider default"
  CheckingText* = "Checking the latest release…"
  CancellingText* = "Cancelling…"
  CancelledText* = "Lookup cancelled."
  StoppingText* = "Stopping… one moment."
  ChannelChangedText* = "Release channel changed. Look up again."
  BuildMissingText* = "Your saved build is unavailable. Choose a replacement to continue."
  BuildNeededText* = "Multiple builds are available. Choose a build variant to continue."
  ReadyText* = "Ready to add."
  ReadyDefaultIconText* = "Ready to add with the default icon."
  ChecksumFoundText* = "Checksum found; checked after download"
  LookUpLabel* = "Look up app"
  CancelLabel* = "Cancel"
  AddLabel* = "Add to library"
  AddInstallLabel* = "Add and install"
  BusyTip* = "Wait for this to finish."
  NotReadyTip* = "Look up an app or choose a file first."
  SuggestTip* = "Put the copied address in the repository field."
  MaxClipboardBytes = 2048
  # github.com pages that look like owner/name but are not repositories.
  SitePages = ["apps", "collections", "features", "marketplace", "orgs", "settings",
               "sponsors", "topics", "users"]
  AddTip* = "Add to your library without installing it."
  AddInstallTip* = "Add to your library and install it now."

type
  BuildChoice* = tuple[pattern, name: string]

  KnownRepo* = tuple[repo, name: string]

  LookupRequest* = object
    ## What a worker needs to look a repository up.
    app*: App
    known*: seq[KnownRepo]  ## the library's apps, to refuse a move onto one of them
    wantIcons*: bool

  LookupOutcome* = object
    ## What the lookup found, or why it found nothing.
    app*: App  ## as asked
    target*: App  ## under its new address when GitHub says it moved
    release*: Option[Release]
    choices*: seq[BuildChoice]  ## the AppImages to choose between
    choiceMissing*: bool  ## the build chosen before is not among them
    icons*: seq[IconCandidate]
    iconError*: string
    error*: string
    cancelled*: bool

  ButtonState* = object
    label*, tip*: string
    enabled*, primary*: bool

  ClipboardSuggestion* = object
    ## A repository found on the clipboard, offered for the repository field.
    repo*, url*: string

  AddForm* = object
    url*, name*: string
    preview*: bool  ## the Preview release channel
    build*: string  ## the build variant the next lookup asks for
    choices*: seq[BuildChoice]
    candidate*: Option[App]
    release*: Option[Release]
    iconTarget*: bool  ## a repository is there to give an icon to
    icons*: seq[IconCandidate]
    iconIndex*: int  ## `icons.len` is AppGlider's default
    status*: string
    isError*: bool
    active*: bool  ## the page is shown
    busy*: bool  ## a lookup is running
    cancelling*: bool  ## the user pressed Cancel on it
    closing*: bool  ## the page was left while it ran: its result is dropped
    windowBusy*: bool  ## a task of the window holds the work slot
    asked: App  ## the app the running lookup is for

# ------------------------------------------------------------------- worker

proc inspectRepository*(lib: Library, request: LookupRequest, cancel: CancelToken = nil,
                        progress: IconProgress = nil): LookupOutcome =
  ## Finds the release a repository offers and the icons it holds. A moved repository is
  ## looked up, and will be added, under its new address. Blocking: runs on a worker.
  result = LookupOutcome(app: request.app, target: request.app)
  try:
    var target = request.app
    var release: Release
    try:
      try:
        release = lib.latestRelease(target, cancel)
      except RepositoryMoved as moved:
        target = customApp(moved.newRepo, request.app.name, request.app.includePrereleases,
                           request.app.buildVariant)
        if isOwnRepo(target.repo):
          result.error = moved.msg & " " & OwnRepoNote
          return
        for known in request.known:
          if cmpIgnoreCase(known.repo, target.repo) == 0:
            result.error = moved.msg & " Already in your library as " & known.name & "."
            return
        result.target = target
        release = lib.latestRelease(target, cancel)
    except BuildChoiceRequired as needed:
      result.choices = needed.choices
      result.choiceMissing = needed.missing
      return
    try:
      discard lib.client().rememberRelease(target, release, lib.cacheDir)
    except CatchableError:
      discard  # the cache is only an optimisation
    if request.wantIcons:
      try:
        result.icons = discoverIcons(lib.client(), target, cancel, progress)
      except Cancelled:
        raise
      except CatchableError as e:
        result.iconError = "Icon lookup unavailable: " & describeError(e)
    result.release = some(release)
  except Cancelled:
    result.cancelled = true
  except CatchableError as e:
    result.error = describeError(e)

# --------------------------------------------------------------------- form

proc say*(form: var AddForm, text: string, error = false) =
  form.status = text
  form.isError = error

proc invalidate*(form: var AddForm, clearBuild = true, clearIcons = true) =
  ## Forgets what was found: the form changed, or it is looked up again.
  form.candidate = none(App)
  form.release = none(Release)
  form.iconTarget = false
  if clearIcons:
    form.icons = @[]
    form.iconIndex = 0
  form.say(AddPrompt)
  if clearBuild:
    form.build = ""
    form.choices = @[]

proc initAddForm*(): AddForm =
  result.invalidate()

proc stop*(form: var AddForm): bool =
  ## Marks a running lookup as unwanted; true when the caller is to cancel it.
  if not form.busy: return false
  form.closing = true
  form.say(StoppingText)
  true

proc start*(form: var AddForm): bool =
  ## Shows an empty form. A lookup still stopping keeps it disabled; true when one is to
  ## be cancelled.
  form.active = true
  form.preview = false
  form.url = ""
  form.name = ""
  form.invalidate()
  form.stop()

proc leave*(form: var AddForm): bool =
  ## The page was left: true when a running lookup is to be cancelled.
  if not form.active: return false
  form.active = false
  result = form.stop()
  if not form.busy:
    form.invalidate()

proc setUrl*(form: var AddForm, text: string) =
  if text != form.url:
    form.url = text
    form.invalidate()

proc setName*(form: var AddForm, text: string) =
  if text != form.name:
    form.name = text
    form.invalidate()

proc setPreview*(form: var AddForm, preview: bool) =
  if preview == form.preview: return
  form.preview = preview
  if not form.busy and form.active:
    let inspected = form.release.isSome
    form.invalidate(clearIcons = false)
    if inspected:
      form.say(ChannelChangedText)

proc chooseBuild*(form: var AddForm, index: int): bool =
  ## Takes entry `index` of the build list (0 asks to choose); true when the repository is
  ## to be looked up again for it.
  if form.busy or index < 1 or index > form.choices.len: return false
  form.build = form.choices[index - 1].pattern
  true

proc repoConflict(repo: string, apps: openArray[App]): string =
  if isOwnRepo(repo): return OwnRepoNote
  for other in apps:
    if cmpIgnoreCase(other.repo, repo) == 0:
      return "Already in your library as " & other.name & "."
  ""

proc addressError*(text: string, apps: openArray[App]): string =
  ## Local feedback only. A blank field keeps its hint until the user types.
  if text.strip().len == 0: return ""
  try:
    # A custom display name can replace an invalid inferred name at lookup.
    result = repoConflict(customApp(text, "App").repo, apps)
  except ValueError as e:
    result = e.msg

proc beginLookup*(form: var AddForm, apps: openArray[App]): Option[LookupRequest] =
  ## Checks what was typed and starts a lookup; none when nothing is to be fetched.
  if form.busy or not form.active or form.windowBusy: return
  form.invalidate(clearBuild = false, clearIcons = false)
  var app: App
  try:
    app = customApp(form.url,
                    if form.name.strip().len > 0: some(form.name.strip()) else: none(string),
                    form.preview, form.build)
  except ValueError as e:
    form.say(e.msg, error = true)
    return
  let conflict = repoConflict(app.repo, apps)
  if conflict.len > 0:
    form.say(conflict, error = true)
    return
  var known: seq[KnownRepo]
  for other in apps:
    known.add (other.repo, other.name)
  form.name = app.name
  form.candidate = some(app)
  form.asked = app
  form.iconTarget = true
  form.busy = true
  form.cancelling = false
  form.say(CheckingText)
  some(LookupRequest(app: app, known: known, wantIcons: form.icons.len == 0))

proc cancelLookup*(form: var AddForm): bool =
  ## The Cancel button; true when the caller is to cancel the running lookup.
  if not form.busy or form.cancelling or form.closing: return false
  form.cancelling = true
  form.say(CancellingText)
  true

proc progressed*(form: var AddForm, text: string) =
  if form.busy and not form.closing and text.len > 0:
    form.say(text)

proc selectedIcon*(form: AddForm): Option[string] =
  ## The chosen picture, or none for AppGlider's default.
  if form.iconIndex >= 0 and form.iconIndex < form.icons.len:
    some(form.icons[form.iconIndex].png)
  else:
    none(string)

proc finishLookup*(form: var AddForm, outcome: LookupOutcome) =
  ## Shows what the lookup found. One whose page was left is dropped.
  form.busy = false
  let cancelled = form.cancelling
  form.cancelling = false
  if form.closing:
    form.closing = false
    form.invalidate()
    return
  let found = outcome.release.isSome or outcome.choices.len > 0
  if outcome.cancelled or (cancelled and not found):
    form.say(CancelledText)
    return
  var moved = ""
  if outcome.target.repo != form.asked.repo and found:
    moved = " " & form.asked.repo & " moved to " & outcome.target.repo &
      " on GitHub, so it is added under the new address."
    form.asked = outcome.target
    form.candidate = some(outcome.target)
    form.url = sourceUrl(outcome.target)
  if outcome.choices.len > 0:
    form.choices = outcome.choices
    form.build = ""
    form.say((if outcome.choiceMissing: BuildMissingText else: BuildNeededText) & moved)
    return
  if outcome.release.isNone:
    form.say(outcome.error, error = true)
    return
  form.release = outcome.release
  if form.icons.len == 0:
    form.icons = outcome.icons
    form.iconIndex = 0
  var text = if form.selectedIcon.isSome: ReadyText else: ReadyDefaultIconText
  if outcome.iconError.len > 0:
    text.add " " & outcome.iconError
  form.say(text & moved)

proc selectIcon*(form: var AddForm, index: int) =
  if not form.busy and index >= 0 and index <= form.icons.len:
    form.iconIndex = index

proc addIcon*(form: var AddForm, label, png: string) =
  ## A picture chosen from disk joins the list and is selected.
  if form.busy or not form.iconTarget: return
  form.icons.add IconCandidate(name: label, png: png)
  form.iconIndex = form.icons.high

proc addInspected*(lib: Library, form: var AddForm): Option[tuple[app: App, warning: string]] =
  ## Adds the looked-up repository with its chosen icon; none when there is nothing to add
  ## or it was refused, which the form then says. `warning` is to follow the report.
  if form.busy or form.windowBusy or form.candidate.isNone or form.release.isNone: return
  let app = form.candidate.get
  let png = form.selectedIcon
  var warning = ""
  try:
    lib.addRepository(app)
    if png.isSome:
      try:
        lib.setIcon(app, png, refreshDatabase = false)  # not installed: no menu entry
      except CatchableError as e:
        warning = " Icon could not be saved: " & describeError(e)
  except CatchableError as e:
    form.say(describeError(e), error = true)
    return
  form.candidate = none(App)
  form.release = none(Release)
  some((app: app, warning: warning))

proc addedNote*(name, warning: string): string =
  "Added " & name & ". Install it from its page." & warning

# ---------------------------------------------------------------- clipboard

proc repoOf(text: string): string =
  ## The owner/name of a repository address, or empty when it is not one.
  try: customApp(text).repo
  except ValueError: ""

proc clipboardRepoSuggestion*(text: string, currentUrl = "",
                              knownRepos: openArray[string] = []): Option[ClipboardSuggestion] =
  ## The repository to offer for copied text. The whole text must be one GitHub address,
  ## so that paths, `owner/name` and prose are never offered. AppGlider itself, the
  ## repository already entered and those in the library are not offered either.
  if text.len > MaxClipboardBytes: return
  let value = pyStrip(text)
  if value.contains(Whitespace): return
  var address = value.toLowerAscii
  for scheme in ["https://", "http://"]:
    if address.startsWith(scheme):
      address.removePrefix(scheme)
      break
  if not (address.startsWith(GithubHostsSlash[0]) or
          address.startsWith(GithubHostsSlash[1])):
    return
  let repo = repoOf(value)
  if repo.len == 0 or isOwnRepo(repo) or repo.split('/')[0] in SitePages: return
  if cmpIgnoreCase(repo, repoOf(currentUrl)) == 0: return
  for known in knownRepos:
    if cmpIgnoreCase(repo, known) == 0: return
  some(ClipboardSuggestion(repo: repo, url: "https://github.com/" & repo))

func clipboardSuggestionLabel*(repo: string): string = "Paste " & repo

# ------------------------------------------------------------------ showing

proc ready*(form: AddForm): bool = form.release.isSome

proc blocked*(form: AddForm): bool = form.busy or form.windowBusy

proc fieldsEnabled*(form: AddForm): bool = not form.busy

proc lookupButton*(form: AddForm, filePicked = false, addressProblem = ""): ButtonState =
  ## Look up app, which cancels the lookup while one runs. It is the primary action until
  ## there is something to add (`filePicked`: a file waits to be added).
  result.primary = not form.ready and not filePicked
  if form.busy:
    let stopping = form.cancelling or form.closing
    result.enabled = not stopping
    result.label = if stopping: CancellingText else: CancelLabel
  else:
    result.enabled = not form.blocked and form.url.strip().len > 0 and addressProblem.len == 0
    result.label = LookUpLabel

proc addTip(form: AddForm, readyTip: string): string =
  if form.windowBusy: WaitTip
  elif form.blocked: BusyTip
  elif not form.ready: NotReadyTip
  else: readyTip

proc addButton*(form: AddForm): ButtonState =
  ButtonState(label: AddLabel, tip: form.addTip(AddTip),
              enabled: not form.blocked and form.ready)

proc installButton*(form: AddForm): ButtonState =
  ButtonState(label: AddInstallLabel, tip: form.addTip(AddInstallTip),
              enabled: not form.blocked and form.ready, primary: form.ready)

proc buildChoiceCaption*(choice: BuildChoice): string =
  ## A build in words, with the file it stands for.
  let label = variantLabel(choice.pattern)
  if label.len > 0: label & " (" & choice.name & ")" else: choice.name

proc buildItems*(form: AddForm): seq[string] =
  result = @[ChooseBuildItem]
  for choice in form.choices: result.add buildChoiceCaption(choice)

proc buildIndex*(form: AddForm): int =
  for i, choice in form.choices:
    if choice.pattern == form.build: return i + 1
  0

proc iconItems*(form: AddForm): seq[string] =
  for icon in form.icons: result.add extractFilename(icon.name)
  result.add DefaultIconItem

proc versionLine*(release: Release, arch = architecture()): string =
  versionText(release.version) & " · Linux " & arch

proc versionBadge*(release: Release): string =
  releaseBadge(release.prerelease, release.isLatest)
