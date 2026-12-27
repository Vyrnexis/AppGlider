import std/[options, os, strutils, unittest]
import appglider/core/catalog
import appglider/github/[assets, icons]
import appglider/install/library
import appglider/ui/addrules

suite "addrules":
  test "address feedback follows the lookup parser and library":
    let apps = @[customApp("owner/tool", "My tool")]
    check addressError("  ", apps) == ""
    for text in ["owner/", "https://github.com", "https://gitlab.com/owner/tool",
                 "github.com/owner/TOOL/releases", "Vyrnexis/AppGlider"]:
      var form = initAddForm()
      discard form.start()
      form.setUrl(text)
      check form.beginLookup(apps).isNone
      check addressError(text, apps) == form.status
    for text in ["owner/new", " https://github.com/owner/new.git ",
                 "github.com/owner/new/releases/tag/v2"]:
      check addressError(text, apps) == ""

  test "beginLookup validates repository, own repo, and duplicates":
    var form = initAddForm()
    discard form.start()
    check form.beginLookup(@[]).isNone
    check form.isError

    form.setUrl("Vyrnexis/AppGlider")
    check form.beginLookup(@[]).isNone
    check form.isError

    let existing = customApp("owner/tool", some("Tool"))
    form.setUrl("https://github.com/owner/tool")
    check form.beginLookup(@[existing]).isNone
    check form.isError
    check "Already in your library" in form.status

    form.setUrl("owner/fresh")
    let req = form.beginLookup(@[existing])
    check req.isSome
    check req.get.app.repo == "owner/fresh"
    check form.busy
    check form.lookupButton().label == CancelLabel

  test "finishLookup handles release, build choices, moved repo, and cancel":
    var form = initAddForm()
    discard form.start()
    form.setUrl("owner/app")
    let req = form.beginLookup(@[]).get
    let rel = initRelease("1.2.0", "App-1.2.0-x86_64.AppImage",
                          "https://github.com/owner/app/releases/download/v1.2.0/App.AppImage",
                          1024, "a".repeat(64))

    # Build choices required
    form.finishLookup(LookupOutcome(
      app: req.app, target: req.app,
      choices: @[("app-musl.appimage", "App-musl.AppImage"),
                 ("app-glibc.appimage", "App-glibc.AppImage")],
    ))
    check not form.busy
    check not form.ready
    check form.choices.len == 2
    check form.buildItems().len == 3
    check form.chooseBuild(2)
    check form.build == "app-glibc.appimage"

    # Second lookup succeeds with moved repo and icon
    let req2 = form.beginLookup(@[]).get
    let movedTarget = customApp("newowner/app", some(req2.app.name), false, "app-glibc.appimage")
    form.finishLookup(LookupOutcome(
      app: req2.app,
      target: movedTarget,
      release: some(rel),
      icons: @[IconCandidate(name: "icon.png", png: "PNGDATA")],
    ))
    check form.ready
    check form.candidate.get.repo == "newowner/app"
    check "moved to newowner/app" in form.status
    check form.selectedIcon == some("PNGDATA")
    check form.addButton().enabled
    check form.installButton().enabled
    check form.installButton().primary

    # Choosing default icon (index == icons.len) clears selectedIcon
    form.selectIcon(1)
    check form.selectedIcon.isNone

    # Changing preview channel invalidates release while keeping icons
    form.setPreview(true)
    check not form.ready
    check form.status == ChannelChangedText
    check form.icons.len == 1

  test "cancel and leave drop in-flight lookup":
    var form = initAddForm()
    discard form.start()
    form.setUrl("owner/app")
    let req = form.beginLookup(@[]).get
    check form.cancelLookup()
    check form.lookupButton().label == CancellingText
    form.finishLookup(LookupOutcome(app: req.app, target: req.app, cancelled: true))
    check form.status == CancelledText

    let req2 = form.beginLookup(@[]).get
    check form.leave()
    form.finishLookup(LookupOutcome(app: req2.app, target: req2.app, error: "ignored"))
    check not form.ready
    check not form.isError

  test "addInspected saves repo to library without overwriting default icon":
    let tmp = getTempDir() / "appglider_taddrules_" & $getCurrentProcessId()
    createDir(tmp)
    defer: removeDir(tmp)
    let lib = newLibrary(tmp / "data", tmp / "apps")
    defer: lib.free()

    var form = initAddForm()
    discard form.start()
    form.setUrl("owner/sample")
    let req = form.beginLookup(@[]).get
    let rel = initRelease("2.0.0", "Sample.AppImage",
                          "https://github.com/owner/sample/releases/download/v2.0.0/Sample.AppImage",
                          2048, "b".repeat(64))
    form.finishLookup(LookupOutcome(app: req.app, target: req.app, release: some(rel)))
    let added = lib.addInspected(form)
    check added.isSome
    check added.get.app.repo == "owner/sample"
    check not form.ready
    check lib.apps.len == 1

