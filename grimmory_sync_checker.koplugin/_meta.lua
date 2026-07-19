local _ = require("gettext")

return {
    name = "grimmorysynchecker",
    fullname = _("Grimmory Sync Checker"),
    description = _([[Periodically checks a Grimmory (or other OPDS-compatible) server for
books that are not yet on this device. Includes an optional "New on
Grimmory" shelf widget for Zen UI's home screen, plus a Dispatcher
action so the check/book-list can be bound to a gesture, quick-settings
button, or a Zen UI custom nav tab.]]),
}
