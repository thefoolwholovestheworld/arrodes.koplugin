-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Outils HTML minimalistes (pas de vrai parseur : des motifs Lua ciblés sur
le HTML des pages Redlib).

@module koplugin.reddit.html
]]

local Html = {}

local function utf8char(cp)
    if cp == 0x200B or cp == 0xFE0F or cp == 0xFEFF then return "" end
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
    end
    return string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
        0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

local NAMED = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ",
    hellip = "…", ndash = "–", mdash = "—", lsquo = "‘", rsquo = "’",
    ldquo = "“", rdquo = "”",
}

--- Décode les entités HTML (en un seul passage : &amp;lt; reste &lt;).
function Html.unescape(s)
    if not s then return "" end
    s = s:gsub("&#[xX](%x+);", function(h) return utf8char(tonumber(h, 16)) end)
    s = s:gsub("&#(%d+);", function(d) return utf8char(tonumber(d)) end)
    s = s:gsub("&(%a+);", function(n) return NAMED[n] or ("&" .. n .. ";") end)
    return s
end

function Html.stripTags(s)
    return (tostring(s or ""):gsub("<[^>]*>", ""))
end

--- HTML d'un commentaire ou d'un post -> texte brut lisible.
function Html.toText(h)
    if not h then return "" end
    h = h:gsub("\r", "")
    h = h:gsub("<[bB][rR]%s*/?>", "\n")
    h = h:gsub("</[pP]>", "\n\n")
    h = h:gsub("</[hH]%d>", "\n\n")
    h = h:gsub("<[lL][iI][^>]*>", "\n• ")
    h = h:gsub("</[uUoO][lL]>", "\n")
    -- citation : « … » (au lieu d'un texte collé au reste sans repère)
    h = h:gsub("<[bB][lL][oO][cC][kK][qQ][uU][oO][tT][eE][^>]*>", "\n« ")
    h = h:gsub("</[bB][lL][oO][cC][kK][qQ][uU][oO][tT][eE]>", " »\n")
    h = h:gsub("<[^>]+>", "")
    h = Html.unescape(h)
    h = h:gsub("«%s+", "« "):gsub("%s+»", " »")
    h = h:gsub("[ \t]+\n", "\n")
    h = h:gsub("\n\n\n+", "\n\n")
    h = h:gsub("^%s+", "")
    h = h:gsub("%s+$", "")
    return h
end

--- Contenu de la balise `tag` ouverte à la position `pos` (équilibrage des
-- balises imbriquées). Retourne le HTML interne et la position qui suit.
function Html.balanced(html, pos, tag)
    local gt = html:find(">", pos, true)
    if not gt then return nil end
    local open_pat = "<" .. tag .. "[%s>]"
    local close_str = "</" .. tag .. ">"
    local depth = 1
    local i = gt + 1
    while true do
        local o = html:find(open_pat, i)
        local c = html:find(close_str, i, true)
        if not c then return nil end
        if o and o < c then
            depth = depth + 1
            i = o + #tag + 1
        else
            depth = depth - 1
            if depth == 0 then
                return html:sub(gt + 1, c - 1), c + #close_str
            end
            i = c + #close_str
        end
    end
end

return Html
