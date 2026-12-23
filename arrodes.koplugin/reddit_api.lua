-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Accès aux données. Deux sources, comme Red3D :
  1. Redlib (miroirs de Reddit) : contenu récent, lu dans des pages HTML
  2. Archive Arctic Shift : JSON, décalage de ~36-48 h, sert de secours

Réglage "data_source" : auto (Redlib puis archive), redlib, archive.

@module koplugin.reddit.api
]]

local Comments = require("reddit_comments")
local Config = require("reddit_config")
local Net = require("reddit_net")
local Redlib = require("reddit_redlib")
local Util = require("reddit_util")
local Saved = require("reddit_saved")
local _ = require("arrodes_gettext")

-- Partagé entre les instances du plugin (KOReader en recrée une à chaque
-- passage entre le gestionnaire de fichiers et un livre)
-- Fils d'accueil déjà chargés, par clé (onglet, tri…)
local home_cache = {}
-- Posts déjà ouverts : les rouvrir est instantané
local detail_cache, detail_order = {}, {}
-- Listes de subreddits déjà chargées (première page) : les rouvrir est instantané
local sub_cache = {}

local Api = {}
Api.__index = Api

--- Version allégée d'un post pour le cache disque (sans les aperçus volumineux).
local function hasPreview(p)
    local pv = type(p.preview) == "table" and type(p.preview.images) == "table" and p.preview.images[1]
    return type(pv) == "table" and (type(pv.source) == "table"
        or (type(pv.resolutions) == "table" and #pv.resolutions > 0))
end

local function slimPost(p)
    return {
        id = p.id, title = p.title, subreddit = p.subreddit, author = p.author, score = p.score,
        num_comments = p.num_comments, created_utc = p.created_utc, url = p.url,
        post_hint = p.post_hint, is_gallery = p.is_gallery, is_video = p.is_video, over_18 = p.over_18,
        selftext = type(p.selftext) == "string" and p.selftext:sub(1, 300) or nil,
        source = p.source, media_url = p.media_url, media_w = p.media_w, media_h = p.media_h,
        thumb_url = p.thumb_url, thumb_src = p.thumb_src, card_src = p.card_src, flair = p.flair,
        has_preview = (p.has_preview or hasPreview(p)) or nil,
        thumb_checked = p.thumb_checked,
    }
end

function Api.new(store)
    return setmetatable({ store = store }, Api)
end

function Api:mode()
    return self.store:get("data_source", "auto")
end

--- Faut-il essayer Redlib pour ce type de page ?
function Api:useRedlib(kind)
    local mode = self:mode()
    if mode == "archive" then return false end
    if mode == "auto" and Redlib.isDown(kind) then return false end
    return true
end

--- Post supprimé ou retiré (texte « [removed] » / « [deleted] », ou retiré par un modérateur) :
-- il n'y a plus rien à lire, on ne le montre pas.
local function isGone(p)
    if p.removed then return true end
    if type(p.removed_by_category) == "string" and p.removed_by_category ~= "" then return true end
    local st = type(p.selftext) == "string" and p.selftext:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if st == "[removed]" or st == "[deleted]" then return true end
    local t = type(p.title) == "string" and p.title or ""
    return t == "[removed]" or t == "[deleted]"
end

local function sortArchive(list, sort)
    if sort == "new" then
        table.sort(list, function(a, b) return (a.created_utc or 0) > (b.created_utc or 0) end)
    else
        table.sort(list, function(a, b) return (a.score or 0) > (b.score or 0) end)
    end
end

---------------------------------------------------------------- archive

--- Posts d'un subreddit depuis l'archive. Retourne une liste, ou nil + erreur.
-- Le champ link_flair_text est demandé à l'archive pour que le filtre par flair
-- fonctionne (sans lui, aucun post de l'archive n'a de flair : le filtre local ne
-- trouvait donc jamais rien). Si l'API le refuse (HTTP 400), on s'en passe.
local flair_field_ok = true

function Api:archivePosts(sub, limit, query, flair)
    local data, err
    for _try = 1, 2 do
        local fields = Config.POST_FIELDS .. (flair_field_ok and ",link_flair_text" or "")
        local url = string.format(
            "%s/api/posts/search?subreddit=%s&limit=%d&sort=desc&fields=%s",
            Config.BASE, Util.urlencode(sub), limit or 100, fields)
        if query then url = url .. "&query=" .. Util.urlencode(query) end
        if flair then url = url .. "&link_flair_text=" .. Util.urlencode(flair) end
        data, err = Net.getJSON(url, 8, (query or flair) and 14 or 30)
        if data or not flair_field_ok or not tostring(err):find("400", 1, true) then break end
        flair_field_ok = false
    end
    if not data then return nil, err end
    local hide_nsfw = self.store:get("hide_nsfw", true)
    local out = {}
    for _i, p in ipairs(data.data or {}) do
        if not (hide_nsfw and p.over_18) and not isGone(p) then
            p.subreddit = p.subreddit or sub
            if type(p.link_flair_text) == "string" and p.link_flair_text ~= "" then
                p.flair = p.flair or p.link_flair_text
            end
            table.insert(out, p)
        end
    end
    sortArchive(out, self.store:get("sort", "hot"))
    return out
end

--- Tous les commentaires depuis l'archive, en liste ordonnée avec profondeur.
-- 1) /api/comments/tree avec une limite très haute : tout l'arbre en une requête ;
-- 2) sinon recherche à plat paginée par date (100 par requête) jusqu'au bout.
function Api:fetchArchiveComments(post_id)
    local tree = Net.getJSON(string.format("%s/api/comments/tree?link_id=t3_%s&limit=25000",
        Config.BASE, Util.urlencode(post_id)), 15, 60)
    if tree then
        local list = Comments.fromTree(tree)
        if list then return list end
    end

    local all, seen, after, first_err = {}, {}, nil, nil
    for _page = 1, 60 do
        local url = string.format(
            "%s/api/comments/search?link_id=%s&limit=100&sort=asc&fields=id,parent_id,author,body,score,created_utc",
            Config.BASE, Util.urlencode(post_id))
        if after then url = url .. "&after=" .. tostring(after) end
        local data, err = Net.getJSON(url, 10, 25)
        if not data then
            first_err = err
            break
        end
        local rows = type(data.data) == "table" and data.data or {}
        local fresh, last = 0, nil
        for _i, c in ipairs(rows) do
            if c.id and not seen[c.id] then
                seen[c.id] = true
                table.insert(all, c)
                fresh = fresh + 1
            end
            last = c.created_utc or last
        end
        if #rows < 100 or fresh == 0 or not last then break end
        after = last
    end
    if #all == 0 and first_err then return nil, first_err end
    return Comments.fromArchive(all, post_id)
