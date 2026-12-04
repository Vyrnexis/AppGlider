# Launch options

Extra arguments and environment variables change how an app is started. They are set for each app, on its page.

## Arguments and environment

**Arguments** and **Environment**, under **Launch options** on an app's page, change how that app is started. Both are optional. Choose **Save** to keep them.

- **Arguments**: extra options for the app, written as you would in a terminal, for example `--profile "work files" --safe-mode`.
- **Environment**: variables as `NAME=value` pairs separated by spaces, for example `GTK_THEME=Adwaita:dark LANG="de_DE.UTF-8"`. Put quotes around a value with spaces in it.

## Where they are used

They are used by **Launch** and by the app's menu entry. The app's extra menu actions (such as "New window") get the variables but not the arguments.

## Apps that run in a terminal

Some AppImages are terminal programs, such as a text editor that runs in a terminal. When an app says so in its own menu details, **Launch** opens it the way your app menu would, in the terminal your desktop is set to use, with your arguments and variables. Its output then shows in that terminal rather than in AppGlider's log.

If AppGlider cannot read what you typed, it does not save it; the line above the list on the Library page says why. The options are kept when you uninstall the app, and go when you remove it from your library.

> [!NOTE]
> Launch options are never included when you [export a catalog](../catalogs.md#export-your-list), because a variable can hold a password.
