-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Source Redlib (miroirs de Reddit) : lecture des pages HTML, comme Red3D.

Les balises recherchées (post_title, post_score, comment_body…) sont celles que
Red3D lit. Si une instance renvoie autre chose (blocage anti-bot, page
d'erreur, HTML modifié), la lecture échoue proprement et le plugin passe au
serveur suivant, puis à l'archive Arctic Shift.

@module koplugin.reddit.redlib
]]

local socket = require("socket")
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local Async = require("reddit_async")
local Config = require("reddit_config")
local JSON = require("json")
local Html = require("reddit_html")
local Net = require("reddit_net")
local Util = require("reddit_util")
local _ = require("arrodes_gettext")

local Redlib = {}

-- Pause après un échec total, par type de page ("list" / "post")
local down_until = {}
-- Pause par serveur : un serveur qui vient d'échouer n'est pas réessayé tout de suite
local host_until = {}

function Redlib.isDown(kind)
    return os.time() < (down_until[kind] or 0)
end

--- Turns what the user typed into a host name ("https://x.org/r/a" -> "x.org").
-- Returns nil if it cannot be used (the plugin only talks HTTPS).
function Redlib.cleanHost(text)
    local h = tostring(text or ""):lower():gsub("%s+", "")
    if h:match("^http://") then return nil end
    h = h:gsub("^https://", ""):gsub("[/?#].*$", "")
    local name = h:gsub(":%d+$", "")
    if not name:match("^[%w%-%.]+$") or not name:match("[%w%-]%.[%w%-]") or name:match("%.onion$") then
        return nil
    end
    return h
end

--- Servers to use: the ones added by the user first, then the built-in list.
function Redlib.hosts(store)
    local out, seen = {}, {}
    for _i, list in ipairs({ store:get("redlib_custom", {}), Config.REDLIB_HOSTS, store:get("redlib_found", {}) }) do
        for _j, h in ipairs(list) do
            if not seen[h] then seen[h] = true; table.insert(out, h) end
        end
    end
    return out
end

-- Demande explicite de la personne (recherche) : on lève la pause générale, mais
-- pas celle des serveurs en échec, pour que d'autres soient essayés.
function Redlib.retryNow(kind)
    down_until[kind] = nil
end

function Redlib.resetDown()
    down_until = {}
    host_until = {}
end

--- Downloads the public instance list. Returns the number of servers that were
-- not already known, or nil + error. Cloudflare-protected ones go last.
function Redlib.discover(store)
    local body, err = Net.getText(Config.REDLIB_LIST_URL, { block = 5, total = 10 })
    if not body then return nil, err end
    local ok, data = pcall(JSON.decode, body)
    if not ok or type(data) ~= "table" or type(data.instances) ~= "table" then
        return nil, _("Invalid JSON response")
    end
    local known = {}
    for _i, h in ipairs(Redlib.hosts(store)) do known[h] = true end
    local found, behind_cf, added = {}, {}, 0
    for _i, inst in ipairs(data.instances) do
        local url = type(inst) == "table" and inst.url
        -- .onion et http sont refusés par cleanHost ; les adresses I2P aussi ici
        local host = type(url) == "string" and Redlib.cleanHost(url)
        if host and not host:match("%.i2p$") then
            if not known[host] then added = added + 1 end
            table.insert(inst.cloudflare == true and behind_cf or found, host)
        end
    end
    for _i, h in ipairs(behind_cf) do table.insert(found, h) end
    if #found == 0 then return nil, _("empty response") end
    store:set("redlib_found", found)
    store:set("redlib_found_at", os.time())
    return added
end

---------------------------------------------------------------- URLs

local MONTHS = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6,
                 Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12 }

local function utcEpoch(y, m, d, h, mi, s)
    if m <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = (m + 9) % 12
    local doy = math.floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return (era * 146097 + doe - 719468) * 86400 + h * 3600 + mi * 60 + s
end