end

--- Post complet depuis l'archive (aperçus, galerie…), sans "fields".
function Api:fetchPostDoc(post_id)
    local url = string.format("%s/api/posts/ids?ids=%s", Config.BASE, Util.urlencode(post_id))
    local data, err = Net.getJSON(url)
    if not data then return nil, err end
    local doc = data.data and data.data[1]
    if type(doc) ~= "table" then return nil, _("Post not found in the archive") end
    return doc
end

--- Complète les posts de l'archive avec leurs aperçus (une seule requête pour
-- tout le lot) afin de pouvoir afficher des miniatures. Silencieux en cas d'échec.
-- Posts dont il faut chercher les vignettes (déjà vérifiés / Redlib / sauvegardés : ignorés)
local function thumbCandidates(posts)
    local ids, wanted = {}, {}
    for _i, p in ipairs(posts) do
        if p.source ~= "redlib" and not p.from_saved and not p.thumb_checked and p.id then
            table.insert(ids, p.id)
            table.insert(wanted, p)
        end
    end
    return ids, wanted
end

local function thumbUrl(ids)
    return string.format("%s/api/posts/ids?ids=%s", Config.BASE, table.concat(ids, ","))
end

-- Applique la réponse du serveur (data) aux posts demandés
local function applyThumbs(wanted, data)
    local Images = require("reddit_images")
    local by_id = {}
    if data and type(data.data) == "table" then
        for _i, doc in ipairs(data.data) do
            if type(doc) == "table" and doc.id then by_id[doc.id] = doc end
        end
    end
    for _i, p in ipairs(wanted) do
        p.thumb_checked = true
        local doc = by_id[p.id]
        if doc then
            p.preview = doc.preview
            if doc.is_gallery == true then p.is_gallery = true end
            if doc.is_video == true then p.is_video = true end
            p.thumb_src = Images.thumbSourceFromDoc(doc)
            -- image de carte (grande) et proportions, pour réserver la place
            local src, w, h = Images.cardSourceFromDoc(doc)
            p.card_src, p.media_w, p.media_h = src, w, h
        end
    end
end

