# AppGlider Test Porting Catalogue

Complete mapping of every Python test case in `tests/test_*.py` against the Nim test suite in `tests/t*.nim`.

## Summary

| Metric | Count |
| --- | ---: |
| Total Python test cases (`test_*.py`, 35 files) | 917 |
| `ported` | 556 |
| `adapted` | 119 |
| `deferred` (Phase 2/3 GUI) | 216 |
| `dropped` | 26 |
| Total Nim test cases (`t*.nim`, 51 files) | 1,310 (1,309 OK, 1 skipped) |
| Nim-specific / standalone module test cases (`tappstatus`, `tbootstrap`, `tcli`, `thtmlscan`, `tpaths`, `tpreferences`, `tqtini`, `trecords`, `tshlex`, `tstorage`, `tsubprocess`, `ttextutil`, `ttransport`) | 215 |

### Notes

- **GUI-only tests (`deferred`)**: All PySide6 widget, window, dialog, icon picker, App page, and cross-page UX tests are deferred to Phase 2/3 (GUI) rather than dropped.
- **Window rules without a window**: `tests/tguilogic.nim` (rows, order, menus, App page, tray, checks), `tests/tsettingshelpers.nim` (folders, commands, space used, AppGlider's own files, catalog export), `tests/tworkmessages.nim` (result sentences, notifications, catalog import), `tests/tactionrules.nim` (confirmations, action reports, Update all, error wording, Sort A–Z, pins), `tests/tselfrules.nim` (self-update banner and restart, tray hint, second launch), `tests/tpagedetails.nim` (the App page's What's new and Versions panels, Roll back) and `tests/tcheckrules.nim` (scheduled checks, quota guard, offline backoff, update notifications, check-time/failure wording, updates banner and badge build-choice rules) port the rules in `ui/viewlogic.nim`, `ui/notices.nim`, `ui/actionrules.nim`, `ui/selfrules.nim`, `ui/checkrules.nim`, `ui/pagedetails.nim` and `ui/mainwindow/settingshelpers.nim`. Widget layout, drawing and signal wiring stay `deferred`.
- **Skipped Nim tests**: `tests/tplace.nim` skips 1 test (`"real unsquashfs extraction when squashfs-tools is installed"`) when `squashfs-tools` (`unsquashfs`/`mksquashfs`) is not installed on the host (29 OK, 1 skipped). It is the only skipped test.
- **Split library suites**: `tests/tlibrary.nim` (141 tests) was split to mirror `src/appglider/install/`: `tests/tlibregistry.nim` (17), `tests/tlibcatalog.nim` (30), `tests/tlibshortcuts.nim` (28), `tests/tliblaunch.nim` (18), `tests/tlibsweep.nim` (7), `tests/tlibinstall.nim` (23), and `tests/tlibcommands.nim` (18).
- **Nim-specific test suites**: Beyond direct ports of Python tests, the Nim suite includes dedicated unit tests for Nim-only or standalone modules: `tests/tappstatus.nim` (21), `tests/tbootstrap.nim` (4), `tests/tcli.nim` (29), `tests/thtmlscan.nim` (10), `tests/tpaths.nim` (5), `tests/tpreferences.nim` (30), `tests/tqtini.nim` (21), `tests/trecords.nim` (11), `tests/tshlex.nim` (12), `tests/tstorage.nim` (3), `tests/tsubprocess.nim` (20), `tests/ttextutil.nim` (8), and `tests/ttransport.nim` (41).

### Nim Test Counts

Actual counts from `bash scripts/test.sh` (51 files, 1,309 OK, 0 failed, 1 skipped):

| Nim Test File | Total | OK | Skipped |
| --- | ---: | ---: | ---: |
| `tests/tactionrules.nim` | 45 | 45 | 0 |
| `tests/tappimage.nim` | 16 | 16 | 0 |
| `tests/tappstatus.nim` | 21 | 21 | 0 |
| `tests/tassets.nim` | 33 | 33 | 0 |
| `tests/tbootstrap.nim` | 4 | 4 | 0 |
| `tests/tcatalog.nim` | 22 | 22 | 0 |
| `tests/tcatalogfile.nim` | 53 | 53 | 0 |
| `tests/tcheckrules.nim` | 16 | 16 | 0 |
| `tests/tcli.nim` | 29 | 29 | 0 |
| `tests/tcontrast.nim` | 11 | 11 | 0 |
| `tests/tdesktopentry.nim` | 25 | 25 | 0 |
| `tests/tdownload.nim` | 42 | 42 | 0 |
| `tests/tguilogic.nim` | 66 | 66 | 0 |
| `tests/thooks.nim` | 21 | 21 | 0 |
| `tests/thtmlscan.nim` | 10 | 10 | 0 |
| `tests/thttp.nim` | 83 | 83 | 0 |
| `tests/ticons.nim` | 38 | 38 | 0 |
| `tests/tinstance.nim` | 10 | 10 | 0 |
| `tests/tlaunchoptions.nim` | 8 | 8 | 0 |
| `tests/tlibcatalog.nim` | 30 | 30 | 0 |
| `tests/tlibcommands.nim` | 18 | 18 | 0 |
| `tests/tlibinstall.nim` | 23 | 23 | 0 |
| `tests/tliblaunch.nim` | 18 | 18 | 0 |
| `tests/tlibregistry.nim` | 17 | 17 | 0 |
| `tests/tlibshortcuts.nim` | 28 | 28 | 0 |
| `tests/tlibsweep.nim` | 7 | 7 | 0 |
| `tests/tmanual.nim` | 33 | 33 | 0 |
| `tests/tmoves.nim` | 6 | 6 | 0 |
| `tests/tnotes.nim` | 35 | 35 | 0 |
| `tests/tpagedetails.nim` | 12 | 12 | 0 |
| `tests/tpages.nim` | 35 | 35 | 0 |
| `tests/tpaths.nim` | 5 | 5 | 0 |
| `tests/tplace.nim` | 30 | 29 | 1 |
| `tests/tpreferences.nim` | 30 | 30 | 0 |
| `tests/tprocesses.nim` | 14 | 14 | 0 |
| `tests/tqtini.nim` | 21 | 21 | 0 |
| `tests/trecords.nim` | 11 | 11 | 0 |
| `tests/treleaseinfo.nim` | 50 | 50 | 0 |
| `tests/tselfupdate.nim` | 66 | 66 | 0 |
| `tests/tselfrules.nim` | 27 | 27 | 0 |
| `tests/tsettingshelpers.nim` | 36 | 36 | 0 |
| `tests/tshlex.nim` | 12 | 12 | 0 |
| `tests/tshortcuts.nim` | 60 | 60 | 0 |
| `tests/tstatus.nim` | 12 | 12 | 0 |
| `tests/tstorage.nim` | 3 | 3 | 0 |
| `tests/tsubprocess.nim` | 20 | 20 | 0 |
| `tests/ttextutil.nim` | 8 | 8 | 0 |
| `tests/ttransport.nim` | 41 | 41 | 0 |
| `tests/tupdateall.nim` | 13 | 13 | 0 |
| `tests/tversions.nim` | 12 | 12 | 0 |
| `tests/tworkmessages.nim` | 24 | 24 | 0 |

## Per-File Summary

| Python Test File | Total | Ported | Adapted | Deferred | Dropped | Nim Counterpart(s) |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| `test_add_settings_ux.py` | 33 | 2 | 2 | 29 | 0 | `tests/tsettingshelpers.nim` |
| `test_app.py` | 3 | 1 | 2 | 0 | 0 | `tests/tinstance.nim`, `tests/tsettingshelpers.nim` |
| `test_app_page.py` | 69 | 8 | 18 | 43 | 0 | `tests/tactionrules.nim`, `tests/tguilogic.nim`, `tests/tnotes.nim`, `tests/tpagedetails.nim` |
| `test_build_docs.py` | 15 | 0 | 0 | 0 | 15 | — |
| `test_builds.py` | 10 | 10 | 0 | 0 | 0 | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tlibcatalog.nim`, `tests/treleaseinfo.nim` |
| `test_catalog_address.py` | 18 | 11 | 4 | 3 | 0 | `tests/tcatalogfile.nim`, `tests/thttp.nim`, `tests/tworkmessages.nim` |
| `test_catalog_import.py` | 10 | 10 | 0 | 0 | 0 | `tests/tlibcatalog.nim` |
| `test_catalogfile.py` | 15 | 15 | 0 | 0 | 0 | `tests/tcatalogfile.nim` |
| `test_check_catalog.py` | 10 | 0 | 0 | 0 | 10 | — |
| `test_contrast.py` | 3 | 3 | 0 | 0 | 0 | `tests/tcontrast.nim` |
| `test_desktopentry.py` | 22 | 22 | 0 | 0 | 0 | `tests/tdesktopentry.nim`, `tests/tshortcuts.nim` |
| `test_discovery.py` | 13 | 13 | 0 | 0 | 0 | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |
| `test_error_messages.py` | 11 | 11 | 0 | 0 | 0 | `tests/tactionrules.nim`, `tests/thttp.nim` |
| `test_file_flow.py` | 12 | 7 | 2 | 3 | 0 | `tests/tguilogic.nim`, `tests/tmanual.nim`, `tests/tplace.nim` |
| `test_github_status.py` | 8 | 8 | 0 | 0 | 0 | `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tstatus.nim` |
| `test_gui.py` | 126 | 34 | 35 | 57 | 0 | `tests/tactionrules.nim`, `tests/tappstatus.nim`, `tests/tcheckrules.nim`, `tests/tguilogic.nim`, `tests/tpreferences.nim`, `tests/tsettingshelpers.nim`, `tests/tworkmessages.nim` |
| `test_icon_picker.py` | 6 | 0 | 0 | 6 | 0 | — |
| `test_icons.py` | 25 | 24 | 0 | 1 | 0 | `tests/ticons.nim`, `tests/tlibshortcuts.nim` |
| `test_install_commands.py` | 27 | 25 | 2 | 0 | 0 | `tests/thooks.nim`, `tests/tlibcommands.nim`, `tests/tworkmessages.nim` |
| `test_install_fixes.py` | 14 | 14 | 0 | 0 | 0 | `tests/tmanual.nim`, `tests/tplace.nim`, `tests/tselfupdate.nim` |
| `test_instance.py` | 5 | 0 | 5 | 0 | 0 | `tests/tinstance.nim` |
| `test_launch_options.py` | 29 | 29 | 0 | 0 | 0 | `tests/tlaunchoptions.nim`, `tests/tliblaunch.nim`, `tests/tlibshortcuts.nim`, `tests/tshortcuts.nim` |
| `test_library.py` | 83 | 83 | 0 | 0 | 0 | `tests/tappimage.nim`, `tests/tassets.nim`, `tests/tlibcatalog.nim`, `tests/tlibinstall.nim`, `tests/tliblaunch.nim`, `tests/tlibregistry.nim`, `tests/tlibshortcuts.nim`, `tests/tlibsweep.nim`, `tests/tprocesses.nim`, `tests/tshortcuts.nim`, `tests/tversions.nim` |
| `test_log_tail.py` | 6 | 6 | 0 | 0 | 0 | `tests/tappimage.nim` |
| `test_manual_apps.py` | 32 | 19 | 2 | 11 | 0 | `tests/tactionrules.nim`, `tests/tappstatus.nim`, `tests/tguilogic.nim`, `tests/tmanual.nim` |
| `test_move_self.py` | 24 | 19 | 3 | 2 | 0 | `tests/tguilogic.nim`, `tests/tmoves.nim`, `tests/tplace.nim`, `tests/tselfupdate.nim`, `tests/tsettingshelpers.nim` |
| `test_moves.py` | 11 | 9 | 1 | 1 | 0 | `tests/tassets.nim`, `tests/thttp.nim`, `tests/tmoves.nim`, `tests/tpages.nim`, `tests/tworkmessages.nim` |
| `test_polish.py` | 20 | 4 | 1 | 15 | 0 | `tests/tsettingshelpers.nim` |
| `test_prereleases.py` | 15 | 15 | 0 | 0 | 0 | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tlibcatalog.nim`, `tests/treleaseinfo.nim` |
| `test_release_info.py` | 42 | 42 | 0 | 0 | 0 | `tests/tassets.nim`, `tests/thttp.nim`, `tests/tpages.nim`, `tests/treleaseinfo.nim` |
| `test_releases.py` | 33 | 32 | 0 | 0 | 1 | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/thttp.nim`, `tests/tpages.nim`, `tests/tversions.nim` |
| `test_repositories.py` | 44 | 14 | 4 | 26 | 0 | `tests/tcatalog.nim`, `tests/tlibcatalog.nim`, `tests/tsettingshelpers.nim`, `tests/tworkmessages.nim` |
| `test_self_update.py` | 92 | 57 | 26 | 9 | 0 | `tests/tcheckrules.nim`, `tests/tguilogic.nim`, `tests/tinstance.nim`, `tests/tselfrules.nim`, `tests/tselfupdate.nim`, `tests/tsettingshelpers.nim`, `tests/tworkmessages.nim` |
| `test_update_all.py` | 3 | 3 | 0 | 0 | 0 | `tests/tupdateall.nim` |
| `test_window_ux.py` | 28 | 6 | 12 | 10 | 0 | `tests/tactionrules.nim`, `tests/tcheckrules.nim`, `tests/tguilogic.nim`, `tests/tselfrules.nim`, `tests/tworkmessages.nim` |

## Detailed Breakdown by Python Test File

### `test_add_settings_ux.py` (33 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `AddPageTests.test_errors_are_red_and_progress_is_muted_with_an_accessible_name` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_a_duplicate_names_the_app_already_in_the_library` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_the_file_panel_comes_last_and_the_result_sits_above_the_buttons` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_a_chosen_file_hides_the_repository_controls_and_is_not_discarded` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_the_file_note_is_said_once` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_a_file_copy_drives_a_determinate_bar_beside_the_button` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_pickers_open_in_downloads_with_a_home_fallback` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_a_chosen_icon_file_is_added_to_the_options_and_selected` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_add_page_build_and_icon_tooltips_escape_rich_text` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_one_primary_button_and_a_tooltip_on_the_disabled_add` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_a_file_has_a_single_primary_add` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_each_way_to_add_emits_only_its_own_signal` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_changing_the_release_channel_after_a_lookup_says_to_look_up_again` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_editing_url_or_name_after_lookup_restores_primary_and_tooltips` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_the_user_visible_wording_avoids_prerelease` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `AddPageTests.test_moved_repository_keeps_icon_lookup_error` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `InstallCommandsTests.test_the_commands_live_in_their_own_panel_at_the_end_of_updates` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `InstallCommandsTests.test_refused_commands_say_not_saved_and_that_the_old_one_is_used` | `ported` | `tests/tsettingshelpers.nim` |  |
| `InstallCommandsTests.test_a_saved_command_shows_saved_for_a_moment` | `adapted` | `tests/tsettingshelpers.nim` | "Saved" only for a changed command; it has no expiry timer |
| `InstallCommandsTests.test_a_command_typed_during_a_task_is_kept_and_saved_afterwards` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `FolderAndCatalogTests.test_a_missing_folder_is_not_applied_and_says_why` | `ported` | `tests/tsettingshelpers.nim` |  |
| `FolderAndCatalogTests.test_an_existing_folder_applies_on_enter_and_confirms_inline` | `adapted` | `tests/tsettingshelpers.nim` | Check and refusal rules; the inline note is not asserted |
| `FolderAndCatalogTests.test_tasks_show_one_muted_line_on_the_blocked_panels` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `FolderAndCatalogTests.test_the_import_result_is_also_shown_in_the_catalogs_panel` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `FolderAndCatalogTests.test_update_space_used_expands_tilde_in_applied_folder` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `FolderAndCatalogTests.test_space_used_skips_startup_build_and_unchanged_refreshes` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `FolderAndCatalogTests.test_catalog_wording_does_not_mention_toml` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `FolderAndCatalogTests.test_without_a_system_tray_the_close_to_tray_row_is_disabled` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `FolderAndCatalogTests.test_modal_dialogs_parent_to_the_main_window` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `FocusTests.test_section_buttons_and_swatches_take_the_keyboard_and_show_a_ring` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `FocusTests.test_tab_moves_the_focus_through_the_section_buttons_and_swatches` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `CatalogPreviewTests.test_enter_accepts_and_a_preview_with_nothing_new_closes` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |
| `CatalogPreviewTests.test_paint_space_segments_guards_non_positive_rects` | `deferred` | — | PySide6 Add page / Settings / catalog preview UX (Phase 2/3 GUI) |

### `test_app.py` (3 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `EntryPointTests.test_packaged_shortcut_points_at_original_image_with_spaces` | `ported` | `tests/tsettingshelpers.nim` |  |
| `EntryPointTests.test_foreign_appimage_environment_does_not_replace_development_command` | `adapted` | `tests/tsettingshelpers.nim` | A development start uses the running binary, not python -O -m appglider |
| `EntryPointTests.test_the_instance_lock_is_released_when_startup_fails` | `adapted` | `tests/tinstance.nim` | Single-instance lock lifecycle covered in tinstance.nim; PySide6 startup wrapper deferred |

### `test_app_page.py` (69 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `AppPageTests.test_force_close_shows_only_while_the_app_runs_and_asks_first` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_an_action_stopped_by_a_running_app_offers_force_close` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_rows_open_the_page_and_back_restores_view_filter_and_search` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_the_back_link_names_the_updates_view_and_keeps_it_selected` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_the_scroll_position_of_the_list_comes_back` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_choosing_a_sidebar_entry_leaves_the_page` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_the_page_follows_window_state_and_closes_when_its_app_is_removed` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_the_primary_action_follows_the_same_rules_as_the_row` | `adapted` | `tests/tguilogic.nim` | Header button rules; the Launch button styling and channel control are not asserted |
| `AppPageTests.test_release_channel_saves_clears_old_results_and_updates_the_row` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_a_failed_channel_save_keeps_the_old_choice` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_hold_and_pin_switches_use_the_window_actions` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_saving_launch_options_leaves_the_desktop_database_to_a_worker` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_a_failed_shortcut_repair_is_reported_after_the_worker_ends` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_launch_options_save_when_editing_finishes_and_refuse_bad_input` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_the_startup_refresh_of_menu_entries_runs_once_in_the_background` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_build_choice_saves_through_the_library_and_keeps_caches_apart` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_cancelling_the_build_choice_changes_nothing` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_failed_build_save_keeps_the_old_choice_and_repository` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_a_build_choice_raised_by_an_install_opens_the_page_and_asks` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_leaving_and_returning_keeps_the_result_of_a_page_job` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_icon_search_saves_the_found_icon_or_asks_between_several` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_icon_search_failures_and_empty_results_leave_the_icon_alone` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_a_local_icon_is_saved_and_a_broken_one_is_refused` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_the_icon_search_can_be_cancelled_without_changing_the_icon` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_shortcut_rollback_and_uninstall_use_the_window_actions` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_rolling_back_asks_first_and_says_the_current_version_is_kept` | `adapted` | `tests/tactionrules.nim` | The question, without the dialog |
| `AppPageTests.test_removing_from_the_library_asks_first_and_returns_to_the_list` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_an_installed_app_cannot_be_removed_from_the_library` | `adapted` | `tests/tguilogic.nim` | Neither the page nor the menu offers removal for an installed app |
| `AppPageTests.test_the_row_menu_offers_only_what_fits_the_app_state` | `adapted` | `tests/tguilogic.nim` | Nim menu captions; no "Open repository" or shortcut entry |
| `AppPageTests.test_a_moved_appimage_shows_as_missing_and_can_be_reinstalled_or_forgotten` | `adapted` | `tests/tguilogic.nim` | The Installed pill counts a missing copy; forgetting asks nothing |
| `AppPageTests.test_the_row_menu_removes_an_uninstalled_app_from_the_library` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_manage_shows_only_the_action_that_applies` | `adapted` | `tests/tguilogic.nim` | Other hints; dividers are drawn |
| `AppPageTests.test_manage_busy_state_disables_the_visible_button` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_busy_buttons_say_why_they_wait` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_launch_waits_only_while_this_app_is_worked_on` | `ported` | `tests/tguilogic.nim` |  |
| `AppPageTests.test_forget_hint_matches_what_is_deleted` | `adapted` | `tests/tguilogic.nim` | Other hint wording |
| `AppPageTests.test_checking_label_follows_the_running_check_after_switching_apps` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_focus_moves_to_remove_when_the_focused_uninstall_button_disappears` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_versions_show_the_installed_copy_the_previous_copy_and_their_size` | `adapted` | `tests/tpagedetails.nim` | The panel's lines and tooltips; the widgets are not shown |
| `AppPageTests.test_stable_and_preview_versions_and_the_check_time_come_from_the_release_info` | `adapted` | `tests/tpagedetails.nim` | The panel's lines and check time; the widgets are not shown |
| `AppPageTests.test_whats_new_shows_the_offered_release_with_its_date_size_and_link` | `adapted` | `tests/tpagedetails.nim` | Heading, date, size, checksum words and link address; the click is not run |
| `AppPageTests.test_missing_notes_say_so_and_still_link_to_the_release` | `adapted` | `tests/tpagedetails.nim` | The wording and link address, without the widgets |
| `AppPageTests.test_notes_never_show_a_local_image` | `ported` | `tests/tnotes.nim` |  |
| `AppPageTests.test_html_in_notes_never_hides_the_rest` | `ported` | `tests/tnotes.nim` |  |
| `AppPageTests.test_a_stray_backtick_does_not_protect_tags_in_later_paragraphs` | `ported` | `tests/tnotes.nim` |  |
| `AppPageTests.test_message_boxes_show_names_as_plain_text` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_notes_never_load_resources_and_only_web_links_open` | `adapted` | `tests/tguilogic.nim` | The parsed document carries no image or unsafe link; there is no resource loader |
| `AppPageTests.test_long_notes_start_as_a_preview_and_expand_in_the_page` | `ported` | `tests/tnotes.nim` |  |
| `AppPageTests.test_short_notes_need_no_toggle` | `ported` | `tests/tnotes.nim` |  |
| `AppPageTests.test_the_page_needs_no_horizontal_scrolling_at_the_minimum_window_size` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_columns_stack_when_a_wide_font_leaves_too_little_room` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_up_to_date_apps_show_the_notes_of_their_current_release` | `ported` | `tests/tguilogic.nim` |  |
| `AppPageTests.test_a_running_app_shows_running_on_the_page_and_launch_says_so` | `adapted` | `tests/tguilogic.nim` | Chip and removal hint; Launch has no "Already running" tooltip |
| `AppPageTests.test_an_available_update_outranks_running_and_keeps_one_button_width` | `adapted` | `tests/tguilogic.nim` | Status and button label; width is layout |
| `AppPageTests.test_changing_the_channel_starts_a_check_of_this_app` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_a_build_saved_while_up_to_date_says_the_copy_is_unchanged` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_build_save_failures_use_plain_sentences` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_finding_icons_says_how_many_were_found` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_the_repository_is_a_link_and_a_not_installed_page_stays_short` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_preference_texts_are_plain_and_the_build_value_is_in_the_control` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_a_refused_pin_resets_the_switch` | `adapted` | `tests/tactionrules.nim` | The refusal and the hint texts; the switch is not asserted |
| `AppPageTests.test_saved_launch_options_say_so_under_the_field` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `AppPageTests.test_failures_note_is_red_offline_is_muted_and_a_missing_file_shows_its_path` | `adapted` | `tests/tpagedetails.nim` | The note, whether it is a failure, the old path and Manage's removal; colour is not read |
| `AppPageTests.test_roll_back_is_a_link_on_the_previous_copy_line` | `adapted` | `tests/tpagedetails.nim` | Where Roll back shows, when it waits and its hint |
| `AppPageTests.test_a_manual_app_keeps_roll_back_in_manage_with_its_own_hints` | `adapted` | `tests/tguilogic.nim` | Other hint wording |
| `AppPageTests.test_the_helpers_format_dates_sizes_versions_and_links` | `ported` | `tests/tpagedetails.nim` |  |
| `AppPageTests.test_the_result_of_a_check_arrives_in_the_labels` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `ControlTests.test_a_switch_toggles_with_space_and_the_mouse_and_paints_in_both_states` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |
| `ControlTests.test_a_segmented_control_is_exclusive_and_reports_only_user_changes` | `deferred` | — | PySide6 App page widgets and release notes UI (Phase 2/3 GUI) |

### `test_build_docs.py` (15 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `BuildDocsTest.test_github_slug` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_slugger_deduplicates` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_heading_ids_and_permalinks` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_link_rewriting` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_image_is_copied_and_sized` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_missing_link_fails` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_missing_page_file_fails` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_invalid_nav_slug_fails` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_page_url_is_escaped_in_html_and_xml` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_stash_re_uses_markdown_html_placeholder` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_alerts` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_tables_and_code` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_full_build` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_rebuild_is_clean_and_deterministic` | `dropped` | — | Tests Python repo packaging/build_docs.py script |
| `BuildDocsTest.test_check_writes_nothing` | `dropped` | — | Tests Python repo packaging/build_docs.py script |

### `test_builds.py` (10 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `BuildTests.test_four_part_versions_preserve_numeric_and_preview_ordering` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tlibcatalog.nim` |  |
| `BuildTests.test_multiple_candidates_require_explicit_choice_and_keep_cpu_filtering` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tlibcatalog.nim` |  |
| `BuildTests.test_saved_variant_survives_version_and_timestamp_changes_but_never_switches` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tlibcatalog.nim` |  |
| `BuildTests.test_colliding_build_dates_remain_selectable_without_arbitrary_matching` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tlibcatalog.nim` |  |
| `BuildTests.test_case_distinct_choices_stay_separate_in_selection_and_caches` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tlibcatalog.nim` |  |
| `BuildTests.test_api_public_fallback_and_cache_agree_on_selected_build` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tlibcatalog.nim` |  |
| `BuildTests.test_discovery_retains_both_channels_and_caches_missing_build_attention` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `BuildTests.test_preferences_are_additive_persist_and_reject_corruption_without_data_loss` | `ported` | `tests/tlibcatalog.nim`, `tests/tassets.nim` |  |
| `BuildTests.test_renamed_preview_build_requires_confirmation_and_retains_both_channels` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `BuildTests.test_four_part_install_update_and_rollback_keep_correct_build_and_records` | `ported` | `tests/tlibcatalog.nim`, `tests/tassets.nim` |  |

### `test_catalog_address.py` (18 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `AddressTests.test_accepted_forms_map_to_the_raw_address` | `ported` | `tests/tcatalogfile.nim` |  |
| `AddressTests.test_folders_and_encoded_parts_are_kept` | `ported` | `tests/tcatalogfile.nim` |  |
| `AddressTests.test_refused_forms_raise_a_plain_sentence` | `ported` | `tests/tcatalogfile.nim` |  |
| `AddressTests.test_a_bare_repository_asks_for_the_file` | `ported` | `tests/tcatalogfile.nim` |  |
| `DownloadTests.test_the_raw_address_is_requested_and_the_body_returned` | `ported` | `tests/thttp.nim`, `tests/tcatalogfile.nim` |  |
| `DownloadTests.test_a_missing_file_has_its_own_message` | `ported` | `tests/thttp.nim`, `tests/tcatalogfile.nim` |  |
| `DownloadTests.test_other_statuses_keep_the_general_message` | `ported` | `tests/thttp.nim`, `tests/tcatalogfile.nim` |  |
| `DownloadTests.test_the_size_limit_holds` | `ported` | `tests/thttp.nim`, `tests/tcatalogfile.nim` |  |
| `DownloadTests.test_offline_is_unreachable` | `ported` | `tests/thttp.nim`, `tests/tcatalogfile.nim` |  |
| `DownloadTests.test_a_cancelled_download_does_not_start` | `ported` | `tests/thttp.nim`, `tests/tcatalogfile.nim` |  |
| `DownloadTests.test_an_untrusted_address_is_refused` | `ported` | `tests/thttp.nim`, `tests/tcatalogfile.nim` |  |
| `AddressRowTests.test_the_row_has_a_named_field_and_a_button_that_waits_for_text` | `deferred` | — | PySide6 catalog address input row widget (Phase 2/3 GUI) |
| `AddressRowTests.test_an_address_downloads_previews_and_adds_the_apps` | `adapted` | `tests/tworkmessages.nim` | Fetch, parse and import; the note names the catalog |
| `AddressRowTests.test_the_field_and_buttons_wait_while_downloading` | `deferred` | — | PySide6 catalog address input row widget (Phase 2/3 GUI) |
| `AddressRowTests.test_an_invalid_address_shows_an_error_and_makes_no_request` | `adapted` | `tests/tworkmessages.nim` | The address is refused before any request; the window shows the reason without a prefix |
| `AddressRowTests.test_a_missing_file_shows_the_error` | `adapted` | `tests/tworkmessages.nim` | Reads "Cannot fetch apps.toml: …" |
| `AddressRowTests.test_a_file_that_is_not_a_catalog_shows_the_error` | `adapted` | `tests/tworkmessages.nim` | Reads "Cannot fetch apps.toml: …" |
| `AddressRowTests.test_nothing_starts_while_the_window_is_busy` | `deferred` | — | PySide6 catalog address input row widget (Phase 2/3 GUI) |

### `test_catalog_import.py` (10 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `CatalogImportTests.test_import_adds_new_entries_with_their_preferences` | `ported` | `tests/tlibcatalog.nim` |  |
| `CatalogImportTests.test_existing_apps_are_left_unchanged_and_reported` | `ported` | `tests/tlibcatalog.nim` |  |
| `CatalogImportTests.test_nothing_new_writes_nothing` | `ported` | `tests/tlibcatalog.nim` |  |
| `CatalogImportTests.test_import_respects_the_library_limit_without_partial_writes` | `ported` | `tests/tlibcatalog.nim` |  |
| `CatalogImportTests.test_installs_made_with_the_old_built_in_ids_match_again_after_importing` | `ported` | `tests/tlibcatalog.nim` |  |
| `CatalogImportTests.test_the_bundled_example_catalog_matches_the_published_one_and_imports_cleanly` | `ported` | `tests/tlibcatalog.nim` |  |
| `CatalogImportTests.test_invalid_entry_is_refused_before_anything_is_written` | `ported` | `tests/tlibcatalog.nim` |  |
| `CatalogImportTests.test_description_survives_a_restart_and_old_files_still_load` | `ported` | `tests/tlibcatalog.nim` |  |
| `CatalogImportTests.test_bad_saved_description_keeps_the_file_untouched` | `ported` | `tests/tlibcatalog.nim` |  |
| `CatalogImportTests.test_export_then_import_into_an_empty_library_reproduces_the_catalog` | `ported` | `tests/tlibcatalog.nim` |  |

### `test_catalogfile.py` (15 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `ParseTests.test_minimal_and_full_entries` | `ported` | `tests/tcatalogfile.nim` |  |
| `ParseTests.test_empty_catalog_is_valid` | `ported` | `tests/tcatalogfile.nim` |  |
| `ParseTests.test_file_level_problems_reject_everything` | `ported` | `tests/tcatalogfile.nim` |  |
| `ParseTests.test_limits` | `ported` | `tests/tcatalogfile.nim` |  |
| `ParseTests.test_one_repository_rule_is_shared` | `ported` | `tests/tcatalogfile.nim` |  |
| `ParseTests.test_reported_problems_never_carry_control_characters` | `ported` | `tests/tcatalogfile.nim` |  |
| `ParseTests.test_bad_entries_are_skipped_and_reported_while_good_ones_stay` | `ported` | `tests/tcatalogfile.nim` |  |
| `ParseTests.test_unknown_keys_are_ignored_and_reported` | `ported` | `tests/tcatalogfile.nim` |  |
| `ParseTests.test_text_is_not_interpreted` | `ported` | `tests/tcatalogfile.nim` |  |
| `RenderTests.test_render_round_trips_through_parse_and_tomllib` | `ported` | `tests/tcatalogfile.nim` |  |
| `RenderTests.test_render_escapes_control_characters_so_the_file_stays_valid` | `ported` | `tests/tcatalogfile.nim` |  |
| `RenderTests.test_entry_for_hides_generated_descriptions_and_keeps_curated_ones` | `ported` | `tests/tcatalogfile.nim` |  |
| `RenderTests.test_built_in_apps_survive_export_and_reimport` | `ported` | `tests/tcatalogfile.nim` |  |
| `StarterCatalogTests.test_the_published_starter_catalog_is_valid_and_matches_the_built_in_apps` | `ported` | `tests/tcatalogfile.nim` |  |
| `ReadTests.test_read_file_and_errors` | `ported` | `tests/tcatalogfile.nim` |  |

### `test_check_catalog.py` (10 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `CheckTests.test_good_catalog_passes` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |
| `CheckTests.test_skipped_and_duplicate_entries_fail` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |
| `CheckTests.test_each_problem_fails_the_check_and_says_why` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |
| `CheckTests.test_rate_limit_is_a_distinct_failure` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |
| `CheckTests.test_no_arguments_fails` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |
| `CommunityCatalogTests.test_parses_without_skipped_entries` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |
| `CommunityCatalogTests.test_is_in_alphabetical_order_by_name` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |
| `CommunityCatalogTests.test_does_not_repeat_the_example_catalog` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |
| `TokenTests.test_a_token_goes_only_to_the_api` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |
| `TokenTests.test_redirects_to_another_host_drop_credentials_and_validators` | `dropped` | — | Tests Python repo packaging/check_catalog.py script |

### `test_contrast.py` (3 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `ThemeContrastTests.test_token_text_and_chips_pass` | `ported` | `tests/tcontrast.nim` |  |
| `ThemeContrastTests.test_accents_pass_in_every_theme` | `ported` | `tests/tcontrast.nim` |  |
| `ThemeContrastTests.test_primary_and_danger_focus_rings_are_explicit_and_visible` | `ported` | `tests/tcontrast.nim` |  |

### `test_desktopentry.py` (22 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `ParsingTests.test_known_fields_are_kept_and_filtered` | `ported` | `tests/tdesktopentry.nim` |  |
| `ParsingTests.test_actions_keep_their_arguments_but_not_the_program_or_field_codes` | `ported` | `tests/tdesktopentry.nim` |  |
| `ParsingTests.test_unwanted_keys_are_dropped_before_anything_is_saved` | `ported` | `tests/tdesktopentry.nim` |  |
| `ParsingTests.test_control_characters_and_backslashes_discard_the_value` | `ported` | `tests/tdesktopentry.nim` |  |
| `ParsingTests.test_lists_are_capped` | `ported` | `tests/tdesktopentry.nim` |  |
| `ParsingTests.test_actions_with_an_env_wrapper_or_too_many_arguments_are_skipped` | `ported` | `tests/tdesktopentry.nim` |  |
| `ParsingTests.test_terminal_and_notify_values` | `ported` | `tests/tdesktopentry.nim` |  |
| `ParsingTests.test_text_without_a_desktop_entry_has_no_metadata` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_a_symlinked_desktop_file_is_followed_inside_the_tree` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_an_icon_behind_a_chain_of_links_is_read` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_a_loop_of_links_ends_without_an_icon` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_a_link_leaving_the_tree_is_not_followed` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_a_plain_top_level_file_needs_one_call` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_the_file_matching_the_app_is_preferred` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_links_leaving_the_tree_or_chained_links_are_refused` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_a_link_through_a_directory_link_cannot_escape` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_an_icon_through_a_directory_link_cannot_escape` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_failures_give_none` | `ported` | `tests/tdesktopentry.nim` |  |
| `ExtractionTests.test_a_runtime_that_hangs_is_killed` | `ported` | `tests/tdesktopentry.nim` |  |
| `EntryTextTests.test_without_metadata_the_entry_is_plain_but_marked` | `ported` | `tests/tshortcuts.nim` |  |
| `EntryTextTests.test_metadata_fills_the_descriptive_keys_only` | `ported` | `tests/tshortcuts.nim` |  |
| `EntryTextTests.test_launch_options_shape_the_exec_lines` | `ported` | `tests/tshortcuts.nim` |  |

### `test_discovery.py` (13 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `DiscoveryTests.test_generic_names_extensions_separators_and_architecture_aliases` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_wrong_architectures_and_companion_files_are_excluded` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_cpu_labels_use_boundaries_and_explicit_host_assets_are_preferred` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_ambiguous_candidates_do_not_depend_on_asset_order` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_one_file_under_two_names_needs_no_build_choice` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_builtin_and_former_names_keep_the_existing_preference` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_unsafe_names_urls_and_invalid_sizes_are_rejected` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_cura_api_public_fallback_and_cache_agree` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_public_digest_must_name_the_selected_asset` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_public_assets_preserve_escaped_names_and_download_urls` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_public_and_api_report_ambiguity_consistently` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_public_parser_rejects_conflicting_digests_and_ignores_foreign_links` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |
| `DiscoveryTests.test_changed_public_markup_fails_without_guessing` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim` |  |

### `test_error_messages.py` (11 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `DescribeErrorTests.test_common_errno_values_get_a_sentence_and_a_next_step` | `ported` | `tests/tactionrules.nim` |  |
| `DescribeErrorTests.test_a_missing_file_name_leaves_the_folder_out` | `ported` | `tests/tactionrules.nim` |  |
| `DescribeErrorTests.test_other_errors_keep_their_text` | `ported` | `tests/tactionrules.nim` |  |
| `DescribeErrorTests.test_an_unknown_os_error_gets_a_short_reason_not_the_raw_errno_text` | `ported` | `tests/tactionrules.nim` |  |
| `GitHubTextTests.test_rate_limit_rounds_minutes_up_and_reassures` | `ported` | `tests/thttp.nim` |  |
| `GitHubTextTests.test_server_errors_blame_github_and_suggest_waiting` | `ported` | `tests/thttp.nim` |  |
| `GitHubTextTests.test_unreachable_keeps_its_old_text` | `ported` | `tests/thttp.nim` |  |
| `UpdateAllMessageTests.test_plural_and_empty_results` | `ported` | `tests/tactionrules.nim` |  |
| `UpdateAllMessageTests.test_a_stop_reason_comes_first` | `ported` | `tests/tactionrules.nim` |  |
| `NetworkErrorTests.test_connection_failures_say_github_could_not_be_reached` | `ported` | `tests/thttp.nim` |  |
| `NetworkErrorTests.test_own_messages_without_an_errno_are_kept` | `ported` | `tests/thttp.nim` |  |

### `test_file_flow.py` (12 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `LegacyFolderTests.test_a_folder_with_two_plus_signs_is_still_owned_but_new_ones_are_not_made` | `ported` | `tests/tmanual.nim` |  |
| `CancelCopyTests.test_a_cancelled_copy_leaves_no_stage_and_raises_cancelled` | `ported` | `tests/tplace.nim`, `tests/tmanual.nim` |  |
| `CancelCopyTests.test_an_uncancelled_copy_is_complete_and_executable` | `ported` | `tests/tplace.nim`, `tests/tmanual.nim` |  |
| `CancelCopyTests.test_add_and_replace_stop_when_cancelled_and_clean_up` | `ported` | `tests/tmanual.nim` |  |
| `IdentifyAfterAddTests.test_the_real_details_are_read_from_the_placed_copy_when_asked` | `ported` | `tests/tmanual.nim` |  |
| `IdentifyAfterAddTests.test_a_name_the_user_edited_is_kept_and_nothing_is_read_unasked` | `ported` | `tests/tmanual.nim` |  |
| `IdentifyAfterAddTests.test_replace_reads_the_version_from_the_placed_copy` | `ported` | `tests/tmanual.nim` |  |
| `NoteTests.test_the_fallback_note_is_shown_and_the_read_happens_on_add` | `adapted` | `tests/tguilogic.nim` | Note and identify flag for a picked file; the add job wiring is not run |
| `NoteTests.test_no_note_when_the_details_were_read` | `adapted` | `tests/tguilogic.nim` | A plain "will copy this file" note; the add job wiring is not run |
| `NoteTests.test_the_add_receives_the_tasks_cancel_event` | `deferred` | — | PySide6 Add/Replace fallback note UI wiring (Phase 2/3 GUI) |
| `NoteTests.test_replace_passes_cancel_and_identify_for_a_fallback_file` | `deferred` | — | PySide6 Add/Replace fallback note UI wiring (Phase 2/3 GUI) |
| `SelfUpdateFailureTests.test_a_failed_self_update_download_shows_a_warning_dialog` | `deferred` | — | PySide6 self-update warning dialog (Phase 2/3 GUI) |

### `test_github_status.py` (8 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `GitHubStatusTests.test_normal_api_responses_report_counts_and_expire_without_guessing` | `ported` | `tests/tstatus.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim` |  |
| `GitHubStatusTests.test_a_slow_older_answer_does_not_raise_the_remaining_count` | `ported` | `tests/tstatus.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim` |  |
| `GitHubStatusTests.test_quota_is_plentiful_only_while_a_large_fresh_count_is_known` | `ported` | `tests/tstatus.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim` |  |
| `GitHubStatusTests.test_rate_limit_errors_and_restored_cooldowns_show_retry_time` | `ported` | `tests/tstatus.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim` |  |
| `GitHubStatusTests.test_secondary_limit_does_not_claim_the_primary_allowance_is_empty` | `ported` | `tests/tstatus.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim` |  |
| `GitHubStatusTests.test_missing_malformed_and_non_api_headers_do_not_invent_counts` | `ported` | `tests/tstatus.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim` |  |
| `GitHubStatusTests.test_api_cache_failure_and_public_fallback_preserve_check_times` | `ported` | `tests/tstatus.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim` |  |
| `GitHubStatusTests.test_install_discovery_and_its_cached_result_are_observed` | `ported` | `tests/tstatus.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim` |  |

### `test_gui.py` (126 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `LibraryTests.test_empty_library_shows_a_welcome_with_add_and_import` | `adapted` | `tests/tguilogic.nim` | When the welcome shows and its wording; the buttons are not pressed |
| `LibraryTests.test_appglider_identity_and_icon` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_entry_point_uses_appglider_identity` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_close_hides_to_tray_and_activation_restores_window` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_tray_start_hides_with_a_tray_and_minimises_without_one` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_start_with_my_desktop_switch_reflects_and_changes_the_entry` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_start_with_my_desktop_reverts_and_explains_an_error` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_no_tray_host_keeps_normal_close_behaviour` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_tray_menu_launches_only_managed_apps_and_shows_update_count` | `adapted` | `tests/tguilogic.nim` | Captions, tooltip and enablement; activating a tray item is not run |
| `LibraryTests.test_an_ampersand_in_an_app_name_shows_in_the_tray_menu` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_tray_icon_gets_an_update_badge_only_while_updates_wait` | `adapted` | `tests/tguilogic.nim` | The badge decision and tooltip; icon images are not compared |
| `LibraryTests.test_background_checks_are_cheap_and_explicit_details_checks_are_full` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_the_details_check_is_a_full_check` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_apps_are_in_name_order_without_a_saved_order_and_there_is_no_sort_box` | `adapted` | `tests/tguilogic.nim` | Order only; the Sort A–Z button is not asserted |
| `LibraryTests.test_apps_without_a_place_in_the_saved_order_come_last` | `ported` | `tests/tappstatus.nim` |  |
| `LibraryTests.test_sort_alphabetically_asks_first_and_keeps_pinned_apps_on_top` | `adapted` | `tests/tactionrules.nim` | The question and the saved order; the button is not clicked |
| `LibraryTests.test_library_options_are_disabled_with_fewer_than_two_apps` | `adapted` | `tests/tactionrules.nim` | The rule and tooltips; the button is not asserted |
| `LibraryTests.test_a_legacy_sort_choice_becomes_the_order_it_showed` | `adapted` | `tests/tactionrules.nim` | The migrated order, without reopening a window |
| `LibraryTests.test_a_legacy_sort_choice_keeps_an_existing_order_and_is_removed` | `ported` | `tests/tpreferences.nim` |  |
| `LibraryTests.test_nothing_is_written_when_there_is_no_legacy_sort` | `ported` | `tests/tpreferences.nim` |  |
| `LibraryTests.test_pinned_apps_come_first_in_every_order_and_persist` | `ported` | `tests/tappstatus.nim`, `tests/tpreferences.nim`, `tests/tguilogic.nim` |  |
| `LibraryTests.test_pinning_still_works_with_search_and_the_tray_menu_follows_the_order` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_unreadable_pinned_and_order_settings_are_ignored` | `ported` | `tests/tpreferences.nim` |  |
| `LibraryTests.test_row_chip_states_follow_the_status_table` | `ported` | `tests/tappstatus.nim`, `tests/tguilogic.nim` |  |
| `LibraryTests.test_install_shows_a_busy_chip_on_that_row_only` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_moving_a_row_saves_a_custom_order` | `adapted` | `tests/tguilogic.nim` | Move up/down on an end row stays in the menu and does nothing |
| `LibraryTests.test_custom_order_keeps_pinned_apps_above_unpinned_ones` | `ported` | `tests/tappstatus.nim`, `tests/tguilogic.nim` |  |
| `LibraryTests.test_installed_filter_reorders_and_keeps_hidden_apps_in_place` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_installed_filter_drop_before_a_row_and_at_the_end` | `adapted` | `tests/tguilogic.nim` | A drag lands on a row (dragging up goes before it, down after it), not on an insertion index |
| `LibraryTests.test_installed_filter_reordering_stays_inside_the_pinned_group` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_dropping_a_row_reorders_the_list_and_shows_a_drop_line` | `adapted` | `tests/tguilogic.nim` | Resulting order only; the drop line is drawn |
| `LibraryTests.test_dropping_below_the_last_row_and_across_the_pin_boundary_is_clamped` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_drag_handle_shows_when_reordering_works_and_only_it_starts_a_drag` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_reordering_is_disabled_while_searching_and_on_updates` | `ported` | `tests/tappstatus.nim`, `tests/tguilogic.nim` |  |
| `LibraryTests.test_tray_installed_apps_follow_the_custom_order` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_held_update_is_hidden_until_released` | `adapted` | `tests/tguilogic.nim` | Menu reads "Resume updates" / "Hold updates" |
| `LibraryTests.test_hold_is_disabled_while_busy_and_details_show_it` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_update_notifications_are_opt_in_and_sent_once_per_new_version` | `ported` | `tests/tcheckrules.nim`, `tests/tworkmessages.nim` |  |
| `LibraryTests.test_notifications_stay_quiet_when_the_user_can_already_see_the_window_or_no_tray` | `adapted` | `tests/tcheckrules.nim` | Quiet-notification rules when visible and focused or without a tray; Qt window focus not run |
| `LibraryTests.test_several_updates_are_combined_into_one_message` | `ported` | `tests/tcheckrules.nim`, `tests/tworkmessages.nim` |  |
| `LibraryTests.test_only_scheduled_checks_notify_and_a_notification_click_opens_the_window` | `adapted` | `tests/tcheckrules.nim` | Scheduled-only notification gating; tray messageClicked signal not run |
| `LibraryTests.test_checks_that_could_not_reach_github_retry_with_longer_waits` | `adapted` | `tests/tcheckrules.nim` | Offline retry delays, attempt reset and failure wording; QTimer and sidebar widgets not run |
| `LibraryTests.test_a_background_self_check_failure_retries_and_notifications_wait` | `adapted` | `tests/tcheckrules.nim` | Background self-check retry rule and deferred notification guard; QTimer not run |
| `LibraryTests.test_notification_setting_defaults_off_and_saves` | `ported` | `tests/tpreferences.nim` |  |
| `LibraryTests.test_update_check_interval_defaults_to_six_hours_and_saves` | `ported` | `tests/tpreferences.nim` |  |
| `LibraryTests.test_general_settings_persist_in_one_section_across_restarts` | `ported` | `tests/tpreferences.nim` |  |
| `LibraryTests.test_scheduled_checks_run_only_when_idle_with_apps_and_enough_quota` | `adapted` | `tests/tcheckrules.nim` | Scheduled-check guard on apps, busy, quitting and quotaLow; QTimer not run |
| `LibraryTests.test_quota_low_needs_a_known_low_unexpired_report` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_hiding_keeps_download_running_and_quit_can_cancel_safely` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_quit_still_closes_when_the_task_ends_during_the_question` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_quitting_during_a_file_copy_asks_and_waits_for_it` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_quitting_during_a_catalog_download_cancels_it_and_drops_the_result` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_a_scan_reads_the_library_records_once` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_actions_for_an_app_that_has_gone_do_nothing` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_catalog_icons_and_install_actions` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_search_by_name_description_repository_and_clear` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_typing_a_search_refreshes_once_after_a_pause` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_empty_filters_and_return_to_library` | `adapted` | `tests/tguilogic.nim` | Other empty-list sentences; Updates with nothing installed says all apps are up to date; no check button there |
| `LibraryTests.test_a_closed_updates_banner_returns_only_for_something_new` | `ported` | `tests/tworkmessages.nim` |  |
| `LibraryTests.test_updates_banner_badge_and_review_switch_views` | `adapted` | `tests/tcheckrules.nim` | Banner text and badge count rules; Review button and widget layout stay deferred |
| `LibraryTests.test_installed_filter_counts_and_hides_other_apps` | `adapted` | `tests/tguilogic.nim` | Pill reads "Installed 1"; an unknown view name is not an error |
| `LibraryTests.test_sidebar_status_block_opens_the_update_settings` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_update_count_and_versions_are_visible_before_selecting_updates` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_rows_fill_the_list_without_overlap_and_survive_filtering` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_row_controls_stay_in_one_line_at_narrow_and_wide_widths` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_clicking_name_opens_the_app_page` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_destroyed_windows_stop_receiving_system_theme_changes` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_destroyed_window_cancels_pending_launch_status_check` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_settings_apply_immediately_and_persist` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_appearance_choices_switch_and_persist` | `ported` | `tests/tpreferences.nim` |  |
| `LibraryTests.test_retired_themes_and_unknown_values_are_migrated_on_read` | `ported` | `tests/tpreferences.nim` |  |
| `LibraryTests.test_retired_theme_applies_and_shows_migrated_values` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_accent_swatches_apply_immediately_and_persist` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_system_appearance_follows_the_desktop_scheme` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_new_folder_name_is_readable_in_light_and_dark_themes` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_empty_library_and_added_repositories_make_no_background_requests` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_the_page_explicitly_checks_an_uninstalled_app_without_downloading` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_the_page_can_change_or_close_while_its_release_check_finishes` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_a_failed_page_check_keeps_cached_versions_and_allows_retry` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_queued_background_check_skips_an_app_that_was_uninstalled` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_unrecognised_entries_can_be_reviewed_kept_or_forgotten` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_release_checks_overlap_only_when_quota_is_plentiful` | `adapted` | `tests/tguilogic.nim` | Number of check workers (up to four) instead of Qt pool tasks |
| `LibraryTests.test_a_forced_check_does_not_force_checks_added_afterwards` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_a_row_shows_its_result_while_other_checks_still_run` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_refresh_only_checks_installed_apps_and_respects_release_preferences` | `adapted` | `tests/tguilogic.nim` | Targets and row results; force flags and controls not asserted |
| `LibraryTests.test_card_preference_changes_offers_and_count_without_installing` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_preferred_window_size_is_limited_to_the_screen` | `ported` | `tests/tsettingshelpers.nim` |  |
| `LibraryTests.test_window_size_is_remembered_between_launches` | `adapted` | `tests/tsettingshelpers.nim` | Saved as "width,height" under window/nim-rect, restored within the screen and the minimum size |
| `LibraryTests.test_failed_refresh_retains_badges_and_shows_last_checked_without_dialog` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_install_rechecks_an_uninstalled_app_after_a_cached_preview_failure` | `adapted` | `tests/tguilogic.nim` | No cached release is reused; the install itself is not run |
| `LibraryTests.test_closing_cancels_background_refresh_without_installation_prompt` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_managed_appimage_gets_launch_action_and_installed_filter` | `adapted` | `tests/tguilogic.nim` | Row, filter and menu; launching and shortcut repair are library tests |
| `LibraryTests.test_legacy_external_link_does_not_appear_as_installed_or_updatable` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_install_update_and_rollback_through_background_ui` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_update_all_counts_only_apps_that_were_really_updated` | `adapted` | `tests/tworkmessages.nim` | The line also names an app that was already up to date |
| `LibraryTests.test_update_all_stops_once_on_a_rate_limit` | `adapted` | `tests/tworkmessages.nim` | The line, reason first; the "Update all stopped" dialog is not shown |
| `LibraryTests.test_update_all_names_a_failed_app_and_goes_on_with_the_rest` | `adapted` | `tests/tactionrules.nim` | The line and the list of failed apps, with fake operations; the dialog is not shown |
| `LibraryTests.test_busy_includes_a_file_copy_on_the_add_page` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_an_app_being_worked_on_is_not_launched` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_pinning_past_the_limit_says_so_and_resets_the_switch` | `adapted` | `tests/tactionrules.nim` | The refusal and its sentence; the switch is not asserted |
| `LibraryTests.test_update_all_skips_a_running_app_and_goes_on_with_the_rest` | `adapted` | `tests/tactionrules.nim` | The line and the apps offered for force close, with fake operations |
| `LibraryTests.test_a_check_from_the_tray_reports_to_a_hidden_window` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_the_tray_check_item_reads_checking_while_a_check_runs` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_a_finished_task_tells_a_hidden_window_through_the_tray` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_a_scheduled_notification_waits_for_a_running_task` | `adapted` | `tests/tcheckrules.nim` | Idle-notification guard while a task runs; task thread not run |
| `LibraryTests.test_rollback_and_remove_hide_cancel_but_other_tasks_keep_it` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_a_second_launch_while_running_says_so_in_the_footer` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_a_late_start_failure_goes_to_the_footer_after_leaving_the_page` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_update_all_shows_each_app_as_it_finishes` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_busy_state_cancellation_and_launch_stays_available` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_failed_assertion_cleans_up_without_an_interactive_dialog` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_a_folder_inside_appimagelaunchers_own_shows_a_warning` | `ported` | `tests/tsettingshelpers.nim` |  |
| `LibraryTests.test_invalid_folder_shows_an_inline_error_and_keeps_the_previous_one` | `adapted` | `tests/tsettingshelpers.nim` | The folder check and its sentences; the inline label is not asserted |
| `LibraryTests.test_folder_and_catalog_changes_wait_for_a_running_task` | `adapted` | `tests/tsettingshelpers.nim` | Applying a folder is refused with a sentence; controls stay enabled |
| `LibraryTests.test_browse_applies_a_valid_choice_at_once` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_storage_space_used_empty_library` | `adapted` | `tests/tsettingshelpers.nim` | Measurement only; an empty total formats as "0 B" |
| `LibraryTests.test_storage_space_used_order_and_sizes_with_rollback` | `adapted` | `tests/tsettingshelpers.nim` | Measured sizes and order; chart widgets and labels not asserted |
| `LibraryTests.test_about_shows_the_version_and_licence_and_each_link_opens_its_page` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_legacy_section_numbers_still_open_the_matching_section` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_footer_version_opens_about_and_settings_sections_are_accessible` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_github_status_shows_in_the_sidebar_without_network_requests` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |
| `LibraryTests.test_row_chip_describes_the_release_and_beta_waits_for_stable` | `ported` | `tests/tappstatus.nim` |  |
| `LibraryTests.test_preview_update_row_shows_the_update_and_installed_version` | `adapted` | `tests/tguilogic.nim` | No "Preview version" tooltip on the version column; row labels not scanned |
| `LibraryTests.test_preview_only_installation_waits_after_disabling_previews` | `ported` | `tests/tappstatus.nim` |  |
| `LibraryTests.test_scan_keeps_newer_channel_information_when_catalog_timestamp_is_equal` | `ported` | `tests/tguilogic.nim` |  |
| `LibraryTests.test_close_to_tray_setting_can_be_disabled` | `deferred` | — | PySide6 main window and widget tests (Phase 2/3 GUI) |

### `test_icon_picker.py` (6 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `IconPickerTests.test_each_icon_is_shown_as_a_picture_with_its_file_name` | `deferred` | — | PySide6 icon picker dialog (Phase 2/3 GUI) |
| `IconPickerTests.test_choosing_returns_the_index_and_cancel_returns_none` | `deferred` | — | PySide6 icon picker dialog (Phase 2/3 GUI) |
| `IconPickerTests.test_empty_icon_list_disables_use_button` | `deferred` | — | PySide6 icon picker dialog (Phase 2/3 GUI) |
| `IconPickerTests.test_only_png_bytes_are_decoded` | `deferred` | — | PySide6 icon picker dialog (Phase 2/3 GUI) |
| `IconPickerTests.test_choose_icon_candidate_deletes_dialog_after_exec` | `deferred` | — | PySide6 icon picker dialog (Phase 2/3 GUI) |
| `IconPickerTests.test_icon_tooltip_escapes_rich_text` | `deferred` | — | PySide6 icon picker dialog (Phase 2/3 GUI) |

### `test_icons.py` (25 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `IconTests.test_png_and_svg_are_normalised_to_bounded_png` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_the_standard_svg_document_type_line_is_accepted` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_processing_instructions_are_dropped_so_no_local_file_is_read` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_raster_icons_are_shrunk_but_never_enlarged` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_changed_icon_files_are_read_again_despite_the_pixmap_cache` | `deferred` | — | PySide6 QPixmap cache icon_pixmap (Phase 2/3 GUI) |
| `IconTests.test_invalid_large_and_external_resource_images_are_rejected` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_shared_shapes_are_accepted_but_repeated_reuse_is_refused_before_drawing` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_with_plenty_of_allowance_one_api_request_lists_files_and_images_come_from_raw` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_the_web_walk_finds_the_same_icons_without_any_api_request` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_reverse_dns_icon_names_and_project_names_decide_the_ranking` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_images_named_after_the_project_count_and_platform_variants_do_not` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_preview_build_logos_and_non_square_artwork_come_after_the_icon` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_a_very_short_project_name_does_not_match_everything_containing_it` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_bad_candidates_are_bounded_and_missing_images_are_skipped` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_a_broken_image_does_not_hide_a_good_one_with_the_same_name` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_cancellation_is_honoured_before_any_request_and_during_the_walk` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_a_moved_repository_is_followed_by_its_new_name` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_a_listing_too_large_for_the_api_falls_back_to_the_web_walk` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_the_walk_opens_top_levels_then_only_artwork_like_folders_and_skips_dependencies` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_the_walk_stops_a_little_after_the_first_strong_candidate` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_what_counts_as_a_strong_candidate` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_the_search_reports_what_it_is_doing_so_a_slow_one_does_not_look_frozen` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_the_walk_is_capped_in_pages_and_time_and_survives_page_failures` | `ported` | `tests/ticons.nim` |  |
| `IconTests.test_saved_icon_survives_restart_and_failed_replacement` | `ported` | `tests/tlibshortcuts.nim` |  |
| `IconTests.test_unknown_and_symlinked_icon_locations_are_preserved` | `ported` | `tests/tlibshortcuts.nim` |  |

### `test_install_commands.py` (27 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `PlaceholderAndEnvironmentTests.test_file_placeholder_replaces_inside_arguments` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `PlaceholderAndEnvironmentTests.test_the_staged_file_is_executable_for_the_before_command` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `PlaceholderAndEnvironmentTests.test_path_is_appended_when_there_is_no_placeholder` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `PlaceholderAndEnvironmentTests.test_a_program_under_home_is_expanded` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `PlaceholderAndEnvironmentTests.test_environment_is_set_and_appimage_variables_are_removed` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `PlaceholderAndEnvironmentTests.test_first_install_has_an_empty_old_version` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `PlaceholderAndEnvironmentTests.test_empty_commands_start_nothing` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `PlaceholderAndEnvironmentTests.test_rollback_runs_no_command` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `PlaceholderAndEnvironmentTests.test_a_version_that_is_already_active_runs_no_command` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `BeforeFailureTests.test_a_failed_before_command_keeps_the_old_version_and_leaves_no_stage` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `BeforeFailureTests.test_a_failed_first_install_leaves_nothing_and_records_nothing` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `BeforeFailureTests.test_a_command_that_cannot_start_fails_the_install` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `BeforeFailureTests.test_failure_on_a_reused_file_keeps_the_record` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `BeforeFailureTests.test_add_file_failure_leaves_nothing_behind` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `BeforeFailureTests.test_replace_file_failure_keeps_the_current_file` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `AfterCommandTests.test_a_failed_after_command_warns_and_keeps_the_install` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `AfterCommandTests.test_a_good_after_command_adds_no_warning` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `AfterCommandTests.test_add_and_replace_report_after_command_warnings` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `AfterCommandTests.test_cancel_during_the_after_command_is_a_warning` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `RunningTests.test_cancel_kills_the_whole_process_group` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `RunningTests.test_a_before_command_that_runs_too_long_fails_the_install` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `RunningTests.test_an_after_command_that_runs_too_long_is_a_warning` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `RunningTests.test_the_last_line_of_long_output_is_kept` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `RunningTests.test_progress_names_the_commands` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `CommandProblemTests.test_each_command_problem_is_explained` | `ported` | `tests/thooks.nim`, `tests/tlibcommands.nim` |  |
| `WindowTests.test_an_after_install_warning_reaches_the_footer_and_a_dialog` | `adapted` | `tests/tworkmessages.nim` | Result line only; no dialog |
| `WindowTests.test_update_all_continues_after_a_before_failure_on_one_app` | `adapted` | `tests/tworkmessages.nim` | The line and the list of failed apps; the dialog is not shown |

### `test_install_fixes.py` (14 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `DescribeTests.test_a_picked_file_is_read_without_running_or_changing_it` | `ported` | `tests/tplace.nim` |  |
| `DescribeTests.test_an_icon_through_a_directory_link_is_not_read` | `ported` | `tests/tplace.nim` |  |
| `DescribeTests.test_without_a_reader_the_preview_comes_from_the_file_name_and_says_so` | `ported` | `tests/tplace.nim` |  |
| `FolderNameTests.test_a_version_with_build_metadata_still_gets_an_owned_folder` | `ported` | `tests/tmanual.nim` |  |
| `FolderNameTests.test_replacing_with_the_same_version_keeps_the_file_owned` | `ported` | `tests/tmanual.nim` |  |
| `AddFileCommitTests.test_a_failing_shortcut_keeps_the_committed_add_and_warns` | `ported` | `tests/tmanual.nim` |  |
| `AddFileCommitTests.test_a_late_failure_after_the_saves_does_not_delete_the_file` | `ported` | `tests/tmanual.nim` |  |
| `AddFileCommitTests.test_a_failure_before_the_saves_leaves_nothing` | `ported` | `tests/tmanual.nim` |  |
| `SelfUpdateRecordTests.test_a_move_after_a_pending_update_removes_the_unused_download` | `ported` | `tests/tselfupdate.nim` |  |
| `SelfUpdateRecordTests.test_an_update_after_a_move_removes_the_file_left_behind_and_clears_the_flag` | `ported` | `tests/tselfupdate.nim` |  |
| `ForgetAndRollbackTests.test_forgetting_a_missing_manual_app_removes_its_owned_folder` | `ported` | `tests/tmanual.nim` |  |
| `ForgetAndRollbackTests.test_rollback_updates_the_file_name_the_app_shows` | `ported` | `tests/tmanual.nim` |  |
| `StageNameTests.test_a_longest_valid_name_can_be_placed` | `ported` | `tests/tplace.nim` |  |
| `StageNameTests.test_names_over_255_bytes_are_not_valid` | `ported` | `tests/tplace.nim` |  |

### `test_instance.py` (5 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `SingleInstanceTests.test_second_launch_is_refused_and_wakes_the_first` | `adapted` | `tests/tinstance.nim` | Adapted from QLocalServer/QLocalSocket to POSIX Unix domain sockets |
| `SingleInstanceTests.test_a_running_instance_that_does_not_answer_is_reported` | `adapted` | `tests/tinstance.nim` | Adapted from QLocalServer/QLocalSocket to POSIX Unix domain sockets |
| `SingleInstanceTests.test_quiet_second_launch_does_not_wake_the_first` | `adapted` | `tests/tinstance.nim` | Adapted from QLocalServer/QLocalSocket to POSIX Unix domain sockets |
| `SingleInstanceTests.test_without_a_runtime_folder_the_socket_is_in_a_private_folder` | `adapted` | `tests/tinstance.nim` | Adapted from QLocalServer/QLocalSocket to POSIX Unix domain sockets |
| `SingleInstanceTests.test_lock_is_released_and_directories_are_independent` | `adapted` | `tests/tinstance.nim` | Adapted from QLocalServer/QLocalSocket to POSIX Unix domain sockets |

### `test_launch_options.py` (29 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `OptionParsingTests.test_arguments_split_like_a_shell` | `ported` | `tests/tlaunchoptions.nim` |  |
| `OptionParsingTests.test_unbalanced_quotes_and_control_characters_are_refused` | `ported` | `tests/tlaunchoptions.nim` |  |
| `OptionParsingTests.test_environment_pairs_are_validated` | `ported` | `tests/tlaunchoptions.nim` |  |
| `OptionParsingTests.test_formatting_round_trips` | `ported` | `tests/tlaunchoptions.nim` |  |
| `LaunchOptionsTests.test_options_persist_per_app_and_clear_cleanly` | `ported` | `tests/tlaunchoptions.nim`, `tests/tlibshortcuts.nim` |  |
| `LaunchOptionsTests.test_a_corrupt_file_is_preserved_and_reported` | `ported` | `tests/tlaunchoptions.nim`, `tests/tlibshortcuts.nim` |  |
| `LaunchOptionsTests.test_launch_adds_arguments_and_environment` | `ported` | `tests/tlaunchoptions.nim`, `tests/tliblaunch.nim` |  |
| `LaunchOptionsTests.test_launch_without_options_is_unchanged` | `ported` | `tests/tlaunchoptions.nim`, `tests/tliblaunch.nim` |  |
| `LaunchOptionsTests.test_saving_rewrites_an_existing_shortcut_and_never_creates_one` | `ported` | `tests/tlaunchoptions.nim`, `tests/tlibshortcuts.nim` |  |
| `LaunchOptionsTests.test_saving_leaves_a_foreign_entry_alone_and_reports_nothing_lost` | `ported` | `tests/tlaunchoptions.nim`, `tests/tlibshortcuts.nim` |  |
| `LaunchOptionsTests.test_removing_a_repository_forgets_its_options` | `ported` | `tests/tlaunchoptions.nim`, `tests/tlibshortcuts.nim` |  |
| `LaunchOptionsTests.test_the_desktop_database_refresh_can_be_left_to_the_caller` | `ported` | `tests/tlaunchoptions.nim`, `tests/tlibshortcuts.nim` |  |
| `LaunchOptionsTests.test_options_are_not_part_of_a_catalog_export` | `ported` | `tests/tlaunchoptions.nim`, `tests/tlibshortcuts.nim` |  |
| `MenuMetadataTests.test_install_writes_the_apps_own_details` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `MenuMetadataTests.test_without_details_the_entry_is_a_working_utility_entry` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `MenuMetadataTests.test_failed_activation_keeps_the_cache_of_the_active_version` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `MenuMetadataTests.test_rollback_reads_the_previous_version` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `MenuMetadataTests.test_cached_details_do_not_apply_to_a_changed_file` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `MenuMetadataTests.test_repair_reads_the_details_when_none_are_saved` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `MenuMetadataTests.test_tampered_cache_values_are_sanitised_again` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `MenuMetadataTests.test_uninstall_removes_the_cache` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `MenuMetadataTests.test_the_desktop_database_is_refreshed_after_changes_when_available` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `StartupRefreshTests.test_old_entries_are_upgraded_once_and_missing_ones_stay_missing` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `StartupRefreshTests.test_the_menu_is_scanned_once_for_the_whole_refresh` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `StartupRefreshTests.test_an_undecodable_foreign_entry_is_skipped` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `StartupRefreshTests.test_entries_from_the_previous_marker_gain_the_launcher_bypass` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `StartupRefreshTests.test_foreign_and_symlinked_entries_are_not_touched` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `StartupRefreshTests.test_unmanaged_and_uninstalled_apps_are_skipped` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `StartupRefreshTests.test_a_cancelled_refresh_stops_before_the_next_app` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |

### `test_library.py` (83 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `LibraryTests.test_update_hold_round_trip_is_lazy_and_cleared_on_uninstall` | `ported` | `tests/tlibcatalog.nim` |  |
| `LibraryTests.test_unmanaged_installs_cannot_be_held` | `ported` | `tests/tlibcatalog.nim` |  |
| `LibraryTests.test_corrupt_update_holds_are_preserved_and_block_changes` | `ported` | `tests/tlibcatalog.nim` |  |
| `LibraryTests.test_unregistered_appimages_are_not_part_of_the_library` | `ported` | `tests/tappimage.nim`, `tests/tlibregistry.nim` |  |
| `LibraryTests.test_legacy_external_link_is_ignored_and_does_not_block_own_install` | `ported` | `tests/tlibregistry.nim` |  |
| `LibraryTests.test_rejects_invalid_or_wrong_architecture_appimages` | `ported` | `tests/tappimage.nim`, `tests/tlibinstall.nim` |  |
| `LibraryTests.test_unlabelled_appimage_with_wrong_cpu_cannot_replace_installed_version` | `ported` | `tests/tappimage.nim`, `tests/tlibinstall.nim` |  |
| `LibraryTests.test_install_update_rollback_forward_and_remove_keep_user_files` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_reinstalling_when_active_file_is_missing_keeps_the_previous_copy` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_portable_folders_follow_updates_and_roll_back` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_portable_folders_are_never_overwritten_and_apps_without_them_are_unaffected` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_a_running_portable_app_is_not_downloaded_for_or_moved` | `ported` | `tests/tprocesses.nim`, `tests/tlibinstall.nim` |  |
| `LibraryTests.test_running_previous_copy_stays_tracked_until_closed` | `ported` | `tests/tprocesses.nim`, `tests/tlibsweep.nim` |  |
| `LibraryTests.test_uninstall_says_where_portable_data_was_kept` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_a_failed_save_puts_the_portable_folders_back` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_bad_checksum_and_cancellation_keep_current_installation` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_state_write_failure_keeps_old_active_version` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_corrupt_state_is_preserved_and_blocks_mutation` | `ported` | `tests/tlibregistry.nim` |  |
| `LibraryTests.test_failed_uninstall_restores_both_versions_and_shortcut` | `ported` | `tests/tshortcuts.nim`, `tests/tlibinstall.nim` |  |
| `LibraryTests.test_uninstall_preserves_recovery_files_if_restoration_or_cleanup_fails` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_force_close_stops_every_process_of_the_app_and_nothing_else` | `ported` | `tests/tprocesses.nim`, `tests/tliblaunch.nim` |  |
| `LibraryTests.test_this_system_can_hold_processes` | `ported` | `tests/tliblaunch.nim` |  |
| `LibraryTests.test_force_close_needs_an_app_folder_appglider_made` | `ported` | `tests/tprocesses.nim`, `tests/tliblaunch.nim` |  |
| `LibraryTests.test_actions_blocked_by_a_running_app_name_it` | `ported` | `tests/tprocesses.nim`, `tests/tlibinstall.nim` |  |
| `LibraryTests.test_ownership_and_running_checks_protect_installed_files` | `ported` | `tests/tprocesses.nim`, `tests/tlibregistry.nim` |  |
| `LibraryTests.test_install_refuses_unowned_folder_and_directory_symlink` | `ported` | `tests/tappimage.nim`, `tests/tlibinstall.nim` |  |
| `LibraryTests.test_install_refuses_a_name_the_library_could_not_manage_later` | `ported` | `tests/tappimage.nim`, `tests/tlibinstall.nim` |  |
| `LibraryTests.test_failed_download_does_not_trust_an_incomplete_file` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_launch_uses_exact_argv_and_clears_bundled_environment` | `ported` | `tests/tliblaunch.nim` |  |
| `LibraryTests.test_missing_ownership_marker_gives_a_clear_error_and_removes_nothing` | `ported` | `tests/tlibregistry.nim` |  |
| `LibraryTests.test_cancelled_install_leaves_no_empty_version_folder` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_stale_download_files_are_cleaned_but_recent_ones_and_others_stay` | `ported` | `tests/tlibsweep.nim` |  |
| `LibraryTests.test_cleanup_stale_sweeps_crash_leftovers_and_restores_interrupted_uninstall` | `ported` | `tests/tlibsweep.nim` |  |
| `LibraryTests.test_uninstall_removes_empty_app_folder_but_keeps_unexpected_files` | `ported` | `tests/tlibsweep.nim` |  |
| `LibraryTests.test_appimagelauncher_folder_comes_from_its_settings_once_it_is_found` | `ported` | `tests/tappimage.nim` |  |
| `LibraryTests.test_nixos_without_appimage_support_explains_the_setting_instead_of_failing` | `ported` | `tests/tappimage.nim`, `tests/tliblaunch.nim` |  |
| `LibraryTests.test_oversized_launch_log_is_rotated` | `ported` | `tests/tliblaunch.nim` |  |
| `LibraryTests.test_launching_a_running_app_leaves_its_oversized_log_alone` | `ported` | `tests/tprocesses.nim`, `tests/tliblaunch.nim` |  |
| `LibraryTests.test_terminal_apps_launch_through_the_desktop` | `ported` | `tests/tshortcuts.nim`, `tests/tliblaunch.nim` |  |
| `LibraryTests.test_other_changes_succeed_while_a_download_is_in_progress` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_install_aborts_if_the_library_changed_during_the_download` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_catalog_is_cached_but_picks_up_edits_and_keeps_reporting_corruption` | `ported` | `tests/tlibcatalog.nim` |  |
| `LibraryTests.test_install_needs_free_space_for_the_download` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_existing_files_are_hashed_outside_the_lock_and_rechecked_cheaply` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_an_existing_file_with_another_checksum_is_kept` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_an_existing_file_changed_after_hashing_is_not_activated` | `ported` | `tests/tlibinstall.nim` |  |
| `LibraryTests.test_lock_waits_briefly_then_reports_another_launcher` | `ported` | `tests/tshortcuts.nim`, `tests/tlibregistry.nim` |  |
| `LibraryTests.test_taking_the_lock_again_in_one_thread_fails_at_once` | `ported` | `tests/tlibregistry.nim` |  |
| `LibraryTests.test_launch_smoke_with_harmless_native_executable` | `ported` | `tests/tliblaunch.nim` |  |
| `LibraryTests.test_launch_refuses_legacy_external_link` | `ported` | `tests/tappimage.nim`, `tests/tliblaunch.nim` |  |
| `LibraryTests.test_menu_name_is_plain_without_a_clash` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_menu_name_gets_suffix_for_user_and_system_clashes` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_menu_name_ignores_hidden_and_appglider_entries` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_menu_name_ignores_system_entry_hidden_by_user_copy` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_name_refresh_keeps_foreign_files_and_actions` | `ported` | `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_menu_shortcut_tracks_active_version_without_duplicates` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_launcher_shortcut_is_stable_and_preserves_foreign_entries` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_unrecognised_entries_are_preserved_until_explicitly_discarded` | `ported` | `tests/tlibregistry.nim` |  |
| `LibraryTests.test_malformed_entries_still_fail_without_rewriting_the_file` | `ported` | `tests/tlibregistry.nim` |  |
| `LibraryTests.test_finished_processes_are_reaped` | `ported` | `tests/tliblaunch.nim` |  |
| `LibraryTests.test_refresh_keeps_a_working_shortcut_unless_a_newer_image_takes_over` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_entries_from_older_versions_gain_the_appimagelauncher_bypass` | `ported` | `tests/tappimage.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_refresh_replaces_a_stale_icon_copy_without_rewriting_the_shortcut` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_autostart_enable_writes_a_marked_tray_entry_and_disable_removes_it` | `ported` | `tests/tshortcuts.nim` |  |
| `LibraryTests.test_autostart_leaves_foreign_files_and_symlinks_alone` | `ported` | `tests/tshortcuts.nim` |  |
| `LibraryTests.test_autostart_refresh_repairs_a_moved_command_but_never_creates_the_entry` | `ported` | `tests/tshortcuts.nim` |  |
| `LibraryTests.test_autostart_refresh_keeps_a_working_entry_for_dev_runs_and_older_images` | `ported` | `tests/tshortcuts.nim` |  |
| `LibraryTests.test_refresh_still_refuses_foreign_shortcuts` | `ported` | `tests/tappimage.nim`, `tests/tshortcuts.nim` |  |
| `LibraryTests.test_packaged_shortcut_accepts_image_path_with_spaces` | `ported` | `tests/tshortcuts.nim` |  |
| `LibraryTests.test_failed_shortcut_write_preserves_the_previous_entry` | `ported` | `tests/tshortcuts.nim` |  |
| `LibraryTests.test_shortcut_commands_quote_special_characters_and_reject_control_characters` | `ported` | `tests/tshortcuts.nim` |  |
| `LibraryTests.test_reopen_preserves_library_and_shortcut_ownership` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_shortcut_repair_and_uninstall_preserve_other_shortcuts` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_uninstall_removes_only_own_menu_entries_that_launch_the_removed_appimage` | `ported` | `tests/tappimage.nim`, `tests/tlibshortcuts.nim` |  |
| `LibraryTests.test_shortcut_repair_preserves_existing_and_dangling_symlink_targets` | `ported` | `tests/tshortcuts.nim`, `tests/tlibshortcuts.nim` |  |
| `PreviousCopyTests.test_the_kept_copy_is_described_by_version_and_size_or_not_at_all` | `ported` | `tests/tlibregistry.nim` |  |
| `ReleaseTests.test_selects_only_correct_architecture_and_repository` | `ported` | `tests/tversions.nim`, `tests/tassets.nim` |  |
| `ReleaseTests.test_checksum_fallback_matches_filename_not_another_asset` | `ported` | `tests/tversions.nim`, `tests/tassets.nim` |  |
| `ReleaseTests.test_rejects_prereleases_unsafe_tags_and_bad_size` | `ported` | `tests/tversions.nim`, `tests/tassets.nim` |  |
| `ReleaseTests.test_a_bare_appimage_extension_is_not_a_filename` | `ported` | `tests/tversions.nim`, `tests/tassets.nim` |  |
| `ReleaseTests.test_release_notes_and_date_come_from_the_api_and_are_bounded_and_validated` | `ported` | `tests/tversions.nim`, `tests/tassets.nim` |  |
| `ReleaseTests.test_versions_compare_numerically_and_do_not_guess_unknown_versions` | `ported` | `tests/tversions.nim`, `tests/tassets.nim` |  |
| `RunningTests.test_finds_the_executable_and_the_appimage_variable_and_nothing_else` | `ported` | `tests/tprocesses.nim` |  |

### `test_log_tail.py` (6 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `LogTailTests.test_a_missing_file_or_a_directory_gives_nothing` | `ported` | `tests/tappimage.nim` |  |
| `LogTailTests.test_keeps_last_non_empty_lines` | `ported` | `tests/tappimage.nim` |  |
| `LogTailTests.test_reads_only_the_end_of_a_large_file` | `ported` | `tests/tappimage.nim` |  |
| `LogTailTests.test_undecodable_bytes_are_replaced` | `ported` | `tests/tappimage.nim` |  |
| `FuseTests.test_recognizes_fuse_failures` | `ported` | `tests/tappimage.nim` |  |
| `FuseTests.test_ignores_other_failures` | `ported` | `tests/tappimage.nim` |  |

### `test_manual_apps.py` (32 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `IdAndStorageTests.test_ids_cannot_collide_with_repository_ids` | `ported` | `tests/tmanual.nim` |  |
| `IdAndStorageTests.test_storage_round_trip_and_old_data_still_loads` | `ported` | `tests/tmanual.nim` |  |
| `IdAndStorageTests.test_bad_file_entries_are_refused_and_the_file_preserved` | `ported` | `tests/tmanual.nim` |  |
| `IdAndStorageTests.test_export_skips_manual_apps_and_import_ignores_them` | `ported` | `tests/tmanual.nim` |  |
| `AddFileTests.test_add_copies_the_file_under_the_marker_and_leaves_the_original` | `ported` | `tests/tmanual.nim` |  |
| `AddFileTests.test_unknown_version_and_icon` | `ported` | `tests/tmanual.nim` |  |
| `AddFileTests.test_a_bad_file_is_refused_and_leaves_nothing` | `ported` | `tests/tmanual.nim` |  |
| `AddFileTests.test_the_same_file_twice_is_refused` | `ported` | `tests/tmanual.nim` |  |
| `AddFileTests.test_uninstall_removes_the_app_and_keeps_the_original` | `ported` | `tests/tmanual.nim` |  |
| `AddFileTests.test_version_helpers` | `ported` | `tests/tmanual.nim` |  |
| `AddFileTests.test_identity_is_read_from_inside_the_appimage` | `ported` | `tests/tmanual.nim` |  |
| `AddFileTests.test_identity_follows_a_linked_desktop_file` | `ported` | `tests/tmanual.nim` |  |
| `ReplaceTests.test_replace_keeps_the_old_file_for_roll_back` | `ported` | `tests/tmanual.nim` |  |
| `ReplaceTests.test_a_failed_replace_leaves_a_file_another_replace_placed` | `ported` | `tests/tmanual.nim` |  |
| `ReplaceTests.test_replace_with_the_same_file_or_an_unknown_version` | `ported` | `tests/tmanual.nim` |  |
| `ReplaceTests.test_replace_while_portable_data_would_move_needs_the_app_closed` | `ported` | `tests/tmanual.nim` |  |
| `ReplaceTests.test_replace_when_active_file_is_missing_keeps_the_previous_copy` | `ported` | `tests/tmanual.nim` |  |
| `StatusTests.test_manual_chip_and_mode` | `ported` | `tests/tmanual.nim`, `tests/tappstatus.nim` |  |
| `ManualGuiTests.test_add_page_file_section_fills_details_and_adds` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_adding_a_file_still_reports_when_the_page_was_left` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_other_actions_wait_while_a_file_is_copied` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_a_copy_that_fails_after_leaving_the_page_opens_a_dialog` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_a_copy_that_fails_on_the_page_keeps_the_inline_status` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_the_add_button_becomes_cancel_while_a_file_is_copied` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_cancelling_a_real_copy_leaves_nothing_behind` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_the_inspect_button_becomes_cancel_while_a_repository_is_checked` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_a_manual_app_page_keeps_one_column_stretch_in_either_direction` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_a_bad_or_duplicate_file_shows_a_plain_message` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_row_and_app_page_for_a_manual_app` | `adapted` | `tests/tguilogic.nim` | Row, menu and check targets; App page panels are layout |
| `ManualGuiTests.test_update_all_and_release_refresh_skip_manual_apps` | `ported` | `tests/tguilogic.nim` |  |
| `ManualGuiTests.test_replace_from_the_app_page_runs_as_a_task_and_keeps_rollback` | `deferred` | — | PySide6 manual app UI flows (Phase 2/3 GUI) |
| `ManualGuiTests.test_uninstall_drops_a_manual_app` | `adapted` | `tests/tactionrules.nim` | The accepted action, without the dialog |

### `test_move_self.py` (24 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `PlaceTests.test_copies_to_the_folder_executable_and_keeps_the_source` | `ported` | `tests/tplace.nim` |  |
| `PlaceTests.test_an_existing_target_is_refused_and_left_alone` | `ported` | `tests/tplace.nim` |  |
| `PlaceTests.test_replace_takes_the_place_of_an_older_appimage_of_the_same_name` | `ported` | `tests/tplace.nim` |  |
| `PlaceTests.test_replace_still_keeps_a_file_that_is_not_an_appimage` | `ported` | `tests/tplace.nim` |  |
| `PlaceTests.test_the_same_file_is_not_copied_onto_itself` | `ported` | `tests/tplace.nim` |  |
| `PlaceTests.test_symlinks_and_non_files_are_refused` | `ported` | `tests/tplace.nim` |  |
| `PlaceTests.test_a_failed_check_leaves_nothing_behind` | `ported` | `tests/tplace.nim` |  |
| `PlaceTests.test_too_little_space_is_refused` | `ported` | `tests/tplace.nim` |  |
| `OwnRepositoryTests.test_the_library_refuses_it_in_any_case` | `ported` | `tests/tmoves.nim` |  |
| `OwnRepositoryTests.test_a_catalog_import_skips_it` | `ported` | `tests/tmoves.nim` |  |
| `OwnRepositoryTests.test_the_add_page_says_why_before_any_lookup` | `ported` | `tests/tguilogic.nim` |  |
| `OwnRepositoryTests.test_a_repository_that_moved_to_it_is_refused_too` | `ported` | `tests/tmoves.nim` |  |
| `MoveSelfTests.test_the_action_shows_only_for_a_packaged_image_outside_the_folder` | `ported` | `tests/tsettingshelpers.nim` |  |
| `MoveSelfTests.test_changing_the_folder_updates_the_action` | `adapted` | `tests/tsettingshelpers.nim` | The rule behind the row; the row itself is not asserted |
| `MoveSelfTests.test_moving_applies_a_typed_folder_before_checking_move_source` | `deferred` | — | PySide6 move-self Settings action and confirmation dialog (Phase 2/3 GUI) |
| `MoveSelfTests.test_moving_asks_first_and_says_what_will_happen` | `ported` | `tests/tsettingshelpers.nim` |  |
| `MoveSelfTests.test_moving_copies_records_and_starts_the_copy` | `adapted` | `tests/tsettingshelpers.nim` | Copy and record; starting the copy is tested apart |
| `MoveSelfTests.test_moving_replaces_an_older_copy_already_in_the_folder` | `ported` | `tests/tsettingshelpers.nim` |  |
| `MoveSelfTests.test_cancelling_the_move_changes_nothing_and_does_not_restart` | `ported` | `tests/tsettingshelpers.nim` |  |
| `MoveSelfTests.test_moving_while_an_update_check_runs_says_to_wait` | `deferred` | — | PySide6 move-self Settings action and confirmation dialog (Phase 2/3 GUI) |
| `MoveSelfTests.test_a_running_copy_in_the_folder_is_not_replaced` | `ported` | `tests/tsettingshelpers.nim` |  |
| `MoveSelfTests.test_a_refused_move_says_so_in_plain_text_and_does_not_restart` | `adapted` | `tests/tsettingshelpers.nim` | The copy fails with the reason; the message box is not asserted |
| `MoveSelfTests.test_the_new_copy_removes_the_old_file_from_the_other_folder` | `ported` | `tests/tselfupdate.nim` |  |
| `MoveSelfTests.test_a_file_in_another_folder_is_still_kept_after_an_update` | `ported` | `tests/tselfupdate.nim` |  |

### `test_moves.py` (11 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `DetectionTests.test_the_redirect_names_the_new_repository` | `ported` | `tests/thttp.nim`, `tests/tpages.nim`, `tests/tassets.nim` |  |
| `DetectionTests.test_files_from_the_new_address_are_accepted_only_when_github_redirects_there` | `ported` | `tests/thttp.nim`, `tests/tpages.nim`, `tests/tassets.nim` |  |
| `DetectionTests.test_files_from_an_unrelated_repository_still_fail_as_before` | `ported` | `tests/thttp.nim`, `tests/tpages.nim`, `tests/tassets.nim` |  |
| `DetectionTests.test_public_pages_detect_a_moved_repository_before_failing` | `ported` | `tests/thttp.nim`, `tests/tpages.nim`, `tests/tassets.nim` |  |
| `LibraryMoveTests.test_the_old_address_of_a_moved_repository_is_not_added_again` | `ported` | `tests/tmoves.nim` |  |
| `LibraryMoveTests.test_a_move_keeps_the_id_install_and_preferences` | `ported` | `tests/tmoves.nim` |  |
| `LibraryMoveTests.test_moving_onto_a_repository_already_listed_is_refused` | `ported` | `tests/tmoves.nim` |  |
| `LibraryMoveTests.test_following_moves_runs_again_with_the_new_address` | `ported` | `tests/tmoves.nim` |  |
| `LibraryMoveTests.test_a_saved_id_must_look_like_one_appglider_gives` | `ported` | `tests/tmoves.nim` |  |
| `WindowMoveTests.test_installing_a_moved_app_records_the_new_address_and_says_so` | `adapted` | `tests/tworkmessages.nim` | Reads "Installed … to v…" followed by the move sentence |
| `WindowMoveTests.test_adding_by_the_old_address_adds_the_new_one` | `deferred` | — | PySide6 repository move notification UI (Phase 2/3 GUI) |

### `test_polish.py` (20 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `PolishTests.test_sidebar_and_check_icons_are_drawn_and_follow_the_theme` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_status_line_keeps_its_height_so_the_list_does_not_jump` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_a_message_expires_once_nothing_is_running` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_ctrl_f_focuses_search_from_any_page` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_escape_leaves_the_app_add_and_settings_pages` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_enter_and_space_on_a_row_name_open_the_app_page` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_tab_visits_the_toolbar_before_the_rows` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_every_control_on_every_page_has_an_accessible_name` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_the_tray_menu_and_window_use_the_check_for_updates_wording` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_unwritable_folder_is_refused` | `ported` | `tests/tsettingshelpers.nim` |  |
| `PolishTests.test_busy_resets_an_unapplied_folder_edit` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_busy_hides_folder_error_when_resetting_an_invalid_edit` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_command_rows_save_and_apply` | `ported` | `tests/tsettingshelpers.nim` |  |
| `PolishTests.test_invalid_command_shows_the_problem_and_keeps_the_old_one` | `ported` | `tests/tsettingshelpers.nim` |  |
| `PolishTests.test_command_rows_wait_for_a_running_task` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `PolishTests.test_saved_commands_apply_at_startup` | `adapted` | `tests/tsettingshelpers.nim` | The library gets them in bootstrap.openLibrary; the Settings field is not asserted |
| `PolishTests.test_install_commands_helper_ignores_bad_values` | `ported` | `tests/tsettingshelpers.nim` |  |
| `PolishTests.test_move_waits_for_the_update_check` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `StylesheetPathTests.test_cache_path_with_space_and_apostrophe_keeps_the_stylesheet` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |
| `StylesheetPathTests.test_glyph_path_handles_empty_or_unwritable_cache_dir` | `deferred` | — | PySide6 window polish, keyboard, accessibility and stylesheet (Phase 2/3 GUI) |

### `test_prereleases.py` (15 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `PrereleaseTests.test_semantic_prerelease_ordering_and_build_metadata` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_dated_prereleases_order_by_date_when_the_label_is_renamed` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_stable_default_and_opted_in_selection` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_only_prereleases_explains_opt_in_and_never_accepts_drafts` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_latest_badge_uses_designated_release_not_every_stable_version` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_release_list_scan_is_bounded` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_api_and_public_prerelease_selection_agree` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_public_only_prereleases_and_quota_fallback` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_public_listing_reads_additional_pages_and_requires_owned_release_links` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_build_metadata_is_supported_and_installation_enforces_opt_in` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_prefixed_short_versions_install_reopen_update_and_roll_back` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_channel_caches_are_separate_and_legacy_stable_cache_still_reads` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_preferences_for_builtin_and_custom_apps_preserve_existing_files` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_bad_preferences_are_preserved_and_rejected` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |
| `PrereleaseTests.test_install_stable_after_beta_rollback_flags_and_no_silent_downgrade` | `ported` | `tests/tassets.nim`, `tests/tdownload.nim`, `tests/treleaseinfo.nim`, `tests/tlibcatalog.nim` |  |

### `test_release_info.py` (42 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `ReleaseInfoTests.test_both_channels_use_two_api_requests_and_keep_user_preference` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_a_listing_too_large_to_read_is_asked_for_again_with_fewer_releases` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_a_single_release_is_the_last_attempt_and_its_error_is_kept` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_an_oversized_answer_is_reported_as_too_large` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_prefixed_short_versions_keep_channel_ordering_and_cache` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_unsupported_tags_keep_the_actionable_discovery_error` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_stable_replaces_preview_and_designated_latest_is_preserved` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_only_preview_needs_opt_in_and_obsolete_preview_is_not_selected` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_unusable_new_preview_is_explained_without_falling_back_when_opted_in` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_offline_refresh_keeps_stale_cache_and_download_cache_expires` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_fresh_cache_avoids_network_and_manual_refresh_bypasses_it` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_corrupt_or_foreign_cached_information_is_rejected` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_release_notes_are_kept_in_the_catalog_cache_and_old_caches_still_load` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_quota_fallback_discovers_both_channels_with_the_same_checksums` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_new_download_information_updates_one_channel_without_faking_freshness` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_cheap_check_reuses_saved_information_when_the_latest_tag_is_unchanged` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_cheap_check_asks_the_api_when_the_tag_changed_or_the_answer_is_unclear` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_cheap_check_is_skipped_without_saved_information_or_when_not_asked` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_a_fresh_cache_needs_no_request_at_all_even_when_cheap` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_apps_with_previews_use_the_feed_and_skip_the_api_when_nothing_is_newer` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_apps_with_previews_ask_the_api_when_the_feed_shows_something_newer_or_unclear` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_the_feed_is_not_used_without_saved_information` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_unreachable_and_server_errors_during_inspection_keep_saved_cache` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `ReleaseInfoTests.test_cheap_check_rechecks_failed_options_unless_build_choice_is_required` | `ported` | `tests/treleaseinfo.nim`, `tests/tassets.nim` |  |
| `FeedTests.test_tags_come_from_this_repositorys_release_links_only_and_are_remembered` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `FeedTests.test_a_saved_etag_makes_the_request_conditional_and_a_304_reuses_the_saved_tags` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `FeedTests.test_failures_and_unusable_saved_files_mean_unknown` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `FeedTests.test_cancellation_is_honoured_before_any_request` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `FeedTests.test_feed_request_is_conditional_bounded_and_never_follows_redirects` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `FeedTests.test_feed_request_outcomes` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `WebFetchTests.test_raw_files_come_from_the_raw_host_with_a_quoted_path_and_a_size_limit` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `WebFetchTests.test_failures_become_plain_errors_and_never_rate_limit_the_api` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `WebFetchTests.test_fetches_honour_cancellation_and_trusted_hosts` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `WebFetchTests.test_a_folder_listing_is_read_from_the_web_page_as_json` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `WebFetchTests.test_a_moved_repository_reports_its_current_name_so_later_requests_skip_the_redirect` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `WebFetchTests.test_a_listing_in_an_unexpected_form_is_an_error_not_a_guess` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `LatestTagTests.test_tags_are_read_from_the_redirect_of_this_repository` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `LatestTagTests.test_anything_else_is_unknown_so_callers_fall_back_to_the_api` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `LatestTagTests.test_cancellation_is_honoured_before_any_request` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `LatestTagTests.test_redirect_location_reports_a_redirect_without_following_it` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `LatestTagTests.test_redirect_location_is_none_for_other_answers_and_failures` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |
| `LatestTagTests.test_the_redirect_handler_never_follows` | `ported` | `tests/thttp.nim`, `tests/tpages.nim` |  |

### `test_releases.py` (33 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `ReleaseTests.test_tag_versions_accept_unambiguous_prefixes_and_short_versions` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_network_failures_are_friendly_and_transient_ones_are_retried` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_cancelling_stops_retries_without_waiting_out_the_delay` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_byte_order_marks_and_names_too_long_for_linux_are_handled` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_interrupted_download_reports_a_plain_error` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_api_etags_make_repeat_requests_conditional` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_the_saved_etags_are_read_again_only_when_the_file_changes` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_other_http_errors_become_plain_errors_and_are_closed` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_etag_cache_is_bounded_and_skips_other_hosts` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_a_full_etag_cache_still_fits_the_size_limit_when_read_back` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_truncated_and_non_json_bodies_are_rejected_and_never_cached` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_download_rejects_a_mismatched_content_length_before_reading` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_download_progress_is_throttled_but_reports_completion` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_public_asset_links_match_slash_tags_in_either_form` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_cadcraft_prefixed_and_short_tags_agree_across_discovery_paths` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_unsupported_tags_report_an_appimage_separately_from_no_releases` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_limit_headers_trigger_cooldown_without_repeated_requests` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_retry_after_and_body_only_rate_limits` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_ordinary_permission_error_does_not_trigger_fallback` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_public_fallback_requires_published_checksum_and_size` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_appimage_names_without_linux_work_for_api_fallback_and_cache` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_mixed_case_appimage_names_keep_the_actual_download_name` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_architecture_aliases_work_for_api_fallback_and_cache` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_checksum_manifest_rejects_conflicting_entries` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_public_fallback_rejects_wrong_repository_missing_checksum_or_size` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_fresh_cache_survives_restart_and_avoids_requests` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_release_notes_survive_the_cache_and_old_caches_still_load` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_expired_or_invalid_cache_is_refetched` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_persisted_cooldown_uses_public_fallback_after_restart` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_a_rate_limited_public_fallback_saves_its_cooldown_too` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_cache_write_failure_does_not_block_release_lookup` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_expired_cache_does_not_masquerade_as_success_when_offline` | `ported` | `tests/thttp.nim`, `tests/tassets.nim`, `tests/tdownload.nim`, `tests/tpages.nim`, `tests/tversions.nim` |  |
| `ReleaseTests.test_opener_is_shared_and_rate_limits_are_saved_publicly` | `dropped` | — | Python urllib _opener cache; Nim transport uses direct sockets |

### `test_repositories.py` (44 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `CatalogTests.test_repository_addresses_are_normalized_and_ids_do_not_collide` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_addresses_as_people_copy_them_are_accepted` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_invalid_sources_names_and_path_traversal_are_rejected` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_catalog_persists_without_altering_the_library` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_known_repositories_keep_their_established_ids_and_icons` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_duplicates_are_rejected_and_every_repository_can_be_removed` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_removing_or_readding_a_repository_clears_a_stale_update_hold` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_corrupt_catalog_is_preserved_and_blocks_mutations` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_failed_catalog_save_keeps_original_file` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_custom_install_update_rollback_restart_and_remove_preserve_ownership` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_a_record_whose_file_was_moved_away_does_not_block_removal` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_only_a_missing_copy_can_be_forgotten` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `CatalogTests.test_custom_filename_matching_is_separate_from_storage_id` | `ported` | `tests/tcatalog.nim`, `tests/tlibcatalog.nim` |  |
| `RepositoryGuiTests.test_import_previews_then_adds_and_cancel_adds_nothing` | `adapted` | `tests/tworkmessages.nim` | A yes/no question listing new entries and counts; no per-entry skip reasons or descriptions |
| `RepositoryGuiTests.test_import_reports_unusable_files_without_changing_the_library` | `ported` | `tests/tworkmessages.nim` |  |
| `RepositoryGuiTests.test_preview_with_nothing_new_cannot_be_accepted` | `adapted` | `tests/tworkmessages.nim` | No preview is shown, only the "Nothing new" note |
| `RepositoryGuiTests.test_export_writes_a_catalog_that_imports_back` | `adapted` | `tests/tsettingshelpers.nim` | ".toml" is added to a chosen name without it |
| `RepositoryGuiTests.test_imported_text_is_shown_as_plain_text` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_the_example_catalog_button_previews_then_adds_the_example_apps` | `adapted` | `tests/tworkmessages.nim` | Yes/no question; nothing new is a note |
| `RepositoryGuiTests.test_catalog_actions_are_disabled_while_a_task_runs` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_the_add_flow_is_a_page_in_the_main_window_and_opens_the_new_app` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_leaving_the_add_page_discards_it` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_add_page_is_unavailable_while_a_task_runs` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_combobox_popups_have_readable_rows_and_contrast_in_both_themes` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_inspect_preview_add_and_restart_update_library_immediately` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_edits_invalidate_preview_and_invalid_or_duplicate_sources_do_not_fetch` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_missing_appimage_or_checksum_is_reported_without_saving` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_discovered_icon_preview_selection_persistence_and_shortcuts` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_icon_lookup_failure_still_allows_the_repository_to_be_added` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_add_multi_build_repo_remembers_choice_and_keeps_preview_preference_independent` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_switching_channel_and_build_retains_repository_icons_and_selection` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_channel_changes_keep_explicit_default_and_local_icon_until_repository_changes` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_failed_icon_lookup_explains_fallback_and_can_be_retried` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_install_discovers_ambiguity_and_opens_build_preferences_without_downloading` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_changing_build_while_background_check_runs_discards_old_results_and_rechecks` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_missing_variant_card_requires_choice_before_updating_and_keeps_installed_copy` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_leaving_the_page_cancels_inspection_and_ignores_its_result` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_a_result_arriving_after_leaving_does_not_fill_the_form_again` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_stopping_a_search_says_so_and_late_messages_do_not_hide_it` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_the_inspection_flow_also_reports_icon_search_progress` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_icon_save_failure_does_not_undo_repository_addition` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_custom_app_install_update_tray_and_repository_removal_guard` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_prerelease_only_repository_can_be_added_after_explicit_opt_in` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |
| `RepositoryGuiTests.test_direct_add_app_opens_the_add_form` | `deferred` | — | PySide6 custom repository dialog and list UI (Phase 2/3 GUI) |

### `test_self_update.py` (92 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `PureTests.test_only_a_strictly_newer_stable_tag_is_offered` | `ported` | `tests/tselfupdate.nim` |  |
| `PureTests.test_an_unreadable_running_version_never_offers_anything` | `ported` | `tests/tselfupdate.nim` |  |
| `PureTests.test_check_returns_the_original_tag_only_when_newer` | `ported` | `tests/tselfupdate.nim` |  |
| `PureTests.test_check_never_falls_back_to_the_api` | `ported` | `tests/tselfupdate.nim` |  |
| `PureTests.test_a_cancelled_check_raises_instead_of_answering` | `ported` | `tests/tselfupdate.nim` |  |
| `PureTests.test_state_describes_itself` | `ported` | `tests/tselfupdate.nim` |  |
| `PureTests.test_the_notification_key_cannot_be_an_app_id` | `ported` | `tests/tselfupdate.nim` |  |
| `ImageTests.test_running_image_needs_the_appimage_and_a_python_inside_its_mount` | `ported` | `tests/tselfupdate.nim` |  |
| `ImageTests.test_other_ways_of_starting_have_no_image` | `ported` | `tests/tselfupdate.nim` |  |
| `ImageTests.test_can_replace_needs_a_regular_file_in_a_writable_folder` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_the_file_lands_next_to_the_running_image_verified_and_executable` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_the_release_keeps_its_own_name_when_it_follows_the_pattern` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_a_wrong_checksum_leaves_nothing_behind` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_a_download_without_an_appimage_header_is_refused` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_a_published_checksum_is_required` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_a_size_that_differs_from_the_published_one_is_refused` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_a_cancel_leaves_nothing_behind` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_a_cancel_after_the_last_byte_still_leaves_nothing` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_only_a_newer_stable_tag_is_ever_downloaded` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_the_release_must_be_the_one_the_check_found` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_an_existing_file_of_that_name_is_replaced_only_after_verification` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_a_symbolic_link_or_folder_of_that_name_is_left_alone` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_the_running_image_is_never_the_target` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_not_enough_free_space_stops_before_anything_is_written` | `ported` | `tests/tselfupdate.nim` |  |
| `DownloadTests.test_progress_and_cancel_reach_the_download` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_the_replaced_file_is_deleted_once_the_new_one_runs` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_a_name_in_other_case_still_counts` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_a_file_in_another_folder_is_kept` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_a_file_that_is_not_named_like_a_release_is_kept` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_a_symbolic_link_is_kept_with_its_target` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_a_file_that_is_not_an_appimage_is_kept` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_a_folder_is_kept` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_a_file_that_is_still_running_is_kept_and_remembered` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_after_a_restart_the_old_file_still_closing_is_removed_on_a_later_try` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_the_running_image_itself_is_never_deleted` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_without_an_appimage_nothing_is_touched` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_a_vanished_old_file_clears_its_record` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_a_vanished_new_file_forgets_everything_and_deletes_nothing` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_other_files_are_never_deleted` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_nothing_recorded_means_nothing_happens` | `ported` | `tests/tselfupdate.nim` |  |
| `CleanupTests.test_startup_skips_the_cleanup_in_smoke_mode` | `ported` | `tests/tselfrules.nim` |  |
| `ReadyTests.test_a_downloaded_newer_file_is_ready` | `ported` | `tests/tselfupdate.nim` |  |
| `ReadyTests.test_a_vanished_file_clears_the_records` | `ported` | `tests/tselfupdate.nim` |  |
| `ReadyTests.test_a_file_that_is_no_longer_an_appimage_or_newer_is_not_offered` | `ported` | `tests/tselfupdate.nim` |  |
| `ReadyTests.test_the_running_file_is_not_its_own_update` | `ported` | `tests/tselfupdate.nim` |  |
| `ReadyTests.test_without_an_appimage_nothing_is_offered_and_nothing_is_cleared` | `ported` | `tests/tselfupdate.nim` |  |
| `ReadyTests.test_hint` | `ported` | `tests/tselfupdate.nim` |  |
| `WaitingForTheLockTests.test_it_acquires_as_soon_as_the_old_instance_lets_go_without_waking_it` | `adapted` | `tests/tinstance.nim` | Adapted from QLocalSocket lock-wait to POSIX socket in tinstance.nim |
| `WaitingForTheLockTests.test_after_the_timeout_it_wakes_the_running_instance_and_gives_up` | `adapted` | `tests/tinstance.nim` | Adapted from QLocalSocket lock-wait to POSIX socket in tinstance.nim |
| `WaitingForTheLockTests.test_a_quiet_start_does_not_wake_it_even_after_the_timeout` | `adapted` | `tests/tinstance.nim` | Adapted from QLocalSocket lock-wait to POSIX socket in tinstance.nim |
| `WaitingForTheLockTests.test_the_flag_chooses_the_waiting_acquire` | `adapted` | `tests/tinstance.nim` | Adapted from QLocalSocket lock-wait to POSIX socket in tinstance.nim |
| `WindowTests.test_nothing_shows_before_a_check` | `adapted` | `tests/tguilogic.nim` | No banner and "Not checked yet"; the Settings widgets are not read |
| `WindowTests.test_a_newer_release_shows_the_banner_above_the_updates_banner` | `adapted` | `tests/tselfrules.nim` | Banner words, button and notes link; order and opening the page are not run |
| `WindowTests.test_banner_also_shows_on_the_updates_page_and_keeps_the_original_tag` | `deferred` | — | PySide6 self-update banner, Settings, About and tray UI (Phase 2/3 GUI) |
| `WindowTests.test_without_an_appimage_the_button_opens_the_releases_page` | `adapted` | `tests/tguilogic.nim` | Button label, hint and address; opening the browser is not run |
| `WindowTests.test_an_image_in_a_folder_that_cannot_be_written_gets_the_releases_button` | `ported` | `tests/tguilogic.nim` |  |
| `WindowTests.test_a_closed_banner_returns_for_a_newer_version_or_a_check_now` | `ported` | `tests/tguilogic.nim` |  |
| `WindowTests.test_banner_goes_away_when_no_newer_release_remains` | `ported` | `tests/tguilogic.nim` |  |
| `WindowTests.test_it_is_not_an_app_and_is_not_counted_as_an_update` | `adapted` | `tests/tguilogic.nim` | Counts and tray tooltip only |
| `WindowTests.test_alone_it_adds_no_count_but_does_light_the_tray_badge` | `adapted` | `tests/tguilogic.nim` | The tray tooltip does not name the AppGlider version |
| `WindowTests.test_hint_states` | `adapted` | `tests/tguilogic.nim` | The window has no line for an explicit failure |
| `WindowTests.test_background_failures_stay_silent` | `ported` | `tests/tguilogic.nim` |  |
| `WindowTests.test_check_now_is_disabled_while_checking_and_never_runs_twice` | `adapted` | `tests/tguilogic.nim` | Only that a running check is not repeated; the button is not asserted |
| `WindowTests.test_an_explicit_request_during_a_background_check_still_reports_failure` | `ported` | `tests/tguilogic.nim` |  |
| `WindowTests.test_a_check_does_not_block_a_task` | `deferred` | — | PySide6 self-update banner, Settings, About and tray UI (Phase 2/3 GUI) |
| `WindowTests.test_results_after_quitting_are_ignored_and_no_check_starts` | `deferred` | — | PySide6 self-update banner, Settings, About and tray UI (Phase 2/3 GUI) |
| `WindowTests.test_a_schedule_of_only_when_i_choose_skips_automatic_checks` | `adapted` | `tests/tselfrules.nim` | The rule only; the timers are not run |
| `WindowTests.test_startup_and_schedule_check_even_with_no_apps_installed` | `adapted` | `tests/tselfrules.nim` | The rules only; the timers are not run |
| `WindowTests.test_the_check_command_asks_about_apps_and_about_appglider` | `deferred` | — | PySide6 self-update banner, Settings, About and tray UI (Phase 2/3 GUI) |
| `WindowTests.test_startup_runs_the_app_checks_as_before` | `deferred` | — | PySide6 self-update banner, Settings, About and tray UI (Phase 2/3 GUI) |
| `WindowTests.test_a_scheduled_check_announces_each_version_once_when_enabled` | `adapted` | `tests/tcheckrules.nim`, `tests/tselfrules.nim` | AppGlider's own notification text and record; sending it is not run |
| `WindowTests.test_it_never_notifies_when_notifications_are_off_or_the_check_is_not_scheduled` | `adapted` | `tests/tcheckrules.nim`, `tests/tselfrules.nim` | Notifications off and unscheduled-check gating; worker threads not run |
| `WindowTests.test_app_and_appglider_updates_share_one_notification` | `adapted` | `tests/tcheckrules.nim` | Combined app and AppGlider notification text and idle wait; workers and tray widget not run |
| `WindowTests.test_app_notifications_keep_their_own_entries` | `ported` | `tests/tworkmessages.nim` |  |
| `WindowTests.test_an_unchecked_session_keeps_the_announcement_it_remembers` | `ported` | `tests/tworkmessages.nim` |  |
| `WindowTests.test_updating_downloads_next_to_the_running_image_and_becomes_ready` | `adapted` | `tests/tselfrules.nim`, `tests/tselfupdate.nim` | The download, the ready banner and its line; the window job is not run |
| `WindowTests.test_an_existing_login_entry_follows_the_update` | `ported` | `tests/tsettingshelpers.nim` |  |
| `WindowTests.test_a_foreign_login_entry_is_left_alone` | `ported` | `tests/tsettingshelpers.nim` |  |
| `WindowTests.test_a_foreign_menu_entry_is_left_alone_and_the_update_still_completes` | `adapted` | `tests/tsettingshelpers.nim` | Other layout |
| `WindowTests.test_a_failed_update_changes_nothing_and_keeps_the_banner` | `deferred` | — | PySide6 self-update banner, Settings, About and tray UI (Phase 2/3 GUI) |
| `WindowTests.test_a_cancelled_update_leaves_nothing_and_can_be_tried_again` | `deferred` | — | PySide6 self-update banner, Settings, About and tray UI (Phase 2/3 GUI) |
| `WindowTests.test_the_download_shows_progress_in_the_footer` | `deferred` | — | PySide6 self-update banner, Settings, About and tray UI (Phase 2/3 GUI) |
| `WindowTests.test_without_a_replaceable_image_the_button_only_opens_the_page` | `deferred` | — | PySide6 self-update banner, Settings, About and tray UI (Phase 2/3 GUI) |
| `WindowTests.test_the_banner_button_is_disabled_while_any_task_runs` | `adapted` | `tests/tselfrules.nim` | The banner state; clicking is not run |
| `WindowTests.test_restart_now_waits_for_an_update_check_and_says_why` | `adapted` | `tests/tselfrules.nim` | The banner state and refusal sentence |
| `WindowTests.test_restart_now_starts_the_new_image_waiting_for_the_lock_then_quits` | `adapted` | `tests/tsettingshelpers.nim` | Arguments, folder and environment seen by a real child; quitting is not run |
| `WindowTests.test_restart_now_starts_a_real_detached_process` | `ported` | `tests/tsettingshelpers.nim` |  |
| `WindowTests.test_restart_now_stays_running_when_the_new_image_cannot_start` | `adapted` | `tests/tsettingshelpers.nim` | Starting raises, which the window reports instead of quitting |
| `WindowTests.test_restart_now_refuses_a_file_that_is_gone_or_not_an_appimage` | `adapted` | `tests/tselfrules.nim` | The reason; the dialog is not run |
| `WindowTests.test_restart_now_refuses_while_a_task_or_a_release_check_runs` | `adapted` | `tests/tselfrules.nim` | The refusal rule |
| `WindowTests.test_running_the_old_file_again_shows_the_ready_banner_not_a_download` | `adapted` | `tests/tselfrules.nim` | The ready record and its banner; a second window is not built |
| `WindowTests.test_a_vanished_ready_file_falls_back_to_the_usual_banner` | `adapted` | `tests/tselfrules.nim` | The records and the banner; a second window is not built |

### `test_update_all.py` (3 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `RunTests.test_a_running_or_failing_app_does_not_stop_the_others` | `ported` | `tests/tupdateall.nim` |  |
| `RunTests.test_an_unreachable_github_stops_the_run_once` | `ported` | `tests/tupdateall.nim` |  |
| `RunTests.test_cancelling_before_a_turn_leaves_the_rest_alone` | `ported` | `tests/tupdateall.nim` |  |

### `test_window_ux.py` (28 tests)

| Test Case | Status | Nim Test File(s) | Notes |
| --- | --- | --- | --- |
| `ConfirmTests.test_cancel_is_the_default_and_the_checkbox_starts_unticked` | `adapted` | `tests/tactionrules.nim` | The question's buttons, default, escape and tick; the dialog is not shown |
| `ConfirmTests.test_the_action_button_and_the_tick_are_reported` | `adapted` | `tests/tactionrules.nim` | Which button counts as the action; pressing it is not run |
| `ConfirmTests.test_ask_and_confirm_delete_the_box_after_exec` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
| `UninstallTests.test_each_answer_to_the_uninstall_question` | `adapted` | `tests/tactionrules.nim` | What each accepted answer does and reports; Cancel is the unaccepted button |
| `UninstallTests.test_a_running_app_offers_force_close_before_asking` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
| `UninstallTests.test_forgetting_a_missing_copy_can_also_remove_the_card` | `adapted` | `tests/tactionrules.nim` | The question and what the tick does, without the dialog |
| `UninstallTests.test_the_menu_offers_exactly_one_way_out_for_each_state` | `ported` | `tests/tguilogic.nim` |  |
| `UninstallTests.test_remove_from_library_is_refused_for_a_missing_copy` | `adapted` | `tests/tactionrules.nim` | A missing copy offers only Forget; the window asks nothing else for it |
| `RollbackTests.test_rollback_holds_the_restored_version_when_ticked` | `adapted` | `tests/tactionrules.nim` | The question and the action, without the dialog |
| `RollbackTests.test_rollback_without_the_tick_sets_no_hold` | `adapted` | `tests/tactionrules.nim` | The action, without the dialog |
| `MessageTests.test_update_all_summary_names_what_was_skipped` | `ported` | `tests/tactionrules.nim` |  |
| `MessageTests.test_a_day_other_than_today_is_named` | `ported` | `tests/tcheckrules.nim` |  |
| `MessageTests.test_a_bad_checksum_says_what_was_kept` | `ported` | `tests/tworkmessages.nim` |  |
| `MessageTests.test_a_second_launch_that_cannot_wake_the_first_is_reported` | `ported` | `tests/tselfrules.nim` |  |
| `WindowBehaviourTests.test_the_banner_offers_choose_build_when_only_choices_wait` | `adapted` | `tests/tcheckrules.nim` | Banner text and Choose build label rules |
| `WindowBehaviourTests.test_check_for_updates_stays_enabled_with_no_apps_installed` | `adapted` | `tests/tguilogic.nim` | The button's tooltip; the Nim window has no F5 shortcut to name |
| `WindowBehaviourTests.test_escape_clears_a_search_before_anything_else` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
| `WindowBehaviourTests.test_busy_controls_say_to_wait` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
| `WindowBehaviourTests.test_a_tray_message_says_what_happened` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
| `WindowBehaviourTests.test_the_first_hide_to_the_tray_explains_itself_once` | `adapted` | `tests/tselfrules.nim` | The wording and showing once; sending the notification is not run |
| `WindowBehaviourTests.test_a_launch_says_so_without_the_log_path` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
| `WindowBehaviourTests.test_failed_checks_are_named_in_the_footer` | `adapted` | `tests/tcheckrules.nim` | checkOutcome naming failed apps and reasons; reported via NoticeBanner in Nim |
| `WindowBehaviourTests.test_an_installed_app_without_a_version_shows_a_dash` | `ported` | `tests/tguilogic.nim` |  |
| `WelcomeTests.test_the_welcome_hides_what_has_nothing_to_act_on` | `adapted` | `tests/tguilogic.nim` | Which toolbar controls show, and the button wording |
| `AppRowTests.test_version_and_chip_render_as_plain_text` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
| `AppRowTests.test_ampersand_in_app_name_is_escaped_only_on_the_button` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
| `AppRowTests.test_launch_action_tooltip_matches_enabled_state` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
| `AppRowTests.test_untrusted_tooltips_escape_rich_text` | `deferred` | — | PySide6 main window and cross-page UX flows (Phase 2/3 GUI) |
