-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Écrans du plugin : accueil, fil, posts, commentaires, images, réglages,
état des serveurs Redlib.

@module koplugin.reddit.views
]]

local Device = require("device")
local Power = require("reddit_power")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local Comments = require("reddit_comments")
local Async = require("reddit_async")
local Config = require("reddit_config")
local Gzip = require("reddit_gzip")
local Net = require("reddit_net")
local Images = require("reddit_images")
local Saved = require("reddit_saved")
local Article = require("reddit_article")
local Redlib = require("reddit_redlib")
local FeedView = require("reddit_feedview")
local PostView = require("reddit_postview")
local ThumbList = require("reddit_thumblist")
local Style = require("reddit_style")
local Translate = require("reddit_translate")
local UI = require("reddit_ui")
local Util = require("reddit_util")
local _ = require("arrodes_gettext")
local Screen = Device.screen

local Views = {}
Views.__index = Views

function Views.new(plugin)
    return setmetatable({
        plugin = plugin,
        store = plugin.store,
        api = plugin.api,
    }, Views)
end

-- Repère affiché devant le titre d'un post dans les listes
local MARKS = { image = "[img] ", video = "[vid] " }

---------------------------------------------------------------- images

function Views:imageTitle(post)
    return Util.cleanText(post.title):sub(1, 60)
end

function Views:showImageUrl(post, url)
    Images.show(url, self:imageTitle(post), self.store:get("image_quality", "screen"))
end

--- Adresse de l'image d'un post (selon la qualité choisie). Peut faire une requête
-- (aperçus de l'archive). Retourne l'URL ou nil.
-- Un lien ou une vidéo n'a, côté Redlib, qu'une petite vignette : on préfère
-- alors les aperçus de l'archive (plus grands, donc nets) et on garde la
-- vignette en dernier recours.
function Views:singleImageUrl(post, quality)
    local kind = Images.classify(post)
    local original = Images.directUrl(post)
    local known = post.media_url or (post.detail_images and post.detail_images[1])

    if kind == "preview" or kind == "video" then
        local doc = self.api:fetchPostDoc(post.id)
        if doc then
            local u = Images.pick(Images.candidatesOf(doc), quality)
            if u then return u end
        end
        return known or post.thumb_url
    end

    -- vraie image fournie par Redlib
    if known and (post.source == "redlib" or post.detail_images) then
        if quality == "original" then return original or known end
        return known
    end
    if quality == "original" and original then return original end
    -- posts de l'archive : les aperçus sont dans le post complet
    local doc = self.api:fetchPostDoc(post.id)
    if doc then
        local u = Images.pick(Images.candidatesOf(doc), quality)
        if u then return u end
    end
    return original or known or post.thumb_url
end

function Views:showPostImage(post, auto)
    local quality = self.store:get("image_quality", "screen")
    Power.runWhenOnline(function()
        local url = UI.withLoading(_("Loading image…"), function()
            return self:singleImageUrl(post, quality)
        end)
        if not url then return UI.showError(_("No image available for this post.")) end
        self:showImageUrl(post, url)
    end)
end

--- Blocs d'images à intégrer dans le post (une image, résolue à la demande ;
-- le fichier est téléchargé ensuite en arrière-plan par la vue).
function Views:mediaBlocks(post, detail)
    local kind = Images.classify(post)
    local quality = self.store:get("image_quality", "screen")
    local out = {}
    if kind == "image" or kind == "preview" or kind == "video" then
        table.insert(out, { kind = "image", resolve = function() return self:singleImageUrl(post, quality) end })
    end
    return out
end

---------------------------------------------------------------- posts

--- Ouvre un post. La vue s'ouvre tout de suite avec ce qu'on sait déjà (titre,
-- auteur, image connue) ; le texte, les commentaires et la galerie arrivent
-- ensuite en arrière-plan. Repli : lecture bloquante en texte simple.
--- Posts déjà ouverts (grisés dans le fil).
function Views:isRead(id)
    if not id then return false end
    if not self.read_set then
        self.read_set = {}
        for _i, rid in ipairs(self.store:get("read_ids", {})) do self.read_set[rid] = true end
    end
    return self.read_set[id] == true
end

function Views:markRead(post)
    local id = post and post.id
    if not id or self:isRead(id) then return end
    self.read_set[id] = true
    local ids = self.store:get("read_ids", {})
    table.insert(ids, id)
    while #ids > 1500 do
        self.read_set[table.remove(ids, 1)] = nil
    end
    self.store:set("read_ids", ids)
end

--- Garder / retirer un post (lisible ensuite sans connexion).
function Views:toggleSaved(post)
    if Saved.isSaved(self.store, post.id) then
        Saved.remove(self.store, post.id)
        return UI.showError(_("Removed from saved posts."))
    end
    Power.runWhenOnline(function()
        local d, err = UI.withLoading(_("Saving post…"), function()
            return self.api:fetchPostDetail(post)
        end)
        if not d then return UI.showError(_("Could not save this post: ") .. tostring(err)) end
        local ok, serr = Saved.add(self.store, post, d)
        if not ok then return UI.showError(_("Could not save this post: ") .. tostring(serr)) end
        UI.showError(_("Post saved: readable offline."))
    end)
end

--- Texte d'un article derrière le lien d'un post, sans pub ni mise en page web.
function Views:readArticle(post)
    if not Article.isExternal(post) then return UI.showError(_("This post has no link to an article.")) end
    self.article_cache = self.article_cache or {}
    local function show(res)
        local head = (res.site and (res.site .. " · ") or "") .. Article.domain(post)
        UIManager:show(TextViewer:new{
            title = Util.truncate(res.title or Util.cleanText(post.title), 60),
            text = head .. "\n" .. res.url .. "\n\n────────────\n\n" .. res.text,
            width = Screen:getWidth(),
            height = Screen:getHeight(),
        })
    end
    local cached = self.article_cache[post.url]
    if cached then return show(cached) end
    Power.runWhenOnline(function()
        local res, err = UI.withLoading(_("Loading article…"), function()
            return Article.fetch(post.url)
        end)
        if not res then return UI.showError(_("Unreadable article: ") .. tostring(err)) end
        self.article_cache[post.url] = res
        show(res)
    end)
end

--- Adresses d'un post et de son image : pour diagnostiquer une image qui ne s'affiche pas.
function Views:showPostLinks(post, card)
    if not post then return end
    local id = post.id and tostring(post.id) or nil
    local host = self.store:get("redlib_last", "")
    local lines = { Util.cleanText(post.title or "?"), "" }
    local function add(label, value)
        if value and tostring(value) ~= "" then
            table.insert(lines, label .. " :")
            table.insert(lines, tostring(value))
            table.insert(lines, "")
        end
    end
    add(_("Post on Reddit"), id and ("https://www.reddit.com/comments/" .. id))
    if post.permalink then add(_("Full address"), "https://www.reddit.com" .. tostring(post.permalink)) end
    add(_("Post on Redlib"), (id and host ~= "") and ("https://" .. host .. "/comments/" .. id))
    add(_("Post link"), post.url)
    add(_("Feed image"), (card and (card.media_src or card.media_path)) or post.card_src or post.media_url)
    add(_("Thumbnail"), post.thumb_url)
    add(_("Data origin"), post.source)
    if card then
        add(_("Image status"), card.media_failed and _("loading failed")
            or (card.media_path and _("loaded") or _("not loaded yet")))
    end
    UIManager:show(TextViewer:new{
        title = _("Post addresses"),
        text = table.concat(lines, "\n"),
        width = Screen:getWidth(),
        height = Screen:getHeight(),
    })
end

function Views:postMenu(post)
    local saved = Saved.isSaved(self.store, post.id)
    local items = {
        { text = saved and _("Remove from saved posts") or _("Save for later"),
          callback = function() self:toggleSaved(post) end },
        { text = _("Profile of u/") .. tostring(post.author or "?"),
          callback = function() self:openUser(post.author) end },
        { text = _("Post addresses (diagnostics)"), callback = function() self:showPostLinks(post) end },
    }
    if Article.isExternal(post) then
        table.insert(items, 1, { text = _("Read the linked article (") .. Article.domain(post) .. ")",
            callback = function() self:readArticle(post) end })
    end
    UI.showMenu(Util.truncate(Util.cleanText(post.title), 60), items)
end

