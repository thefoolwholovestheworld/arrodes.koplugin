-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Liste en cartes : miniature (ou icône) à gauche, titre en clair, infos en gris
(comme Red3D). Sert pour les posts, les subreddits et la page d'accueil.

Le Menu de KOReader ne sait pas afficher d'image par ligne : ce widget dessine
sa propre liste paginée.
  - toucher une ligne : l'ouvre (elle s'assombrit tout de suite, pour confirmer) ;
  - appui long : action secondaire de la ligne (hold_callback) ;
  - balayer, ou toucher « Préc. » / « Suiv. » : changer de page ; × : fermer.

La page s'affiche tout de suite ; les miniatures arrivent ensuite une par une
(chargement en arrière-plan via `loader`), la page suivante est préchargée, et
tout reste en cache sur le disque.

@module koplugin.reddit.thumblist
]]

local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Async = require("reddit_async")
local Power = require("reddit_power")
local Config = require("reddit_config")
local Avatar = require("reddit_avatar")
local Images = require("reddit_images")
local Style = require("reddit_style")
local UI = require("reddit_ui")
local Util = require("reddit_util")
local _ = require("arrodes_gettext")
local Screen = Device.screen

local ThumbList = InputContainer:extend{
    is_arrodes = true,         -- reconnu par reddit_power (écran du plugin ouvert)
    title = "",
    subtitle = nil,
    items = nil,    -- { { callback, hold_callback, post | loadable, avatar_name, no_icon, chevron, ... }, ... }
    format = nil,   -- function(item) -> titre, infos (texte ou { { text, bold }, ... })
    loader = nil,   -- { enrich = function(posts), fetch = function(item) -> chemin | nil }
}

