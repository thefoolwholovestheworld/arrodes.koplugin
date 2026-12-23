-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Accueil façon site Reddit : onglets « Pour toi » / « Suivies », puis un fil de
cartes. Chaque carte : icône du subreddit, nom, « il y a 13 min », bouton
« Rejoindre » et « … » ; titre en gras ; grande image arrondie ; pastilles de
score et de commentaires.

La vue s'ouvre tout de suite ; le fil, les icônes et les images arrivent en
arrière-plan (une étape à la fois, l'interface reste utilisable), la page
suivante du fil se charge quand on arrive au bout.
  - toucher le nom ou l'icône : ouvrir le subreddit ; « Rejoindre » : suivre ;
    « … » : actions ; ailleurs sur la carte : ouvrir le post ;
  - toucher l'onglet actif : actualiser ; ≡ : menu (recherche, réglages…) ;
  - balayer vers la gauche / la droite / le haut, ou « Préc. » / « Suiv. » : changer de page ;
  - balayer de haut en bas : fermer.

@module koplugin.reddit.feedview
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local IconWidget = require("ui/widget/iconwidget")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local Async = require("reddit_async")
local Power = require("reddit_power")
local Config = require("reddit_config")
local Images = require("reddit_images")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Avatar = require("reddit_avatar")
local lfs = require("libs/libkoreader-lfs")
local Style = require("reddit_style")
local UI = require("reddit_ui")
local Util = require("reddit_util")
local _ = require("arrodes_gettext")
local Screen = Device.screen

local FeedView = InputContainer:extend{
    is_arrodes = true,         -- reconnu par reddit_power (écran du plugin ouvert)
    tab = "foryou",   -- "foryou" (Pour toi) | "following" (Suivies)
    loader = nil,     -- { feed(tab, force) -> cartes, source, suite?, note | nil, erreur ;
                      --   more() -> cartes, suite? | nil, erreur ;
                      --   media(carte) -> adresse, largeur, hauteur ;
                      --   enrich(posts) ; icon(sub) -> chemin ; image(carte) -> chemin, largeur, hauteur ;
                      --   is_followed(sub) ; toggle_follow(sub) -> bool }
    on_open = nil,       -- function(carte) : ouvrir le post
    on_sub = nil,        -- function(carte) : ouvrir le subreddit
    on_menu = nil,       -- (ancien menu ≡, non utilisé par la barre à trois entrées)
    on_search = nil,     -- function() : « Recherche » (posts, subreddits, ouvrir un subreddit)
    on_settings = nil,   -- function() : « Paramètres »
    on_card_menu = nil,  -- function(carte) : actions « … »
    on_tab = nil,        -- function(tab) : mémoriser l'onglet choisi
    title = nil,         -- nom de l'écran, en petit sous le logo « Arrodes »
    on_filter = nil,     -- function() : bouton filtre (facultatif)
    tabs = nil,          -- { {id=, label=}, ... } : pastilles sous la barre du haut (facultatif)
}

function FeedView:init()
    self.width = Screen:getWidth()
    self.height = Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.covers_fullscreen = true
    self.images = {}
    self.layout = {}
    self.icons = {}        -- sub -> chemin | false (sans icône)
    self.icon_busy = {}    -- sub -> vrai pendant le téléchargement en arrière-plan
    self.async_busy = 0    -- tâches de cet écran en cours ou en attente
    self.token = 0

    self.pad = Screen:scaleBySize(10)
    self.bar_h = math.max(Screen:scaleBySize(68), Style.brandHeight(1))
    self.src_h = 0                      -- plus de ligne de source sous la barre
    self.tab_h = (self.tabs and #self.tabs > 1) and Screen:scaleBySize(46) or 0
    self.tab_off = 1
    self.tab_ensure = true
    self.top_h = self.bar_h + 4 + self.tab_h
    self.footer_h = Screen:scaleBySize(52)
    self.av = Screen:scaleBySize(34)
    self.page = 1
    self.starts = { 1 }
    self.max_pages = Config.MAX_PAGES
    self.items = {}
    self.source_text = ""

    local ok, group = pcall(function() return Device.input.group end)
    if ok and group and Device:hasKeys() then
        self.key_events = {
            Close = { { group.Back } },
            NextPage = { { group.PgFwd } },
            PrevPage = { { group.PgBack } },
        }
    end
    if Device:isTouchDevice() then
        self.ges_events = {
            FeedTap = { GestureRange:new{ ges = "tap", range = self.dimen } },
            FeedSwipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
            FeedHold = { GestureRange:new{ ges = "hold", range = self.dimen } },
        }
    end

    self:setLoading()
    self.feed_pending = self.loader ~= nil and self.loader.feed ~= nil
    self.more_pending = false
    require("reddit_nav").add(self)
    self:buildPage()
    if not self.hold then self:startLoading() end   -- hold : l'appelant lance le chargement
end

function FeedView:freeImages()
    for _i, w in ipairs(self.images or {}) do
        if w.free then pcall(w.free, w) end
    end
    self.images = {}
end

function FeedView:onCloseWidget()
    self.closed = true
    Power.closed()
    Async.cancelWaiting(self)
    self.token = self.token + 1
    self:freeImages()
end

---------------------------------------------------------------- contenu (états)

function FeedView:setLoading()
    self.items = { { kind = "status", text = (self.loader and self.loader.loading_text) or _("Loading feed…") } }
    self.page = 1
    self.starts = { 1 }
    self.max_pages = Config.MAX_PAGES
    self.source_text = _("Loading…")
end

--- Texte de fin de fil : combien de posts, et d'où ils viennent.
function FeedView:endText()
    local n = 0
    for _i, it in ipairs(self.items) do
        if it.kind == "card" then n = n + 1 end
    end
    local src = (self.source_text and self.source_text ~= "") and (" · " .. self.source_text) or ""
    return string.format(_("End of feed: %d posts, nothing more to load"), n) .. src
end

function FeedView:setCards(cards, source, has_more, note)
    self.items = {}
    for _i, c in ipairs(cards) do table.insert(self.items, { kind = "card", card = c }) end
    if #cards == 0 then
        table.insert(self.items, { kind = "status", text = note or _("No posts to display.") })
        has_more = false
    end
    self.source_text = source or ""
    if has_more and self.loader and self.loader.more then
        table.insert(self.items, { kind = "status", tail = true, text = _("Loading more of the feed…") })
        self.more_pending = true
    else
        self.more_pending = false
        if #cards > 0 then table.insert(self.items, { kind = "status", text = self:endText() }) end
    end
    self.page = 1
    self.starts = { 1 }
    self.max_pages = Config.MAX_PAGES
    self:refresh()
    -- recherche et autres listes : un rafraîchissement complet à l'arrivée des
    -- résultats efface les traces du clavier et du message de chargement
    if self.tab == "list" then UIManager:setDirty(self, "full") end
end

function FeedView:setError(err)
    self.items = { { kind = "status", retry = true,
        text = _("Loading failed: ") .. tostring(err or "?") .. "  —  " .. _("tap to retry") } }
    self.more_pending = false
    self.source_text = ""
    self.page = 1
    self.starts = { 1 }
    self:refresh()
    if self.tab == "list" then UIManager:setDirty(self, "full") end
end

---------------------------------------------------------------- barre du haut

local LINE_H = {}      -- hauteurs de ligne déjà mesurées (police:taille:largeur)
local ICON_OK = {}     -- icônes de thème présentes (évite un accès disque à chaque dessin)

--- Pastilles d'onglets sous la barre du haut (Accueil, Pour toi, fils personnalisés…).
function FeedView:buildTabBar()
    local pad = self.pad
    local tabs = self.tabs
    local gap = Screen:scaleBySize(8)
    local avail_w = self.width - pad * 2
    local active = 1
    for i, t in ipairs(tabs) do if t.id == self.tab then active = i end end

    local function chip(label, on)
        local txt = TextWidget:new{ text = Util.truncate(label, 14), face = Style.face("author"),
            fgcolor = on and Blitbuffer.COLOR_WHITE or Style.color("text") }
        return FrameContainer:new{
            background = on and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
            bordersize = 1, color = Style.color("border"), radius = Screen:scaleBySize(16),
            padding = 0, padding_left = Screen:scaleBySize(12), padding_right = Screen:scaleBySize(12),
            padding_top = Screen:scaleBySize(5), padding_bottom = Screen:scaleBySize(5), margin = 0,
            txt,
        }
    end
    local ws, widths = {}, {}
    for i, t in ipairs(tabs) do
        ws[i] = chip(t.label, i == active)
        widths[i] = ws[i]:getSize().w
    end
    local marker_w = chip("‹", false):getSize().w

    local function lastVisible(off)
        local total = (off > 1) and (marker_w + gap) or 0
        local j = off
        while j <= #tabs do
            local need = widths[j] + gap + ((j < #tabs) and (marker_w + gap) or 0)
            if total + need > avail_w and j > off then break end
            total = total + widths[j] + gap
            j = j + 1
        end
        return j - 1
    end
    if self.tab_off > #tabs then self.tab_off = #tabs end
    if self.tab_ensure then
        self.tab_ensure = false
        if active < self.tab_off then self.tab_off = active end
        while self.tab_off < active and lastVisible(self.tab_off) < active do
            self.tab_off = self.tab_off + 1
        end
    end
    local off = self.tab_off
    local last = lastVisible(off)

    local row = HorizontalGroup:new{ align = "center", HorizontalSpan:new{ width = pad } }
    local zones = {}
    local x = pad
    local function add(widget, w, id)
        table.insert(row, widget)
        table.insert(row, HorizontalSpan:new{ width = gap })
        table.insert(zones, { x0 = x, x1 = x + w + gap, id = id })
        x = x + w + gap
    end
    if off > 1 then add(chip("‹", false), marker_w, "<") end
    for i = off, last do add(ws[i], widths[i], tabs[i].id) end
    if last < #tabs then add(chip("›", false), marker_w, ">") end
    self.tab_zones = zones
    return LeftContainer:new{ dimen = Geom:new{ w = self.width, h = self.tab_h }, row }
end

function FeedView:buildTopBar()
    local pad = self.pad
    local bar_h = self.bar_h
    local zones = {}

    -- icône de KOReader (loupe, engrenage) ; si elle manque, un petit symbole de repli
    local icon_sz = Screen:scaleBySize(38)
    local function icon(name, fallback)
        -- l'icône n'existe pas dans tous les thèmes : on vérifie le fichier avant
        local exists = ICON_OK[name]
        if exists == nil then
            exists = false
            for _i, theme in ipairs({ "mdlight", "mdlight_old" }) do
                if lfs.attributes("resources/icons/" .. theme .. "/" .. name .. ".svg", "mode") == "file" then
                    exists = true
                    break
                end
            end
            ICON_OK[name] = exists
        end
        if exists then
            local w = Style.iconWidget({ icon = name }, icon_sz, icon_sz)
            if w then return w end
        end
        return TextWidget:new{ text = fallback, face = Style.face("nav_big"), fgcolor = Style.color("text") }
    end

    local cell_w = icon_sz + Screen:scaleBySize(28)
    local function cell(widget)
        return CenterContainer:new{ dimen = Geom:new{ w = cell_w, h = bar_h - Screen:scaleBySize(10) }, widget }
    end
    local function fileIcon(name, fallback)
        local src = debug.getinfo(1, "S").source or ""
        local dir = src:match("^@(.*)/[^/]*$") or "."
        local w = Style.iconWidget({ file = dir .. "/icons/" .. name .. ".svg" }, icon_sz, icon_sz)
        if w then return w end
        return TextWidget:new{ text = fallback, face = Style.face("nav_big"), fgcolor = Style.color("text") }
    end
    local cells_group = HorizontalGroup:new{ align = "center" }
    if self.on_filter then table.insert(cells_group, cell(fileIcon("filter", "≡"))) end
    table.insert(cells_group, cell(icon("cre.render.reload", "↻")))
    table.insert(cells_group, cell(icon("appbar.search", "?")))
    table.insert(cells_group, cell(icon("appbar.settings", "*")))
    local fp = Screen:scaleBySize(3)
    local pill = FrameContainer:new{
        background = Style.gray(0xF2),
        bordersize = 1, color = Style.color("border"), radius = math.floor(bar_h / 2),
        padding = fp, margin = 0,
        cells_group,
    }
    local pill_w = pill:getSize().w
    local x0 = self.width - pad - pill_w + 1 + fp
    local k = 0
    if self.on_filter then
        zones.filter_x0 = x0 - pad
        k = 1
    end
    zones.refresh_x0 = (k == 0) and (x0 - pad) or (x0 + cell_w * k)
    zones.search_x0 = x0 + cell_w * (k + 1)
    zones.settings_x0 = x0 + cell_w * (k + 2)

    -- logo « Arrodes » sur tous les écrans, nom de l'écran en petit en dessous
    local left = Style.logoLeft()
    local title = Style.brand(self.title, math.max(1, self.width - pill_w - left - pad * 2))
    local title_w = title:getSize().w
    local gap_w = math.max(0, self.width - pad - pill_w - left - title_w)
    local row = HorizontalGroup:new{
        align = "center",
        HorizontalSpan:new{ width = left },
        title,
        HorizontalSpan:new{ width = gap_w },
        pill,
    }
    self.zones = zones
    return LeftContainer:new{ dimen = Geom:new{ w = self.width, h = bar_h }, row }
end

---------------------------------------------------------------- cartes

local function pill(text)
    return FrameContainer:new{
        bordersize = 1, color = Style.color("border"), radius = Screen:scaleBySize(14),
        padding = Screen:scaleBySize(5), margin = 0,
        TextWidget:new{ text = " " .. text .. " ", face = Style.face("meta") },
    }
end

function FeedView:buildStatus(item)
    local pad = self.pad
    return VerticalGroup:new{
        align = "left",
        FrameContainer:new{
            bordersize = 0, padding = pad * 2, margin = 0,
            TextBoxWidget:new{
                text = Util.truncate(item.text or "", 240),
                face = Style.face("body"),
                fgcolor = (item.retry or item.retry_more) and Style.color("text") or Style.color("muted"),
                width = self.width - pad * 4,
                height = Screen:scaleBySize(120),
                height_adjust = true,
            },
        },
        Style.rule(self.width, "band", Screen:scaleBySize(10)),
    }
end

--- Une carte compacte, en 3 niveaux de compacité (1 = confortable, 3 = minimal).
-- buildPage essaie le niveau 1 et ne descend que si la carte ne tient pas dans la
-- place restante : les cartes s'empilent donc sans laisser de vide en bas de page.
--   niveau 1 : petite miniature à gauche, titre (3 lignes), extrait (2 lignes), votes ;
--   niveau 2 : mini-miniature, titre (2 lignes), votes ;
--   niveau 3 : pas d'image, titre (1 ligne), votes.
function FeedView:buildCard(item, avail, level)
    level = level or 1
    local card = item.card
    local loader = self.loader or {}
    local pad = self.pad
    local vpad = Style.space(level == 1 and 4 or 2)
    local cw = self.width - pad * 4
    local gap = pad
    local sub = card.sub or "?"

    ------------------------------------------------ en-tête : (r) r/sub • il y a …
    local av = Screen:scaleBySize(level == 1 and 26 or 22)
    local avatar
    local icon_path = self.icons[sub]
    if icon_path then
        local bb, shared = Images.fitted(icon_path, av - 2, av - 2)
        if bb then
            local img = ImageWidget:new{
                image = bb, image_disposable = not shared, alpha = true,
                width = bb:getWidth(), height = bb:getHeight(), scale_factor = 0,
            }
            table.insert(self.images, img)
            avatar = FrameContainer:new{
                background = Style.color("white"),
                bordersize = 1, color = Style.color("text"), radius = math.floor(av / 2),
                padding = 0, margin = 0, width = av, height = av,
                CenterContainer:new{ dimen = Geom:new{ w = av - 2, h = av - 2 }, img },
            }
        end
    end
    if not avatar then
        avatar = FrameContainer:new{
            background = Style.color("white"),
            bordersize = 1, color = Style.color("text"), radius = math.floor(av / 2),
            padding = 0, margin = 0, width = av, height = av,
            CenterContainer:new{
                dimen = Geom:new{ w = av - 2, h = av - 2 },
                TextWidget:new{ text = tostring(sub):sub(1, 1):upper(), face = Style.face("meta"),
                    fgcolor = Style.color("text") },
            },
        }
    end
    local name_max = math.max(Screen:scaleBySize(60), cw - av - gap)
    local name = TextWidget:new{ text = "r/" .. sub, face = Style.face("author"), max_width = name_max }
    local left = HorizontalGroup:new{ align = "center", avatar, HorizontalSpan:new{ width = gap }, name }
    if card.ago and card.ago ~= "" and name_max - name:getSize().w > Screen:scaleBySize(60) then
        table.insert(left, TextWidget:new{
            text = "  •  " .. card.ago, face = Style.face("meta"), fgcolor = Style.color("muted"),
            max_width = name_max - name:getSize().w,
        })
    end
    local header = FrameContainer:new{
        bordersize = 0, padding = 0, margin = 0,
        padding_left = pad, padding_right = pad, padding_top = vpad * 2, padding_bottom = 0,
        left,
    }
    local zone = { header_h = header:getSize().h }

    ------------------------------------------------ média
    local src, mw, mh
    if loader.media then src, mw, mh = loader.media(card) else src, mw, mh = card.media_src, card.media_w, card.media_h end
    local dw = (card.media_path and card.media_dw) or mw
    local dh = (card.media_path and card.media_dh) or mh
    local known = dw and dh and dw > 0 and dh > 0
    local aspect = known and (dh / dw) or 1
    -- image introuvable (supprimée chez Reddit) : pas de cadre vide, le texte prend la place
    local show_img = src and level < 3 and not card.media_failed

    ------------------------------------------------ texte
    local kind = loader.kind and loader.kind(card) or card.kind

    -- hauteur d'une ligne de cette police (mesurée, pas devinée)
    local function lineH(face, w)
        local key = tostring(face and face.font) .. ":" .. tostring(face and face.size) .. ":" .. w
        local h = LINE_H[key]
        if h then return h end
        local probe = TextBoxWidget:new{ text = "Ag", face = face, width = w }
        h = probe:getSize().h
        pcall(function() probe:free() end)
        LINE_H[key] = h
        return h
    end
    -- texte limité à `lines` lignes (le widget n'est plafonné que s'il dépasse)
    local function limited(text, face, w, lines, fg)
        local lh = lineH(face, w)
        local max_h = lh * lines + math.floor(lh / 2)
        local tw = TextBoxWidget:new{ text = text, face = face, width = w, fgcolor = fg }
        if tw:getSize().h <= max_h then return tw end
        pcall(function() tw:free() end)
        return TextBoxWidget:new{
            text = text, face = face, width = w, fgcolor = fg,
            height = max_h, height_adjust = true, height_overflow_show_ellipsis = true,
        }
    end

    local function textBlock(w)
        local col = VerticalGroup:new{ align = "left" }
        local title_lines = (level == 1 and 3) or (level == 2 and 2) or 1
        local is_read = self.loader and self.loader.is_read and self.loader.is_read(card)
        table.insert(col, limited(Util.truncate(card.title or "", 220), Style.face("title"), w, title_lines,
            is_read and Style.color("read") or nil))
        if level == 1 then
            local extra_txt
            if card.snippet and card.snippet ~= "" then
                extra_txt = Util.truncate(card.snippet, 200)
            elseif not src and card.domain and card.domain ~= "" then
                extra_txt = Util.truncate(card.domain, 60)
            end
            if extra_txt then
                table.insert(col, VerticalSpan:new{ width = Style.space(2) })
                table.insert(col, limited(extra_txt, Style.face("meta"), w, 2, Style.color("muted")))
            end
        end
        local row = HorizontalGroup:new{ align = "center" }
        table.insert(row, TextWidget:new{ text = "↑", face = Style.face("title"), fgcolor = Style.color("text") })
        table.insert(row, HorizontalSpan:new{ width = Screen:scaleBySize(4) })
        table.insert(row, TextWidget:new{ text = tostring(card.score or 0), face = Style.face("author"),
            fgcolor = Style.color("text") })
        table.insert(row, HorizontalSpan:new{ width = Screen:scaleBySize(14) })
        do
            local ic
            local src = debug.getinfo(1, "S").source or ""
            local dir = src:match("^@(.*)/[^/]*$") or "."
            local w = Style.iconWidget({ file = dir .. "/icons/comment.svg" },
                Screen:scaleBySize(20), Screen:scaleBySize(20))
            if w then ic = w end
            if ic then table.insert(row, ic) else table.insert(row, HorizontalSpan:new{ width = 1 }) end
        end
        table.insert(row, HorizontalSpan:new{ width = Screen:scaleBySize(6) })
        table.insert(row, TextWidget:new{ text = tostring(card.num_comments or 0) .. " " .. _("com."),
            face = Style.face("author"), fgcolor = Style.color("text") })
        local tag = (kind == "video" and _("Video")) or nil
        if tag and level < 3 then
            table.insert(row, HorizontalSpan:new{ width = Screen:scaleBySize(12) })
            table.insert(row, FrameContainer:new{
                background = Style.gray(0xDD), bordersize = 0, radius = Screen:scaleBySize(12),
                padding = Screen:scaleBySize(3), margin = 0,
                TextWidget:new{ text = " " .. tag .. " ", face = Style.face("meta"),
                    fgcolor = Style.color("muted") },
            })
        end
        if card.meta_text then          -- carte de subreddit : abonnés / état, pas de score
            row = HorizontalGroup:new{ align = "center",
                TextWidget:new{ text = card.meta_text, face = Style.face("author"),
                    fgcolor = Style.color("text"), max_width = w } }
            if card.followed then
                table.insert(row, HorizontalSpan:new{ width = Screen:scaleBySize(12) })
                table.insert(row, FrameContainer:new{
                    background = Style.gray(0xDD), bordersize = 0, radius = Screen:scaleBySize(12),
                    padding = Screen:scaleBySize(3), margin = 0,
                    TextWidget:new{ text = " " .. _("Following") .. " ", face = Style.face("meta"),
                        fgcolor = Style.color("muted") },
                })
            end
        end
        table.insert(col, VerticalSpan:new{ width = Style.space(level == 1 and 5 or 3) })
        table.insert(col, row)
        return col
    end

    ------------------------------------------------ image : cadre + contenu (ou message d'attente)
    local function imageBox(box_w, box_h)
        local inner
        if card.media_path then
            local fw, fh = box_w - 2, box_h - 2
            local iw, ih = fw, fh
            if known then
                local sc = math.min(fw / dw, fh / dh)
                iw, ih = math.max(1, math.floor(dw * sc)), math.max(1, math.floor(dh * sc))
            end
            local bb, shared = Images.fitted(card.media_path, iw, ih)
            if bb then
                local img = ImageWidget:new{
                    image = bb, image_disposable = not shared, alpha = true,
                    width = bb:getWidth(), height = bb:getHeight(), scale_factor = 0,
                }
                table.insert(self.images, img)
                inner = img
            elseif loader.more_sources and loader.more_sources(card) then
                card.media_try = (card.media_try or 1) + 1
                card.media_path, card.media_dw, card.media_dh = nil, nil, nil
                card.media_failed, card.media_loading = nil, nil
                UIManager:scheduleIn(0.1, function()
                    if not self.closed then self:startLoading() end
                end)
                inner = TextWidget:new{ text = "…", face = Style.face("small"),
                    fgcolor = Style.color("muted"), max_width = box_w - 8 }
            else
                local why = Images.failReason(card.media_path)
                inner = TextBoxWidget:new{
                    text = why and (_("[unreadable: ") .. why .. "]") or _("[unreadable image]"),
                    face = Style.face("small"), fgcolor = Style.color("muted"),
                    width = box_w - 8, alignment = "center",
                }
            end
        else
            inner = TextWidget:new{
                text = card.media_failed and _("[unavailable]") or "…",
                face = Style.face("small"), fgcolor = Style.color("muted"), max_width = box_w - 8,
            }
        end
        return FrameContainer:new{
            background = Style.color("band"),
            bordersize = 1, color = Style.color("border"), radius = Screen:scaleBySize(8),
            padding = 0, margin = 0, width = box_w, height = box_h,
            CenterContainer:new{ dimen = Geom:new{ w = box_w - 2, h = box_h - 2 }, inner },
        }
    end

    local group = VerticalGroup:new{ align = "left", header }
    local body
    if show_img then
        -- petite miniature à GAUCHE (toujours, paysage ou portrait), texte à sa droite
        local col_w = math.floor(cw * (level == 1 and 0.26 or 0.18))
        local lo, hi
        local ik = Style.imgScale()
        if level == 1 then lo, hi = Screen:scaleBySize(60 * ik), Screen:scaleBySize(96 * ik)
        else lo, hi = Screen:scaleBySize(48 * ik), Screen:scaleBySize(56 * ik) end
        local box_h = math.max(lo, math.min(math.floor(col_w * aspect), hi))
        body = HorizontalGroup:new{
            align = "top",
            imageBox(col_w, box_h),
            HorizontalSpan:new{ width = gap },
            textBlock(cw - col_w - gap),
        }
    else
        body = textBlock(cw)
    end
    table.insert(group, FrameContainer:new{
        bordersize = 0, padding = 0, margin = 0,
        padding_left = pad, padding_right = pad, padding_top = vpad, padding_bottom = vpad * 2,
        body,
    })

    local frame = FrameContainer:new{
        background = Style.gray(0xF4),
        bordersize = 1, color = Style.color("border"), radius = Screen:scaleBySize(12),
        padding = 0, margin = 0, width = self.width - pad * 2,
        group,
    }
    local top_gap = Style.space(level == 1 and 6 or 4)
    local outer = FrameContainer:new{
        bordersize = 0, padding = 0, margin = 0,
        padding_left = pad, padding_right = pad, padding_top = top_gap, padding_bottom = 0,
        frame,
    }
    zone.header_h = zone.header_h + top_gap + 1
    return outer, zone
end

function FeedView:buildBlock(item, avail, level)
    if item.kind == "card" then
        local ok, w, zone = pcall(self.buildCard, self, item, avail, level)
        if ok and w then return w, zone end
        pcall(function() require("logger").warn("Reddit : carte impossible :", w) end)
        return self:buildStatus({ text = _("Error displaying a card: ") .. tostring(w):sub(1, 200) }), nil
    end
    return self:buildStatus(item), nil
end

---------------------------------------------------------------- page

function FeedView:buildPage()
    self:freeImages()
    self.layout = {}
    local avail = self.height - self.top_h - self.footer_h
    local group = VerticalGroup:new{ align = "left", self:buildTopBar() }
    if self.tab_h > 0 then
        table.insert(group, self:buildTabBar())
        table.insert(group, VerticalSpan:new{ width = self.top_h - self.bar_h - self.tab_h })
    else
        table.insert(group, VerticalSpan:new{ width = self.top_h - self.bar_h })
    end

    local function dropImagesFrom(n0)
        for j = #self.images, n0 + 1, -1 do
            local w = self.images[j]
            if w and w.free then pcall(w.free, w) end
            table.remove(self.images, j)
        end
    end

    -- page limite : on réserve la place du bouton « Charger plus »
    local cap_page = self.page >= (self.max_pages or Config.MAX_PAGES)
    local more_item = { kind = "status", loadmore = true, text = "▼  " .. _("Load more") .. "  ▼" }
    local more_w, more_h
    if cap_page then
        more_w = self:buildStatus(more_item)
        more_h = more_w:getSize().h
        avail = avail - more_h
    end

    -- 1) on tasse : chaque carte essaie le niveau 1 (confortable), puis 2, puis 3
    --    (minimal) tant qu'elle ne tient pas dans la place restante
    local blocks = {}
    local used, n = 0, 0
    local i = self.starts[self.page] or 1
    while i <= #self.items do
        local item = self.items[i]
        local nimg = #self.images
        local maxlevel = (item.kind == "card") and 3 or 1
        local w, zone, h
        local sig
        if item.kind == "card" then
            local c = item.card
            sig = table.concat({ tostring(c.media_path), tostring(c.media_dh), tostring(c.media_failed),
                tostring(c.followed), tostring(c.snippet and #c.snippet), tostring(#(c.title or "")) }, "|")
            if item.hsig ~= sig then item.hsig, item.hcache = sig, {} end
        end
        for level = 1, maxlevel do
            local known = item.hcache and item.hcache[level]
            if known and level < maxlevel and used + known > avail then
                h = known                                  -- on sait déjà que ce niveau ne tient pas
            else
                if level > 1 then dropImagesFrom(nimg) end
                w, zone = self:buildBlock(item, avail, level)
                h = w:getSize().h
                if item.hcache then item.hcache[level] = h end
                if used + h <= avail then break end
            end
        end
        if used + h > avail and n > 0 then
            dropImagesFrom(nimg)
            break
        end
        table.insert(blocks, { w = w, h = h, zone = zone, idx = i })
        used = used + h
        n = n + 1
        i = i + 1
    end

    -- 2) s'il reste de la place et que la page n'est pas la dernière, on la répartit
    --    entre les cartes : plus de vide en bas
    local extra = 0
    if i <= #self.items and n > 0 and avail - used > 0 then
        extra = math.floor((avail - used) / n)
    end
    local y = self.top_h
    for _i, b in ipairs(blocks) do
        if extra > 0 then table.insert(group, VerticalSpan:new{ width = extra }) end
        table.insert(group, b.w)
        local entry = { y0 = y, y1 = y + extra + b.h, idx = b.idx }
        if b.zone then entry.header_y1 = y + extra + b.zone.header_h end
        table.insert(self.layout, entry)
        y = y + extra + b.h
    end
    self.capped_here = false
    if cap_page and i <= #self.items then
        -- 10 pages affichées : la suite attend l'appui sur « Charger plus »
        self.capped_here = true
        self.cap_next = i
        self.starts[self.page + 1] = nil
        self.total = nil
        table.insert(group, more_w)
        table.insert(self.layout, { y0 = y, y1 = y + more_h, idx = 0, item = more_item })
    elseif i <= #self.items then
        self.starts[self.page + 1] = i
        self.total = nil
    else
        self.starts[self.page + 1] = nil
        if self.more_pending or self.feed_pending then
            self.total = nil
        else
            self.total = self.page
        end
    end

    Style.fillTo(group, self.height - self.footer_h)
    local footer = Style.footer(self.width, self.footer_h, self.page, self.total,
        self.page > 1, self.starts[self.page + 1] ~= nil, tostring(self.page), true)
    local body = FrameContainer:new{
        background = Style.color("white"),
        bordersize = 0, padding = 0, margin = 0,
        width = self.width, height = self.height - self.footer_h,
        group,
    }
    self[1] = FrameContainer:new{
        background = Style.color("white"),
        bordersize = 0, padding = 0, margin = 0,
        width = self.width, height = self.height,
        VerticalGroup:new{ align = "left", body, footer },
    }
end

function FeedView:refresh()
    self:buildPage()
    -- « partial » : texte plus net que « ui » (le mode rapide laisse le texte pâle)
    UIManager:setDirty(self, function() return Power.refreshMode(), self.dimen end)
end

--- Vrai si la personne vient de toucher l'écran (moins de 1,5 s).
function FeedView:recentlyTouched()
    return self.last_touch ~= nil and os.clock() - self.last_touch < 1.5
end

function FeedView:goTo(page)
    if page < 1 or not self.starts[page] or page == self.page then return true end
    self.last_touch = os.clock()
    self.page = page
    Async.cancelWaiting(self)
    self:refresh()
    self:startLoading()
    return true
end

--- Saut de plusieurs pages (flèches du pied de page). Vers l'avant, les pages
-- intermédiaires sont mises en page une à une pour connaître où commence la suivante.
function FeedView:jumpPages(delta)
    local start = self.page
    if delta < 0 then return self:goTo(math.max(1, self.page + delta)) end
    local target, guard = self.page + delta, 0
    while self.page < target and self.starts[self.page + 1] and guard < 300 do
        guard = guard + 1
        self.page = self.page + 1
        if self.page < target then self:buildPage() end
    end
    if self.page ~= start then
        Async.cancelWaiting(self)
        self:refresh()
        self:startLoading()
    end
    return true
end

function FeedView:onNextPage() return self:goTo(self.page + 1) end
function FeedView:onPrevPage() return self:goTo(self.page - 1) end

function FeedView:onClose()
    UIManager:close(self)
    return true
end

function FeedView:onFeedSwipe(_arg, ges)
    -- glisser de haut en bas (au milieu de l'écran : les bords gardent la luminosité) : fermer
    if ges and ges.direction == "south" then
        local x = ges.pos and ges.pos.x
        if x and x >= self.width / 8 and x <= self.width * 7 / 8 then
            return self:onClose()
        end
        return false
    end
    local step = Util.swipeStep(ges, self.width)
    if step then return self:goTo(self.page + step) end
    return false
end

--- Recharge le fil de l'onglet courant (token : annule le chargement en cours).
function FeedView:reload(force)
    self.token = self.token + 1
    self.loading = false
    Async.cancelWaiting(self)       -- images/icônes en attente de l'ancien onglet : inutiles
    self.force_next = force or false
    self.feed_pending = self.loader ~= nil and self.loader.feed ~= nil
    self.more_pending = false
    self:setLoading()
    self:refresh()
    self:startLoading()
end

function FeedView:switchTab(tab)
    if tab == self.tab then
        self:reload(true)       -- toucher l'onglet actif : actualiser
        return
    end
    self.tab = tab
    self.tab_ensure = true
    if self.on_tab then pcall(self.on_tab, tab) end
    self:reload(false)
end

function FeedView:onFeedTap(_arg, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    local z = self.zones or {}

    if self.tab_h > 0 and pos.y >= self.bar_h and pos.y < self.top_h then
        for _i, tz in ipairs(self.tab_zones or {}) do
            if pos.x >= tz.x0 and pos.x < tz.x1 then
                if tz.id == "<" then
                    self.tab_off = math.max(1, self.tab_off - 1); self:refresh()
                elseif tz.id == ">" then
                    self.tab_off = self.tab_off + 1; self:refresh()
                else
                    self:switchTab(tz.id)
                end
                return true
            end
        end
        return true
    end
    if pos.y < self.top_h then
        if pos.x < Style.logoRight() then
            require("reddit_nav").goHome()                 -- « Arrodes » : accueil
        elseif pos.x >= (z.settings_x0 or self.width) then
            if self.on_settings then UI.safe(self.on_settings) end
        elseif pos.x >= (z.search_x0 or self.width) then
            if self.on_search then UI.safe(self.on_search) end
        elseif pos.x >= (z.refresh_x0 or self.width) then
            self:reload(true)                              -- bouton actualiser
        elseif z.filter_x0 and pos.x >= z.filter_x0 and self.on_filter then
            UI.safe(self.on_filter)                        -- bouton filtre
        else
            self:reload(true)                              -- reste de la barre : actualiser
        end
        return true
    end
    if pos.y >= self.height - self.footer_h then
        if pos.x < self.width / 3 then return self:jumpPages(-5) end
        if pos.x > self.width * 2 / 3 then return self:jumpPages(5) end
        return true
    end

    for _i, l in ipairs(self.layout) do
        if pos.y >= l.y0 and pos.y < l.y1 then
            local item = l.item or self.items[l.idx]
            if not item then break end
            if item.loadmore then return self:loadMorePages() end
            if item.kind == "status" then
                if item.retry then
                    pcall(function() require("reddit_redlib").resetDown() end)
                    self:reload(true)
                elseif item.retry_more then
                    item.retry_more = nil
                    item.text = _("Loading more of the feed…")
                    self.more_pending = true
                    self:refresh()
                    self:startLoading()
                end
            else
                local card = item.card
                if l.header_y1 and pos.y < l.header_y1 then
                    if self.on_sub then UI.safe(self.on_sub, card) end
                elseif self.on_open then
                    UI.safe(self.on_open, card)
                    self:scheduleRefresh()                      -- le post ouvert passe en grisé au retour
                end
            end
            break
        end
    end
    return true
end

--- Appui long sur une carte : menu (ouvrir, ouvrir le subreddit, suivre / ne plus suivre).
function FeedView:onFeedHold(_arg, ges)
    local pos = ges and ges.pos
    if pos and pos.y >= self.height - self.footer_h then
        -- appui long sur une flèche : première page / fin du fil chargé
        if pos.x < self.width / 3 then return self:jumpPages(-100000) end
        if pos.x > self.width * 2 / 3 then return self:jumpPages(100000) end
        return true
    end
    if not pos or pos.y < self.top_h then return true end
    for _i, l in ipairs(self.layout) do
        if pos.y >= l.y0 and pos.y < l.y1 then
            local item = self.items[l.idx]
            if item and item.kind == "card" and self.on_card_menu then
                UI.safe(self.on_card_menu, item.card)
            end
            break
        end
    end
    return true
end

---------------------------------------------------------------- chargement en arrière-plan

local function isTop(self)
    local ok, top = pcall(function() return UIManager:getTopmostVisibleWidget() end)
    if not ok or not top then return true end
    return top == self or top.is_hint == true
end

--- Redessine la page UNE fois pour plusieurs arrivées proches (icônes, images).
function FeedView:scheduleRefresh()
    if self.refresh_pending then return end
    self.refresh_pending = true
    local function go()
        if self.closed then self.refresh_pending = false; return end
        if not isTop(self) then return UIManager:scheduleIn(1.5, go) end   -- un post est ouvert
        self.refresh_pending = false
        self:refresh()
    end
    -- aucune attente : redessin dès l'arrivée (les arrivées simultanées sont regroupées)
    UIManager:nextTick(go)
end

function FeedView:isVisible(idx)
    for _i, l in ipairs(self.layout) do
        if l.idx == idx then return true end
    end
    return false
end

--- Indices à préparer : cartes de la page affichée, puis des 8 suivantes.
function FeedView:workOrder(visible_only)
    local order = {}
    local last = 0
    for _i, l in ipairs(self.layout) do
        if l.idx > 0 then table.insert(order, l.idx); last = math.max(last, l.idx) end
    end
    if not visible_only and not self.capped_here then
        local n = 0
        for i = last + 1, #self.items do
            if self.items[i].kind == "card" then
                table.insert(order, i)
                n = n + 1
                if n >= 8 then break end
            end
        end
    end
    return order
end

--- Prochain travail : "enrich", lot de cartes | "image", carte | "icon", liste de
-- subreddits | nil. Les images passent avant les icônes (ce qu'on regarde d'abord) ;
-- les icônes d'une page sont chargées d'un coup, avec un seul redessin.
function FeedView:nextWork(visible_only)
    local loader = self.loader
    local order = self:workOrder(visible_only)
    local async_enrich = loader.enrich_async ~= nil
    if loader.enrich or async_enrich then
        local batch = {}
        for _i, idx in ipairs(order) do
            local it = self.items[idx]
            if it and it.kind == "card" and not it.card.enriched then table.insert(batch, it.card) end
        end
        if #batch > 0 then return "enrich", batch end
    end
    if loader.image_async or loader.image then
        for _i, idx in ipairs(order) do
            local it = self.items[idx]
            if it and it.kind == "card" then
                local c = it.card
                -- l'adresse de la bonne image n'est connue qu'après l'enrichissement
                local ready = not async_enrich or c.enrich_done
                if ready and not c.media_path and not c.media_failed and not c.media_loading then
                    local src = loader.media and loader.media(c) or c.media_src
                    if src then return "image", c, idx end
                end
            end
        end
    end
    if loader.icon_async or loader.icon then
        local subs, seen = {}, {}
        for _i, idx in ipairs(order) do
            local it = self.items[idx]
            local sub = it and it.kind == "card" and it.card.sub
            if sub and not seen[sub] and self.icons[sub] == nil and not self.icon_busy[sub] then
                seen[sub] = true
                table.insert(subs, sub)
            end
        end
        if #subs > 0 then return "icon", subs end
    end
    return nil
end

--- Bouton « Charger plus » : 10 pages de plus (déjà chargées, ou à récupérer).
function FeedView:loadMorePages()
    if not self.cap_next then return true end
    self.max_pages = (self.max_pages or Config.MAX_PAGES) + Config.MAX_PAGES
    self.starts[self.page + 1] = self.cap_next
    self.cap_next = nil
    self.capped_here = false
    self.last_touch = os.clock()
    self.page = self.page + 1
    Async.cancelWaiting(self)
    self:refresh()
    self:startLoading()
    return true
end

--- Faut-il encore charger des posts en arrière-plan pour remplir les pages permises ?
-- (estimation d'après les pages déjà mises en page ; au-delà, on attend le bouton)
function FeedView:needMore()
    local limit = self.max_pages or Config.MAX_PAGES
    local seen = #self.starts - 1
    local per = (seen >= 1) and ((self.starts[#self.starts] - 1) / seen) or 3
    local cards = 0
    for _i, it in ipairs(self.items) do
        if it.kind == "card" then cards = cards + 1 end
    end
    return cards < per * limit
end

--- Charge le lot suivant du fil et l'insère avant le bloc de fin.
function FeedView:fetchMore()
    local tail
    for i, it in ipairs(self.items) do
        if it.tail then tail = i; break end
    end
    if not tail then self.more_pending = false; return end
    local ok, cards, has_more = pcall(self.loader.more)
    if ok and cards then
        -- on écarte les posts déjà affichés ; si rien de neuf, c'est la fin du fil
        local have = {}
        for _i, it in ipairs(self.items) do
            local id = it.kind == "card" and it.card.post and it.card.post.id
            if id then have[tostring(id)] = true end
        end
        local fresh = {}
        for _i, c in ipairs(cards) do
            local id = c.post and c.post.id
            if not (id and have[tostring(id)]) then table.insert(fresh, c) end
        end
        if #fresh == 0 then has_more = false end
        cards = fresh
        for k, c in ipairs(cards) do table.insert(self.items, tail + k - 1, { kind = "card", card = c }) end
        if not has_more then
            for _i, it in ipairs(self.items) do
                if it.tail then it.tail = nil; it.text = self:endText(); break end
            end
            self.more_pending = false
        end
    else
        local it = self.items[tail]
        it.retry_more = true
        it.text = _("Could not load more: ") .. tostring(ok and has_more or cards or "?")
            .. "  —  " .. _("tap to retry")
        self.more_pending = false
    end
    for _i, l in ipairs(self.layout) do
        if l.idx >= tail then self:refresh(); return end
    end
    if self.starts[self.page + 1] == nil then self:refresh() end
end

--- Une étape à la fois : fil, puis icônes et images de la page affichée, puis
-- la suite du fil si on est au bout, puis les images des cartes suivantes.
function FeedView:startLoading()
    if not self.loader or self.loading then return end
    local token = self.token

    local function work(job, a, b)
        if job == "enrich" then
            local posts = {}
            for _i, c in ipairs(a) do
                c.enriched = true
                if c.post then table.insert(posts, c.post) end
            end
            if self.loader.enrich_async then
                -- en arrière-plan : l'écran reste libre, un seul redessin à l'arrivée
                self.async_busy = self.async_busy + 1
                local function reset()
                    for _i, c in ipairs(a) do c.enriched = nil end
                end
                local started = pcall(self.loader.enrich_async, posts, function()
                    self.async_busy = self.async_busy - 1
                    for _i, c in ipairs(a) do c.enrich_done = true end
                    if self.closed or token ~= self.token then return end   -- onglet changé entre-temps
                    self:scheduleRefresh()
                    self:startLoading()                       -- les images peuvent partir
                end, self, function()                         -- annulée avant de démarrer
                    self.async_busy = self.async_busy - 1
                    reset()
                end)
                if not started then
                    self.async_busy = self.async_busy - 1
                    for _i, c in ipairs(a) do c.enrich_done = true end
                end
            else
                pcall(self.loader.enrich, posts)
                for _i, c in ipairs(a) do c.enrich_done = true end
                self:refresh()
            end
        elseif job == "icon" then
            if self.loader.icon_async then
                for _i, sub in ipairs(a) do
                    self.icon_busy[sub] = true
                    self.async_busy = self.async_busy + 1
                    pcall(self.loader.icon_async, sub, function(path)
                        self.async_busy = self.async_busy - 1
                        self.icon_busy[sub] = nil
                        if self.closed then return end
                        self.icons[sub] = path or false
                        if path and token == self.token then self:scheduleRefresh() end
                    end, self, function()                     -- annulée avant de démarrer
                        self.async_busy = self.async_busy - 1
                        self.icon_busy[sub] = nil
                    end)
                end
            else
                local any = false
                for _i, sub in ipairs(a) do
                    local ok, path = pcall(self.loader.icon, sub)
                    self.icons[sub] = (ok and path) or false
                    if ok and path then any = true end
                end
                if any then self:refresh() end
            end
        elseif self.loader.image_async then
            a.media_loading = true
            self.async_busy = self.async_busy + 1
            local started = pcall(self.loader.image_async, a, function(path, w, h)
                self.async_busy = self.async_busy - 1
                a.media_loading = nil
                if self.closed then return end
                if path then
                    a.media_path, a.media_dw, a.media_dh = path, w, h
                else
                    a.media_failed = true
                end
                if token ~= self.token then return end       -- onglet changé entre-temps
                if self.items[b] and self.items[b].card == a and self:isVisible(b) then self:scheduleRefresh() end
            end, self, function()
                self.async_busy = self.async_busy - 1
                a.media_loading = nil
            end)
            if not started then
                self.async_busy = self.async_busy - 1
                a.media_loading = nil
                a.media_failed = true
            end
        else
            local ok, path, w, h = pcall(self.loader.image, a)
            if ok and path then
                a.media_path, a.media_dw, a.media_dh = path, w, h
            else
                a.media_failed = true
            end
            if self:isVisible(b) then self:refresh() end
        end
    end

    local step
    step = function()
        if self.closed then self.loading = false; return end
        if token ~= self.token then return end        -- un rechargement a pris le relais
        if not isTop(self) then return UIManager:scheduleIn(1.5, step) end

        if self.feed_pending then
            self.feed_pending = false
            local force = self.force_next
            self.force_next = false
            -- la requête bloque l'écran : on dessine d'abord le message de chargement
            -- (« full » sur une recherche : efface le clavier et l'ancien écran)
            UIManager:setDirty(self, self.tab == "list" and "full" or "ui")
            UIManager:forceRePaint()
            local ok, cards, source, has_more, note = pcall(self.loader.feed, self.tab, force)
            if ok and cards then
                self:setCards(cards, source, has_more, note)
            else
                self:setError(ok and source or cards)
            end
            return UIManager:scheduleIn(0.01, step)
        end

        -- assez de téléchargements en cours : on attend qu'il en reste moins, pour que
        -- les images de la page affichée (ajoutées ensuite) ne fassent pas la queue
        if self.async_busy >= 6 then return UIManager:scheduleIn(0.5, step) end

        local job, a, b = self:nextWork(true)
        if job then
            work(job, a, b)
        elseif self.more_pending and self.starts[self.page + 1] == nil and not self.capped_here then
            self:fetchMore()
        else
            job, a, b = self:nextWork(false)
            if job then
                work(job, a, b)
            elseif self.more_pending and self:needMore() then
                -- préchargement non urgent, mais bloquant : on attend que la lecture se calme
                if self:recentlyTouched() then return UIManager:scheduleIn(0.8, step) end
                self:fetchMore()
            else
                self.loading = false
                return
            end
        end
        UIManager:scheduleIn(0.01, step)
    end

    self.loading = true
    UIManager:scheduleIn(0.02, step)
end

return FeedView
