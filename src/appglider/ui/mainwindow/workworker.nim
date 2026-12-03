# Included by librarywindow.nim; not a module.

proc workWorker(job: WorkJob) {.thread.} =
  {.cast(gcsafe).}:
    case job.kind
    of wkInstall:
      var lastPct = -1
      var startTime = getMonoTime()
      var lastReport = startTime
      var reported = false
      let appId = job.app.id
      let progressCb: Progress = proc (message: string, done, total: int64) {.closure, gcsafe.} =
        if total > 0:
          let pct = int(clamp((done * 100) div total, 0'i64, 100'i64))
          let now = getMonoTime()
          let elapsed = float((now - lastReport).inNanoseconds) / 1e9
          if pct != lastPct and (not reported or pct == 100 or elapsed >= 0.12):
            lastPct = pct
            lastReport = now
            reported = true
            let totalElapsed = float((now - startTime).inNanoseconds) / 1e9
            let detail =
              if totalElapsed >= 0.4 and done > 0 and pct < 100:
                formatTransferInfo(float(done) / totalElapsed, max(0'i64, total - done))
              else:
                ""
            runOnUi(WorkResultMsg(
              kind: wkInstall,
              done: false,
              appId: appId,
              progress: some(pct),
              transferDetail: detail,
            ), onWorkResult)
      try:
        var activeApp = job.app
        let rel =
          if job.cachedRelease.isSome:
            job.cachedRelease.get
          else:
            job.lib.followingMoves(job.app, proc (cur: App): Release =
              activeApp = cur
              job.lib.latestRelease(cur, job.cancel))
        var warnings: seq[string]
        var inst = job.lib.install(activeApp, rel, job.cancel, progressCb, warnings)
        discard job.lib.client().rememberRelease(activeApp, rel, job.lib.cacheDir)
        # Still the default icon: use the AppImage's own (no GitHub requests); when it has
        # none, the window looks on GitHub.
        var iconApplied = false
        var findIcon = false
        try:
          if job.lib.usesDefaultIcon(activeApp):
            var extracted = none(string)
            try:
              extracted = place.describeAppImage(inst.path, job.cancel).icon
            except Cancelled:
              raise  # the install is done; skip the icon, including the search for one
            except CatchableError:
              discard
            if extracted.isSome:
              job.lib.setIcon(activeApp, extracted, cancel = job.cancel)
              iconApplied = true
            else:
              findIcon = true
        except CatchableError:
          discard
        runOnUi(WorkResultMsg(
          kind: wkInstall,
          done: true,
          appId: job.app.id,
          appName: activeApp.name,
          isUpdate: job.isUpdate,
          installed: some(move inst),  # moved, never shared: Installed holds a JsonNode
          release: some(rel),
          warnings: warnings,
          iconApplied: iconApplied,
          findIcon: findIcon,
        ), onWorkResult)
      except Cancelled:
        runOnUi(WorkResultMsg(
          kind: wkInstall,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          cancelled: true,
        ), onWorkResult)
      except BuildChoiceRequired as e:
        runOnUi(WorkResultMsg(
          kind: wkInstall,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          buildChoices: e.choices,
          error: e.msg,
        ), onWorkResult)
      except CatchableError as e:
        runOnUi(WorkResultMsg(
          kind: wkInstall,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          error: e.msg,
        ), onWorkResult)

    of wkProbeBuild:
      try:
        var activeApp = job.app
        let rel = job.lib.followingMoves(job.app, proc (cur: App): Release =
          activeApp = cur
          job.lib.latestRelease(cur, job.cancel))
        runOnUi(WorkResultMsg(
          kind: wkProbeBuild,
          done: true,
          appId: job.app.id,
          appName: activeApp.name,
          isUpdate: job.isUpdate,
          release: some(rel),
        ), onWorkResult)
      except Cancelled:
        runOnUi(WorkResultMsg(
          kind: wkProbeBuild,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          cancelled: true,
        ), onWorkResult)
      except BuildChoiceRequired as e:
        runOnUi(WorkResultMsg(
          kind: wkProbeBuild,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          buildChoices: e.choices,
          error: e.msg,
        ), onWorkResult)
      except CatchableError as e:
        runOnUi(WorkResultMsg(
          kind: wkProbeBuild,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          error: e.msg,
        ), onWorkResult)

    of wkUpdateAll:
      var activeIdx = 0
      var lastAppId = ""
      var lastPct = -2
      var appStartTime = getMonoTime()
      var lastReport = appStartTime
      let targetApps = job.apps
      let progressCb: Progress = proc (message: string, done, total: int64) {.closure, gcsafe.} =
        if activeIdx >= targetApps.len: return
        let appId = targetApps[activeIdx].id
        let now = getMonoTime()
        if appId != lastAppId:
          appStartTime = now
        let pctOpt =
          if total > 0: some(int(clamp((done * 100) div total, 0'i64, 100'i64)))
          else: none(int)
        let pctKey = if pctOpt.isSome: pctOpt.get else: -1
        let elapsed = float((now - lastReport).inNanoseconds) / 1e9
        if appId != lastAppId or (pctKey != lastPct and (pctKey == 100 or pctKey < 0 or elapsed >= 0.12)):
          lastAppId = appId
          lastPct = pctKey
          lastReport = now
          let totalElapsed = float((now - appStartTime).inNanoseconds) / 1e9
          let detail =
            if totalElapsed >= 0.4 and done > 0 and total > 0 and pctKey < 100:
              formatTransferInfo(float(done) / totalElapsed, max(0'i64, total - done))
            else:
              ""
          runOnUi(WorkResultMsg(
            kind: wkUpdateAll,
            done: false,
            stepDone: false,
            appId: appId,
            working: "Updating",
            progress: pctOpt,
            transferDetail: detail,
          ), onWorkResult)
      let stepCb: Step = proc (appId: string, releases: OrderedTable[string, Release],
                               errors: OrderedTable[string, string]) =
        inc activeIdx
        let relOpt = if appId in releases: some(releases[appId]) else: none(Release)
        let errStr = errors.getOrDefault(appId)
        runOnUi(WorkResultMsg(
          kind: wkUpdateAll,
          done: false,
          stepDone: true,
          appId: appId,
          release: relOpt,
          error: errStr,
        ), onWorkResult)
      let describeCb: Describe = proc (err: ref Exception): string =
        if err != nil and err.msg.len > 0: err.msg else: "Update failed."
      let run = updateall.runUpdateAll(
        job.lib, job.apps, job.versions, job.cancel, progressCb, stepCb, describeCb)
      var firstErr = ""
      for _, e in run.errors:
        firstErr = e
        break
      var firstWarn = ""
      for _, w in run.warnings:
        firstWarn = w
        break
      var multiChoices: seq[tuple[appId: string, choices: seq[tuple[pattern, name: string]]]]
      for aid, bc in run.buildChoices:
        if bc != nil and bc.choices.len > 0:
          multiChoices.add (appId: aid, choices: bc.choices)
      runOnUi(WorkResultMsg(
        kind: wkUpdateAll,
        done: true,
        updatedCount: run.updated.len,
        skippedRunningCount: run.skippedRunning.len,
        errorCount: run.errors.len,
        firstError: firstErr,
        firstWarning: firstWarn,
        stopped: run.stopped,
        cancelled: run.cancelled,
        multiBuildChoices: multiChoices,
      ), onWorkResult)

    of wkRollback, wkUninstall, wkForceClose, wkRemoveRepo, wkForgetMissing:
      var msg = WorkResultMsg(kind: job.kind, done: true, appId: job.app.id,
                              appName: job.app.name, manual: job.app.manual)
      try:
        case job.kind
        of wkRollback:
          job.lib.rollback(job.app, job.cancel)
        of wkUninstall:
          msg.note =
            if job.app.manual: manual.removeFileApp(job.lib, job.app)
            else: job.lib.remove(job.app)
        of wkForceClose:
          discard job.lib.forceClose(job.app)
        of wkRemoveRepo:
          job.lib.removeRepository(job.app.id)
        of wkForgetMissing:
          job.lib.forgetMissing(job.app.id)
          if job.app.manual:
            try: job.lib.removeRepository(job.app.id)
            except CatchableError: discard
        else:
          discard
      except CatchableError as e:
        msg.error = e.msg
      runOnUi(msg, onWorkResult)

    of wkAddFile:
      var msg = WorkResultMsg(kind: wkAddFile, done: true, appId: job.app.id,
                              appName: job.app.name, manual: true)
      try:
        msg.note = manual.addFile(job.lib, job.app, job.source, job.version, job.icon,
                                  job.cancel, identify = job.identify)
      except CatchableError as e:
        msg.error = e.msg
      runOnUi(msg, onWorkResult)

    of wkReplaceFile:
      var msg = WorkResultMsg(kind: wkReplaceFile, done: true, appId: job.app.id,
                              appName: job.app.name, manual: job.app.manual)
      try:
        manual.replaceFile(job.lib, job.app, job.source, job.version, job.cancel)
      except CatchableError as e:
        msg.error = e.msg
      runOnUi(msg, onWorkResult)

    of wkMoveSelf:
      var msg = WorkResultMsg(kind: wkMoveSelf, done: true, source: job.source)
      try:
        let target = job.folder / extractFilename(job.source)
        if fileExists(target) and not selfupdate.sameFile(target, job.source) and
            replaceable(target) and processes.running(target):
          raise newException(ValueError,
            "The copy of AppGlider in " & job.folder & " is running. Close it first.")
        msg.path = placeAppImage(job.source, job.folder, job.cancel, replace = true)
      except CatchableError as e:
        msg.error = e.msg
      runOnUi(msg, onWorkResult)