local function parseDate(s)
    if not s then return nil end
    local mon, d, y, h, mi, sec = s:match("(%a+)%s+(%d+)%s+(%d+),%s*(%d+):(%d+):(%d+)")
    local m = mon and MONTHS[mon:sub(1, 3)]
    if not m then return nil end
    return utcEpoch(tonumber(y), m, tonumber(d), tonumber(h), tonumber(mi), tonumber(sec))
end

local function num(s)
    if not s then return nil end
    local d = s:gsub("[^%d%-]", "")
    return tonumber(d)
end

--- Chemin proxifié par Redlib -> adresse directe du CDN de Reddit
-- (Red3D fait pareil : cela évite de charger les serveurs Redlib).
function Redlib.mapUrl(u, host)
    if not u or u == "" then return nil end
    u = Html.unescape(u)
    if u:sub(1, 2) == "//" then return "https:" .. u end
    if u:match("^https?://") then
        local h, path = u:match("^https?://([^/]+)(/.*)$")
        if host and h == host and path then u = path else return u end
    end
    local rest = u:match("^/img/(.+)$")
    if rest then return "https://i.redd.it/" .. rest end
    rest = u:match("^/preview/pre/(.+)$")
    if rest then return "https://preview.redd.it/" .. rest end
    rest = u:match("^/preview/external%-pre/(.+)$")
    if rest then return "https://external-preview.redd.it/" .. rest end
    rest = u:match("^/style/(.+)$")
    if rest then return "https://styles.redditmedia.com/" .. rest end
    local letter, r2 = u:match("^/thumb/(%a)/(.+)$")
    if letter then return string.format("https://%s.thumbs.redditmedia.com/%s", letter, r2) end
    rest = u:match("^/vid/(.+)$")
    if rest then return "https://v.redd.it/" .. rest end
    return nil
end

function Redlib.listingPath(subspec, sort, after)
    local names = {}
    for name in tostring(subspec or ""):gmatch("[^+]+") do
        table.insert(names, Util.urlencode(name))
    end
    local spec = #names > 0 and table.concat(names, "+") or "popular"
    local ok_sort = { hot = true, new = true, top = true, rising = true }
    sort = ok_sort[sort] and sort or "hot"
    local path = "/r/" .. spec .. "/" .. sort
    local q = {}
    if sort == "top" then table.insert(q, "t=day") end
    if after then table.insert(q, "after=t3_" .. after) end
    if #q > 0 then path = path .. "?" .. table.concat(q, "&") end
    return path
end

--- Recherche de posts : partout (/search) ou dans un subreddit (restrict_sr).
function Redlib.searchPath(query, sub, sort, after)
    local ok_sort = { relevance = true, hot = true, top = true, new = true, comments = true }
    sort = ok_sort[sort] and sort or "relevance"
    local q = { "q=" .. Util.urlencode(query) }
    if sub and sub ~= "" then table.insert(q, "restrict_sr=on") end
    table.insert(q, "sort=" .. sort)
    table.insert(q, "t=all")
    if after then table.insert(q, "after=t3_" .. after) end
    local base = "/search"
    if sub and sub ~= "" then
        local names = {}
        for name in tostring(sub):gmatch("[^+]+") do table.insert(names, Util.urlencode(name)) end
        base = "/r/" .. table.concat(names, "+") .. "/search"
    end
    return base .. "?" .. table.concat(q, "&")
end

function Redlib.userPath(name, after)
    local path = "/user/" .. Util.urlencode(name) .. "?sort=new"
    if after then path = path .. "&after=t3_" .. after end
    return path
end

function Redlib.postPath(post)
    if post.subreddit and post.subreddit ~= "" then
        return "/r/" .. Util.urlencode(post.subreddit) .. "/comments/" .. Util.urlencode(post.id) .. "/"
    end
    return "/comments/" .. Util.urlencode(post.id) .. "/"
end

---------------------------------------------------------------- liste de posts

-- Ouverture de la balise qui contient la position pos
local function tagAround(c, pos)
    local s = c:sub(1, pos):find("<[^<]*$")
    if not s then return nil end
    return c:match("^<[^>]*>", s)
end