--- Version bloquante (l'écran attend la réponse) : gardée pour les autres vues.
function Api:enrichThumbs(posts)
    local ids, wanted = thumbCandidates(posts)
    if #ids == 0 then return end
    applyThumbs(wanted, Net.getJSON(thumbUrl(ids), 6, 12))
end

--- Version en arrière-plan : la requête part dans un sous-processus qui écrit la
-- réponse dans un fichier ; l'interface reste libre pendant ce temps.
-- done() est toujours appelé (même en cas d'échec) ; cancel() si la tâche est
-- annulée avant de démarrer.
function Api:enrichThumbsAsync(posts, done, owner, cancel)
    local ids, wanted = thumbCandidates(posts)
    if #ids == 0 then return done() end
    local JSON = require("json")
    local Async = require("reddit_async")
    local url = thumbUrl(ids)
    local tmp = os.tmpname()
    Async.queue{
        owner = owner, cancel = function()
            os.remove(tmp)
            if cancel then cancel() end
        end,
        front = true,
        fn = function()
            local data = Net.getJSON(url, 6, 12)
            if data then
                local ok, txt = pcall(JSON.encode, data)
                if ok and txt then
                    local f = io.open(tmp, "wb")
                    if f then f:write(txt); f:close() end
                end
            end
        end,
        done = function()
            local data
            local f = io.open(tmp, "rb")
            if f then
                local txt = f:read("*a"); f:close()
                if txt and #txt > 0 then
                    local ok, d = pcall(JSON.decode, txt)
                    if ok and type(d) == "table" then data = d end
                end
            end
            os.remove(tmp)
            applyThumbs(wanted, data)
            done()
        end,
    }
end

--- Adresse de l'icône d'un subreddit (archive), mémorisée dans les réglages :
-- une requête la première fois seulement. Retourne l'URL ou nil.
function Api:subredditIcon(name)
    local Images = require("reddit_images")
    local key = tostring(name):lower()
    local cache = self.store:get("sub_icons", {})
    local hit = cache[key]
    if hit ~= nil then return hit or nil end      -- false = ce subreddit n'a pas d'icône
    local data = Net.getJSON(string.format("%s/api/subreddits/search?subreddit=%s&limit=1",
        Config.BASE, Util.urlencode(name)), 8, 15)
    if not data then return nil end                -- erreur réseau : on réessaiera plus tard
    local doc = type(data.data) == "table" and data.data[1] or nil
    local url = doc and Images.subIconFromDoc(doc) or nil
    cache[key] = url or false
    self.store:set("sub_icons", cache)
    return url
end

-- Photos de profil déjà trouvées (pseudo en minuscules -> adresse | false = aucune).
-- En mémoire seulement : écrire dans les réglages à chaque auteur coûterait un
-- accès disque chaque fois.
local user_icons, user_icon_count = {}, 0

--- Adresse de la photo de profil d'un auteur. Retourne  url | nil, définitif
-- (définitif = vrai si la réponse est sûre : pas la peine de réessayer).
-- Seul Redlib la connaît (page /user/<nom>?limit=1, légère) ; l'archive non.
-- On n'utilise pas Redlib.fetch : un compte supprimé répond 404, ce qui mettrait
-- le serveur « en pause » pour tout le reste du plugin.
function Api:userIcon(name)
    if self:mode() == "archive" then return nil, true end
    name = tostring(name or "")
    if name == "" or name == "?" or name:find("^%[") then return nil, true end
    local key = name:lower()
    local hit = user_icons[key]
    if hit ~= nil then return hit or nil, true end

    local hosts = {}
    local forced = self.store:get("redlib_server", "")
    if forced ~= "" then
        hosts = { forced }
    else
        local last = self.store:get("redlib_last", "")
        if last ~= "" then table.insert(hosts, last) end
        for _i, h in ipairs(Redlib.hosts(self.store)) do
            if h ~= last then table.insert(hosts, h) end
        end
    end
    local path = "/user/" .. Util.urlencode(name) .. "?limit=1"
    local tries = 0
    for _i, host in ipairs(hosts) do
        if tries >= 2 then break end
        tries = tries + 1
        local html, err = Net.getText("https://" .. host .. path, { block = 4, total = 9 })
        local res
        if html then
            local ok, r = pcall(Redlib.parseUserIcon, html, host)
            if ok then res = r end
        elseif tostring(err):find("404", 1, true) then
            res = { missing = true }
        end
        if res then
            if user_icon_count >= 600 then user_icons, user_icon_count = {}, 0 end
            user_icons[key] = res.icon or false
            user_icon_count = user_icon_count + 1
            return res.icon, true
        end
    end
    return nil, false          -- réseau ou serveur : on pourra réessayer plus tard
end

--- (sous-processus) Photo de profil d'un auteur -> <base>.img ou <base>.none.
-- Rien n'est écrit en cas d'erreur réseau : on pourra réessayer plus tard.
function Api:fetchAvatarInto(name, base)
    local Images = require("reddit_images")
    local url, known = self:userIcon(name)
    if url then
        Images.downloadInto(url, base .. ".img", 6, 15)
    elseif known then
        Images.markNone(base)
    end
end

--- Photo de profil d'un auteur, en arrière-plan : done(chemin | nil).
function Api:avatarState(name)
    local Images = require("reddit_images")
    return Images.iconState(Images.iconBase("usr", name))
end

function Api:avatarAsync(name, done, owner, cancel, front)
    local Images = require("reddit_images")
    local base = Images.iconBase("usr", name)
    Images.iconAsync(base, function() self:fetchAvatarInto(name, base) end, owner, done, cancel, front)
end

--- (sous-processus) Icône d'un subreddit -> <base>.img ou <base>.none.
-- Pas d'écriture dans les réglages ici : le sous-processus ne doit pas les toucher.
function Api:fetchSubIconInto(name, base)
    local Images = require("reddit_images")
    local data = Net.getJSON(string.format("%s/api/subreddits/search?subreddit=%s&limit=1",
        Config.BASE, Util.urlencode(name)), 8, 15)
    if not data then return end                    -- erreur réseau : réessai possible
    local doc = type(data.data) == "table" and data.data[1] or nil
    local url = doc and Images.subIconFromDoc(doc) or nil
    if not url then return Images.markNone(base) end
    Images.downloadInto(url, base .. ".img", 6, 15)
end

--- Icône d'un subreddit en arrière-plan : done(chemin | nil).
function Api:subIconAsync(name, done, owner, cancel)
    local Images = require("reddit_images")
    local base = Images.iconBase("sub", name)
    Images.iconAsync(base, function() self:fetchSubIconInto(name, base) end, owner, done, cancel)
end

function Api:searchSubs(prefix)
    local errs
    if self:useRedlib("list") then
        local res, host = Redlib.fetch(self.store, Redlib.subSearchPath(prefix), Redlib.parseSubSearch, "list")
        if res then return res.subs end
        errs = host
        if self:mode() == "redlib" then return nil, errs end
    end
    local list, err = self:searchSubsArchive(prefix)
    if not list then return nil, (errs and (errs .. " | ") or "") .. tostring(err) end
    return list
end

function Api:searchSubsArchive(prefix)
    local url = string.format("%s/api/subreddits/search?subreddit_prefix=%s&limit=25",
        Config.BASE, Util.urlencode(prefix))
    local data, err = Net.getJSON(url, 8, 15)
    if not data then return nil, err end
    return data.data or {}
end

---------------------------------------------------------------- Redlib

--- Liste via Redlib. subspec : "sub" ou "a+b+c". Retourne posts, meta ; ou nil + erreur.
-- `cards` : le fil en cartes veut les grandes images de Redlib ; toutes les autres
-- listes se contentent des vignettes (disposition « compact », bien plus légère).
function Api:redlibListing(subspec, after, cards, fresh, sort_override)
    local sort = sort_override or self.store:get("sort", "hot")
    local path = Redlib.listingPath(subspec, sort, after)
    local opts = { compact = not cards, fresh = fresh }
    if after then
        -- la page suivante ne doit pas contenir le post « after » : sinon le serveur
        -- a ignoré la demande et renvoyé la première page
        opts.reject = function(r)
            for _i, p in ipairs(r.posts) do
                if tostring(p.id) == tostring(after) then return true end
            end
            return false
        end
    end
    local res, host = Redlib.fetch(self.store, path, Redlib.parseListing, "list", opts)
    if not res then return nil, host end
    local hide = self.store:get("hide_nsfw", true)
    local posts = {}
    for _i, p in ipairs(res.posts) do
        if not (hide and p.over_18) and not isGone(p) then table.insert(posts, p) end
    end
    if res.after then pcall(self.prefetchListing, self, subspec, res.after, sort, cards) end
    return posts, { source = "Redlib (" .. host .. ")", after = res.after }
end

---------------------------------------------------------------- préchargement

-- Demandes silencieuses, en arrière-plan : elles ne servent qu'à rendre la suite
-- instantanée. Rien si Redlib n'est pas la source en cours.

--- Page suivante d'une liste de subreddit (mêmes paramètres que la page affichée).
function Api:prefetchListing(subspec, after, sort, cards)
    if not after or not self:useRedlib("list") or self.store:get("prefetch", "next") == "off" then return end
    local path = Redlib.listingPath(subspec, sort or self.store:get("sort", "hot"), after)
    Redlib.prefetch(self.store, path, Redlib.parseListing, "list", { compact = not cards })
end

--- Page suivante d'une recherche.
function Api:prefetchSearch(query, sub, after, sort, cards)
    if not after or not self:useRedlib("list") or self.store:get("prefetch", "next") == "off" then return end
    local path = Redlib.searchPath(query, sub, sort or self.store:get("search_sort", "relevance"), after)
    Redlib.prefetch(self.store, path, Redlib.parseSearch, "list", { compact = not cards })
end

--- Page d'un post (texte + premiers commentaires), pour l'ouvrir sans attendre.
function Api:prefetchPost(post)
    if not post or post.source ~= "redlib" or not self:useRedlib("post") then return end
    Redlib.prefetch(self.store, Redlib.postPath(post), Redlib.parsePostPage, "post")
end

---------------------------------------------------------------- recherche de posts

--- Recherche de posts. `sub` (optionnel) limite la recherche à un subreddit.
-- Redlib cherche partout ; l'archive ne sait chercher que dans un subreddit
-- (limite de l'API) : sans `sub`, elle cherche dans ceux du fil d'accueil.
-- Retourne posts, meta {source, after, failed} ; ou nil + erreur.
function Api:searchPosts(query, sub, after, flair, cards, sort_override, redlib_only)
    local errs
    if redlib_only and not self:useRedlib("list") then return nil, "redlib" end
    if flair then query = 'flair_name:"' .. flair .. '"' end
    if self:useRedlib("list") then
        local sort = sort_override or (flair and "new" or self.store:get("search_sort", "relevance"))
        if sort == "rising" then sort = "new" end
        local path = Redlib.searchPath(query, sub, sort, after)
        local res, host = Redlib.fetch(self.store, path, Redlib.parseSearch, "list", { compact = not cards })
        if res then
            local hide = self.store:get("hide_nsfw", true)
            local posts = {}
            for _i, p in ipairs(res.posts) do
                if not (hide and p.over_18) and not isGone(p) then table.insert(posts, p) end
            end
            if res.after then pcall(self.prefetchSearch, self, query, sub, res.after, sort, cards) end
            return posts, { source = "Redlib (" .. host .. ")", after = res.after }
        end
        errs = host
        if self:mode() == "redlib" or after or redlib_only then return nil, errs end
    elseif self:mode() == "auto" then
        errs = _("Redlib skipped (recently unavailable)")
    end

    local targets = {}
    if sub and sub ~= "" then
        targets = { sub }
    else
        for i, s in ipairs(self.store:homeSubs()) do
            if i > Config.HOME_ARCHIVE_SUBS then break end
            table.insert(targets, s)
        end
    end
    local all, failed, last_err, tried = {}, 0, nil, 0
    for _i, s in ipairs(targets) do
        -- trois échecs de suite : inutile d'attendre les subreddits suivants
        if failed >= 3 and #all == 0 then break end
        tried = tried + 1
        local list, err = self:archivePosts(s, flair and 50 or 25, (not flair) and query or nil, flair)
        if list then
            for _j, p in ipairs(list) do table.insert(all, p) end
        else
            failed = failed + 1
            last_err = err
        end
    end
    if failed == tried then
        return nil, (errs and (errs .. " | ") or "") .. tostring(last_err or _("No results"))
    end
    sortArchive(all, self.store:get("search_sort", "relevance") == "top" and "top" or "new")
    while #all > 100 do table.remove(all) end
    local where = (#targets == 1) and ("r/" .. targets[1]) or string.format(_("%d subreddits"), #targets)
    return all, { source = _("Archive") .. " · " .. where, failed = failed }
end

---------------------------------------------------------------- flairs (plusieurs méthodes)

local function normFlair(s)
    return (tostring(s or ""):lower():gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " "))
end

--- Posts d'un subreddit avec un flair donné. Essaie la recherche Redlib
-- (flair_name puis flair), puis, si elle ne donne rien, parcourt le subreddit page
-- par page en filtrant sur le flair. `after` : jeton de reprise (préfixe « scan: »).
function Api:flairListing(sub, flair, after, cards, sort)
    local want = normFlair(flair)
    local clean = tostring(flair):gsub('"', "")
    local function scan(token)
        local acc, tries, last_meta = {}, 0, nil
        while #acc < 8 and tries < 10 do
            tries = tries + 1
            local posts, meta = self:loadSub(sub, token, cards, sort)
            if not posts then
                if #acc > 0 then break end
                return nil, meta
            end
            last_meta = meta
            for _i, p in ipairs(posts) do
                local pf = normFlair(p.flair or p.link_flair_text)
                if pf ~= "" and (pf == want or pf:find(want, 1, true) or want:find(pf, 1, true)) then
                    table.insert(acc, p)
                end
            end
            token = meta.after
            if not token then break end
        end
        local meta = { source = ((last_meta and last_meta.source) or "") .. " · " .. _("flair"),
            after = token and ("scan:" .. token) or nil }
        return acc, meta
    end

    if after and tostring(after):sub(1, 5) == "scan:" then
        return scan(tostring(after):sub(6))
    end
    -- choix explicite de l'utilisateur : on lève la pause « Redlib indisponible »
    if not after and self:mode() ~= "archive" then Redlib.resetDown() end
    -- 1) recherche Redlib : flair_name:"X", puis flair:"X"
    if self:useRedlib("list") or after then
        for _i, key in ipairs({ "flair_name", "flair" }) do
            local posts, meta = self:searchPosts(key .. ':"' .. clean .. '"', sub, after, nil, cards, sort, true)
            if posts and #posts > 0 then return posts, meta end
            if after then break end
        end
    end
    if after then return {}, { source = "" } end
    -- 2) archive : champ link_flair_text
    if self:mode() ~= "redlib" then
        local list = self:archivePosts(sub, 50, nil, flair)
        if list and #list > 0 then return list, { source = _("Archive") .. " · " .. _("flair") } end
        -- la requête par flair expire souvent (HTTP 422 Timeout) : requête simple + filtre local
        local plain = self:archivePosts(sub, 100)
        if plain then
            local found = {}
            for _i, p in ipairs(plain) do
                local pf = normFlair(p.flair or p.link_flair_text)
                if pf ~= "" and (pf == want or pf:find(want, 1, true) or want:find(pf, 1, true)) then
                    table.insert(found, p)
                end
            end
            if #found > 0 then return found, { source = _("Archive") .. " · " .. _("flair") } end
        end
    end
    -- 3) parcours du subreddit avec filtre local
    return scan(nil)
