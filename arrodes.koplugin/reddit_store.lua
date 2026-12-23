-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Réglages et abonnements (fichier settings/reddit.lua).

@module koplugin.reddit.store
]]

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local Config = require("reddit_config")
local Util = require("reddit_util")
local UIManager = require("ui/uimanager")

local Store = {}
Store.__index = Store

function Store.new()
    local self = setmetatable({}, Store)
    self.file = LuaSettings:open(DataStorage:getSettingsDir() .. "/reddit.lua")
    if not self.file:readSetting("subs") then
        self.file:saveSetting("subs", {})
    end
    return self
end

function Store:get(key, default)
    local v = self.file:readSetting(key)
    if v == nil then return default end
    return v
end

-- Les écritures sont regroupées : réécrire tout le fichier à chaque réglage est lent
-- sur une liseuse. Le fichier est vidé 2 s après la dernière modification, ou à la fermeture.
function Store:flush()
    self.flush_pending = false
    pcall(function() self.file:flush() end)
end
function Store:scheduleFlush()
    if self.flush_pending then return end
    self.flush_pending = true
    UIManager:scheduleIn(2, function() self:flush() end)
end
function Store:set(key, value)
    self.file:saveSetting(key, value)
    self:scheduleFlush()
end

function Store:subs()
    return self.file:readSetting("subs") or {}
end

function Store:saveSubs(list)
    self.file:saveSetting("subs", list)
    self:scheduleFlush()
end

function Store:addSub(name)
    name = name:gsub("^/?r/", ""):gsub("%s+", "")
    if name == "" then return end
    local subs = self:subs()
    for _i, s in ipairs(subs) do
        if s:lower() == name:lower() then return end
    end
    table.insert(subs, name)
    self:saveSubs(subs)
end

function Store:removeSub(name)
    local subs = self:subs()
    for i, s in ipairs(subs) do
        if s == name then table.remove(subs, i); break end
    end
    self:saveSubs(subs)
end

--- Subreddits suggérés (selon la langue ou le thème choisi).
function Store:suggestionSubs()
    local theme = self:get("theme", "lang")
    local spec
    if theme == "lang" or not Config.THEME_FEEDS[theme] then
        spec = Config.LANG_FEEDS[self:get("lang", "all")] or Config.LANG_FEEDS.all
    else
        spec = Config.THEME_FEEDS[theme]
    end
    return Util.splitPlus(spec)
end

--- Subreddits fusionnés dans le fil d'accueil.
function Store:isFollowing(name)
    local low = tostring(name):lower()
    for _i, s in ipairs(self:subs()) do
        if s:lower() == low then return true end
    end
    return false
end

--- Subreddits d'un fil. `src` : "suggestions" | "subs" | "both" (par défaut le
-- réglage). `strict` : ne pas se rabattre sur les suggestions si rien n'est suivi.
function Store:homeSubs(src, strict)
    src = src or self:get("source", "suggestions")
    local out, seen = {}, {}
    local function add(list)
        for _i, s in ipairs(list) do
            local k = s:lower()
            if not seen[k] then seen[k] = true; table.insert(out, s) end
        end
    end
    if src == "subs" or src == "both" then add(self:subs()) end
    if src == "suggestions" or src == "both" or (#out == 0 and not strict) then add(self:suggestionSubs()) end
    while #out > Config.HOME_MAX_SUBS do table.remove(out) end
    return out
end

return Store
