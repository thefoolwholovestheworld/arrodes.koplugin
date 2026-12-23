-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Posts gardés pour plus tard : un index léger dans les réglages, et pour chaque
post un fichier (texte + commentaires) lisible sans connexion.

@module koplugin.reddit.saved
]]

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local lfs = require("libs/libkoreader-lfs")

local Saved = {}

local MAX_COMMENTS = 400

local function dir()
    local d = DataStorage:getDataDir() .. "/arrodes_saved"
    if lfs.attributes(d, "mode") ~= "directory" then lfs.mkdir(d) end
    return d
end

local function path(id)
    return dir() .. "/" .. (tostring(id):gsub("[^%w_%-]", "_")) .. ".lua"
end

function Saved.index(store)
    return store:get("saved", {})
end

function Saved.isSaved(store, id)
    if not id then return false end
    for _i, p in ipairs(Saved.index(store)) do
        if p.id == id then return true end
    end
    return false
end

--- Garde un post avec son détail (selftext, commentaires...). Retourne true | nil, erreur.
function Saved.add(store, post, detail)
    local d = {}
    for k, v in pairs(detail or {}) do
        if type(v) ~= "function" then d[k] = v end
    end
    if type(d.comments) == "table" and #d.comments > MAX_COMMENTS then
        local cut = {}
        for i = 1, MAX_COMMENTS do cut[i] = d.comments[i] end
        d.comments = cut
    end
    d.selftext = d.selftext or post.selftext
    local ok, err = pcall(function()
        local f = LuaSettings:open(path(post.id))
        f:saveSetting("detail", d)
        f:flush()
    end)
    if not ok then return nil, err end
    local list = Saved.index(store)
    for i, p in ipairs(list) do
        if p.id == post.id then table.remove(list, i); break end
    end
    table.insert(list, 1, {
        id = post.id, title = post.title, subreddit = post.subreddit, author = post.author,
        score = post.score, num_comments = post.num_comments, created_utc = post.created_utc,
        url = post.url, flair = post.flair, over_18 = post.over_18, permalink = post.permalink,
        selftext = type(post.selftext) == "string" and post.selftext:sub(1, 300) or nil,
    })
    store:set("saved", list)
    return true
end

function Saved.remove(store, id)
    local list = Saved.index(store)
    for i, p in ipairs(list) do
        if p.id == id then table.remove(list, i); break end
    end
    store:set("saved", list)
    os.remove(path(id))
end

function Saved.load(id)
    local p = path(id)
    if lfs.attributes(p, "mode") ~= "file" then return nil end
    local ok, d = pcall(function() return LuaSettings:open(p):readSetting("detail") end)
    return ok and d or nil
end

--- Posts gardés, prêts à être ouverts (sans réseau).
function Saved.list(store)
    local out = {}
    for _i, p in ipairs(Saved.index(store)) do
        local c = {}
        for k, v in pairs(p) do c[k] = v end
        c.from_saved = true
        table.insert(out, c)
    end
    return out
end

return Saved
