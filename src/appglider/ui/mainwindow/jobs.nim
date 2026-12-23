# Included by librarywindow.nim; not a module.

type
  CheckResultMsg = object
    appId: string
    info: Option[ReleaseInfo]
    release: Option[Release]
    error: string
    done: bool
    offline: bool
    githubLabel: string
    checkedAt: float

  RefreshJob = object
    lib: Library
    apps: seq[App]
    cancel: CancelToken
    force: bool

  RepoLookupJob = object
    lib: Library
    request: LookupRequest
    cancel: CancelToken

  LinkJob = object
    lib: Library
    app: App
    address: string
    gen: int
    cancel: CancelToken

  LinkResultMsg = object
    gen: int
    finding: Option[LinkFinding]
    error: string  ## why the app cannot be linked; empty when cancelled

  RunningScanJob = object
    lib: Library
    apps: seq[App]
    gen: int

  RunningScanMsg = object
    gen: int
    ids: HashSet[string]
    failed: bool

  CatalogFetchJob = object
    lib: Library
    url: string
    source: string
    cancel: CancelToken

  CatalogFetchResultMsg = object
    source: string
    parsed: ParsedCatalog
    error: string

  IconFetchJob = object
    lib: Library
    app: App
    apps: seq[App]
    interactive: bool
    batch: bool
    cancel: CancelToken

  IconFetchResultMsg = object
    appId: string
    appName: string
    interactive: bool
    batch: bool
    batchDone: bool
    batchFound: int
    batchTotal: int
    candidates: seq[IconCandidate]
    error: string

  RepoLookupResultMsg = object
    done: bool
    progress: string
    outcome: LookupOutcome

  SelfUpdateJob = object
    lib: Library
    cancel: CancelToken

  SelfDownloadJob = object
    lib: Library
    image: string
    tag: string
    cancel: CancelToken

  SelfDownloadResultMsg = object
    done: bool
    progress: Option[int]
    downloaded: Option[Downloaded]
    error: string
    cancelled: bool

  SelfUpdateResultMsg = object
    tag: string
    failed: bool
    checkedAt: float

  WorkKind = enum
    wkInstall
    wkUpdateAll
    wkProbeBuild
    wkRollback
    wkUninstall
    wkForceClose
    wkRemoveRepo
    wkForgetMissing
    wkAddFile
    wkReplaceFile
    wkMoveSelf

  WorkJob = object
    kind: WorkKind
    lib: Library
    app: App
    isUpdate: bool
    changing: bool  ## wkProbeBuild: list every build for Change build, install nothing
    cachedRelease: Option[Release]
    apps: seq[App]
    versions: Table[string, Option[string]]
    cancel: CancelToken
    source: string  ## wkAddFile, wkReplaceFile, wkMoveSelf: the file to copy
    folder: string  ## wkMoveSelf: where it goes
    version: string  ## wkAddFile, wkReplaceFile
    icon: Option[string]  ## wkAddFile
    identify: bool  ## wkAddFile: read the details from the copy
    alsoRemove: bool  ## wkUninstall, wkForgetMissing: also take the app out of the library
    hold: bool  ## wkRollback: hold the app at the restored version
    target: string  ## wkRollback: the version it goes back to, in words
    chooseFirst: seq[string]  ## wkUpdateAll: apps left out until their build is chosen

  WorkResultMsg = object
    kind: WorkKind
    done: bool
    stepDone: bool
    appId: string
    appName: string
    isUpdate: bool
    changing: bool  ## wkProbeBuild: the user asked to change the build
    working: string
    progress: Option[int]
    transferDetail: string
    installed: Option[Installed]
    release: Option[Release]
    warnings: seq[string]
    error: string
    cancelled: bool
    buildChoices: seq[tuple[pattern, name: string]]
    summary: UpdateSummary  ## wkUpdateAll: what the run leaves to report
    appRunning: bool  ## the work stopped because `appId` is running
    closed: bool  ## wkForceClose: nothing of the app is left running
    multiBuildChoices: seq[tuple[appId: string, choices: seq[tuple[pattern, name: string]]]]
    removed: bool  ## the action took the app out of the library
    note: string  ## what the action reports; wkAddFile: its extra note
    path: string  ## wkMoveSelf: the placed copy
    source: string  ## wkMoveSelf: the AppImage that was copied
    iconApplied: bool  ## wkInstall: the AppImage's own icon was saved
    findIcon: bool  ## wkInstall: still the default icon, look for one on GitHub

  InspectJob = object
    path: string
    gen: int
    cancel: CancelToken

  InspectResultMsg = object
    gen: int
    path: string
    name: string
    version: string
    sizeText: string
    note: string
    icon: Option[string]
    identify: bool  ## the details came from the file name, not from inside the file
    error: string

  DesktopDbJob = object
    lib: Library
    cancel: CancelToken

  DesktopDbMsg = object
    done: bool

  StartupJob = object
    lib: Library
    cancel: CancelToken
