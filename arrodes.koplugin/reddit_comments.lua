-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Commentaires : mise en forme commune (archive ou Redlib).
Une liste de commentaires est ordonnée et chaque entrée porte sa profondeur :
{ author, score, created_utc, body, depth, op }

@module koplugin.reddit.comments
]]

local Util = require("reddit_util")
local _ = require("arrodes_gettext")

local Comments = {}

--- Adresses d'images reddit présentes dans le texte d'un commentaire (4 au plus).
local function bodyImages(body)
    if type(body) ~= "string" then return nil end
    local out, seen = nil, {}
    for raw in body:gmatch("https?://[%w%.%-]*redd%.it/[^%s%)%]>\"'<]+") do
        local u = raw:gsub("&amp;", "&")
        local path = u:gsub("%?.*$", "")
        local ext = (path:match("%.(%a+)$") or ""):lower()
        local ok_host = u:find("//preview.redd.it/", 1, true) or u:find("//i.redd.it/", 1, true)
            or u:find("//external-preview.redd.it/", 1, true)
        if ok_host and (ext == "jpg" or ext == "jpeg" or ext == "png" or ext == "gif" or ext == "webp")
            and not seen[u] and (not out or #out < 4) then
            seen[u] = true
            out = out or {}
            table.insert(out, u)
        end
    end
    return out
end

--- Convertit la liste à plat de l'archive (parent_id) en liste ordonnée.
-- `known` (optionnel) : table id -> auteur des commentaires déjà chargés par un
-- lot précédent ; une réponse à l'un d'eux garde son auteur dans `reply_to`
-- (le commentaire est alors affiché à la racine du nouveau lot).
function Comments.fromArchive(list, post_id, known)
    local ids, children = {}, {}
    for _i, c in ipairs(list) do
        if c.id then ids[c.id] = true end
    end
    local reply_to = {}
    for _i, c in ipairs(list) do
        local pid = tostring(c.parent_id or ""):gsub("^t%d_", "")
        if pid ~= post_id and not ids[pid] and known and known[pid] and c.id then
            reply_to[c.id] = known[pid]
        end
        if pid == post_id or not ids[pid] then pid = "ROOT" end
        children[pid] = children[pid] or {}
        table.insert(children[pid], c)
    end
    for _k, t in pairs(children) do
        table.sort(t, function(a, b) return (a.score or 0) > (b.score or 0) end)
    end
    local out = {}
    local function walk(key, depth)
        for _i, c in ipairs(children[key] or {}) do
            table.insert(out, {
                id = c.id,
                author = c.author or "?",
                score = c.score,
                created_utc = c.created_utc,
                body = Util.cleanText(c.body),
                images = bodyImages(c.body),
                depth = depth,
                reply_to = c.id and reply_to[c.id] or nil,
            })
            if c.id then walk(c.id, depth + 1) end
        end
    end
    walk("ROOT", 0)
    return out
end

--- Convertit la réponse de /api/comments/tree (structure imbriquée, comme
-- l'affichage de Reddit) en liste ordonnée. Tolérant sur la forme exacte :
-- nœuds { kind, data = {...} } ou directement les champs, "replies" sous forme
-- de Listing, de tableau ou de chaîne vide. Les nœuds "more" sont ignorés.
-- Retourne nil si rien d'exploitable (la forme n'est pas reconnue).
function Comments.fromTree(root)
    local function childrenOf(x)
        if type(x) ~= "table" then return {} end
        if type(x.data) == "table" and type(x.data.children) == "table" then return x.data.children end
        if type(x.children) == "table" then return x.children end
        return x
    end
    local out = {}
    local function walk(list, depth)
        local items = {}
        for _i, n in ipairs(list) do
            if type(n) == "table" and n.kind ~= "more" then
                local d = (type(n.data) == "table" and n.data.kind == nil) and n.data or n
                if type(d) == "table" and (d.body ~= nil or d.author ~= nil) then
                    table.insert(items, d)
                end
            end
        end
        table.sort(items, function(a, b) return (tonumber(a.score) or 0) > (tonumber(b.score) or 0) end)
        for _i, d in ipairs(items) do
            table.insert(out, {
                id = d.id,
                author = d.author or "?",
                score = d.score,
                created_utc = d.created_utc,
                body = Util.cleanText(d.body),
                images = bodyImages(d.body),
                depth = depth,
            })
            if type(d.replies) == "table" then walk(childrenOf(d.replies), depth + 1) end
        end
    end
    local top = root
    if type(root) == "table" and root.data ~= nil and root.author == nil and root.body == nil then
        top = root.data
    end
    walk(childrenOf(top), 0)
    if #out == 0 then return nil end
    return out
end

--- Liste ordonnée -> texte indenté.
function Comments.render(list)
    if not list or #list == 0 then return _("No comments.") end
    local lines = {}
    for _i, c in ipairs(list) do
        local depth = c.depth or 0
        local pad = string.rep("    ", math.min(depth, 6))
        local mark = depth > 0 and "↳ " or ""
        local meta = "↑" .. tostring(c.score or 0)
        if c.created_utc then meta = meta .. " · " .. Util.dateOf(c.created_utc) end
        table.insert(lines, string.format("%s%s%s%s  (%s)",
            pad, mark, c.author or "?", c.op and " [OP]" or "", meta))
        for line in tostring(c.body or ""):gmatch("[^\n]+") do
            table.insert(lines, pad .. "  " .. line)
        end
        table.insert(lines, "")
    end
    return table.concat(lines, "\n")
end

return Comments