end

---------------------------------------------------------------- profil d'un auteur

function Api:userPosts(name, after, cards)
    if self:useRedlib("list") then
        local res, host = Redlib.fetch(self.store, Redlib.userPath(name, after), Redlib.parseListing,
            "list", { compact = not cards })
        if res then
            local hide = self.store:get("hide_nsfw", true)
            local posts = {}
            for _i, p in ipairs(res.posts) do
                if not (hide and p.over_18) and not isGone(p) then table.insert(posts, p) end
            end
            if #posts > 0 then
                return posts, { source = "Redlib (" .. host .. ")", after = res.after }
            end
        end
        if after or self:mode() == "redlib" then return nil, host end
    end
    local url = string.format("%s/api/posts/search?author=%s&limit=50&sort=desc&fields=%s",
        Config.BASE, Util.urlencode(name), Config.POST_FIELDS)
    local data, err = Net.getJSON(url, 8, 20)
    if not data then return nil, err end
    local out = {}
    for _i, p in ipairs(data.data or {}) do table.insert(out, p) end
    return out, { source = _("Archive") }
end

---------------------------------------------------------------- liste d'un subreddit

--- Retourne posts, meta {source, after} ; ou nil + erreur.
function Api:fetchSub(sub, after, cards, sort, force)
    sort = sort or self.store:get("sort", "hot")
    local key = tostring(sub):lower() .. "|" .. sort .. "|" .. self:mode() .. "|"
        .. tostring(self.store:get("hide_nsfw", true)) .. "|" .. (cards and "c" or "l")
    local hit = sub_cache[key]
    if not after and not force and hit and os.time() - hit.time < Config.HOME_TTL then
        return hit.posts, hit.meta
    end
    local posts, meta = self:loadSub(sub, after, cards, sort, force)
    if posts and not after then
        sub_cache[key] = { time = os.time(), posts = posts, meta = meta }
        pcall(self.saveStale, self, key, posts, meta)
    elseif not posts and not after then
        -- toutes les sources ont échoué : on montre la dernière liste connue plutôt qu'une erreur
        local st = self:loadStale(key)
        if st then
            local mins = math.max(1, math.floor((os.time() - (st.time or 0)) / 60))
            local age = mins < 120 and (mins .. " min") or (math.floor(mins / 60) .. " h")
            return st.posts, { source = _("Offline copy") .. " · " .. string.format(_("%s ago"), age)
                .. " · " .. _("sources unreachable: refresh later"), stale = true }
        end
    end
    return posts, meta
