-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
local here = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local _ = dofile(here .. "arrodes_gettext.lua")
return {
    name = "arrodes",
    fullname = _("Arrodes"),
    description = _([[Arrodes: read Reddit on your e-reader: home feed, subreddits, comments and images (through Redlib mirrors, with the Arctic Shift archive as a fallback; no account or API key).]]),
    version = "0.1",
}
