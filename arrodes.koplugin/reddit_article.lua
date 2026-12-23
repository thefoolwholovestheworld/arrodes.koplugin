-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Lecture d'un article : télécharge la page d'un lien et en extrait le texte principal
(titre, paragraphes, listes), sans publicité ni mise en page web.

@module koplugin.reddit.article
]]

local Html = require("reddit_html")
local Net = require("reddit_net")
local _ = require("arrodes_gettext")

local Article = {}

local MAX_CHARS = 80000

-- blocs entiers qu'on retire avant d'extraire le texte
local DROP = { "script", "style", "noscript", "nav", "header", "footer", "aside", "form",
    "svg", "iframe", "button", "select", "template", "picture" }

local function dropBlocks(html)
    html = html:gsub("<!%-%-.-%-%->", "")
    for _i, tag in ipairs(DROP) do
        html = html:gsub("<" .. tag .. "[%s>].-</" .. tag .. ">", "")
        html = html:gsub("<" .. tag:upper() .. "[%s>].-</" .. tag:upper() .. ">", "")
    end
    return html
end

local function latin1ToUtf8(s)
    return (s:gsub("[\128-\255]", function(c)
        local b = c:byte()
        return string.char(0xC0 + math.floor(b / 64), 0x80 + (b % 64))
    end))
end

local function cleanLine(s)
    s = s:gsub("<[bB][rR]%s*/?>", " ")
    s = Html.unescape(Html.stripTags(s))
    s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return s
end

--- Part d'un texte qui est un lien (les menus et listes de liens sont écartés).
local function linkShare(inner, total_len)
    if total_len == 0 then return 1 end
    local linked = 0
    for a in inner:gmatch("<[aA][%s>].-</[aA]>") do linked = linked + #cleanLine(a) end
    return linked / total_len
end

local JUNK = { "cookie", "newsletter", "subscribe", "abonne", "sign up", "inscri", "all rights reserved",
    "tous droits", "advertisement", "publicité", "accept all", "privacy policy" }

local function looksJunk(text)
    if #text > 220 then return false end
    local low = text:lower()
    for _i, w in ipairs(JUNK) do
        if low:find(w, 1, true) then return true end
    end
    return false
end

--- Extrait { title, text } d'une page HTML, ou nil + message.
function Article.extract(html)
    if not html or html == "" then return nil, _("empty page") end
    html = html:gsub("\r", "")
    local head = html:sub(1, 6000):lower()
    if head:find("charset=[\"']?iso%-8859%-1") or head:find("charset=[\"']?windows%-1252") then
        html = latin1ToUtf8(html)
    end
    local title = html:match('<meta[^>]-property=["\']og:title["\'][^>]-content=["\'](.-)["\']')
        or html:match('<meta[^>]-content=["\'](.-)["\'][^>]-property=["\']og:title["\']')
        or html:match("<[tT][iI][tT][lL][eE][^>]*>(.-)</[tT][iI][tT][lL][eE]>")
    title = title and cleanLine(title) or nil
    local site = html:match('<meta[^>]-property=["\']og:site_name["\'][^>]-content=["\'](.-)["\']')
    site = site and cleanLine(site) or nil

    local body = dropBlocks(html)
    -- conteneur : <article> s'il est fourni, sinon <main>, sinon toute la page
    local container
    for _i, tag in ipairs({ "article", "main" }) do
        local s = body:find("<" .. tag .. "[%s>]")
        if s then
            local e = select(2, body:find("</" .. tag .. ">", s, true))
            if e and (e - s) > 1500 then container = body:sub(s, e); break end
        end
    end
    container = container or body

    local found = {}
    local function collect(tag, kind)
        local pos = 1
        while true do
            local s = container:find("<" .. tag .. "[%s>]", pos)
            if not s then break end
            local gt = container:find(">", s, true)
            if not gt then break end
            local cs, ce = container:find("</" .. tag .. ">", gt, true)
            if not cs then break end
            table.insert(found, { pos = s, kind = kind, inner = container:sub(gt + 1, cs - 1) })
            pos = ce + 1
        end
    end
    collect("p", "p"); collect("h1", "h"); collect("h2", "h"); collect("h3", "h"); collect("h4", "h")
    collect("li", "li")
    table.sort(found, function(a, b) return a.pos < b.pos end)

    local out, last, chars = {}, nil, 0
    for _i, f in ipairs(found) do
        local text = cleanLine(f.inner)
        local keep = false
        if f.kind == "p" then
            keep = (#text >= 40 or (#text >= 20 and text:find("[%.%?!:]$"))) and not looksJunk(text)
        elseif f.kind == "h" then
            keep = #text >= 3 and #text <= 200
        elseif f.kind == "li" then
            keep = #text >= 30 and not looksJunk(text)
            if keep then text = "• " .. text end
        end
        if keep and linkShare(f.inner, #text) > 0.6 then keep = false end
        if keep and text ~= last then
            table.insert(out, f.kind == "h" and ("▌ " .. text) or text)
            last = text
            chars = chars + #text
            if chars > MAX_CHARS then break end
        end
    end
    if chars < 400 then
        return nil, _("Could not extract the article (empty page, subscribers only, or loaded by JavaScript).")
    end
    return { title = title, site = site, text = table.concat(out, "\n\n") }
end

--- Télécharge et extrait un article. Retourne { title, site, text, url } ou nil + erreur.
function Article.fetch(url)
    local html, final_url_or_err = Net.getPage(url)
    if not html then return nil, final_url_or_err end
    local res, err = Article.extract(html)
    if not res then return nil, err end
    res.url = final_url_or_err
    return res
end

--- Le lien d'un post mène-t-il vers un article externe (et pas vers Reddit, une image ou une vidéo) ?
function Article.isExternal(post)
    local url = type(post and post.url) == "string" and post.url or ""
    if not url:match("^https?://") then return false end
    local host = url:match("^https?://([^/]+)") or ""
    host = host:lower()
    for _i, bad in ipairs({ "reddit.com", "redd.it", "redditmedia.com", "redditstatic.com", "imgur.com",
        "youtube.com", "youtu.be", "gfycat.com", "giphy.com", "streamable.com", "twitter.com", "x.com" }) do
        if host == bad or host:sub(-#bad - 1) == "." .. bad then return false end
    end
    local path = url:lower():gsub("[%?#].*$", "")
    if path:match("%.jpe?g$") or path:match("%.png$") or path:match("%.gif$") or path:match("%.webp$")
        or path:match("%.mp4$") or path:match("%.webm$") or path:match("%.pdf$") then
        return false
    end
    return true
end

function Article.domain(post)
    local url = type(post and post.url) == "string" and post.url or ""
    local host = (url:match("^https?://([^/]+)") or ""):gsub("^www%.", "")
    return host
end

return Article