end

-- Dernière liste réussie de chaque subreddit (12 au plus, 7 jours) : sert uniquement
-- quand Redlib ET l'archive échouent en même temps.
local STALE_MAX_AGE = 7 * 86400
local STALE_KEEP = 12

function Api:saveStale(key, posts, meta)
    local all = self.store:get("sub_stale", {})
    local slim = {}
    for i, p in ipairs(posts) do
        if i > 60 then break end
        slim[i] = slimPost(p)
    end
    all[key] = { time = os.time(), posts = slim, meta = { source = meta and meta.source } }
    local keys = {}
    for k in pairs(all) do table.insert(keys, k) end
    if #keys > STALE_KEEP then
        table.sort(keys, function(x, y) return (all[x].time or 0) > (all[y].time or 0) end)
        for i = STALE_KEEP + 1, #keys do all[keys[i]] = nil end
    end
    self.store:set("sub_stale", all)
end

function Api:loadStale(key)
    local c = self.store:get("sub_stale", {})[key]
    if c and c.posts and #c.posts > 0 and os.time() - (c.time or 0) < STALE_MAX_AGE then return c end
    return nil
end

function Api:loadSub(sub, after, cards, sort, fresh)
    local errs
    if self:useRedlib("list") then
        local posts, info = self:redlibListing(sub, after, cards, fresh, sort)
        if posts and #posts > 0 then return posts, info end
        errs = posts and _("no post to display") or info
        if self:mode() == "redlib" or after then return nil, errs end
    elseif self:mode() == "auto" then
        errs = _("Redlib skipped (recently unavailable)")
    end
    local posts, err
    if tostring(sub):find("+", 1, true) then
        posts, err = {}, "archive"
        local n = 0
        for part in tostring(sub):gmatch("[^+]+") do
            n = n + 1
            if n > 4 then break end
            local list = self:archivePosts(part, 40)
            for _i, p in ipairs(list or {}) do table.insert(posts, p) end
        end
        table.sort(posts, function(x, y) return (x.created_utc or 0) > (y.created_utc or 0) end)
        if #posts == 0 then posts = nil end
    else
        posts, err = self:archivePosts(sub, 100)
    end
    if not posts then
        return nil, (errs and (errs .. " | ") or "") .. tostring(err)
    end
    return posts, { source = _("Archive") }