function ThumbList:init()
    self.items = self.items or {}
    self.width = Screen:getWidth()
    self.height = Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.covers_fullscreen = true
    self.images = {}

    self.pad = Screen:scaleBySize(8)
    self.title_h = Style.brandHeight((self.subtitle and self.subtitle ~= "") and 2 or 1)
    self.footer_h = Screen:scaleBySize(52)
    self.thumb = Screen:scaleBySize(56)

    local all_plain = #self.items > 0
    for _i, it in ipairs(self.items) do
        if not it.no_icon then all_plain = false; break end
    end
    local min_row = all_plain and Screen:scaleBySize(72) or (self.thumb + self.pad * 3)
    local avail = self.height - self.title_h - self.footer_h
    local per_page = math.max(3, math.floor(avail / min_row))
    self.per_page = per_page
    self.row_h = math.floor(avail / per_page)
    -- 10 pages à la fois : le reste attend l'appui sur « Charger plus »
    self.chunk = Config.MAX_PAGES * per_page
    self.pending = {}
    for _i, it in ipairs(self.items) do table.insert(self.pending, it) end
    self.items = {}
    self:takeChunk()
    self.pages = math.max(1, math.ceil(#self.items / per_page))
    self.page = 1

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
            ThumbTap = { GestureRange:new{ ges = "tap", range = self.dimen } },
            ThumbSwipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
            ThumbHold = { GestureRange:new{ ges = "hold", range = self.dimen } },
        }
    end

    self:buildPage()
    self:startLoading()
    require("reddit_nav").add(self)
end

--- « partial » : texte net (le mode rapide « ui » le laisse pâle), sans le flash noir
-- d'un rafraîchissement complet. La liste couvre tout l'écran (Style.fillTo).
--- Passe au maximum 10 pages d'éléments de `pending` vers `items` ; s'il en reste,
-- le dernier élément est le bouton « Charger plus ».
function ThumbList:takeChunk()
    local n = #self.pending
    local take = (n > self.chunk) and (self.chunk - 1) or n
    for _i = 1, take do
        table.insert(self.items, table.remove(self.pending, 1))
    end
    if #self.pending > 0 then
        table.insert(self.items, {
            plain = "▼  " .. _("Load more") .. "  ▼", no_icon = true,
            callback = function() self:loadMore() end,
        })
    end
end

function ThumbList:loadMore()
    table.remove(self.items)               -- le bouton
    self:takeChunk()
    self.pages = math.max(1, math.ceil(#self.items / self.per_page))
    self:goTo(self.page + 1)               -- première page ajoutée
    self:startLoading()                    -- miniatures des nouvelles pages
end

function ThumbList:onShow()
    UIManager:setDirty(self, function() return Power.refreshMode(), self.dimen end)
end

function ThumbList:freeImages()
    for _i, w in ipairs(self.images or {}) do
        if w.free then pcall(w.free, w) end
    end
    self.images = {}
end

function ThumbList:onCloseWidget()
    self.closed = true
    Power.closed()
    Async.cancelWaiting(self)
    self.load_token = (self.load_token or 0) + 1
    self:freeImages()
end

---------------------------------------------------------------- chargement en arrière-plan

function ThumbList:pageRange(page)
    local first = (page - 1) * self.per_page + 1
    return first, math.min(#self.items, first + self.per_page - 1)
end

local function isTop(self)
    local ok, top = pcall(function() return UIManager:getTopmostVisibleWidget() end)
    if not ok or not top then return true end
    return top == self
end

--- Télécharge les miniatures de la page affichée, puis de la suivante.
-- Un pas à la fois : l'interface reste utilisable entre deux téléchargements,
-- et un changement de page annule le chargement en cours.
function ThumbList:startLoading()
    if not self.loader then return end
    Async.cancelWaiting(self)          -- les images d'une page quittée n'ont plus de priorité
    self.thumb_fails = 0
    self.load_token = (self.load_token or 0) + 1
    local token = self.load_token
    local queue = {}
    local function enqueue(page)
        if page < 1 or page > self.pages then return end
        local first, last = self:pageRange(page)
        local idx = {}
        for i = first, last do
            if self.items[i].post or self.items[i].loadable then table.insert(idx, i) end
        end
        if #idx > 0 then table.insert(queue, { page = page, idx = idx, enriched = false }) end
    end
    enqueue(self.page)
    enqueue(self.page + 1)
    local fails = 0

    local function step()
        if token ~= self.load_token or self.closed then return end
        -- un autre écran (un post, une image) est ouvert : on patiente
        if not isTop(self) then return UIManager:scheduleIn(1.5, step) end
        if self.stale then
            self.stale = false
            self:buildPage()
            UIManager:setDirty(self, function() return Power.refreshMode(), self.dimen end)
        end
        local job = queue[1]
        if not job then return end
        if not job.enriched then
            job.enriched = true
            if self.loader.enrich then
                local posts = {}
                for _i, i in ipairs(job.idx) do
                    if self.items[i].post then table.insert(posts, self.items[i].post) end
                end
                if #posts > 0 then pcall(self.loader.enrich, posts) end
            end
            return UIManager:scheduleIn(0.01, step)
        end
        -- on lance tout d'un coup : les téléchargements avancent en parallèle, en
        -- arrière-plan (3 à la fois), et l'écran reste utilisable
        table.remove(queue, 1)
        for _i, i in ipairs(job.idx) do
            local it = self.items[i]
            if it and not it.thumb_path and not it.thumb_tried then
                self:fetchThumb(it)
            end
        end
        UIManager:scheduleIn(0.01, step)
    end
    UIManager:scheduleIn(0.02, step)
end

--- Miniature d'une ligne : en arrière-plan si le chargeur le sait (`start`),
-- sinon (ancien chargeur) en direct.
function ThumbList:fetchThumb(it)
    local loader = self.loader
    it.thumb_tried = true
    if loader.start then
        local ok = pcall(loader.start, it, function(path)
            if self.closed then return end
            if path then
                it.thumb_path = path
                self:thumbArrived()
            else
                self.thumb_fails = (self.thumb_fails or 0) + 1
                -- 4 échecs : le réseau doit être coupé, inutile d'insister
                if self.thumb_fails >= 4 then Async.cancelWaiting(self) end
            end
        end, self, function() it.thumb_tried = false end)    -- annulée : on réessaiera
        if not ok then it.thumb_tried = true end
    elseif loader.fetch then
        local ok, path = pcall(loader.fetch, it)
        if ok and path then
            it.thumb_path = path
            self:thumbArrived()
        end
    end
end

--- Une miniature est arrivée : on redessine la page UNE fois pour plusieurs
-- arrivées proches (reconstruire toute la page à chaque image coûtait cher).
function ThumbList:thumbArrived()
    if self.flush_pending then return end
    self.flush_pending = true
    UIManager:scheduleIn(0.4, function() self:flushThumbs() end)
end

function ThumbList:flushThumbs()
    if self.closed then self.flush_pending = false; return end
    -- un autre écran (un post, une image) est ouvert : on redessinera au retour
    if not isTop(self) then return UIManager:scheduleIn(1.5, function() self:flushThumbs() end) end
    self.flush_pending = false
    self:buildPage()
    UIManager:setDirty(self, function() return Power.refreshMode(), self.dimen end)
end

---------------------------------------------------------------- dessin

function ThumbList:buildRow(item, idx)
    local pad = self.pad
    local title, meta = item.plain or item.title or "", ""
    if self.format then title, meta = self.format(item) end

    -- icône : miniature encadrée, sinon avatar rond, sinon rien
    local box
    local box_w = 0
    -- Miniature décodée À LA TAILLE du carré (jamais via le cache d'images de
    -- KOReader : une image d'origine trop grosse le faisait planter).
    local thumb_bb, shared
    if item.thumb_path then
        thumb_bb, shared = Images.fitted(item.thumb_path, self.thumb, self.thumb)
    end
    if thumb_bb then
        local img = ImageWidget:new{
            image = thumb_bb,
            alpha = true,
            image_disposable = not shared,
            width = thumb_bb:getWidth(),
            height = thumb_bb:getHeight(),
            scale_factor = 0,
        }
        table.insert(self.images, img)
        box = FrameContainer:new{
            bordersize = 1, color = Style.color("border"), radius = Screen:scaleBySize(6),
            padding = 0, margin = 0,
            CenterContainer:new{ dimen = Geom:new{ w = self.thumb, h = self.thumb }, img },
        }
        box_w = self.thumb + 2
    elseif item.avatar_name then
        box = Avatar.new(item.avatar_name, self.thumb)
        box_w = self.thumb
    end
    -- sans image (ni avatar) : aucune place réservée, le texte part du bord

    local chevron
    local chevron_w = 0
    if item.chevron then
        chevron = TextWidget:new{ text = "›", face = Style.face("nav_big"), fgcolor = Style.color("border") }
        chevron_w = chevron:getSize().w + pad * 2
    end
    local text_w = self.width - box_w - chevron_w - pad * (box and 4 or 3)

    local meta_widget
    if type(meta) == "table" then
        meta_widget = Style.metaRow(meta, text_w)
    else
        meta_widget = TextWidget:new{
            text = Util.truncate(meta, 90),
            face = Style.face("meta"),
            fgcolor = Style.color("muted"),
            max_width = text_w,
        }
    end
    local meta_h = meta_widget:getSize().h
    local gap = Screen:scaleBySize(3)
    local title_h = self.row_h - meta_h - gap - pad * 2
    local title_widget = TextBoxWidget:new{
        text = Util.truncate(title, 140),
        face = Style.face("body"),
        width = text_w,
        height = math.max(title_h, Screen:scaleBySize(24)),
        height_adjust = true,
        height_overflow_show_ellipsis = true,
    }
    local text_block = VerticalGroup:new{
        align = "left", title_widget, VerticalSpan:new{ width = gap }, meta_widget,
    }

    local row = HorizontalGroup:new{ align = "center", HorizontalSpan:new{ width = pad } }
    if box then
        table.insert(row, box)
        table.insert(row, HorizontalSpan:new{ width = pad * 2 })
    end
    table.insert(row, text_block)
    if chevron then
        table.insert(row, HorizontalSpan:new{ width = pad })
        table.insert(row, chevron)
    end

    local cell = LeftContainer:new{
        dimen = Geom:new{ w = self.width, h = self.row_h - Size.line.thin },
        row,
    }
    if self.pressed == idx then
        -- ligne touchée : fond gris, confirmation immédiate
        cell = FrameContainer:new{
            background = Style.color("highlight"),
            bordersize = 0, padding = 0, margin = 0,
            width = self.width, height = self.row_h - Size.line.thin,
            cell,
        }
    end
    return VerticalGroup:new{ align = "left", cell, Style.rule(self.width, "line") }
end

function ThumbList:buildPage()
    self:freeImages()
    local first, last = self:pageRange(self.page)

    local pager = self.pages > 1 and string.format("%d/%d", self.page, self.pages) or nil
    local title_bar, zones = Style.titleBar{
        width = self.width, height = self.title_h, pad = self.pad,
        title = self.title, subtitle = self.subtitle, pager = pager,
    }
    self.close_x0 = zones.close_x0

    local group = VerticalGroup:new{ align = "left", title_bar }
    for i = first, last do
        table.insert(group, self:buildRow(self.items[i], i))
    end

    Style.fillTo(group, self.height - self.footer_h)
    local footer = Style.footer(self.width, self.footer_h, self.page, self.pages,
        self.page > 1, self.page < self.pages)
    local body = FrameContainer:new{
        background = Style.color("white"),
        bordersize = 0, padding = 0, margin = 0,
        width = self.width,
        height = self.height - self.footer_h,
        group,
    }
    self[1] = FrameContainer:new{
        background = Style.color("white"),
        bordersize = 0, padding = 0, margin = 0,
        width = self.width,
        height = self.height,
        VerticalGroup:new{ align = "left", body, footer },
    }
end

function ThumbList:refresh()
    self:buildPage()
    -- « partial » : texte plus net que « ui » (le mode rapide laisse le texte pâle)
    UIManager:setDirty(self, function() return Power.refreshMode(), self.dimen end)
    self:startLoading()
end

--- Redessine une ligne (miniature arrivée, ligne touchée) : zone d'écran réduite.
function ThumbList:refreshRow(i)
    self:buildPage()
    local first = self:pageRange(self.page)
    local region = Geom:new{
        x = 0,
        y = self.title_h + (i - first) * self.row_h,
        w = self.width,
        h = self.row_h,
    }
    UIManager:setDirty(self, function() return Power.refreshMode(), region end)
end

function ThumbList:goTo(page)
    page = math.max(1, math.min(self.pages, page))
    if page ~= self.page then
        self.page = page
        self:refresh()
    end
    return true
end

function ThumbList:onNextPage() return self:goTo(self.page + 1) end
function ThumbList:onPrevPage() return self:goTo(self.page - 1) end

function ThumbList:onClose()
    UIManager:close(self)
    return true
end

function ThumbList:onThumbSwipe(_arg, ges)
    local step = Util.swipeStep(ges, self.width)
    if step then return self:goTo(self.page + step) end
    return false
end

function ThumbList:indexAt(y)
    if y < self.title_h or y >= self.height - self.footer_h then return nil end
    local idx = (self.page - 1) * self.per_page + math.floor((y - self.title_h) / self.row_h) + 1
    if self.items[idx] then return idx end
    return nil
end

function ThumbList:itemAt(y)
    local idx = self:indexAt(y)
    return idx and self.items[idx] or nil
end

function ThumbList:onThumbTap(_arg, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    -- barre de titre : croix de fermeture
    if pos.y < self.title_h then
        if pos.x < Style.logoRight() then require("reddit_nav").goHome()
        elseif pos.x >= (self.close_x0 or self.width) then self:onClose() end
        return true
    end
    -- pied de page : précédente / suivante
    if pos.y >= self.height - self.footer_h then
        if pos.x < self.width / 3 then return self:goTo(self.page - 5) end
        if pos.x > self.width * 2 / 3 then return self:goTo(self.page + 5) end
        return true
    end
    local idx = self:indexAt(pos.y)
    local item = idx and self.items[idx]
    if item and item.callback then
        -- retour visuel immédiat, avant le travail (réseau) de l'action
        self.pressed = idx
        self:refreshRow(idx)
        pcall(function() UIManager:forceRePaint() end)
        UI.safe(item.callback)
        self.pressed = nil
        self:buildPage()   -- l'écran est sans doute recouvert : on remet la ligne normale sans redessiner
    end
    return true
end

function ThumbList:onThumbHold(_arg, ges)
    local pos = ges and ges.pos
    if pos and pos.y >= self.height - self.footer_h then
        if pos.x < self.width / 3 then return self:goTo(1) end
        if pos.x > self.width * 2 / 3 then return self:goTo(self.pages) end
        return true
    end
    local item = pos and self:itemAt(pos.y)
    if item and item.hold_callback then UI.safe(item.hold_callback) end
    return true
end

return ThumbList
