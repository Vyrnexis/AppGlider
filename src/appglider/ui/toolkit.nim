## Shared nimvcl imports for the GUI. Keep the accessibility providers available
## without pulling in the designer, docking system and other unused components.

import nimvcl/graphics/[color, geometry, font, image, context, canvas]
import nimvcl/platform/[sdlutil, events, window, dbus, atspi]
import nimvcl/core/[types, component, theme, control, layout, input, form, timer,
                    application, accessibility, fdwatch]
import nimvcl/controls/[common, label, button, checkbox, panel, paintbox, imagectl,
                        edit, searchedit, scrolling, scrollbox, menus, hint, progressbar,
                        dialogs, memo, combobox, segmentedcontrol, scrollbar,
                        toggleswitch, richview, notifier, trayicon]
import nimvcl/dsl/formmacro

export color, geometry, font, image, context, canvas
export sdlutil, events, window, dbus, atspi
export types, component, theme, control, layout, input, form, timer, application,
       accessibility, fdwatch
export common, label, button, checkbox, panel, paintbox, imagectl, edit, searchedit, scrolling,
       scrollbox, menus, hint, progressbar, dialogs, memo, combobox, segmentedcontrol,
       scrollbar, toggleswitch, richview, notifier, trayicon, formmacro