end

---------------------------------------------------------------- fil d'accueil

--- Fil fusionnant plusieurs subreddits. Retourne posts, meta {source, after, failed}.
function Api:fetchHome(force, after, source, cards)
    local subs = self.store:homeSubs(source, source == "subs")
    if #subs == 0 then
        return {}, { source = _("My subscriptions"), empty = true }
    end
    local sort = self.store:get("sort", "hot")
    local mode = self:mode()
    local key = table.concat(subs, "+") .. "|" .. sort .. "|" .. mode .. "|"
        .. tostring(self.store:get("hide_nsfw", true)) .. "|" .. (cards and "cards" or "list")
    local hit = home_cache[key]
    if not force and not after and hit and os.time() - hit.time < Config.HOME_TTL then
        return hit.posts, hit.meta
    end
    -- fil de la session précédente : affichage immédiat (actualiser pour le renouveler)
    if not force and not after then
        local disk = self:loadFeedCache(key)
        if disk then
            local meta = { source = (disk.meta.source or "") .. " · " .. _("cached"), failed = disk.meta.failed,
                after = disk.meta.after, cached = true }
            home_cache[key] = { time = disk.time, posts = disk.posts, meta = meta }
            return disk.posts, meta
        end
    end

    local errs
    if self:useRedlib("list") then
        -- une seule requête : Redlib accepte r/a+b+c
        local posts, info = self:redlibListing(table.concat(subs, "+"), after, cards, force)
        if posts and #posts > 0 then
            if not after then
                home_cache[key] = { time = os.time(), posts = posts, meta = info }
                self:saveFeedCache(key, posts, info)
            end
            return posts, info
        end
        errs = posts and _("no post to display") or info
        if mode == "redlib" or after then return nil, errs end
    elseif mode == "auto" then
        errs = _("Redlib skipped (recently unavailable)")
    end

    -- archive : une requête par subreddit
    local all, failed, last_err = {}, 0, nil
    for i, s in ipairs(subs) do
        if i > Config.HOME_ARCHIVE_SUBS then break end
        local list, err = self:archivePosts(s, Config.HOME_PER_SUB)
        if list then
            for _j, p in ipairs(list) do table.insert(all, p) end
        else
            failed = failed + 1
            last_err = err
        end
    end
    if #all == 0 then
        return nil, (errs and (errs .. " | ") or "") .. tostring(last_err or _("No results"))
    end
    sortArchive(all, sort)
    while #all > 100 do table.remove(all) end
    local meta = { source = _("Archive"), failed = failed }
    home_cache[key] = { time = os.time(), posts = all, meta = meta }
    self:saveFeedCache(key, all, meta)
    return all, meta