--- Écran de posts avec la mise en page de l'accueil (cartes). cfg :
--   title, fetch(after, force) -> posts, meta ; empty (texte si vide) ;
--   menu(view) -> liste d'entrées pour l'engrenage (facultatif) ; on_search ; on_filter.
function Views:openPostFeed(cfg)
    local state = { after = nil }
    local view
    local loader = self:feedLoader()
    loader.loading_text = cfg.loading_text
    loader.feed = function(_tab, force)
        local posts, meta = cfg.fetch(nil, force)
        if not posts then return nil, meta end
        state.after = type(meta) == "table" and meta.after or nil
        local note = (#posts == 0) and (cfg.empty or _("No posts to display.")) or nil
        return self:feedCards(posts), type(meta) == "table" and meta.source or "", state.after ~= nil, note
    end
    loader.more = function()
        local posts, meta = cfg.fetch(state.after)
        if not posts then return nil, meta end
        state.after = type(meta) == "table" and meta.after or nil
        return self:feedCards(posts), state.after ~= nil
    end
    local function settingsMenu()
        local m
        local items = {}
        if cfg.menu then
            for _i, it in ipairs(cfg.menu(view) or {}) do
                local cb = it.callback
                it.callback = function() UIManager:close(m); if cb then cb() end end
                table.insert(items, it)
            end
        end
        table.insert(items, { text = _("Settings"), callback = function() UIManager:close(m); self:showSettings() end })
        table.insert(items, { text = _("Close this screen"), callback = function() UIManager:close(m); UIManager:close(view) end })
        m = UI.showMenu(cfg.title, items)
    end
    view = FeedView:new{
        tab = "list",
        title = cfg.title,
        loader = loader,
        hold = cfg.online,
        on_open = function(card) self:showPost(card.post) end,
        on_sub = function(card) if card.sub then self:openSub(card.sub) end end,
        on_search = cfg.on_search or function() self:askSearch() end,
        on_filter = cfg.on_filter,
        on_settings = settingsMenu,
        on_card_menu = function(card) self:cardMenu(card) end,
    }
    UIManager:show(view)
    if cfg.online then
        -- l'écran de chargement d'abord, le réseau (Wi-Fi compris) ensuite
        UIManager:setDirty(view, "full")
        UIManager:forceRePaint()
        Power.runWhenOnline(function()
            if not view.closed then view:startLoading() end
        end)
    end
    return view
end

function Views:showSaved()
    if #Saved.index(self.store) == 0 then
        return UI.showError(_("No saved posts. Long-press a post → “Save for later”."))
    end
    self:openPostFeed{
        title = _("Saved posts"),
        empty = _("No saved posts."),
        fetch = function() return Saved.list(self.store), { source = _("offline") } end,
    }
end

function Views:showPost(post)
    self:markRead(post)
    if self.store:get("avatars", true) then
        local ok, perr = pcall(function() self:showPostView(post) end)
        if ok then return end
        require("logger").warn("Reddit : vue avec avatars impossible, texte simple :", perr)
    end
    self:showPostClassic(post)
end

--- Lecture en texte simple (TextViewer) : attend le chargement complet.
function Views:showPostClassic(post)
    Power.runWhenOnline(function()
        local detail, err = UI.withLoading(_("Loading post and comments…"), function()
            return self.api:fetchPostDetail(post)
        end)
        local selftext, comments_text
        if detail then
            post.detail_images = detail.images
            selftext = detail.selftext or Util.cleanText(post.selftext)
            comments_text = string.format(_("Comments (%d) · %s"), #detail.comments, detail.source or "")
                .. "\n\n" .. Comments.render(detail.comments)
        else
            selftext = Util.cleanText(post.selftext)
            comments_text = _("Comments unavailable: ") .. tostring(err)
                .. "\n" .. _("(close the post and reopen it to retry)")
        end
        self:displayPost(post, selftext, comments_text)
        -- l'image s'ouvre par-dessus le texte
        if self.store:get("images", true) and self.store:get("auto_images", true) then
            local kind = Images.classify(post)
            if kind == "image" then
                self:showPostImage(post, true)
            end
        end
    end)
end

--- Bloc d'un commentaire (avatar, infos, texte).
local function commentBlock(c)
    local score = "↑" .. tostring(c.score or 0)
    local parts = { { text = c.author or "?", bold = true } }
    if c.op then table.insert(parts, { text = "OP" }) end
    if c.reply_to then table.insert(parts, { text = string.format(_("replying to %s"), c.reply_to) }) end
    table.insert(parts, { text = score })
    if c.created_utc then table.insert(parts, { text = Util.dateOf(c.created_utc) }) end
    return {
        kind = "comment",
        avatar_name = c.author or "?",
        parts = parts,
        meta = (c.author or "?") .. (c.op and " [OP]" or "")
            .. (c.reply_to and (" → " .. c.reply_to) or "") .. " · " .. score,
        body = c.body,
        depth = c.depth or 0,
    }
end

--- Un commentaire suivi de ses images (si les images sont activées).
local function commentBlocks(c, with_images)
    local out = { commentBlock(c) }
    if with_images and c.images then
        for _i, u in ipairs(c.images) do
            table.insert(out, { kind = "image", url = u, comment_image = true, depth = c.depth or 0 })
        end
    end
    return out
end

--- Texte du bandeau : « Commentaires (87) », ou « (40 sur 2 345…) » pendant le chargement.
local function sectionText(loaded_count, expected, done)
    if done then return string.format(_("Comments (%d)"), loaded_count) end
    return string.format(_("Comments (%d of %d…)"), loaded_count, math.max(expected, loaded_count))
end

--- Vue du post (instantanée) : en-tête avec l'icône du subreddit, image connue,
-- texte déjà connu, puis une ligne « Chargement… » remplacée par le reste.
function Views:showPostView(post)
    local run = post.from_saved and function(f) f() end or function(f) Power.runWhenOnline(f) end
    run(function()
        local images_on = self.store:get("images", true)
        local inline_on = images_on and self.store:get("auto_images", true)
        local kind = Images.classify(post)
        local loaded = {}
        local upfront = Util.chunkText(Util.cleanText(post.selftext), Config.TEXT_CHUNK)

        local blocks = { {
            kind = "header",
            avatar_name = post.subreddit or "?",
            parts = {
                { text = "r/" .. (post.subreddit or "?"), bold = true },
                { text = "u/" .. (post.author or "?") },
                { text = "↑" .. tostring(post.score or 0) },
                { text = tostring(post.num_comments or 0) .. " " .. _("com.") },
                { text = Util.dateOf(post.created_utc) },
            },
            title = Util.cleanText(post.title),
            depth = 0,
        } }
        -- image, aperçu de lien ou affiche de vidéo : juste sous le titre, avant le texte
        if inline_on and (kind == "image" or kind == "preview" or kind == "video") then
            for _i, mb in ipairs(self:mediaBlocks(post)) do table.insert(blocks, mb) end
        end
        for _i, chunk in ipairs(upfront) do table.insert(blocks, { kind = "text", body = chunk }) end
        table.insert(blocks, { kind = "section", text = _("Loading comments…"), pending = true })

        local loader = {
            -- texte, galerie et premier lot de commentaires : chargés après l'ouverture
            detail = function()
                local d, err = self.api:fetchPostDetailStream(post)
                if not d then return nil, err end
                loaded.detail = d
                post.detail_images = d.images
                local out = {}
                if #upfront == 0 then
                    local text = d.selftext or Util.cleanText(post.selftext)
                    for _i, chunk in ipairs(Util.chunkText(text, Config.TEXT_CHUNK)) do
                        table.insert(out, { kind = "text", body = chunk })
                    end
                end
                local expected = tonumber(post.num_comments) or 0
                local sec = { kind = "section", text = sectionText(#d.comments, expected, d.more == nil) }
                loaded.sec, loaded.expected = sec, expected
                table.insert(out, sec)
                for _i, c in ipairs(d.comments) do
                    for _j, b in ipairs(commentBlocks(c, images_on)) do table.insert(out, b) end
                end
                return out, d.source, d.more ~= nil
            end,
            -- lots suivants, en arrière-plan : ils s'ajoutent à la fin
            more = function()
                local d = loaded.detail
                if not d or not d.more then return {}, true end
                local entries, done = d.more()          -- en cas d'échec : nil, message
                if not entries then return nil, done end
                local out = {}
                for _i, c in ipairs(entries) do
                    table.insert(d.comments, c)
                    for _j, b in ipairs(commentBlocks(c, images_on)) do table.insert(out, b) end
                end
                if done then d.more = nil end
                loaded.sec.text = sectionText(#d.comments, loaded.expected, done)
                return out, done
            end,
        }
        -- bouton « Traduire » : Google Traduction, puis MyMemory en secours
        loader.translate = function(texts)
            local results = Translate.run(texts, self.store:get("translate_to", _.defaultTarget()))
            return results
        end
        if images_on then
            if post.subreddit and post.subreddit ~= "" then
                loader.icon_async = function(done, owner)
                    self.api:subIconAsync(post.subreddit, done, owner)
                end
            end
            -- vraies photos de profil des auteurs de commentaires (sinon : initiale)
            loader.avatar_state = function(name) return self.api:avatarState(name) end
            loader.avatar_fetch = function(name, done, owner, cancel, front)
                self.api:avatarAsync(name, done, owner, cancel, front)
            end
            loader.image = function(b)
                b.url = b.url or b.resolve()
                if not b.url then return nil end
                local path = Images.fetchFile(b.url)
                if not path then return nil end
                local w, h = Images.dimensions(path)
                -- l'image voisine arrive en arrière-plan : le passage suivant sera rapide
                if b.urls then
                    local nx = b.urls[(b.idx or 1) + 1]
                    if nx then pcall(Images.fileAsync, nx, nil, function() end) end
                end
                return path, w, h
            end
        end

        UIManager:show(PostView:new{
            title = "r/" .. (post.subreddit or "?"),
            subtitle = _("Loading…"),
            blocks = blocks,
            loader = loader,
            has_image = images_on and kind ~= nil,
            on_title_hold = function() self:postMenu(post) end,
            on_image = function() self:showPostImage(post) end,
            on_block = function(b, translated)
                if b.kind == "image" then
                    if b.comment_image then
                        if b.url then self:showImageUrl(post, b.url) end   -- image d'un commentaire
                    elseif b.urls then
                        -- galerie : seulement l'image affichée (on change d'image avec les boutons ‹ ›)
                        local u = b.url or b.urls[b.idx or 1]
                        if u then self:showImageUrl(post, u) end
                    elseif b.url then
                        self:showImageUrl(post, b.url)
                    end
                elseif b.kind == "header" or b.kind == "text" then
                    -- lecture complète : texte du post et tous les commentaires
                    local d = loaded.detail
                    local selftext = (d and d.selftext) or Util.cleanText(post.selftext)
                    local ctext = d and (string.format(_("Comments (%d) · %s"), #d.comments, d.source or "")
                        .. "\n\n" .. Comments.render(d.comments)) or _("Comments are loading…")
                    self:displayPost(post, selftext, ctext)
                else
                    UIManager:show(TextViewer:new{
                        title = (b.meta or ""):sub(1, 60),
                        text = (b.meta or "") .. "\n\n" .. ((translated and b.tr and b.tr.body) or b.body or ""),
                        width = Screen:getWidth(),
                        height = Screen:getHeight(),
                    })
                end
            end,
        })
    end)
end

function Views:displayPost(post, selftext, comments_text)
    local kind = Images.classify(post)
    local head = string.format("r/%s\n%s\n\nu/%s · ↑%s · %s · %s\n%s\n\n",
        post.subreddit or "?", Util.cleanText(post.title), post.author or "?", tostring(post.score or 0),
        string.format(_("%s comments"), tostring(post.num_comments or 0)), Util.dateOf(post.created_utc), post.url or "")
    if kind == "video" then
        head = head .. _("[Video: cannot be played here, preview only]") .. "\n\n"
    end

    local row = {}
    if self.store:get("images", true) and kind then
        local label = _("Image")
        if kind == "video" then label = _("Video preview")
        elseif kind == "preview" then label = _("Link preview") end
        table.insert(row, { text = label, callback = function() self:showPostImage(post) end })
    end

    UIManager:show(TextViewer:new{
        title = Util.cleanText(post.title):sub(1, 60),
        text = head .. selftext .. "\n\n────────────\n" .. comments_text,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        buttons_table = #row > 0 and { row } or nil,
    })
end

--- Texte d'un post dans une liste : titre, et infos (subreddit en gras, reste en gris).
function Views:postLine(p, with_sub)
    local parts = {}
    if with_sub and p.subreddit then table.insert(parts, { text = "r/" .. p.subreddit, bold = true }) end
    table.insert(parts, { text = "↑" .. tostring(p.score or 0) })
    table.insert(parts, { text = tostring(p.num_comments or 0) .. " " .. _("com.") })
    if p.created_utc then table.insert(parts, { text = Util.dateOf(p.created_utc) }) end
    return (MARKS[Images.classify(p)] or "") .. Util.cleanText(p.title), parts
end

--- Liste en cartes avec une miniature à gauche de chaque post (comme Red3D).
function Views:showThumbList(title, posts, with_sub, next_cb, subtitle, top)
    local items = {}
    if top then
        table.insert(items, { plain = top.text, no_icon = true, callback = top.callback })
    end
    for _i, p in ipairs(posts) do
        table.insert(items, { post = p, callback = function() self:showPost(p) end,
            hold_callback = p.from_saved and function() self:toggleSaved(p) end or nil })
    end
    if next_cb then
        table.insert(items, { plain = _("Next page →"), no_icon = true, callback = next_cb })
    end
    local loader
    if self.store:get("images", true) then
        loader = {
            enrich = function(batch) self.api:enrichThumbs(batch) end,
            -- téléchargement en arrière-plan : done(chemin | nil)
            start = function(item, done, owner, cancel)
                local src = item.post and Images.thumbSource(item.post)
                if not src then return done(nil) end
                Images.thumbAsync(src, owner, done, cancel)
            end,
        }
    end
    UIManager:show(ThumbList:new{
        title = title,
        subtitle = subtitle,
        items = items,
        format = function(item)
            if item.post then return self:postLine(item.post, with_sub) end
            return item.plain, ""
        end,
        loader = loader,
    })
end

function Views:showPostList(title, posts, with_sub, next_cb, subtitle, top)
    posts = self:filterPosts(posts)
    if self.store:get("thumbs", true) then
        local ok, err = pcall(function() self:showThumbList(title, posts, with_sub, next_cb, subtitle, top) end)
        if ok then return end
        require("logger").warn("Reddit : liste avec miniatures impossible, menu classique :", err)
    end
    local items = {}
    if top then table.insert(items, { text = top.text, callback = top.callback }) end
    for _i, p in ipairs(posts) do
        local meta = string.format("↑%s · %s " .. _("com."), tostring(p.score or 0), tostring(p.num_comments or 0))
        if with_sub and p.subreddit then meta = "r/" .. p.subreddit .. " · " .. meta end
        table.insert(items, {
            text = (MARKS[Images.classify(p)] or "") .. Util.cleanText(p.title),
            mandatory = meta,
            callback = function() self:showPost(p) end,
        })
    end
    if next_cb then
        table.insert(items, { text = _("Next page →"), callback = next_cb })
    end
    UI.showMenu(subtitle and (title .. " · " .. subtitle) or title, items)
end

--- Après l'affichage d'une liste : on prépare la suite en arrière-plan, selon le
-- réglage « Préchargement ». `next_fn` précharge la page suivante.
function Views:prefetch(posts, next_fn)
    local mode = self.store:get("prefetch", "next")
    if mode == "off" then return end
    pcall(function()
        if next_fn then next_fn() end
        if mode == "posts" then
            local n = 0
            for _i, p in ipairs(posts) do
                if n >= 4 then break end                       -- les premiers seulement
                if p.source == "redlib" and (tonumber(p.num_comments) or 0) > 0 then
                    self.api:prefetchPost(p)
                    n = n + 1
                end
            end
        end
    end)
end

--- Flairs connus d'un subreddit (relevés sur les posts vus, gardés sur disque).
function Views:rememberFlairs(sub, posts)
    local all = self.store:get("flairs", {})
    local key = tostring(sub):lower()
    local list = all[key] or {}
    local have = {}
    for _i, n in ipairs(list) do have[n] = true end
    local changed = false
    for _i, p in ipairs(posts or {}) do
        local fl = p.flair
        if type(fl) == "string" and fl ~= "" and not have[fl] and #list < 40 then
            have[fl] = true
            table.insert(list, fl)
            changed = true
        end
    end
    if changed then
        table.sort(list, function(x, y) return x:lower() < y:lower() end)
        all[key] = list
        self.store:set("flairs", all)
    end
end

--- Menu des flairs d'un subreddit : tous les posts, un flair connu, ou un flair saisi.
function Views:showFlairMenu(sub, on_pick)
    on_pick = on_pick or function(fl)
        if fl then self:flairPosts(sub, fl) else self:openSub(sub) end
    end
    local list = (self.store:get("flairs", {})[tostring(sub):lower()]) or {}
    local m
    local items = {
        { text = _("All posts"), callback = function() UIManager:close(m); on_pick(nil) end },
    }
    for _i, name in ipairs(list) do
        table.insert(items, { text = name, callback = function()
            UIManager:close(m)
            on_pick(name)
        end })
    end
    table.insert(items, { text = _("Other flair (type its name)…"), callback = function()
        UIManager:close(m)
        UI.askText(_("Flair from r/") .. sub, "Plugins", function(t) on_pick(t) end)
    end })
    m = UI.showMenu(_("Flair · r/") .. sub, items)
end

--- Posts d'un subreddit portant un flair donné.
function Views:flairPosts(sub, flair)
    Power.runWhenOnline(function()
        self:openPostFeed{
            title = "r/" .. sub .. " · " .. flair,
            empty = string.format(_("No posts with the flair “%s” in r/%s."), flair, sub),
            fetch = function(after) return self.api:flairListing(sub, flair, after, true, nil) end,
            on_filter = function() self:showFlairMenu(sub) end,
        }
    end)
end

---------------------------------------------------------------- filtres personnels

local function parseWords(text)
    local out, seen = {}, {}
    for w in tostring(text):gmatch("[^,\n]+") do
        w = w:gsub("^%s+", ""):gsub("%s+$", ""):lower()
        if w ~= "" and not seen[w] then seen[w] = true; table.insert(out, w) end
    end
    return out
end

local function parseSubs(text)
    local out, seen = {}, {}
    for w in tostring(text):gmatch("[^,%s%+\n]+") do
        w = w:gsub("^/?[rR]/", ""):lower()
        if w ~= "" and not seen[w] then seen[w] = true; table.insert(out, w) end
    end
    return out
end

function Views:filters()
    local f = self.store:get("filters", nil) or {}
    f.words = f.words or {}
    f.subs = f.subs or {}
    return f
end

--- Retire les posts masqués (mots du titre / du flair, subreddits). `explicit` : subreddits
-- ouverts exprès (en minuscules), qu'on ne masque pas dans leur propre écran.
function Views:filterPosts(posts, explicit)
    local f = self:filters()
    if #f.words == 0 and #f.subs == 0 then return posts end
    local mute = {}
    for _i, s in ipairs(f.subs) do mute[s] = true end
    local out = {}
    for _i, p in ipairs(posts or {}) do
        local keep = true
        if not p.from_saved then
            local sub = tostring(p.subreddit or ""):lower()
            if mute[sub] and not (explicit and explicit[sub]) then keep = false end
            if keep and #f.words > 0 then
                local text = (tostring(p.title or "") .. " " .. tostring(p.flair or "")):lower()
                for _j, w in ipairs(f.words) do
                    if text:find(w, 1, true) then keep = false; break end
                end
            end
        end
        if keep then table.insert(out, p) end
    end
    return out
end

function Views:muteSub(sub)
    local f = self:filters()
    sub = tostring(sub):lower()
    for _i, s in ipairs(f.subs) do if s == sub then return end end
    table.insert(f.subs, sub)
    self.store:set("filters", f)
end

function Views:showFiltersMenu()
    local f = self:filters()
    local m
    local function reopen() self:showFiltersMenu() end
    m = UI.showMenu(_("Personal filters"), {
        { text = string.format(_("Hidden words (%d)"), #f.words), callback = function()
            UIManager:close(m)
            UI.askText(_("Hidden words, separated by commas"), "spoiler, giveaway", function(t)
                f.words = parseWords(t); self.store:set("filters", f); reopen()
            end, table.concat(f.words, ", "))
        end },
        { text = string.format(_("Hidden subreddits (%d)"), #f.subs), callback = function()
            UIManager:close(m)
            UI.askText(_("Hidden subreddits, separated by spaces"), "memes funny", function(t)
                f.subs = parseSubs(t); self.store:set("filters", f); reopen()
            end, table.concat(f.subs, " "))
        end },
        { text = _("Clear all"), callback = function()
            UIManager:close(m)
            self.store:set("filters", { words = {}, subs = {} })
            UI.showError(_("Filters cleared."))
        end },
    })
end

---------------------------------------------------------------- fils personnalisés

function Views:openCustomFeed(feed)
    self:openSubFeed(table.concat(feed.subs, "+"), feed.name)
end

local function saveFeeds(self, feeds) self.store:set("feeds", feeds) end

function Views:askFeedSubs(title, initial, on_ok)
    UI.askText(title, "koreader ereader kindle", function(t)
        local subs = parseSubs(t)
        if #subs == 0 then return UI.showError(_("No subreddit entered.")) end
        on_ok(subs)
    end, initial)
end

function Views:showFeedsMenu()
    local feeds = self.store:get("feeds", {})
    local m
    local items = {}
    for _i, feed in ipairs(feeds) do
        table.insert(items, { text = feed.name, mandatory = string.format(_("%d subreddits"), #feed.subs),
            callback = function() UIManager:close(m); self:openCustomFeed(feed) end })
    end
    table.insert(items, { text = _("+ New feed…"), callback = function()
        UIManager:close(m)
        UI.askText(_("Feed name"), _("Reading"), function(name)
            self:askFeedSubs(_("Subreddits in the feed (separated by spaces)"), "", function(subs)
                table.insert(feeds, { name = name, subs = subs })
                saveFeeds(self, feeds)
                self:showFeedsMenu()
            end)
        end)
    end })
    if #feeds > 0 then
        table.insert(items, { text = _("Edit / delete…"), callback = function()
            UIManager:close(m); self:manageFeeds()
        end })
    end
    m = UI.showMenu(_("My feeds"), items)
end

function Views:manageFeeds()
    local feeds = self.store:get("feeds", {})
    local m
    local items = {}
    for i, feed in ipairs(feeds) do
        table.insert(items, { text = feed.name, callback = function()
            UIManager:close(m)
            local m2
            m2 = UI.showMenu(feed.name, {
                { text = _("Rename"), callback = function()
                    UIManager:close(m2)
                    UI.askText(_("New name"), feed.name, function(n)
                        feed.name = n; saveFeeds(self, feeds); self:manageFeeds()
                    end, feed.name)
                end },
                { text = _("Change subreddits"), callback = function()
                    UIManager:close(m2)
                    self:askFeedSubs(_("Subreddits in the feed"), table.concat(feed.subs, " "), function(subs)
                        feed.subs = subs; saveFeeds(self, feeds); self:manageFeeds()
                    end)
                end },
                { text = _("Delete this feed"), callback = function()
                    UIManager:close(m2)
                    table.remove(feeds, i); saveFeeds(self, feeds)
                    UI.showError(_("Feed deleted."))
                end },
            })
        end })
    end
    m = UI.showMenu(_("Edit / delete a feed"), items)
end

--- Ajoute un subreddit à un fil existant (ou en crée un).
function Views:addSubToFeed(sub)
    local feeds = self.store:get("feeds", {})
    local m
    local items = {}
    for _i, feed in ipairs(feeds) do
        table.insert(items, { text = feed.name, callback = function()
            UIManager:close(m)
            for _j, s in ipairs(feed.subs) do
                if s:lower() == sub:lower() then return UI.showError(_("Already in this feed.")) end
            end
            table.insert(feed.subs, sub:lower())
            saveFeeds(self, feeds)
            UI.showError(string.format(_("r/%s added to the feed “%s”."), sub, feed.name))
        end })
    end
    table.insert(items, { text = _("+ New feed…"), callback = function()
        UIManager:close(m)
        UI.askText(_("Feed name"), _("Reading"), function(name)
            table.insert(feeds, { name = name, subs = { sub:lower() } })
            saveFeeds(self, feeds)
            UI.showError(string.format(_("Feed “%s” created with r/%s."), name, sub))
        end)
    end })
    m = UI.showMenu(_("Add r/") .. sub .. _(" to…"), items)
end

---------------------------------------------------------------- télécharger pour la route

--- Garde d'un coup les premiers posts d'un écran (texte + commentaires), lisibles sans connexion.
function Views:saveFeedPosts(view, n)
    n = n or 15
    local list = {}
    for _i, item in ipairs(view and view.items or {}) do
        local p = item.card and item.card.post
        if p and p.id and not p.from_saved and not Saved.isSaved(self.store, p.id) and #list < n then
            table.insert(list, p)
        end
    end
    if #list == 0 then return UI.showError(_("Nothing new to save on this screen.")) end
    Power.runWhenOnline(function()
        local InfoMessage = require("ui/widget/infomessage")
        local done, failed = 0, 0
        local msg
        local function step(i)
            if msg then UIManager:close(msg); msg = nil end
            if i > #list then
                return UI.showError(string.format(_("%d post(s) saved for later, %d failure(s)."), done, failed))
            end
            msg = InfoMessage:new{ text = string.format(_("Downloading %d/%d…"), i, #list) }
            UIManager:show(msg)
            UIManager:forceRePaint()
            UIManager:scheduleIn(0.05, function()
                local ok = pcall(function()
                    local d = self.api:fetchPostDetail(list[i])
                    if d and Saved.add(self.store, list[i], d) then done = done + 1 else failed = failed + 1 end
                end)
                if not ok then failed = failed + 1 end
                step(i + 1)
            end)
        end
        step(1)
    end)
end

---------------------------------------------------------------- subreddit en cartes

local SORTS = {
    { "hot", "Popular" }, { "new", "Newest" }, { "top", "Top today" }, { "rising", "Rising" },
}

--- Subreddit avec la même mise en page que l'accueil (cartes), tri et flair au choix.
function Views:openSubFeed(sub, display)
    local api, store = self.api, self.store
    local multi = tostring(sub):find("+", 1, true) ~= nil      -- fil personnalisé : plusieurs subreddits
    local explicit = {}
    for part in tostring(sub):gmatch("[^+]+") do explicit[part:lower()] = true end
    local opts = { sort = store:get("sort", "hot"), flair = nil }
    local state = { after = nil }
    local view
    local loader = self:feedLoader()

    local function titleText()
        local t = display or ("r/" .. sub)
        if opts.flair then t = t .. " · " .. opts.flair end
        return t
    end
    local function fetch(after, force)
        if opts.flair then
            return api:flairListing(sub, opts.flair, after, true, opts.sort)
        end
        return api:fetchSub(sub, after, true, opts.sort, force)
    end
    loader.feed = function(_tab, force)
        local posts, meta = fetch(nil, force)
        if not posts then return nil, meta end
        state.after = meta.after
        if not multi then self:rememberFlairs(sub, posts) end
        local cards = self:feedCards(posts, explicit)
        local note = (#cards == 0) and (opts.flair
            and string.format(_("No posts with the flair “%s” in r/%s. (Hidden words or subreddits in your personal filters can also hide everything.)"), opts.flair, tostring(sub))
            or _("No posts to display.")) or nil
        return cards, meta.source or "", meta.after ~= nil, note
    end
    loader.more = function()
        local posts, meta = fetch(state.after)
        if not posts then return nil, meta end
        state.after = meta.after
        if not multi then self:rememberFlairs(sub, posts) end
        return self:feedCards(posts, explicit), meta.after ~= nil
    end

    local function reapply()
        view.title = titleText()
        view:reload(true)
    end
    local function optionsMenu()
        local m
        local items = {}
        for _i, s in ipairs(SORTS) do
            local key, label = s[1], _(s[2])
            table.insert(items, {
                text = (opts.sort == key and "● " or "○ ") .. _(label),
                callback = function() UIManager:close(m); opts.sort = key; store:set("sort", key); reapply() end,
            })
        end
        if not multi then
            table.insert(items, { text = opts.flair and (_("Flair: ") .. opts.flair .. " — " .. _("change…"))
                or _("Filter by flair…"),
                callback = function()
                    UIManager:close(m)
                    self:showFlairMenu(sub, function(fl) opts.flair = fl; reapply() end)
                end })
            table.insert(items, { text = _("Similar subreddits"),
                callback = function() UIManager:close(m); self:showSimilar(sub) end })
            local followed = store:isFollowing(sub)
            table.insert(items, { text = followed and (_("Unfollow r/") .. sub) or (_("Follow r/") .. sub),
                callback = function()
                    UIManager:close(m)
                    if followed then store:removeSub(sub) else store:addSub(sub) end
                    UI.showError(followed and (_("Removed: r/") .. sub) or (_("Subscribed: r/") .. sub))
                end })
            table.insert(items, { text = _("Add to a custom feed…"),
                callback = function() UIManager:close(m); self:addSubToFeed(sub) end })
        end
        table.insert(items, { text = _("Download the first 15 posts (offline)"),
            callback = function() UIManager:close(m); self:saveFeedPosts(view, 15) end })
        table.insert(items, { text = _("Close this screen"),
            callback = function() UIManager:close(m); UIManager:close(view) end })
        m = UI.showMenu(titleText(), items)
    end

    view = FeedView:new{
        tab = "sub",
        title = titleText(),
        loader = loader,
        on_open = function(card) self:showPost(card.post) end,
        on_sub = function(card)
            if card.sub and not explicit[card.sub:lower()] then self:openSub(card.sub) end
        end,
        on_search = function()
            UI.askText(_("Search in ") .. (display or ("r/" .. sub)), _("words"),
                function(t) self:searchPosts(t, sub) end)
        end,
        on_filter = optionsMenu,                           -- entonnoir : tri, flair, abonnement…
        on_settings = function() self:showSettings() end,  -- engrenage : vrais réglages
        on_card_menu = function(card) self:cardMenu(card) end,
    }
    UIManager:show(view)
    UIManager:setDirty(view, "full")
    UIManager:forceRePaint()
end

--- Subreddit en liste simple (secours si l'affichage en cartes échoue).
function Views:openSubList(sub, after)
    Power.runWhenOnline(function()
        local posts, meta = UI.withLoading(_("Loading…"), function()
            return self.api:fetchSub(sub, after)
        end)
        if not posts then return UI.showError(_("Error: ") .. tostring(meta)) end
        local next_cb = meta.after and function() self:openSubList(sub, meta.after) end or nil
        self:rememberFlairs(sub, posts)
        self:showPostList("r/" .. sub, posts, false, next_cb, meta.source,
            { text = _("Filter by flair…"), callback = function() self:showFlairMenu(sub) end })
        self:prefetch(posts, meta.after and function() self.api:prefetchListing(sub, meta.after) end or nil)
    end)
end

function Views:openSub(sub, after)
    if after then return self:openSubList(sub, after) end
    Power.runWhenOnline(function()
        local ok, err = pcall(function() self:openSubFeed(sub) end)
        if not ok then
            require("logger").warn("Reddit : subreddit en cartes impossible, liste :", err)
            self:openSubList(sub)
        end
    end)
end

--- Recherche de posts, avec pagination Redlib.
function Views:searchPosts(query, sub)
        local title = string.format(_("Search: %s"), query)
        if sub and sub ~= "" then title = title .. " (r/" .. sub .. ")" end
        self:openPostFeed{
            title = title,
            online = true,
            loading_text = _("Searching…"),
            empty = string.format(_("No posts found for “%s”."), query),
            fetch = function(after)
                -- traces dans crash.log pour situer un plantage pendant une recherche
                local log = require("logger")
                log.info("Arrodes: search start")
                if not after then require("reddit_redlib").retryNow("list") end
                local posts, meta = self.api:searchPosts(query, sub, after, nil, true)
                log.info("Arrodes: search end", posts and #posts or tostring(meta))
                return posts, meta
            end,
            menu = function(view)
                local items = {}
                local cur = self.store:get("search_sort", "relevance")
                for _i, s in ipairs({ { "relevance", "Relevance" }, { "hot", "Popular" }, { "new", "New" },
                    { "top", "Top" }, { "comments", "Most commented" } }) do
                    table.insert(items, { text = (cur == s[1] and "● " or "○ ") .. _(s[2]), callback = function()
                        self.store:set("search_sort", s[1])
                        view:reload(true)
                    end })
                end
                return items
            end,
        }
end

function Views:runPostSearch(t)
    t = t:gsub("^%s+", ""):gsub("%s+$", "")
    local only_sub = t:match("^/?r/([%w_]+)$")
    if only_sub then return self:openSub(only_sub) end
    local sub, rest = t:match("^/?r/([%w_]+)%s+(.+)$")
    if sub then return self:searchPosts(rest, sub) end
    if #t < 2 then return UI.showError(_("Type at least 2 characters.")) end
    self:searchPosts(t, nil)
end

function Views:askPostSearch()
    UI.askText(_("Search posts"), _("words   or   r/pics words"), function(t) self:runPostSearch(t) end)
end

--- « Recherche » de l'accueil : une seule case de saisie, comme sur le site.
-- Entrée / « Posts » : cherche des posts ; « Subreddits » : cherche des communautés ;
-- « r/nom » ouvre directement le subreddit.
function Views:askSearch()
    UI.askTextActions(_("Search Reddit"), _("words, or r/subreddit, or r/pics words"), {
        { text = _("Subreddits"), callback = function(t)
            t = t:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^/?r/", "")
            self:searchAndShow(t)
        end },
        { text = _("Posts"), default = true, callback = function(t) self:runPostSearch(t) end },
    })
end

function Views:showHomeFeed(force, after)
    Power.runWhenOnline(function()
        local posts, meta = UI.withLoading(_("Loading home feed…"), function()
            return self.api:fetchHome(force, after)
        end)
        if not posts then return UI.showError(_("Error: ") .. tostring(meta)) end
        local subtitle = meta.source or ""
        if (meta.failed or 0) > 0 then subtitle = subtitle .. string.format(" (%d ✗)", meta.failed) end
        local next_cb = meta.after and function() self:showHomeFeed(false, meta.after) end or nil
        self:showPostList(_("Home feed"), posts, true, next_cb, subtitle)
    end)
end

---------------------------------------------------------------- listes de subreddits

--- Liste de subreddits avec icône (vraie image si connue, sinon initiale).
-- subs : { { name, callback, hold_callback, meta, icon_url }, ... }
--- Liste de subreddits avec la mise en page de l'accueil (cartes). Chaque entrée :
-- name, desc, subscribers_text, meta, icon_url, callback, hold_callback.
function Views:showSubList(title, subs)
    local ok, err = pcall(function()
        local urls, by_name = {}, {}
        local cards = {}
        for _i, s in ipairs(subs) do
            urls[s.name] = s.icon_url
            local followed = self.store:isFollowing(s.name)
            local desc = (s.desc and s.desc ~= "") and s.desc or nil
            local c = {
                sub = s.name,
                title = desc or ("r/" .. s.name),
                meta_text = s.subscribers_text or s.meta or _("Subreddit"),
                followed = followed,
                open = s.callback, hold = s.hold_callback,
            }
            by_name[s.name] = c
            table.insert(cards, c)
        end
        local loader = self:feedLoader()
        loader.feed = function() return cards, "", false, (#cards == 0) and _("Nothing to display.") or nil end
        loader.more = nil
        loader.kind = function() return nil end
        loader.media = function() return nil end
        loader.more_sources = nil
        loader.image, loader.image_async, loader.enrich, loader.icon = nil, nil, nil, nil
        loader.enrich_async = nil
        loader.is_read = function() return false end
        loader.icon_async = function(sub, done, owner, cancel)
            if urls[sub] then return Images.thumbAsync(urls[sub], owner, done, cancel) end
            self.api:subIconAsync(sub, done, owner, cancel)
        end
        local view
        view = FeedView:new{
            tab = "subs",
            title = title,
            loader = loader,
            on_open = function(card) if card.open then card.open() end end,
            on_sub = function(card) if card.open then card.open() end end,
            on_search = function() self:askSearch() end,
            on_settings = function()
                local m
                m = UI.showMenu(title, {
                    { text = _("Settings"), callback = function() UIManager:close(m); self:showSettings() end },
                    { text = _("Close this screen"), callback = function() UIManager:close(m); UIManager:close(view) end },
                })
            end,
            on_card_menu = function(card)
                if card.hold then UI.safe(card.hold) elseif card.open then UI.safe(card.open) end
            end,
        }
        UIManager:show(view)
    end)
    if ok then return end
    require("logger").warn("Reddit : liste de subreddits en cartes impossible, liste classique :", err)
    self:showSubListClassic(title, subs)
end

function Views:showSubListClassic(title, subs)
    if self.store:get("thumbs", true) then
        local ok, err = pcall(function()
            local items = {}
            for _i, s in ipairs(subs) do
                table.insert(items, {
                    sub = s.name, icon_url = s.icon_url, meta = s.meta,
                    avatar_name = s.name, loadable = true,
                    callback = s.callback, hold_callback = s.hold_callback,
                })
            end
            local loader
            if self.store:get("images", true) then
                loader = {
                    start = function(it, done, owner, cancel)
                        if it.icon_url then return Images.thumbAsync(it.icon_url, owner, done, cancel) end
                        self.api:subIconAsync(it.sub, done, owner, cancel)
                    end,
                }
            end
            UIManager:show(ThumbList:new{
                title = title,
                items = items,
                format = function(it) return "r/" .. it.sub, it.meta or "" end,
                loader = loader,
            })
        end)
        if ok then return end
        require("logger").warn("Reddit : liste de subreddits avec icônes impossible, menu classique :", err)
    end
    local items = {}
    for _i, s in ipairs(subs) do
        table.insert(items, {
            text = "r/" .. s.name, mandatory = s.meta,
            callback = s.callback, hold_callback = s.hold_callback,
        })
    end
    UI.showMenu(title, items)
end

function Views:showFavs()
    local subs = {}
    for _i, s in ipairs(self.store:subs()) do
        table.insert(subs, {
            name = s,
            callback = function() self:openSub(s) end,
            hold_callback = function()
                self.store:removeSub(s)
                UI.showError(_("Removed: r/") .. s .. _("\n(reopen the list to refresh)"))
            end,
        })
    end
    if #subs == 0 then
        return UI.showError(_("No subscriptions. Long-press a subreddit (suggestions, search) to add it."))
    end
    self:showSubList(_("My subreddits (long-press = remove)"), subs)
end

--- Subreddits proches d'un nom (recherche par mots proches).
function Views:showSimilar(sub)
    Power.runWhenOnline(function()
        local res, err = UI.withLoading(_("Looking for similar subreddits…"), function()
            return self.api:searchSubs(sub)
        end)
        if not res then return UI.showError(_("Error: ") .. tostring(err)) end
        local subs = {}
        for _i, s in ipairs(res) do
            local name = s.display_name or s.name
            if name and name:lower() ~= sub:lower() then
                local meta = s.subscribers and string.format(_("%s subscribers"), tostring(s.subscribers)) or ""
                local desc = Util.cleanText(s.public_description)
                if desc ~= "" then meta = meta .. (meta ~= "" and " · " or "") .. desc:gsub("%s+", " ") end
                table.insert(subs, {
                    name = name, meta = meta,
                    desc = (desc:gsub("%s+", " ")),
                    subscribers_text = s.subscribers and string.format(_("%s subscribers"), tostring(s.subscribers)) or nil,
                    icon_url = s.icon_url or Images.subIconFromDoc(s),
                    callback = function() self:openSub(name) end,
                    hold_callback = function()
                        self.store:addSub(name)
                        UI.showError(_("Subscribed: r/") .. name)
                    end,
                })
            end
        end
        if #subs == 0 then return UI.showError(_("No similar subreddit found.")) end
        self:showSubList(_("Similar to r/") .. sub .. _(" (long-press = subscribe)"), subs)
    end)
end

--- Choix d'un thème, puis suggestions de ce thème.
function Views:showThemePicker()
    local m
    local items = {}
    for _i, key in ipairs(Config.THEME_ORDER) do
        table.insert(items, { text = _(Config.THEME_LABELS[key] or key), callback = function()
            UIManager:close(m)
            self:showSuggestions(key)
        end })
    end
    m = UI.showMenu(_("Discover by topic"), items)
end

--- Derniers posts d'un auteur.
function Views:openUser(name)
    if not name or name == "" or name == "[deleted]" then
        return UI.showError(_("Unknown author."))
    end
    Power.runWhenOnline(function()
        self:openPostFeed{
            title = "u/" .. name,
            empty = _("No public posts by this author."),
            fetch = function(after) return self.api:userPosts(name, after, true) end,
        }
    end)
end

function Views:showSuggestions(theme)
    local subs = {}
    local list
    if theme and theme ~= "lang" and Config.THEME_FEEDS[theme] then
        list = Util.splitPlus(Config.THEME_FEEDS[theme])
    elseif theme == "lang" then
        list = Util.splitPlus(Config.LANG_FEEDS[self.store:get("lang", "all")] or Config.LANG_FEEDS.all)
    else
        list = self.store:suggestionSubs()
    end
    for _i, s in ipairs(list) do
        if not self.store:isFollowing(s) then
            table.insert(subs, {
                name = s,
                meta = Config.THEME_LABELS[theme or ""] and _(Config.THEME_LABELS[theme]) or nil,
                callback = function() self:openSub(s) end,
                hold_callback = function()
                    self.store:addSub(s)
                    UI.showError(_("Subscribed: r/") .. s)
                end,
            })
        end
    end
    if #subs == 0 then return UI.showError(_("You already follow all the subreddits of this topic.")) end
    self:showSubList(_("Suggestions (long-press = subscribe)"), subs)
end

function Views:searchAndShow(prefix)
    -- écran de chargement plein écran, affiché avant toute requête
    local wait
    wait = FeedView:new{
        tab = "list",
        title = string.format(_("Search: %s"), prefix),
        loader = { loading_text = _("Searching…") },
        on_settings = function() UIManager:close(wait) end,   -- pour sortir si le Wi-Fi échoue
    }
    UIManager:show(wait)
    UIManager:setDirty(wait, "full")
    UIManager:forceRePaint()
    local function fail(msg)
        UIManager:close(wait)
        UI.showError(msg)
    end
    Power.runWhenOnline(function()
        if wait.closed then return end
        local ok, res, err = pcall(self.api.searchSubs, self.api, prefix)
        if not ok then res, err = nil, res end
        if not res then return fail(_("Error: ") .. tostring(err)) end
        local subs = {}
        for _i, s in ipairs(res) do
            local name = s.display_name or s.name
            if name then
                local meta = s.subscribers and string.format(_("%s subscribers"), tostring(s.subscribers)) or ""
                local desc = Util.cleanText(s.public_description)
                if desc ~= "" then meta = meta .. (meta ~= "" and " · " or "") .. desc:gsub("%s+", " ") end
                table.insert(subs, {
                    name = name,
                    meta = meta,
                    desc = (desc:gsub("%s+", " ")),
                    subscribers_text = s.subscribers and string.format(_("%s subscribers"), tostring(s.subscribers)) or nil,
                    icon_url = s.icon_url or Images.subIconFromDoc(s),
                    callback = function() self:openSub(name) end,
                    hold_callback = function()
                        self.store:addSub(name)
                        UI.showError(_("Subscribed: r/") .. name)
                    end,
                })
            end
        end
        if #subs == 0 then return fail(_("No subreddit found.")) end
        self:showSubList(_("Results (long-press = subscribe)"), subs)
        UIManager:close(wait)
    end)
end

---------------------------------------------------------------- serveurs Redlib

local function fmtBytes(n)
    if n >= 1048576 then return string.format("%.1f Mo", n / 1048576) end
    if n >= 1024 then return string.format("%d Ko", math.floor(n / 1024)) end
    return string.format("%d o", n)
end

--- Écran de diagnostic : l'état du plugin en un coup d'œil, pour comprendre un
-- souci (lenteur, images absentes…) sans fouiller les fichiers de la liseuse. Une
-- capture d'écran de cet écran suffit pour qu'on puisse t'aider.
function Views:showDiagnostic()
    local store = self.store
    local version = "?"
    pcall(function()
        local src = debug.getinfo(1, "S").source:gsub("^@", "")
        local dir = src:match("^(.*)/[^/]*$") or "."
        local meta = dofile(dir .. "/_meta.lua")
        if meta and meta.version then version = tostring(meta.version) end
    end)
    local data_source = store:get("data_source", "auto")
    local forced = store:get("redlib_server", "")
    local last = store:get("redlib_last", "")
    local server = forced ~= "" and (forced .. _(" (forced)"))
        or (last ~= "" and last or _("none yet"))
    local stats = Async.stats
    local cs = Images.cacheStats()
    local pages_n, pages_b = Redlib.pageStats()
    local errors = Net.recentErrors()

    local items = {
        { text = _("Plugin version"), mandatory = version },
        { text = _("Data source"), mandatory = _(Config.DATA_SOURCE_LABELS[data_source] or data_source) },
        { text = _("Redlib server"), mandatory = server },
        { text = _("Gzip compression"),
          mandatory = Gzip.available() and _("active") or _("unavailable (nothing serious)") },
        { text = _("Background tasks"),
          mandatory = string.format(_("%d in subprocesses · %d direct"), stats.forked, stats.direct) },
        { text = _("Cache: thumbnails"), mandatory = string.format("%d · %s", cs.thumbs[1], fmtBytes(cs.thumbs[2])) },
        { text = _("Cache: images"), mandatory = string.format("%d · %s", cs.images[1], fmtBytes(cs.images[2])) },
        { text = _("Cache: preloaded pages"), mandatory = string.format("%d · %s", pages_n, fmtBytes(pages_b)) },
        { text = _("Test subprocesses"),
          callback = function()
              local f0, d0 = Async.stats.forked, Async.stats.direct
              Async.queue{
                  key = "diag:" .. tostring(os.time()),
                  fn = function() end,
                  done = function()
                      if Async.stats.forked > f0 then
                          UI.showError(_("Subprocesses: working."))
                      else
                          UI.showError(_("Subprocesses unavailable: the plugin falls back to direct mode (the screen waits during downloads)."))
                      end
                  end,
              }
          end },
        { text = _("Test the current Redlib server"),
          callback = function()
              self:testRedlibHost(forced ~= "" and forced or (last ~= "" and last or Redlib.hosts(store)[1]))
          end },
        { text = _("Latest network errors"), mandatory = tostring(#errors),
          callback = function()
              local list = {}
              for _i, e in ipairs(Net.recentErrors()) do
                  table.insert(list, { text = os.date("%H:%M:%S", e.t) .. "  " .. e.host, mandatory = e.msg:sub(1, 40) })
              end
              if #list == 0 then list = { { text = _("No errors since startup") } } end
              UI.showMenu(_("Latest network errors"), list)
          end },
    }
    UI.showMenu(string.format(_("Diagnostics · v%s"), version), items)
end

function Views:testRedlibHost(host)
    Power.runWhenOnline(function()
        local ok, detail = UI.withLoading(_("Testing ") .. host .. "…", function()
            return Redlib.test(host)
        end)
        UI.showError(host .. "\n" .. (ok and "✓ " or "✗ ") .. tostring(detail))
    end)
end

function Views:showRedlibServers()
    local store = self.store
    local forced = store:get("redlib_server", "")
    local last = store:get("redlib_last", "")
    local m
    local function reopen()
        UIManager:close(m)
        self:showRedlibServers()
    end
    local items = {
        { text = _("Automatic (tries the servers in order)"),
          mandatory = forced == "" and "✓" or nil,
          callback = function() store:set("redlib_server", ""); Redlib.resetDown(); reopen() end },
    }
    local custom = {}
    for _i, host in ipairs(store:get("redlib_custom", {})) do custom[host] = true end
    local function force(host)
        store:set("redlib_server", host); Redlib.resetDown(); reopen()
    end
    for _i, host in ipairs(Redlib.hosts(store)) do
        local tag
        if host == forced then tag = _("forced ✓")
        elseif host == last then tag = _("last OK")
        elseif custom[host] then tag = _("added") end
        table.insert(items, {
            text = host,
            mandatory = tag,
            callback = function() self:testRedlibHost(host) end,
            hold_callback = function()
                if not custom[host] then return force(host) end
                local sm
                sm = UI.showMenu(host, {
                    { text = _("Force this server"), callback = function() UIManager:close(sm); force(host) end },
                    { text = _("Remove this server"), callback = function()
                        UIManager:close(sm)
                        self:removeRedlibHost(host)
                        reopen()
                    end },
                })
            end,
        })
    end
    table.insert(items, 2, { text = _("+ Add a server…"), callback = function()
        UI.askText(_("Redlib server address"), "redlib.example.org", function(text)
            local host = Redlib.cleanHost(text)
            if not host then return UI.showError(_("Invalid address. Use an HTTPS server name.")) end
            self:addRedlibHost(host)
            reopen()
            self:testRedlibHost(host)
        end)
    end })
    table.insert(items, 3, { text = _("Search for new servers"), callback = function()
        Power.runWhenOnline(function()
            local added, err = UI.withLoading(_("Searching…"), function()
                return Redlib.discover(store)
            end)
            if not added then return UI.showError(tostring(err)) end
            Redlib.resetDown()
            reopen()
            UI.showError(string.format(_("%d new server(s)"), added))
        end)
    end })
    m = UI.showMenu(_("Redlib servers (tap = test, long-press = force)"), items)
end

function Views:addRedlibHost(host)
    for _i, h in ipairs(Redlib.hosts(self.store)) do
        if h == host then return end
    end
    local list = self.store:get("redlib_custom", {})
    table.insert(list, host)
    self.store:set("redlib_custom", list)
    Redlib.resetDown()
end

function Views:removeRedlibHost(host)
    local list = self.store:get("redlib_custom", {})
    for i, h in ipairs(list) do
        if h == host then table.remove(list, i); break end
    end
    self.store:set("redlib_custom", list)
    if self.store:get("redlib_server", "") == host then self.store:set("redlib_server", "") end
    if self.store:get("redlib_last", "") == host then self.store:set("redlib_last", "") end
    Redlib.resetDown()
end

---------------------------------------------------------------- réglages

function Views:showSettings(view)
    local store = self.store
    local m
    local function change(key, value)
        store:set(key, value)
        UIManager:close(m)
        self:showSettings()
    end
    local lang = store:get("lang", "all")
    local theme = store:get("theme", "lang")
    local source = store:get("source", "suggestions")
    local sort = store:get("sort", "hot")
    local search_sort = store:get("search_sort", "relevance")
    local translate_to = store:get("translate_to", _.defaultTarget())
    local scale_key = tostring(store:get("text_scale", "1"))
    local density = store:get("density", "normal")
    local contrast = store:get("contrast", "normal")
    local data_source = store:get("data_source", "auto")
    local nsfw = store:get("hide_nsfw", true)
    local images = store:get("images", true)
    local auto_images = store:get("auto_images", true)
    local thumbs = store:get("thumbs", true)
    local avatars = store:get("avatars", true)
    local feed_home = store:get("feed_home", true)
    local quality = store:get("image_quality", "screen")
    local prefetch = store:get("prefetch", "next")
    local wifi_cut_existing = store:get("wifi_cut_existing", true)
    local fast_refresh = store:get("fast_refresh", true)
    local wifi_idle = tostring(store:get("wifi_idle", tostring(Power.DEFAULT_IDLE)))
    local items = {
        { text = _("Plugin language"), mandatory = _.LABELS[_.language()],
          callback = function()
              _.setLanguage(Util.nextOf(_.LANGS, _.language()))
              UIManager:close(m)
              self:showSettings(view)
              UI.showError(_("Close and reopen Arrodes to update all screens."))
          end },
        { text = _("Saved posts"), mandatory = tostring(#Saved.index(store)),
          callback = function() self:showSaved() end },
        { text = _("My feeds"), mandatory = tostring(#store:get("feeds", {})),
          callback = function() self:showFeedsMenu() end },
        { text = _("Personal filters"),
          callback = function() self:showFiltersMenu() end },
        { text = _("My subreddits"), mandatory = string.format(_("%d subscription(s)"), #store:subs()),
          callback = function() self:showFavs() end },
        { text = _("Suggestions"), callback = function() self:showSuggestions() end },
        { text = _("List feed (no cards)"), callback = function() self:showHomeFeed(false) end },
        { text = _("Data source"), mandatory = _(Config.DATA_SOURCE_LABELS[data_source] or data_source),
          callback = function() Redlib.resetDown(); change("data_source", Util.nextOf(Config.DATA_SOURCE_ORDER, data_source)) end },
        { text = _("Redlib servers…"), callback = function() self:showRedlibServers() end },
        { text = _("Content language"), mandatory = _(Config.LANG_LABELS[lang] or lang),
          callback = function() change("lang", Util.nextOf(Config.LANG_ORDER, lang)) end },
        { text = _("Suggestion topic"), mandatory = _(Config.THEME_LABELS[theme] or theme),
          callback = function() change("theme", Util.nextOf(Config.THEME_ORDER, theme)) end },
        { text = _("Home feed content"), mandatory = _(Config.SOURCE_LABELS[source] or source),
          callback = function() change("source", Util.nextOf(Config.SOURCE_ORDER, source)) end },
        { text = _("Sort"), mandatory = _(Config.SORT_LABELS[sort] or sort),
          callback = function() change("sort", Util.nextOf(Config.SORT_ORDER, sort)) end },
        { text = _("Search sort"), mandatory = _(Config.SEARCH_SORT_LABELS[search_sort] or search_sort),
          callback = function() change("search_sort", Util.nextOf(Config.SEARCH_SORT_ORDER, search_sort)) end },
        { text = _("Text size"), mandatory = _(Config.TEXT_SCALE_LABELS[scale_key] or scale_key),
          callback = function()
              local nxt = Util.nextOf(Config.TEXT_SCALES, scale_key)
              Style.setScale(nxt)
              change("text_scale", nxt)
          end },
        { text = _("Display density"), mandatory = _(Config.DENSITY_LABELS[density] or density),
          callback = function()
              local nxt = Util.nextOf(Config.DENSITY_ORDER, density)
              Style.setDensity(nxt)
              change("density", nxt)
          end },
        { text = _("Contrast"), mandatory = _(Config.CONTRAST_LABELS[contrast] or contrast),
          callback = function()
              local nxt = Util.nextOf(Config.CONTRAST_ORDER, contrast)
              Style.setContrast(nxt)
              change("contrast", nxt)
          end },
        { text = _("Translation language"), mandatory = Translate.LABELS[translate_to] or translate_to,
          callback = function() change("translate_to", Util.nextOf(Translate.LANGS, translate_to)) end },
        { text = _("Hide NSFW content"), mandatory = nsfw and _("Yes") or _("No"),
          callback = function() change("hide_nsfw", not nsfw) end },
        { text = _("Images"), mandatory = images and _("Yes") or _("No"),
          callback = function() change("images", not images) end },
        { text = _("Card feed home screen"), mandatory = feed_home and _("Yes") or _("No"),
          callback = function() change("feed_home", not feed_home) end },
        { text = _("Avatars in posts and comments"), mandatory = avatars and _("Yes") or _("No"),
          callback = function() change("avatars", not avatars) end },
        { text = _("Previews in lists"), mandatory = thumbs and _("Yes") or _("No"),
          callback = function() change("thumbs", not thumbs) end },
        { text = _("Images inside posts"), mandatory = auto_images and _("Yes") or _("No"),
          callback = function() change("auto_images", not auto_images) end },
        { text = _("Image quality"), mandatory = _(Config.QUALITY_LABELS[quality] or quality),
          callback = function() change("image_quality", Util.nextOf(Config.QUALITY_ORDER, quality)) end },
        { text = _("Background preloading"), mandatory = _(Config.PREFETCH_LABELS[prefetch] or prefetch),
          callback = function() change("prefetch", Util.nextOf(Config.PREFETCH_ORDER, prefetch)) end },
        { text = _("Turn off Wi-Fi when idle"), mandatory = _(Config.WIFI_IDLE_LABELS[wifi_idle] or wifi_idle),
          callback = function() change("wifi_idle", Util.nextOf(Config.WIFI_IDLE_ORDER, wifi_idle)) end },
        { text = _("Also turn off Wi-Fi that was already on"), mandatory = wifi_cut_existing and _("Yes") or _("No"),
          callback = function() change("wifi_cut_existing", not wifi_cut_existing) end },
        { text = _("Page refresh"), mandatory = fast_refresh and _("Fast") or _("Sharp"),
          callback = function() change("fast_refresh", not fast_refresh) end },
        { text = _("Diagnostics…"), callback = function() self:showDiagnostic() end },
        { text = _("Clear home feed cache"),
          callback = function() self.api:clearHomeCache(); UI.showError(_("Feed cache cleared.")) end },
        { text = _("Clear image cache"),
          callback = function()
              local n = Images.clearCache()
              UI.showError(string.format(_("%d image(s) deleted."), n))
          end },
    }
    if view then
        table.insert(items, 1, { text = _("Download the first 15 posts (offline)"),
            callback = function() UIManager:close(m); self:saveFeedPosts(view, 15) end })
    end
    m = UI.showMenu("v" .. Config.VERSION .. " · " .. _("Settings"), items)
end

---------------------------------------------------------------- accueil

--- Cartes du fil d'accueil à partir de posts.
function Views:feedCards(posts, explicit_subs)
    posts = self:filterPosts(posts, explicit_subs)
    local cards = {}
    -- les deux premiers posts de la liste sont préchargés en arrière-plan : ils s'ouvrent plus vite
    if self.store:get("prefetch", "next") ~= "off" then
        pcall(function()
            local n = 0
            for _i, p in ipairs(posts) do
                if n >= 2 then break end
                if p.source == "redlib" and not p.from_saved and (tonumber(p.num_comments) or 0) > 0 then
                    self.api:prefetchPost(p)
                    n = n + 1
                end
            end
        end)
    end
    for _i, p in ipairs(posts) do
        local snippet = Util.cleanText(p.selftext):gsub("%s+", " ")
        local host = (type(p.url) == "string" and p.url:match("^https?://([^/]+)")) or ""
        if host:find("redd%.it$") or host:find("reddit%.com$") then host = "" end
        table.insert(cards, {
            post = p,
            sub = p.subreddit,
            title = Util.cleanText(p.title),
            ago = Util.timeAgo(p.created_utc),
            score = p.score,
            num_comments = p.num_comments,
            kind = Images.classify(p),
            snippet = snippet,
            domain = host,
        })
    end
    return cards
end

--- Chargeur du fil (réseau, images, abonnements) branché sur l'API.
function Views:feedLoader()
    local store, api = self.store, self.api
    local state = { seen = {} }
    local function postKey(p) return tostring(p.id or p.permalink or p.title) end
    -- mémorise les posts déjà chargés, par onglet (pour que « actualiser » montre du neuf)
    local function remember(tab, posts)
        state.seen[tab] = state.seen[tab] or {}
        for _i, p in ipairs(posts) do state.seen[tab][postKey(p)] = true end
    end
    local loader = {
        feed = function(tab, force)
            local custom = tab and tostring(tab):match("^feed:(%d+)$")
            if custom then
                local def = store:get("feeds", {})[tonumber(custom)]
                if not def then return nil, _("Feed not found.") end
                local spec = table.concat(def.subs, "+")
                local posts, meta = api:fetchSub(spec, nil, true, store:get("sort", "hot"), force)
                if not posts then return nil, meta end
                state.custom_spec, state.after, state.tab = spec, meta.after, tab
                state.explicit = {}
                for _i, s in ipairs(def.subs) do state.explicit[s:lower()] = true end
                local cards = self:feedCards(posts, state.explicit)
                return cards, meta.source or "", meta.after ~= nil,
                    (#cards == 0) and _("No posts to display.") or nil
            end
            state.custom_spec = nil
            local source = "suggestions"
            if tab == "following" then
                source = "subs"
            elseif store:get("source", "suggestions") == "both" then
                source = "both"
            end
            local posts, meta = api:fetchHome(force, nil, source, true)
            if not posts then return nil, meta end
            state.after, state.source, state.tab = meta.after, source, tab
            -- Actualiser : le classement « Tendance » change peu d'une requête à l'autre.
            -- On remonte donc en tête les posts jamais affichés (en allant chercher les
            -- pages suivantes si besoin) ; les posts déjà vus passent à la fin.
            local seen = state.seen[tab]
            if force and seen and #posts > 0 then
                local fresh, old = {}, {}
                local function split(list)
                    for _i, p in ipairs(list) do
                        table.insert(seen[postKey(p)] and old or fresh, p)
                    end
                end
                split(posts)
                local after, tries = meta.after, 0
                while #fresh < 15 and after and tries < 5 do
                    tries = tries + 1
                    local more, m2 = api:fetchHome(false, after, source, true)
                    if not more or #more == 0 then break end
                    split(more)
                    after = m2.after
                end
                state.after = after
                local m = {}
                for k, v in pairs(meta) do m[k] = v end      -- meta peut être celle du cache
                m.after = after
                meta = m
                posts = fresh
                for _i, p in ipairs(old) do table.insert(posts, p) end
            end
            remember(tab, posts)
            local label = meta.source or ""
            if (meta.failed or 0) > 0 then label = label .. string.format(" (%d ✗)", meta.failed) end
            local note
            if meta.empty then
                note = _("No subscriptions. Tap “Join” on a post to follow a subreddit.")
            end
            return self:feedCards(posts), label, meta.after ~= nil, note
        end,
        more = function()
            if state.custom_spec then
                local posts, meta = api:fetchSub(state.custom_spec, state.after, true, store:get("sort", "hot"))
                if not posts then return nil, meta end
                state.after = meta.after
                return self:feedCards(posts, state.explicit), meta.after ~= nil
            end
            local posts, meta = api:fetchHome(false, state.after, state.source, true)
            if not posts then
                -- page suivante vide : c'est la vraie fin du fil, pas une erreur
                if meta == _("no post to display") then state.after = nil; return {}, false end
                -- aucun serveur Redlib ne sait donner la suite : on complète une fois avec l'archive
                if tostring(meta):find(Redlib.NO_PAGING, 1, true) and not state.archive_used then
                    state.archive_used, state.after = true, nil
                    local arch = api:fetchHomeArchive(state.source)
                    remember(state.tab or "foryou", arch or {})
                    return self:feedCards(arch or {}), false
                end
                if tostring(meta):find(Redlib.NO_PAGING, 1, true) then state.after = nil; return {}, false end
                return nil, meta
            end
            state.after = meta.after
            remember(state.tab or "foryou", posts)
            return self:feedCards(posts), meta.after ~= nil
        end,
        kind = function(card) return Images.classify(card.post) end,
        is_read = function(card) return self:isRead(card.post and card.post.id) end,
        is_followed = function(sub) return store:isFollowing(sub) end,
        toggle_follow = function(sub)
            if store:isFollowing(sub) then store:removeSub(sub) else store:addSub(sub) end
            return store:isFollowing(sub)
        end,
    }
    if store:get("images", true) then
        -- Sources d'image d'un post, de la meilleure à la plus petite : si l'une est
        -- illisible, on essaie la suivante (miniature, vignette, aperçu...).
        local function candidates(card)
            local list, seen = {}, {}
            local post = card.post
            local first = Images.cardMedia(post)
            for _i, u in ipairs({ first or false, post.thumb_src or false,
                                  post.thumb_url or false, post.media_url or false }) do
                if u and not seen[u] then seen[u] = true; table.insert(list, u) end
            end
            return list
        end
        local function cardSrc(card)
            return candidates(card)[card.media_try or 1]
        end
        loader.media = function(card)
            local src = cardSrc(card)
            if (card.media_try or 1) == 1 then
                local _s, w, h = Images.cardMedia(card.post)
                return src, w, h
            end
            return src
        end
        loader.more_sources = function(card)
            return #candidates(card) > (card.media_try or 1)
        end
        loader.enrich = function(posts) api:enrichThumbs(posts) end
        loader.enrich_async = function(posts, done, owner, cancel)
            api:enrichThumbsAsync(posts, done, owner, cancel)
        end
        loader.icon_async = function(sub, done, owner, cancel)
            api:subIconAsync(sub, done, owner, cancel)
        end
        loader.image_async = function(card, done, owner, cancel)
            local src = cardSrc(card)
            if not src then return done(nil) end
            Images.fileAsync(src, owner, function(path)
                if not path then return done(nil) end
                local w, h = Images.dimensions(path)
                done(path, w, h)
            end, cancel)
        end
        loader.image = function(card)
            local src = cardSrc(card)
            if not src then return nil end
            local path = Images.fetchFile(src)
            if not path then return nil end
            local w, h = Images.dimensions(path)
            return path, w, h
        end
    end
    return loader
end

--- Actions « … » d'une carte du fil.
function Views:cardMenu(card)
    local sub = card.sub or "?"
    local followed = self.store:isFollowing(sub)
    local items = {
        { text = _("Open post"), callback = function() self:showPost(card.post) end },
        { text = Saved.isSaved(self.store, card.post and card.post.id) and _("Remove from saved posts")
            or _("Save for later"), callback = function() self:toggleSaved(card.post) end },
        { text = _("Post addresses (diagnostics)"), callback = function() self:showPostLinks(card.post, card) end },
        { text = _("Open r/") .. sub, callback = function() self:openSub(sub) end },
        { text = _("Profile of u/") .. tostring(card.post and card.post.author or "?"),
          callback = function() self:openUser(card.post and card.post.author) end },
        { text = followed and (_("Unfollow r/") .. sub) or (_("Follow r/") .. sub),
          callback = function()
              if followed then self.store:removeSub(sub) else self.store:addSub(sub) end
              UI.showError(followed and (_("Removed: r/") .. sub) or (_("Subscribed: r/") .. sub))
          end },
        { text = _("Hide r/") .. sub,
          callback = function()
              self:muteSub(sub)
              UI.showError(_("r/") .. sub .. _(" hidden: takes effect after refresh."))
          end },
    }
    if card.post and Article.isExternal(card.post) then
        table.insert(items, 2, { text = _("Read the linked article (") .. Article.domain(card.post) .. ")",
            callback = function() self:readArticle(card.post) end })
    end
    UI.showMenu("r/" .. sub, items)
end

--- Accueil façon site Reddit : onglets « Pour toi » / « Suivies » et fil de cartes.
-- S'ouvre tout de suite ; le fil, les icônes et les images arrivent ensuite.
function Views:showHome()
    -- l'accueil est TOUJOURS le fil de cartes (un ancien réglage « Non » renvoyait au menu)
    if self.store:get("feed_home", true) == false then self.store:set("feed_home", true) end
    Power.runWhenOnline(function()
        local ok, err = pcall(function()
            local home
            local base = (#self.store:subs() > 0) and "following" or "foryou"
            local tabs = { { id = base, label = _("Home") } }
            for i, feed in ipairs(self.store:get("feeds", {})) do
                table.insert(tabs, { id = "feed:" .. i, label = feed.name })
            end
            home = FeedView:new{
                -- onglets : Accueil (tes abonnements ou les suggestions), Pour toi, tes fils personnalisés
                tab = base,
                is_home = true,
                home_tab = base,
                tabs = (#tabs > 1) and tabs or nil,
                loader = self:feedLoader(),
                on_open = function(card) self:showPost(card.post) end,
                on_sub = function(card) if card.sub then self:openSub(card.sub) end end,
                on_search = function() self:askSearch() end,
                on_settings = function() self:showSettings(home) end,
                on_card_menu = function(card) self:cardMenu(card) end,
            }
            UIManager:show(home)
            require("reddit_nav").welcome(self.store)
        end)
        if not ok then
            require("logger").warn("Reddit : accueil en cartes impossible, menu :", err)
            self:showMainMenu()
            UI.showError(_("Card home screen failed:\n") .. tostring(err):sub(1, 350))
        end
    end)
end

--- « Recherche » : les trois façons de chercher.
function Views:showSearchMenu()
    UI.showMenu(_("Search"), {
        { text = _("Search posts…"), mandatory = _("Everywhere, or r/pics words"),
          callback = function() self:askPostSearch() end },
        { text = _("Search for a subreddit…"), mandatory = _("With their icon"),
          callback = function() UI.askText(_("Start of the name"), "ask", function(t) self:searchAndShow(t) end) end },
        { text = _("Open a subreddit…"), mandatory = _("By name"),
          callback = function()
              UI.askText(_("Subreddit name"), "AskReddit", function(t)
                  t = t:gsub("^/?r/", ""):gsub("%s+", "")
                  self:openSub(t)
              end)
          end },
    })
end

--- Menu général (≡) : abonnements, suggestions, recherches, réglages.
function Views:showMainMenu()
    local store = self.store
    local entries = {
        { title = _("List feed"), meta = string.format(_("%d subreddits merged"), #store:homeSubs()),
          callback = function() self:showHomeFeed(false) end },
        { title = _("Saved posts"), meta = string.format(_("%d post(s), readable offline"), #Saved.index(store)),
          callback = function() self:showSaved() end },
        { title = _("My feeds"), meta = string.format(_("%d custom feed(s)"), #store:get("feeds", {})),
          callback = function() self:showFeedsMenu() end },
        { title = _("Personal filters"), meta = _("hide words or subreddits"),
          callback = function() self:showFiltersMenu() end },
        { title = _("My subreddits"), meta = string.format(_("%d subscription(s)"), #store:subs()),
          callback = function() self:showFavs() end },
        { title = _("Discover by topic"), meta = _("books, movies, anime, DIY…"),
          callback = function() self:showThemePicker() end },
        { title = _("Suggestions"), meta = _(Config.THEME_LABELS[store:get("theme", "lang")] or ""),
          callback = function() self:showSuggestions() end },
        { title = _("Open a subreddit…"), meta = _("By name, for example pics"),
          callback = function()
              UI.askText(_("Subreddit name"), "AskReddit", function(t)
                  t = t:gsub("^/?r/", ""):gsub("%s+", "")
                  self:openSub(t)
              end)
          end },
        { title = _("Search posts…"), meta = _("Everywhere, or in a subreddit: r/pics words"),
          callback = function() self:askPostSearch() end },
        { title = _("Search for a subreddit…"), meta = _("With their icon"),
          callback = function()
              UI.askText(_("Start of the name"), "ask", function(t) self:searchAndShow(t) end)
          end },
        { title = _("Settings"), meta = _("Source, sorting, images, avatars…"),
          callback = function() self:showSettings() end },
    }
    if self.store:get("thumbs", true) then
        local ok, err = pcall(function()
            local items = {}
            for _i, e in ipairs(entries) do
                table.insert(items, { title = e.title, meta = e.meta, callback = e.callback, no_icon = true, chevron = true })
            end
            UIManager:show(ThumbList:new{
                title = _("Menu"),
                items = items,
                format = function(it) return it.title, it.meta end,
            })
        end)
        if ok then return end
        require("logger").warn("Reddit : menu en cartes impossible, menu classique :", err)
    end
    local items = {}
    for _i, e in ipairs(entries) do
        table.insert(items, { text = e.title, mandatory = e.meta, callback = e.callback })
    end
    UI.showMenu(_("Menu"), items)
end

return Views