local function parsePostChunk(c, host)
    local tag = c:match("^<div[^>]*>")
    local id = tag and tag:match('id="([%w_]+)"')
    if not id then return nil end
    id = id:gsub("^t3_", "")
    local p = { id = id, source = "redlib", selftext = "" }

    p.subreddit = c:match('class="post_subreddit"[^>]-href="/r/([^"]+)"')
        or c:match('href="/r/([^"/]+)"[^>]-class="post_subreddit"')
    p.author = c:match('class="post_author[^"]*"[^>]-href="/u/([^"]+)"')
        or c:match('class="post_author[^"]*"[^>]-href="/user/([^"]+)"')
        or c:match('href="/user/([^"]+)"')
    p.created_utc = parseDate(c:match('class="created" title="([^"]*)"'))
    p.over_18 = c:find('class="nsfw"', 1, true) and true or nil
    -- texte retiré par les modérateurs ou supprimé par son auteur
    if c:find("<p>%s*%[removed%]%s*</p>") or c:find("<p>%s*%[deleted%]%s*</p>") then p.removed = true end
    p.score = num(c:match('class="post_score" title="([^"]*)"'))
    p.num_comments = num(c:match('class="post_comments" title="([^"]*)"'))

    -- titre : le lien qui pointe vers .../comments/<id>/
    local tpos = c:find('class="post_title"', 1, true)
    local title, permalink
    if tpos then
        local seg_end = c:find("</h2>", tpos, true) or #c
        local seg = c:sub(tpos, seg_end)
        permalink, title = seg:match('<a[^>]-href="([^"]*/comments/[^"]*)"[^>]*>(.-)</a>')
        local flair = seg:match('class="post_flair"[^>]*>(.-)</a>')
        if flair then p.flair = Html.unescape(Html.stripTags(flair)):gsub("^%s+", ""):gsub("%s+$", "") end
    end
    title = title and Html.unescape(Html.stripTags(title)):gsub("%s+", " ") or nil
    p.title = (title and title ~= "" and title) or _("(untitled)")
    permalink = permalink and Html.unescape(permalink) or nil

    -- média affiché dans la liste
    local ms = c:find('class="post_media_content"', 1, true)
    if ms then
        local seg = c:sub(ms, ms + 2500)
        if seg:find("<video", 1, true) then
            p.is_video = true
            p.media_url = Redlib.mapUrl(seg:match('poster="([^"]+)"'), host)
        else
            local src = seg:match('<img[^>]-src="([^"]+)"')
            if src then
                p.post_hint = "image"
                p.media_url = Redlib.mapUrl(src, host)
                local imgtag = seg:match('<img[^>]*>') or ""
                p.media_w = tonumber(imgtag:match('width="(%d+)"'))
                p.media_h = tonumber(imgtag:match('height="(%d+)"'))
                local href = seg:match('<a[^>]-href="([^"]+)"')
                p.url = Redlib.mapUrl(href, host) or p.media_url
            end
        end
    end

    -- vignette (lien externe ou galerie)
    -- (« no_thumbnail » : le post n'a pas de vignette, mais l'étiquette de type est là)
    local ts = c:find('class="post_thumbnail', 1, true)
    if ts then
        local seg = c:sub(ts, math.min(c:find("</a>", ts, true) or (ts + 900), ts + 1500))
        local open_tag = tagAround(c, ts + 5) or ""
        local href = open_tag:match('href="([^"]+)"') or seg:match('href="([^"]+)"')
        if not open_tag:find("no_thumbnail", 1, true) then
            p.thumb_url = Redlib.mapUrl(seg:match('<img[^>]-src="([^"]+)"'), host)
        end
        -- étiquette de type : image, gallery, video, gif, ou le nom de domaine d'un lien
        local label = seg:match("<span>([^<]*)</span>")
        if label == "gallery" then
            p.is_gallery = true
        elseif label == "video" or label == "gif" then
            p.is_video = true
        elseif label == "image" then
            p.post_hint = p.post_hint or "image"
        elseif href and href:match("^https?://") and not p.url then
            p.url = Html.unescape(href)
            p.post_hint = p.post_hint or "link"
        end
    end

    if not p.url and permalink then p.url = "https://www.reddit.com" .. permalink end
    if not p.subreddit and permalink then p.subreddit = permalink:match("^/r/([^/]+)/") end
    return p