end

--- Posts de l'archive pour le fil d'accueil (une seule fois, sans suite) : sert de
-- complément quand aucun serveur Redlib ne sait donner la page suivante.
function Api:fetchHomeArchive(source)
    local subs = self.store:homeSubs(source, source == "subs")
    local all, failed = {}, 0
    for i, s in ipairs(subs) do
        if i > Config.HOME_ARCHIVE_SUBS then break end
        local list = self:archivePosts(s, Config.HOME_PER_SUB)
        if list then
            for _j, p in ipairs(list) do table.insert(all, p) end
        else
            failed = failed + 1
        end
    end
    sortArchive(all, self.store:get("sort", "hot"))
    return all, { source = _("Archive"), failed = failed }
end

--- Mémorise le fil sur disque : à la prochaine ouverture il s'affiche tout de suite.
function Api:saveFeedCache(key, posts, meta)
    local cache = self.store:get("feed_cache", {})
    local slim = {}
    for i, p in ipairs(posts) do slim[i] = slimPost(p) end
    cache[key] = { time = os.time(), posts = slim,
        meta = { source = meta.source, failed = meta.failed, after = meta.after } }
    -- trois fils au plus (onglets et réglages différents) : on garde les plus récents
    local keys = {}
    for k in pairs(cache) do table.insert(keys, k) end
    if #keys > 3 then
        table.sort(keys, function(x, y) return (cache[x].time or 0) > (cache[y].time or 0) end)
        for i = 4, #keys do cache[keys[i]] = nil end
    end
    self.store:set("feed_cache", cache)
end

function Api:loadFeedCache(key)
    local c = self.store:get("feed_cache", {})[key]
    if c and c.posts and #c.posts > 0 and os.time() - (c.time or 0) < Config.HOME_DISK_TTL then return c end
    return nil
end

function Api:clearHomeCache()
    self.store:set("feed_cache", {})
    self.store:set("sub_stale", {})
    home_cache = {}
    sub_cache = {}
    detail_cache, detail_order = {}, {}
end

---------------------------------------------------------------- un post

--- Détail d'un post : { selftext, images, comments (ordonnés), source }.
-- Redlib d'abord ; si ses commentaires sont vides alors qu'il y en a, ou si
-- Redlib est indisponible, les commentaires viennent de l'archive.
function Api:fetchPostDetail(post)
    if post.from_saved then
        local d = Saved.load(post.id)
        if d then d.source = _("Saved (offline)"); return d end
    end
    local key = tostring(post.id) .. "|" .. self:mode()
    local hit = detail_cache[key]
    if hit and os.time() - hit.time < Config.DETAIL_TTL then return hit.detail end
    local detail, err = self:loadPostDetail(post)
    if detail then
        if not detail_cache[key] then
            table.insert(detail_order, key)
            while #detail_order > Config.DETAIL_KEEP do
                detail_cache[table.remove(detail_order, 1)] = nil
            end
        end
        detail_cache[key] = { time = os.time(), detail = detail }
    end
    return detail, err
end

