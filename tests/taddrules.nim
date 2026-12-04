import std/[options, os, strutils, unittest]
import appglider/core/catalog
import appglider/github/[assets, icons]
import appglider/install/library
import appglider/ui/addrules

suite "addrules":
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