end

--- Page de liste -> { posts = {...}, after = "<id>" } ou nil si rien de lisible.
function Redlib.parseListing(html, host)
    -- Les pages de subreddit ont <div id="posts">, mais pas les pages de
    -- recherche de Redlib : les posts y sont directement dans #column_one.
    local start = html:find('<div id="posts"', 1, true)
        or html:find('id="column_one"', 1, true)
    if not start then return nil end
    local body = html:sub(start)
    local starts, init = {}, 1
    while true do
        local s = body:find('<div class="post[ "]', init)
        if not s then break end
        table.insert(starts, s)
        init = s + 1
    end
    local posts = {}
    for k, s in ipairs(starts) do
        local e = starts[k + 1] and (starts[k + 1] - 1) or math.min(#body, s + 15000)
        local ok, p = pcall(parsePostChunk, body:sub(s, e), host)
        if ok and p then table.insert(posts, p) end
    end
    if #posts == 0 then return nil end
    local after
    for token in body:gmatch("after=(t3_[%w]+)") do after = token end
    if after then after = after:gsub("^t3_", "") end
    -- Certaines instances n'affichent pas le lien « page suivante » : une page pleine
    -- (25 posts) a pourtant une suite, qu'on demande à partir du dernier post.
    if not after and #posts >= 20 then
        local last = posts[#posts]
        if last and last.id and tostring(last.id):match("^[%w]+$") then after = tostring(last.id) end
    end
    return { posts = posts, after = after }
end

--- Page de résultats de recherche : comme une liste, mais "aucun résultat"
-- est une réponse valide (liste vide) et pas une page bloquée.
function Redlib.parseSearch(html, host)
    local res = Redlib.parseListing(html, host)
    if res then return res end
    -- Attention : le formulaire id="search_sort" est présent sur TOUTE page de
    -- recherche, même pleine de résultats. Seuls les messages de Redlib prouvent
    -- qu'il n'y a vraiment aucun post ; sinon la page est illisible (nil), et le
    -- plugin essaie un autre serveur puis l'archive.
    if html:find("No posts were found", 1, true)
        or html:find("All posts are hidden because they are NSFW", 1, true)
        or html:find("All content on this page has been filtered", 1, true) then
        return { posts = {} }
    end
    return nil
end

--- Chemin de la recherche de subreddits (même page que Red3D : type=sr_user).
function Redlib.subSearchPath(query)
    return "/search?q=" .. Util.urlencode(query) .. "&type=sr_user"
end

--- Page de résultats de subreddits -> { subs = { { display_name, subscribers,
-- public_description, icon_url }, ... } } ; liste vide valide si la page est
-- bien une page de recherche sans résultat ; nil si la page est illisible.
function Redlib.parseSubSearch(html, host)
    -- Chaque résultat est <a href="/r/nom/" class="search_subreddit"> : le href
    -- est AVANT la classe et finit par "/". On lit donc la balise ouvrante
    -- entière, puis le contenu jusqu'au résultat suivant.
    local tags, init = {}, 1
    while true do
        local s, e = html:find('<a%s[^>]-class="search_subreddit"[^>]*>', init)
        if not s then break end
        table.insert(tags, { s = s, e = e })
        init = e + 1
    end
    local subs, seen = {}, {}
    for k, t in ipairs(tags) do
        local tag = html:sub(t.s, t.e)
        local name = tag:match('href="/r/([^"/?]+)')
        -- le lien "More subreddit results" / "Back to post results" n'est pas un résultat
        if name and not tag:find('id="more_subreddits"', 1, true) and not seen[name:lower()] then
            seen[name:lower()] = true
            local stop = tags[k + 1] and (tags[k + 1].s - 1) or math.min(#html, t.e + 4000)
            local chunk = html:sub(t.e + 1, stop)
            local members = chunk:match('class="search_subreddit_members"[^>]-title="([^"]*)"')
            local desc = chunk:match('class="search_subreddit_description">(.-)</p>')
            local icon = chunk:match('<img[^>]-src="([^"]+)"')
            table.insert(subs, {
                display_name = name,
                subscribers = num(members),
                public_description = desc and Html.toText(desc) or "",
                icon_url = icon and Redlib.mapUrl(icon, host) or nil,
            })
        end
    end
    if #subs > 0 then return { subs = subs } end
    -- Aucun résultat valide : seulement si la page le dit (conteneur présent,
    -- sans autre lien que "retour") ; sinon page illisible -> nil.
    if #tags <= 1 and html:find('id="search_subreddits"', 1, true) then return { subs = {} } end
    return nil
end

---------------------------------------------------------------- page d'un post

local function parseComments(html, from, host)
    local events, i = {}, from
    while true do
        local s, e = html:find('<%a+[^>]-class="comment[ "][^>]*>', i)
        if not s then break end
        local cid = html:sub(s, e):match('id="([%w_]+)"')
        table.insert(events, { pos = s, kind = "c", id = cid and cid:gsub("^t1_", "") or nil })
        i = s + 1
    end
    if #events == 0 then return {} end
    i = from
    while true do
        local s = html:find("<blockquote", i, true)
        if not s then break end
        table.insert(events, { pos = s, kind = "+" })
        i = s + 1
    end
    i = from
    while true do
        local s = html:find("</blockquote>", i, true)
        if not s then break end
        table.insert(events, { pos = s, kind = "-" })
        i = s + 1
    end
    table.sort(events, function(a, b) return a.pos < b.pos end)

    local starts, depth = {}, 0
    for _i, ev in ipairs(events) do
        if ev.kind == "+" then
            depth = depth + 1
        elseif ev.kind == "-" then
            depth = math.max(0, depth - 1)
        else
            ev.depth = depth
            table.insert(starts, ev)
        end
    end

    local out = {}
    for k, ev in ipairs(starts) do
        if #out >= 50000 then break end
        local seg_end = starts[k + 1] and (starts[k + 1].pos - 1) or math.min(#html, ev.pos + 30000)
        local seg = html:sub(ev.pos, seg_end)
        local author = seg:match('class="comment_author[^"]*"[^>]-href="/user/([^"]+)"')
            or seg:match('class="comment_author[^"]*"[^>]-href="/u/([^"]+)"')
        local op = seg:find('class="comment_author[^"]* op"') ~= nil
        local score = num(seg:match('class="comment_score" title="([^"]*)"'))
        local body, images
        local bpos = seg:find('<div class="comment_body', 1, true)
        if bpos then
            local inner = Html.balanced(seg, bpos, "div")
            if inner then
                body = Html.toText(inner)
                -- images du commentaire (meme, capture…), 4 au plus ; emojis et icônes ignorés
                for tag in inner:gmatch("<img[^>]*>") do
                    local src = tag:match('src="([^"]+)"')
                    local wpx = tonumber(tag:match('width="(%d+)"'))
                    local u = src and Redlib.mapUrl(src, host)
                    if u and not (wpx and wpx < 48) and not tag:find("emoji", 1, true)
                        and not u:find("emoji", 1, true) and not u:find("/static/", 1, true) then
                        images = images or {}
                        local dup = false
                        for _j, x in ipairs(images) do if x == u then dup = true end end
                        if not dup and #images < 4 then table.insert(images, u) end
                    end
                end
            end
        end
        -- « More replies (N) » : Redlib n'affiche pas ces réponses ; on le signale
        local more = tonumber(seg:match('class="deeper_replies"[^>]*>[^<]-%((%d+)%)'))
        if more and more > 0 then
            body = (body or "") .. "\n\n↳"
                .. string.format(more == 1 and _(" %d more reply on Reddit") or _(" %d more replies on Reddit"), more)
        end
        if author or body then
            table.insert(out, {
                id = ev.id,
                author = author or "[deleted]",
                score = score,
                body = body or "",
                images = images,
                depth = ev.depth,
                op = op or nil,
            })
        end
    end
    return out
end

--- Page d'un post -> { selftext, images, comments } ou nil si ce n'est pas un post.
function Redlib.parsePostPage(html, host)
    local tpos = html:find('class="post_title"', 1, true)
    if not tpos then return nil end
    local detail = { comments = {} }

    local bs = html:find('<div class="post_body', tpos, true)
    if bs then
        -- on ne cherche le texte que DANS le bloc du post : un post sans texte
        -- (lien, image) a un bloc vide, et le premier .md rencontré serait alors
        -- celui du premier commentaire
        local block = Html.balanced(html, bs, "div")
        local md = block and block:find('<div class="md">', 1, true)
        if md then
            local inner = Html.balanced(block, md, "div")
            if inner then
                local text = Html.toText(inner)
                if text ~= "" then detail.selftext = text end
            end
        end
    end

    -- images du post (image unique ou galerie)
    local region_end = bs or html:find('class="post_score"', tpos, true) or (tpos + 6000)
    local region = html:sub(tpos, region_end)
    local images, seen = {}, {}
    for src in region:gmatch('<img[^>]-src="([^"]+)"') do
        local u = Redlib.mapUrl(src, host)
        if u and not seen[u] and not u:find("emoji", 1, true) and not u:find("/static/", 1, true) then
            seen[u] = true
            table.insert(images, u)
        end
    end
    if #images > 0 then detail.images = images end

    detail.comments = parseComments(html, bs or tpos, host)
    return detail
end

---------------------------------------------------------------- réseau

--- Essaie les serveurs un par un. `parse(html, host)` doit retourner la donnée
-- ou nil. Retourne donnée, host ; ou nil + texte d'erreurs.
---------------------------------------------------------------- pages préchargées

-- Une page (liste ou post) téléchargée à l'avance par une tâche de fond est
-- gardée quelques minutes sur le disque : l'ouvrir ne coûte plus aucun réseau.
-- Toujours revalidée par le parseur ; en cas de doute on retourne sur le réseau.
local PAGE_TTL = 600
local PAGE_KEEP = 60

local function pageDir()
    local base = DataStorage:getDataDir() .. "/cache"
    local dir = base .. "/reddit"
    if lfs.attributes(dir, "mode") ~= "directory" then lfs.mkdir(base); lfs.mkdir(dir) end
    dir = dir .. "/pages"
    if lfs.attributes(dir, "mode") ~= "directory" then lfs.mkdir(dir) end
    return dir
end

local function pageFile(path, opts)
    return pageDir() .. "/" .. Util.hash(path .. ((opts and opts.compact) and "|c" or "|f")) .. ".html"
end

--- html, host d'une page préchargée encore fraîche ; sinon nil.
local function pageCacheGet(path, opts)
    local ok, html, host = pcall(function()
        local file = pageFile(path, opts)
        local a = lfs.attributes(file)
        if not a or a.mode ~= "file" or os.time() - (a.modification or 0) > PAGE_TTL then return nil end
        local f = io.open(file, "rb")
        if not f then return nil end
        local data = f:read("*a")
        f:close()
        local nl = data and data:find("\n", 1, true)
        if not nl then return nil end
        return data:sub(nl + 1), data:sub(1, nl - 1)
    end)
    if ok and html and html ~= "" then return html, host end
    return nil
end

--- Nombre de pages préchargées gardées sur le disque.
function Redlib.pageStats()
    local n, bytes = 0, 0
    pcall(function()
        local dir = pageDir()
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." then
                local a = lfs.attributes(dir .. "/" .. name)
                if a and a.mode == "file" then n = n + 1; bytes = bytes + (a.size or 0) end
            end
        end
    end)
    return n, bytes
end

local function trimPages(dir)
    local files, now = {}, os.time()
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local p = dir .. "/" .. name
            local a = lfs.attributes(p)
            if a and a.mode == "file" then
                if now - (a.modification or 0) > PAGE_TTL then
                    os.remove(p)
                else
                    table.insert(files, { p = p, t = a.modification or 0 })
                end
            end
        end
    end
    if #files > PAGE_KEEP then
        table.sort(files, function(x, y) return x.t > y.t end)
        for i = PAGE_KEEP + 1, #files do os.remove(files[i].p) end
    end
end

-- Disposition « compact » de Redlib (réglage lu dans un cookie, rien à créer côté
-- serveur) : la liste donne la petite vignette de Reddit (~140 px) de chaque post,
-- au lieu de l'image d'origine (souvent plusieurs Mo). Les anciens Redlib qui ne
-- connaissent pas ce réglage l'ignorent : on retombe alors sur l'ancien comportement.
local COMPACT_HEADERS = { Cookie = "layout=compact" }

-- Serveurs qui ignorent le paramètre « page suivante » (ils renvoient la 1re page).
local no_paging = {}
Redlib.NO_PAGING = _("does not support the next page")

function Redlib.fetch(store, path, parse, kind, opts)
    -- page déjà préchargée : aucun réseau
    -- (sauf actualisation demandée : opts.fresh force un vrai téléchargement)
    local chtml, chost
    if not (opts and opts.fresh) then chtml, chost = pageCacheGet(path, opts) end
    if chtml then
        local okc, resc = pcall(parse, chtml, chost)
        if okc and resc and not (opts and opts.reject and opts.reject(resc)) then return resc, chost end
    end
    local forced = store:get("redlib_server", "")
    local hosts = {}
    if forced ~= "" then
        hosts = { forced }
    else
        local last = store:get("redlib_last", "")
        if last ~= "" then table.insert(hosts, last) end
        for _i, h in ipairs(Redlib.hosts(store)) do
            if h ~= last then table.insert(hosts, h) end
        end
    end
    local errs, tries, bad_page, skipped_paging = {}, 0, 0, false
    local now = os.time()
    local timeouts = (kind == "post") and { block = 6, total = 20 } or { block = 4, total = 8 }
    if opts and opts.compact then timeouts.headers = COMPACT_HEADERS end
    for _i, host in ipairs(hosts) do
        if tries >= Config.REDLIB_MAX_TRIES then break end
        -- un serveur qui vient d'échouer est ignoré (sauf s'il est imposé)
        if opts and opts.reject and no_paging[host] and forced == "" then
            skipped_paging = true                       -- déjà vu : ce serveur ne sait pas paginer
        elseif forced ~= "" or (host_until[host] or 0) <= now then
            tries = tries + 1
            local html, err = Net.getText("https://" .. host .. path, timeouts)
            local failure
            if html then
                local ok, res = pcall(parse, html, host)
                if ok and res and opts and opts.reject and opts.reject(res) then
                    bad_page = bad_page + 1
                    no_paging[host] = true
                    failure = Redlib.NO_PAGING
                elseif ok and res then
                    if store:get("redlib_last", "") ~= host then store:set("redlib_last", host) end
                    down_until[kind or "list"] = nil
                    host_until[host] = nil
                    return res, host
                else
                    failure = _("unreadable page (blocked?)")
                end
            else
                failure = tostring(err)
            end
            -- un serveur qui répond mais ne pagine pas n'est pas « en panne »
            if failure ~= Redlib.NO_PAGING then host_until[host] = now + Config.REDLIB_HOST_PAUSE end
            table.insert(errs, host .. " : " .. failure)
        end
    end
    if tries == 0 then
        table.insert(errs, skipped_paging and Redlib.NO_PAGING or _("all Redlib servers are paused"))
    end
    -- tous les essais ont échoué : on va chercher la liste à jour, puis on
    -- réessaie une fois (les serveurs en échec sont en pause, donc sautés)
    if forced == "" and #errs > 0 and bad_page < tries and not (opts and opts.retried)
        and os.time() - (tonumber(store:get("redlib_found_at", 0)) or 0) >= Config.REDLIB_LIST_DELAY then
        if Redlib.discover(store) then
            local again = {}
            for k, v in pairs(opts or {}) do again[k] = v end
            again.retried = true
            return Redlib.fetch(store, path, parse, kind, again)
        end
    end
    -- seulement des serveurs sans pagination : Redlib marche, on ne le met pas en pause
    if not ((bad_page > 0 and bad_page == tries) or (tries == 0 and skipped_paging)) then
        down_until[kind or "list"] = os.time() + Config.REDLIB_DOWN_SECONDS
    end
    return nil, table.concat(errs, " ; ")
end

--- Page /user/<nom> -> { icon = url | nil, missing = true | nil }, ou nil si la page
-- est illisible. `icon` : adresse directe de la photo de profil (hors Redlib).
function Redlib.parseUserIcon(html, host)
    local s = html:find('id="user_icon"', 1, true)
    if s then
        local win = html:sub(math.max(1, s - 300), s + 700)
        for tag in win:gmatch("<img[^>]*>") do
            if tag:find('id="user_icon"', 1, true) then
                local src = tag:match('src="([^"]+)"')
                if src then
                    src = Html.unescape(src)
                    -- avatars par défaut de Reddit, servis par Redlib sous /static/
                    local rest = src:match("^/static/(.+)$")
                    local url = rest and ("https://www.redditstatic.com/" .. rest) or Redlib.mapUrl(src, host)
                    return { icon = url }
                end
            end
        end
        return {}
    end
    if html:find('id="user"', 1, true) then return {} end        -- profil sans photo
    if html:find('id="error"', 1, true) then
        local low = html:lower()
        if low:find("suspend", 1, true) or low:find("banned", 1, true) or low:find("not found", 1, true)
            or low:find("doesn't exist", 1, true) or low:find("deleted", 1, true) then
            return { missing = true }                                -- compte supprimé / suspendu
        end
    end
    return nil
end

local function hostOrder(store)
    local forced = store:get("redlib_server", "")
    if forced ~= "" then return { forced } end
    local hosts, now, last = {}, os.time(), store:get("redlib_last", "")
    if last ~= "" and (host_until[last] or 0) <= now then table.insert(hosts, last) end
    for _i, h in ipairs(Redlib.hosts(store)) do
        if h ~= last and (host_until[h] or 0) <= now then table.insert(hosts, h) end
    end
    return hosts
end

--- Télécharge une page en arrière-plan (sous-processus) pour plus tard. Ne fait
-- rien si elle est déjà là. Seule une page que le parseur sait lire est gardée.
function Redlib.prefetch(store, path, parse, kind, opts)
    pcall(function()
        local file = pageFile(path, opts)
        local a = lfs.attributes(file)
        if a and a.mode == "file" and os.time() - (a.modification or 0) <= PAGE_TTL then return end
        trimPages(pageDir())
        local hosts = hostOrder(store)
        local timeouts = (kind == "post") and { block = 6, total = 20 } or { block = 4, total = 8 }
        if opts and opts.compact then timeouts.headers = COMPACT_HEADERS end
        Async.queue{
            key = "page:" .. file,
            fn = function()
                for i, host in ipairs(hosts) do
                    if i > 2 then break end
                    local html = Net.getText("https://" .. host .. path, timeouts)
                    if html then
                        local okp, res = pcall(parse, html, host)
                        if okp and res then
                            local tmp = file .. ".part"
                            local f = io.open(tmp, "wb")
                            if f then
                                f:write(host, "\n", html)
                                f:close()
                                os.rename(tmp, file)
                            end
                            return
                        end
                    end
                end
            end,
        }
    end)
end

--- Test d'un serveur (charge r/popular). Retourne ok, texte de résultat.
function Redlib.test(host)
    local t0 = socket.gettime()
    local html, err = Net.getText("https://" .. host .. "/r/popular", { block = 6, total = 12 })
    local ms = math.floor((socket.gettime() - t0) * 1000)
    if not html then return false, string.format("%s (%d ms)", tostring(err), ms) end
    local ok, res = pcall(Redlib.parseListing, html, host)
    if not ok or not res then
        return false, string.format(_("page without posts, probably blocked (%d ms)"), ms)
    end
    host_until[host] = nil
    return true, string.format(_("%d ms · %d posts"), ms, #res.posts)
end

return Redlib
