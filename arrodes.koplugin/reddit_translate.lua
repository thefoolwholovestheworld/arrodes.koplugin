-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Traduction (comme Red3D) : Google Traduction sans compte, avec MyMemory en
secours. Les textes sont regroupés en peu de requêtes ; les longs textes sont
découpés puis recollés ; les résultats sont gardés en mémoire.

Attention : le point d'accès de Google utilisé ici (translate_a/t, client=gtx)
n'est pas une API officielle. Il peut être limité ou changer sans prévenir ;
MyMemory prend alors le relais (quota gratuit limité).

@module koplugin.reddit.translate
]]

local Html = require("reddit_html")
local Net = require("reddit_net")
local Util = require("reddit_util")
local _ = require("arrodes_gettext")

local Translate = {}

Translate.LANGS = { "fr", "en", "es", "de", "it", "pt" }
Translate.LABELS = {
    fr = "Français", en = "English", es = "Español",
    de = "Deutsch", it = "Italiano", pt = "Português",
}

local GOOGLE = "https://translate.googleapis.com/translate_a/t?client=gtx&sl=auto&tl=%s"
local MYMEMORY = "https://api.mymemory.translated.net/get?q=%s&langpair=autodetect%%7C%s"

local MAX_PIECE = 1500    -- caractères par morceau envoyé
local MAX_GROUP = 10      -- morceaux par requête Google
local MAX_URL = 3000      -- longueur (encodée) des textes d'une requête
local MM_PIECE = 450      -- MyMemory refuse plus de ~500 octets
local CACHE_MAX = 600

local cache, cache_n = {}, 0

function Translate.clearCache()
    cache, cache_n = {}, 0
end

local function cacheSet(key, value)
    if cache[key] == nil then
        if cache_n >= CACHE_MAX then cache, cache_n = {}, 0 end
        cache_n = cache_n + 1
    end
    cache[key] = value
end

--- Rien à traduire dans un texte sans lettres (nombres, ponctuation, emojis…).
-- Les octets 0xC3-0xE1 et 0xE3-0xED ouvrent des lettres accentuées, grecques,
-- cyrilliques, arabes, chinoises… ; 0xC2 (symboles), 0xE2 (ponctuation, flèches)
-- et 0xEE-0xF4 (emojis) n'en sont pas.
local function hasLetters(t)
    return t:find("%a") ~= nil or t:find("[\195-\225\227-\237]") ~= nil
end

--- Lit la réponse de Google : tableau de textes, de [texte, langue], ou
-- ancien format imbriqué quand il n'y a qu'un texte.
local function parseGoogle(data, n)
    if type(data) ~= "table" then return nil end
    if n == 1 and type(data[1]) == "table" and type(data[1][1]) == "table" then
        local out = {}
        for _i, seg in ipairs(data[1]) do
            if type(seg) == "table" and type(seg[1]) == "string" then table.insert(out, seg[1]) end
        end
        if #out == 0 then return nil end
        return { table.concat(out) }
    end
    local out = {}
    for i = 1, n do
        local it = data[i]
        if type(it) == "string" then
            out[i] = it
        elseif type(it) == "table" and type(it[1]) == "string" then
            out[i] = it[1]
        end
    end
    return out
end

local function googleRequest(pieces, target)
    local url = string.format(GOOGLE, Util.urlencode(target))
    for _i, p in ipairs(pieces) do url = url .. "&q=" .. Util.urlencode(p) end
    local data, err = Net.getJSON(url, 8, 25)
    if not data then return nil, err end
    local out = parseGoogle(data, #pieces)
    if not out then return nil, _("unexpected response") end
    for i = 1, #pieces do
        if not out[i] or out[i] == "" then return nil, _("incomplete response") end
        out[i] = Html.unescape(out[i])
    end
    return out
end

local function memoryRequest(piece, target)
    local out = {}
    for _i, part in ipairs(Util.chunkText(piece, MM_PIECE)) do
        local data, err = Net.getJSON(string.format(MYMEMORY, Util.urlencode(part), Util.urlencode(target)), 8, 20)
        if not data then return nil, err end
        if data.quotaFinished == true then return nil, _("MyMemory quota reached") end
        local rd = type(data.responseData) == "table" and data.responseData or {}
        local t = rd.translatedText
        if type(t) ~= "string" or t == "" or t:find("MYMEMORY WARNING", 1, true) then
            return nil, _("unexpected response")
        end
        table.insert(out, Html.unescape(t))
    end
    return table.concat(out, "\n\n")
end

--- Traduit une liste de textes vers `target` (fr, en, es, de, it, pt).
-- Retourne results, nb_échecs, dernière_erreur ; results[i] = texte traduit,
-- ou false si ce texte n'a pas pu l'être.
function Translate.run(texts, target)
    target = target or "fr"
    local results, failed, last_err = {}, 0, nil

    local jobs = {}
    for i, text in ipairs(texts) do
        text = tostring(text or "")
        if text == "" or not hasLetters(text) then
            results[i] = text
        else
            local hit = cache[target .. "|" .. text]
            if hit then
                results[i] = hit
            else
                table.insert(jobs, { idx = i, text = text, pieces = Util.chunkText(text, MAX_PIECE), done = {} })
            end
        end
    end

    local queue = {}
    for _i, j in ipairs(jobs) do
        for pi, piece in ipairs(j.pieces) do table.insert(queue, { job = j, pi = pi, piece = piece }) end
    end
    local k = 1
    while k <= #queue do
        local group, len = {}, 0
        while k <= #queue and #group < MAX_GROUP do
            local enc = #Util.urlencode(queue[k].piece) + 3
            if #group > 0 and len + enc > MAX_URL then break end
            table.insert(group, queue[k])
            len = len + enc
            k = k + 1
        end
        local pieces = {}
        for _i, g in ipairs(group) do table.insert(pieces, g.piece) end
        local out, err = googleRequest(pieces, target)
        if out then
            for gi, g in ipairs(group) do g.job.done[g.pi] = out[gi] end
        else
            last_err = err
            -- secours : MyMemory, un morceau à la fois
            for _i, g in ipairs(group) do
                local t, e = memoryRequest(g.piece, target)
                if t then g.job.done[g.pi] = t else last_err = e end
            end
        end
    end

    for _i, j in ipairs(jobs) do
        local parts, complete = {}, true
        for pi = 1, #j.pieces do
            if j.done[pi] then
                parts[pi] = j.done[pi]
            else
                complete = false
                break
            end
        end
        if complete and #parts > 0 then
            local t = table.concat(parts, "\n\n")
            results[j.idx] = t
            cacheSet(target .. "|" .. j.text, t)
        else
            results[j.idx] = false
            failed = failed + 1
        end
    end
    return results, failed, last_err
end

return Translate
