-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Plugin translations. The code is written in English; other languages live in
arrodes_l10n_<lang>.lua next to this file. The plugin starts in English and the
language is chosen in its settings (independently of KOReader's language).

@module koplugin.arrodes.gettext
]]

local here = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"

-- shared with every copy of this module (_meta.lua loads it by path)
local KEY = "arrodes_language"

local M = {}

M.LANGS = { "en", "fr" }
M.LABELS = { en = "English", fr = "Français" }

function M.language()
    local settings = rawget(_G, "G_reader_settings")
    local lang = settings and settings:readSetting(KEY)
    return M.LABELS[lang] and lang or "en"
end

function M.setLanguage(lang)
    local settings = rawget(_G, "G_reader_settings")
    if settings and M.LABELS[lang] then settings:saveSetting(KEY, lang) end
end

--- Default target for post translation: the plugin language.
function M.defaultTarget()
    return M.language()
end

local cache = {}
local function messages(lang)
    if not cache[lang] then
        local ok, t = pcall(dofile, here .. "arrodes_l10n_" .. lang .. ".lua")
        cache[lang] = ok and type(t) == "table" and t or {}
    end
    return cache[lang]
end

return setmetatable(M, {
    __call = function(_self, msgid)
        local lang = M.language()
        if lang == "en" then return msgid end
        return messages(lang)[msgid] or msgid
    end,
})
