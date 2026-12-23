-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Petites fonctions utilitaires (texte, URL, dates).

@module koplugin.reddit.util
]]

local _ = require("arrodes_gettext")
local Util = {}

function Util.urlencode(s)
    return (tostring(s):gsub("[^%w%-_%.~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

--- Décode les entités HTML courantes des textes Reddit.
function Util.cleanText(s)
    if type(s) ~= "string" then return "" end
    s = s:gsub("&amp;#x200B;", ""):gsub("&#x200B;", "")
    s = s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&#39;", "'"):gsub("&amp;", "&")
    return s
end

--- Les URLs d'aperçu Reddit arrivent avec &amp; à la place de &.
function Util.unescapeUrl(u)
    return (tostring(u or ""):gsub("&amp;", "&"))
end

function Util.splitPlus(s)
    local out = {}
    for name in tostring(s):gmatch("[^+]+") do table.insert(out, name) end
    return out
end

--- Coupe un texte UTF-8 à `max_chars` caractères (sans casser un caractère) et ajoute "…".
function Util.truncate(s, max_chars)
    local out, n = {}, 0
    for ch in tostring(s or ""):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        n = n + 1
        if n > max_chars then
            table.insert(out, "…")
            break
        end
        table.insert(out, ch)
    end
    return table.concat(out)
end

--- Découpe un long texte en morceaux d'au plus `max_chars` caractères, aux
-- limites de paragraphes (sinon de phrases, sinon d'espaces), pour qu'il se
-- répartisse sur plusieurs pages.
function Util.chunkText(text, max_chars)
    local out = {}
    local t = tostring(text or ""):gsub("\r", "")
    t = t:gsub("^%s+", "")
    t = t:gsub("%s+$", "")
    if t == "" then return out end
    local cur = ""
    local function flush()
        if cur ~= "" then table.insert(out, cur); cur = "" end
    end
    for para in (t .. "\n\n"):gmatch("(.-)\n\n+") do
        while #para > max_chars do
            local window = para:sub(1, max_chars)
            local cut = window:match(".*[%.%!%?]()%s") or window:match(".*()%s") or max_chars
            -- ne jamais couper au milieu d'un caractère UTF-8
            while cut > 1 and para:byte(cut + 1) and para:byte(cut + 1) >= 0x80 and para:byte(cut + 1) < 0xC0 do
                cut = cut - 1
            end
            if #cur > 0 then flush() end
            table.insert(out, (para:sub(1, cut):gsub("%s+$", "")))
            para = para:sub(cut + 1):gsub("^%s+", "")
        end
        if para ~= "" then
            if cur ~= "" and #cur + #para + 2 > max_chars then flush() end
            cur = (cur == "") and para or (cur .. "\n\n" .. para)
        end
    end
    flush()
    return out
end

--- Valeur suivante dans une liste circulaire.
function Util.nextOf(order, cur)
    for i, v in ipairs(order) do
        if v == cur then return order[i % #order + 1] end
    end
    return order[1]
end

function Util.dateOf(ts)
    if not ts then return "" end
    return os.date("%Y-%m-%d", tonumber(ts))
end

--- Ancienneté d'un post, comme sur le site : « 13 min ago ».
function Util.timeAgo(ts, now)
    ts = tonumber(ts)
    if not ts then return "" end
    local d = (now or os.time()) - ts
    if d < 60 then return _("just now") end
    local m = math.floor(d / 60)
    if m < 60 then return string.format(_("%d min ago"), m) end
    local h = math.floor(m / 60)
    if h < 24 then return string.format(_("%d h ago"), h) end
    local j = math.floor(h / 24)
    if j < 30 then return string.format(_("%d d ago"), j) end
    if j < 360 then return string.format(_("%d mo ago"), math.floor(j / 30)) end
    local a = math.max(1, math.floor(j / 365))
    return string.format(a > 1 and _("%d years ago") or _("%d year ago"), a)
end

--- Hash simple (djb2) pour nommer les fichiers du cache.
function Util.hash(s)
    local h = 5381
    for i = 1, #s do
        h = (h * 33 + s:byte(i)) % 4294967296
    end
    return string.format("%08x%x", h, #s)
end

--- Sens d'un balayage dans une vue à pages : 1 = page suivante, -1 = précédente,
-- nil = autre geste (à laisser passer). Horizontal comme dans KOReader, ou vertical
-- pour « défiler » (vers le haut = suite). Les bords gauche et droit gardent leurs
-- balayages verticaux habituels (luminosité, etc.).
function Util.swipeStep(ges, width)
    local dir = ges and ges.direction
    if dir == "west" then return 1 end
    if dir == "east" then return -1 end
    if dir == "north" or dir == "south" then
        local x = ges.pos and ges.pos.x
        if x and x >= width / 8 and x <= width * 7 / 8 then
            return (dir == "north") and 1 or -1
        end
    end
    return nil
end

return Util