--- Source de commentaires par tranches, depuis l'archive : chaque appel de la
-- fonction renvoyée charge le lot suivant (40 puis 100, du plus ancien au plus
-- récent) et retourne  liste_ordonnée, terminé  ou  nil, erreur  (on peut
-- réessayer : l'état n'avance qu'en cas de succès).
-- `seen` : ids déjà affichés (non répétés) ; `known` : id -> auteur, pour
-- annoncer « répond à … » quand le parent est dans un lot précédent.
function Api:archiveStream(post, seen, known)
    local after, first, finished = nil, true, false
    return function()
        if finished then return {}, true end
        local limit = first and Config.COMMENTS_FIRST or Config.COMMENTS_CHUNK
        local url = string.format(
            "%s/api/comments/search?link_id=%s&limit=%d&sort=asc&fields=id,parent_id,author,body,score,created_utc",
            Config.BASE, Util.urlencode(post.id), limit)
        if after then url = url .. "&after=" .. tostring(after) end
        local data, err = Net.getJSON(url, 10, 25)
        if not data then return nil, err end
        first = false
        local rows = type(data.data) == "table" and data.data or {}
        local fresh, last = {}, nil
        for _i, c in ipairs(rows) do
            if c.id then
                last = c.created_utc or last
                if not seen[c.id] then
                    seen[c.id] = true
                    table.insert(fresh, c)
                end
            end
        end
        if #rows < limit or not last then
            finished = true
        else
            -- jamais deux fois la même date (sinon boucle infinie)
            after = (last == after) and (last + 1) or last
        end
        local entries = Comments.fromArchive(fresh, post.id, known)
        for _i, e in ipairs(entries) do
            if e.id then known[e.id] = e.author end
        end
        return entries, finished
    end
end

--- Comme fetchPostDetail, mais pour un gros fil : retourne vite un premier lot de
-- commentaires et, dans `detail.more`, une fonction qui charge la suite lot par
-- lot (voir archiveStream). Un petit fil (ou déjà en cache) est chargé d'un coup.
function Api:fetchPostDetailStream(post)
    if post.from_saved then
        local d = Saved.load(post.id)
        if d then d.source = _("Saved (offline)"); d.more = nil; return d end
    end
    local mode = self:mode()
    local expected = tonumber(post.num_comments) or 0
    local key = tostring(post.id) .. "|" .. mode
    local hit = detail_cache[key]
    if (hit and os.time() - hit.time < Config.DETAIL_TTL) or expected <= Config.COMMENTS_STREAM_MIN then
        return self:fetchPostDetail(post)
    end

    local errs
    if self:useRedlib("post") then
        local res, host = Redlib.fetch(self.store, Redlib.postPath(post), Redlib.parsePostPage, "post")
        if res then
            res.source = "Redlib (" .. host .. ")"
            if mode == "auto" and expected > #res.comments * 1.25 + 10 then
                -- Redlib n'affiche qu'une partie du fil : la suite vient de l'archive
                local seen, known = {}, {}
                for _i, c in ipairs(res.comments) do
                    if c.id then seen[c.id] = true; known[c.id] = c.author end
                end
                res.more = self:archiveStream(post, seen, known)
                res.source = res.source .. " + " .. _("archive")
            end
            return res
        end
        errs = host
        if mode == "redlib" then return nil, errs end
    elseif mode == "auto" then
        errs = _("Redlib skipped (recently unavailable)")
    end

    -- archive seule : premier lot tout de suite, le reste en arrière-plan
    local more = self:archiveStream(post, {}, {})
    local first, done_or_err = more()
    if not first then
        return nil, (errs and (errs .. " | ") or "") .. tostring(done_or_err)
    end
    local detail = { comments = first, source = _("Archive") }
    if not done_or_err then detail.more = more end
    return detail
end

function Api:loadPostDetail(post)
    local mode = self:mode()
    local detail, errs
    if self:useRedlib("post") then
        local res, host = Redlib.fetch(self.store, Redlib.postPath(post), Redlib.parsePostPage, "post")
        if res then
            res.source = "Redlib (" .. host .. ")"
            local expected = tonumber(post.num_comments) or 0
            if #res.comments > 0 or expected == 0 or mode == "redlib" then
                -- Redlib n'affiche qu'une partie des gros fils : on complète avec l'archive
                if mode == "auto" and expected > #res.comments * 1.25 + 10 then
                    local full = self:fetchArchiveComments(post.id)
                    if full and #full > #res.comments then
                        res.comments = full
                        res.source = res.source .. " + " .. _("archive")
                    end
                end
                return res
            end
            detail = res
        else
            errs = host
            if mode == "redlib" then return nil, errs end
        end
    elseif mode == "auto" then
        errs = _("Redlib skipped (recently unavailable)")
    end

    local list, err = self:fetchArchiveComments(post.id)
    if not list then
        if detail then return detail end
        return nil, (errs and (errs .. " | ") or "") .. tostring(err)
    end
    local out = detail or {}
    out.comments = list
    out.source = detail and (detail.source .. " + " .. _("archive")) or _("Archive")
    return out
end

return Api