suite "addrules clipboard suggestion":
  proc offered(text: string, currentUrl = "", known: seq[string] = @[]): string =
    let found = clipboardRepoSuggestion(text, currentUrl, known)
    if found.isNone: return ""
    check found.get.url == "https://github.com/" & found.get.repo
    found.get.repo

  test "offers explicit GitHub addresses as owner/name":
    for text in ["https://github.com/owner/repo",
                 "http://github.com/owner/repo",
                 "github.com/owner/repo",
                 "www.github.com/owner/repo",
                 "https://www.github.com/owner/repo/",
                 "HTTPS://GitHub.com/Owner/Repo",
                 "  https://github.com/owner/repo\n",
                 "https://github.com/owner/repo.git",
                 "https://github.com/owner/repo/releases",
                 "github.com/owner/repo/releases/tag/v1.2.0",
                 "https://github.com/owner/repo/releases/download/v1/App.AppImage",
                 "https://github.com/owner/repo/blob/main/README.md#install",
                 "https://github.com/owner/repo?tab=readme-ov-file"]:
      checkpoint text
      check offered(text) == "owner/repo"

  test "ignores text that is not a GitHub address":
    for text in ["", "   ", "\n\n", "owner/repo", "/home/user/app",
                 "~/Downloads/App.AppImage", "./github.com/owner/repo",
                 "/github.com/owner/repo", "file:///home/github.com/owner/repo",
                 "git@github.com:owner/repo.git", "ssh://git@github.com/owner/repo",
                 "https://gitlab.com/owner/repo", "https://gist.github.com/owner/abc",
                 "https://github.com.example.org/owner/repo",
                 "https://example.org/github.com/owner/repo",
                 "see https://github.com/owner/repo",
                 "https://github.com/owner/repo\nhttps://github.com/owner/other",
                 "github.com/owner/repo and more", "https://github.com/",
                 "https://github.com/owner", "github.com/owner/..",
                 "https://github.com/settings/profile",
                 "https://github.com/orgs/owner",
                 "https://github.com/owner/repo\x00",
                 "https://github.com/owner/repo/" & "a".repeat(5000)]:
      checkpoint text
      check offered(text) == ""

  test "ignores AppGlider, the entered repository and the library's":
    check offered("https://github.com/Vyrnexis/AppGlider") == ""
    check offered("github.com/vyrnexis/appglider/releases") == ""

    let text = "https://github.com/owner/repo/releases"
    check offered(text, currentUrl = "https://github.com/Owner/Repo") == ""
    check offered(text, currentUrl = "OWNER/repo") == ""
    check offered(text, currentUrl = "https://github.com/owner/other") == "owner/repo"
    check offered(text, currentUrl = "not an address") == "owner/repo"

    check offered(text, known = @["Owner/REPO"]) == ""
    check offered(text, known = @["", "owner/other"]) == "owner/repo"

  test "labels the offer with the repository":
    check clipboardSuggestionLabel("owner/repo") == "Paste owner/repo"
