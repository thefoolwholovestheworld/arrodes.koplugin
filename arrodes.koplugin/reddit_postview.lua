-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Vue d'un post : en-tête, images intégrées, texte, puis tous les commentaires,
chacun précédé d'un avatar (icône du subreddit pour le post, initiale pour les
auteurs) et relié à son fil par des traits verticaux selon sa profondeur.

La vue s'ouvre tout de suite avec ce qu'on sait déjà ; le reste (texte,
commentaires, galerie) arrive en arrière-plan via `loader.detail`, puis les
images via `loader.image`. Les blocs sont rangés page par page selon leur
hauteur réelle.
  - toucher un commentaire : lecture complète ; toucher une image : plein écran ;
  - toucher la ligne d'erreur : réessayer ;
  - balayer, ou « Préc. » / « Suiv. » : changer de page ; ↻ : actualiser ; × : fermer.

@module koplugin.reddit.postview
]]

local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local Images = require("reddit_images")
local InputContainer = require("ui/widget/container/inputcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local RightContainer = require("ui/widget/container/rightcontainer")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local Blitbuffer = require("ffi/blitbuffer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local LineWidget = require("ui/widget/linewidget")
local Async = require("reddit_async")
local Power = require("reddit_power")
local Avatar = require("reddit_avatar")
local Style = require("reddit_style")
local UI = require("reddit_ui")
local Util = require("reddit_util")
local _ = require("arrodes_gettext")
local Screen = Device.screen

local PostView = InputContainer:extend{
    is_arrodes = true,         -- reconnu par reddit_power (écran du plugin ouvert)
    title = "",
    subtitle = nil,
    blocks = nil,       -- { { kind = "header"|"image"|"text"|"section"|"comment"|"label", avatar_name, icon_path,
                        --     meta, parts, title, body, text, depth, path/w/h (image), pending, retry } }
    loader = nil,       -- { detail = function() -> blocs, sous-titre, suite_à_charger | nil, erreur,
                        --   more = function() -> blocs, terminé | nil, erreur   (lot suivant de commentaires),
                        --   icon = function() -> chemin | nil,
                        --   image = function(bloc) -> chemin, largeur, hauteur | nil }
    on_block = nil,     -- function(bloc) : lecture complète / plein écran
    on_image = nil,     -- function() : image du post
    has_image = false,
}

function PostView:init()
    self.blocks = self.blocks or {}
    self.width = Screen:getWidth()
    self.height = Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.covers_fullscreen = true
    self.images = {}
    self.layout = {}

    self.pad = Style.space(8)
    self.title_h = math.max(Screen:scaleBySize(80), Style.brandHeight(2))
    self.footer_h = Screen:scaleBySize(52)
    self.av = Screen:scaleBySize(36)
    self.text_min = Screen:scaleBySize(50)    -- place mini pour couper un texte
    self.fill_min = Screen:scaleBySize(110)   -- place mini pour remplir avec un commentaire tronqué
    self.page = 1
    self.starts = { 1 }
    self.base_n = 0
    for _i, b in ipairs(self.blocks) do
        if b.pending then break end
        self.base_n = self.base_n + 1
    end
    self.detail_pending = self.loader ~= nil and self.loader.detail ~= nil
    self.icon_pending = self.loader ~= nil and (self.loader.icon_async ~= nil or self.loader.icon ~= nil)
    self.more_pending = false    -- d'autres lots de commentaires restent à charger
    self.tr_on = false           -- traduction affichée ?
    self.tr_failed = 0           -- textes qui n'ont pas pu être traduits
    self.tr_halted = false       -- traduction interrompue (réseau, quota)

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
            PostTap = { GestureRange:new{ ges = "tap", range = self.dimen } },
            PostSwipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
            PostHold = { GestureRange:new{ ges = "hold", range = self.dimen } },
        }
    end

    self:buildPage()
    self:startLoading()
    require("reddit_nav").add(self)
end

function PostView:freeImages()
    for _i, w in ipairs(self.images or {}) do
        if w.free then pcall(w.free, w) end
    end
    self.images = {}
end

function PostView:onCloseWidget()
    self.closed = true
    Power.closed()
    Async.cancelWaiting(self)
    self:freeImages()
end

---------------------------------------------------------------- blocs

local function separator(self)
    return Style.rule(self.width, "line")
end

--- Ligne de texte discrète (attente, erreur).
function PostView:buildLabel(text, tappable)
    local pad = self.pad
    return VerticalGroup:new{
        align = "left",
        FrameContainer:new{
            bordersize = 0, padding = pad, margin = 0,
            TextWidget:new{
                text = Util.truncate(text or "", 110),
                face = Style.face("meta"),
                fgcolor = tappable and Style.color("text") or Style.color("muted"),
                max_width = self.width - pad * 2,
            },
        },
        separator(self),
    }
end

--- Bandeau de section (« Commentaires (87) »).
function PostView:buildSection(text)
    local pad = self.pad
    return FrameContainer:new{
        background = Style.color("band"),
        bordersize = 0, padding = pad, margin = 0,
        width = self.width,
        TextWidget:new{
            text = Util.truncate(text or "", 100),
            face = Style.face("author"),
            max_width = self.width - pad * 2,
        },
    }
end

--- Image intégrée : taille réservée d'après l'en-tête du fichier ; tant qu'elle
-- n'est pas téléchargée, une ligne d'attente tient sa place.
--- Boutons ‹ › (sans fond : l'image reste visible derrière) et compteur, posés
-- sur une image de galerie. Retourne le widget superposé ; b.nav garde les zones
-- tactiles (x absolus, y relatifs au haut du bloc).
function PostView:navOverlay(b, content, max_w, bh)
    local pad = self.pad
    local bs = Screen:scaleBySize(40)
    local edge = Screen:scaleBySize(6)
    local function button(glyph)
        local tw = TextWidget:new{ text = glyph, face = Style.face("nav_big"), fgcolor = Style.color("text") }
        -- contour sombre doublé d'un liseré blanc : lisible sur n'importe quelle image
        return FrameContainer:new{
            bordersize = 2, color = Blitbuffer.COLOR_WHITE, radius = Screen:scaleBySize(10),
            padding = 0, margin = 0,
            FrameContainer:new{
                bordersize = 2, color = Style.color("text"), radius = Screen:scaleBySize(8),
                padding = 0, margin = 0,
                CenterContainer:new{ dimen = Geom:new{ w = bs, h = bs }, tw },
            },
        }
    end
    local dim = Geom:new{ w = max_w, h = bh }
    local counter = FrameContainer:new{
        bordersize = 0, background = Blitbuffer.COLOR_WHITE, padding = Screen:scaleBySize(3), margin = 0,
        TextWidget:new{ text = string.format("%d / %d", b.idx or 1, b.count or 1),
            face = Style.face("meta"), fgcolor = Style.color("text") },
    }
    local group = OverlapGroup:new{
        dimen = Geom:new{ w = max_w, h = bh },
        content,
        LeftContainer:new{ dimen = Geom:new{ w = max_w, h = bh },
            HorizontalGroup:new{ HorizontalSpan:new{ width = edge }, button("‹") } },
        RightContainer:new{ dimen = Geom:new{ w = max_w, h = bh },
            HorizontalGroup:new{ button("›"), HorizontalSpan:new{ width = edge } } },
        BottomContainer:new{ dimen = dim, counter },
    }
    local bw = bs + 4
    local x0 = pad + 1                         -- bord gauche du panneau
    local cy = pad + 1 + math.floor(bh / 2)    -- milieu de l'image, dans le bloc
    local half = math.floor(bw / 2) + Screen:scaleBySize(10)   -- zone tactile élargie
    b.nav = {
        y0 = cy - half, y1 = cy + half,
        l0 = x0, l1 = x0 + edge + bw + Screen:scaleBySize(10),
        r0 = x0 + max_w - bw - edge - Screen:scaleBySize(10), r1 = x0 + max_w,
    }
    return group
end

function PostView:buildImageBlock(b, avail, room, n)
    local pad = self.pad
    local max_w = self.width - pad * 2 - 2
    local multi = (b.count or 0) > 1
    if not b.path then
        local text = b.failed and _("[image unavailable]") or _("Loading image…")
        if not multi then return self:buildLabel(text) end
        -- galerie : on garde les boutons pour pouvoir changer d'image même en cas d'échec
        local bh = math.min(b.last_bh or math.floor(Screen:getHeight() * 0.3), avail - pad * 2 - 4)
        local label = CenterContainer:new{ dimen = Geom:new{ w = max_w, h = bh },
            TextWidget:new{ text = text, face = Style.face("meta"), fgcolor = Style.color("muted"),
                max_width = max_w - Screen:scaleBySize(120) } }
        local overlay = self:navOverlay(b, label, max_w, bh)
        return VerticalGroup:new{
            align = "left",
            CenterContainer:new{ dimen = Geom:new{ w = self.width, h = bh + pad * 2 + 2 }, overlay },
            separator(self),
        }
    end
    local max_h = avail - pad * 2 - Size.line.thin - 2
    if b.comment_image then max_h = math.min(max_h, math.floor(Screen:getHeight() * 0.4)) end
    -- image placée sous le titre : on la réduit pour qu'elle tienne dans la place
    -- restante de la page (sinon elle partait en page 2 et laissait un grand vide) ;
    -- si la place est vraiment trop petite, elle passe à la page suivante.
    if n and n > 0 and room then
        local fit = room - pad * 2 - Size.line.thin - 2
        if fit >= math.floor(max_h * 0.3) then max_h = math.min(max_h, fit) end
    end
    local bw, bh
    if b.w and b.h and b.w > 0 and b.h > 0 then
        bw = max_w
        bh = math.floor(bw * b.h / b.w)
        if bh > max_h then
            bh = max_h
            bw = math.floor(bh * b.w / b.h)
        end
    else
        bw = max_w
        bh = math.min(max_h, math.floor(max_w * 0.66))
    end
    local bb, shared = Images.fitted(b.path, bw, bh)
    if not bb then return self:buildLabel(_("[image unreadable or too large]")) end
    local img = ImageWidget:new{
        image = bb, image_disposable = not shared,
        width = bb:getWidth(), height = bb:getHeight(), scale_factor = 0,
    }
    table.insert(self.images, img)
    -- panneau gris clair arrondi, image centrée dedans (comme sur la maquette)
    b.last_bh = bh
    local inner = CenterContainer:new{ dimen = Geom:new{ w = max_w, h = bh }, img }
    if multi then inner = self:navOverlay(b, inner, max_w, bh) else b.nav = nil end
    local panel = FrameContainer:new{
        bordersize = 0, color = Style.color("border"), radius = 0,
        background = Style.color("white"), padding = 0, margin = 0,
        inner,
    }
    return VerticalGroup:new{
        align = "left",
        CenterContainer:new{ dimen = Geom:new{ w = self.width, h = bh + pad * 2 + 2 }, panel },
        separator(self),
    }
end

--- Morceau du texte du post (pleine largeur, sans avatar).
function PostView:buildTextBlock(b, avail)
    local pad = self.pad
    return FrameContainer:new{
        bordersize = 0, padding = pad, margin = 0,
        TextBoxWidget:new{
            text = Util.truncate(self:shown(b, "body") or "", 12000),
            face = Style.face("body"),
            width = self.width - pad * 4,
            height = math.max(avail - pad * 2, Screen:scaleBySize(30)),
            height_adjust = true,
            height_overflow_show_ellipsis = true,
        },
    }
end

--- En-tête du post ou commentaire : avatar, ligne d'infos, titre, texte ;
-- les commentaires imbriqués sont reliés par un trait vertical par niveau.
--- Avatar d'un auteur : la photo si on l'a, sinon l'initiale. Les deux font EXACTEMENT
-- la même taille (self.av), ce qui permet de passer de l'une à l'autre sur place.
function PostView:avatarBox(b)
    local av = self.av
    local inner = av - 2                       -- + 1 px de bordure de chaque côté
    local bb, shared
    if b.icon_path then bb, shared = Images.fitted(b.icon_path, inner, inner) end
    if bb then
        local img = ImageWidget:new{
            image = bb, image_disposable = not shared, alpha = true,
            width = bb:getWidth(), height = bb:getHeight(), scale_factor = 0,
        }
        table.insert(self.images, img)
        return FrameContainer:new{
            bordersize = 1, color = Style.color("border"), radius = Screen:scaleBySize(6),
            padding = 0, margin = 0,
            CenterContainer:new{ dimen = Geom:new{ w = inner, h = inner }, img },
        }, true
    end
    return Avatar.new(b.avatar_name, av), false
end

function PostView:buildPersonBlock(b, avail)
    local pad = self.pad
    local step = Screen:scaleBySize(12)
    local depth = math.min(b.depth or 0, 5)
    local indent = depth * step
    local av = self.av
    local margin = Screen:scaleBySize(4)          -- espace autour de la carte
    local card = margin * 2 + 2                   -- marges + bordure, sur une largeur / hauteur

    local box = self:avatarBox(b)

    local text_w = self.width - indent - av - pad * 4 - card
    local head
    if b.parts then
        head = Style.metaRow(b.parts, text_w)
    else
        head = TextWidget:new{
            text = Util.truncate(b.meta or "", 100),
            face = Style.face("meta"), fgcolor = Style.color("muted"), max_width = text_w,
        }
    end
    local gap = Screen:scaleBySize(3)
    local used_h = head:getSize().h
    local room = avail - pad * 2 - card
    local min_h = Screen:scaleBySize(30)
    local col = VerticalGroup:new{ align = "left", head }
    if b.title and b.title ~= "" then
        local tb = TextBoxWidget:new{
            text = Util.truncate(self:shown(b, "title") or "", 300),
            face = Style.face("title_big"),
            width = text_w,
            height = math.max(room - used_h - gap, min_h),
            height_adjust = true,
            height_overflow_show_ellipsis = true,
        }
        table.insert(col, VerticalSpan:new{ width = gap })
        table.insert(col, tb)
        used_h = used_h + gap + tb:getSize().h
    end
    if b.body and b.body ~= "" then
        table.insert(col, VerticalSpan:new{ width = gap })
        table.insert(col, TextBoxWidget:new{
            text = Util.truncate(self:shown(b, "body") or "", 12000),
            face = Style.face("body"),
            width = text_w,
            height = math.max(room - used_h - gap, min_h),
            height_adjust = true,
            height_overflow_show_ellipsis = true,
        })
    end

    local row = HorizontalGroup:new{ align = "top", box, HorizontalSpan:new{ width = pad * 2 }, col }
    -- on retient où est l'avatar pour pouvoir le remplacer sur place (voir applyAvatar)
    -- (dx, dy : position de l'avatar dans le bloc, marge + bordure + marge intérieure)
    b.slot = { row = row, box = box, depth = depth, dx = indent + margin + 1 + pad, dy = margin + 1 + pad }
    -- carte à bordure arrondie, comme sur la maquette
    local framed = FrameContainer:new{
        bordersize = (b.kind == "header") and 0 or 1,      -- l'en-tête du post est à plat
        color = Style.color("border"), radius = Screen:scaleBySize(8),
        padding = pad, margin = margin,
        row,
    }
    local content = framed
    if depth > 0 then
        local h = framed:getSize().h
        local guides = HorizontalGroup:new{ align = "top" }
        local left = math.floor(step / 2)
        for _l = 1, depth do
            table.insert(guides, HorizontalSpan:new{ width = left })
            table.insert(guides, LineWidget:new{
                dimen = Geom:new{ w = 2, h = h }, background = Style.color("line"),
            })
            table.insert(guides, HorizontalSpan:new{ width = step - left - 2 })
        end
        table.insert(guides, framed)
        content = guides
    end
    return VerticalGroup:new{ align = "left", content }
end

function PostView:buildBlock(b, avail, room, n)
    if b.kind == "label" then return self:buildLabel(b.text, b.retry or b.retry_more) end
    if b.kind == "section" then return self:buildSection(b.text) end
    if b.kind == "image" then return self:buildImageBlock(b, avail, room, n) end
    if b.kind == "text" then return self:buildTextBlock(b, avail) end
    return self:buildPersonBlock(b, avail)
end

---------------------------------------------------------------- estimation du nombre de pages

--- Hauteur d'un bloc (mise en cache), sans créer d'avatar ni d'image.
function PostView:measureBlock(b, avail)
    local key = table.concat({ self.tr_on and "t" or "f", avail, self.width,
        tostring(b.path ~= nil), tostring(b.idx or 0), tostring(b.w or 0), tostring(b.h or 0),
        tostring(b.failed), #(tostring(b.body or "")), #(tostring(b.title or "")), #(tostring(b.text or "")) }, "|")
    if b._mk == key and b._mh then return b._mh end
    local pad = self.pad
    local h
    if b.kind == "image" and b.path then
        local max_w = self.width - pad * 2 - 2
        local max_h = avail - pad * 2 - Size.line.thin - 2
        if b.comment_image then max_h = math.min(max_h, math.floor(Screen:getHeight() * 0.4)) end
        local bh = max_h
        if b.w and b.h and b.w > 0 and b.h > 0 then
            bh = math.min(max_h, math.floor(max_w * b.h / b.w))
        else
            bh = math.min(max_h, math.floor(max_w * 0.66))
        end
        h = bh + pad * 2 + 2 + Size.line.thin + Screen:scaleBySize(2)
    elseif b.kind == "comment" or b.kind == "header" then
        local step = Screen:scaleBySize(12)
        local indent = math.min(b.depth or 0, 5) * step
        local margin = Screen:scaleBySize(4)
        local card = margin * 2 + 2
        local text_w = self.width - indent - self.av - pad * 4 - card
        local gap = Screen:scaleBySize(3)
        local min_h = Screen:scaleBySize(30)
        local room = avail - pad * 2 - card
        local head = TextWidget:new{ text = "Ag", face = Style.face("meta") }
        local used_h = head:getSize().h
        head:free()
        local function box(text, face_name)
            local tb = TextBoxWidget:new{
                text = Util.truncate(text or "", face_name == "body" and 12000 or 300),
                face = Style.face(face_name), width = text_w,
                height = math.max(room - used_h - gap, min_h),
                height_adjust = true, height_overflow_show_ellipsis = true,
            }
            local th = tb:getSize().h
            tb:free()
            used_h = used_h + gap + th
        end
        if b.title and b.title ~= "" then box(self:shown(b, "title"), "title_big") end
        if b.body and b.body ~= "" then box(self:shown(b, "body"), "body") end
        h = math.max(self.av, used_h) + pad * 2 + card
    else
        local ok, w = pcall(function() return self:buildBlock(b, avail, avail, 0) end)
        h = ok and w and w:getSize().h or Screen:scaleBySize(40)
    end
    b._mk, b._mh = key, h
    return h
end

--- Nombre total de pages estimé : on rejoue la mise en page à partir de la page
-- courante avec les hauteurs mesurées (même règle de remplissage que buildPage).
function PostView:estimateTotal()
    local avail = self.height - self.title_h - self.footer_h
    local used, n, pages = 0, 0, 1
    local j = self.starts[self.page] or 1
    local j0, limit = j, j + 59          -- on mesure 60 blocs au plus ; le reste est extrapolé
    while j <= #self.blocks and j <= limit do
        local b = self.blocks[j]
        local h = self:measureBlock(b, avail)
        if used + h > avail and n > 0 then
            if b.kind == "text" and avail - used >= self.text_min then
                pages = pages + 1; used = math.max(h - (avail - used), 0); n = 1   -- coupé
            elseif b.kind == "comment" and avail - used >= self.fill_min then
                pages = pages + 1; used = 0; n = 0          -- tronqué pour remplir la page
            else
                pages = pages + 1; used = h; n = 1
            end
        else
            used = used + h; n = n + 1
        end
        j = j + 1
    end
    local measured = j - j0
    local left = #self.blocks - (j - 1)
    if left > 0 and measured > 0 then
        pages = pages + math.ceil(left * (pages / measured))
    end
    return self.page + pages - 1
end

function PostView:pageLabel()
    local total = self.total
    local plus = ""
    if not total then
        local ok, t = pcall(self.estimateTotal, self)
        total = ok and t or nil
        if self.more_pending or self.detail_pending then plus = "+" end
    end
    total = total and math.max(total, self.page)
    return total and string.format("%d/%d%s", self.page, total, plus) or tostring(self.page)
end

--- Coupe le bloc de texte `i` pour que son début tienne dans `room` pixels ; la suite
-- devient un nouveau bloc juste après. Retourne true si la coupe a eu lieu.
function PostView:splitTextBlock(i, room)
    local b = self.blocks[i]
    local pad = self.pad
    local shown = self:shown(b, "body") or ""
    if shown == "" then return false end
    local limit = room - pad * 2
    local function height(txt)
        local tb = TextBoxWidget:new{ text = txt, face = Style.face("body"), width = self.width - pad * 4 }
        local h = tb:getSize().h
        tb:free()
        return h
    end
    -- positions possibles de coupe : après chaque espace
    local cuts = {}
    for pos in shown:gmatch("%s()") do cuts[#cuts + 1] = pos - 1 end
    if #cuts == 0 then return false end
    local lo, hi, best = 1, #cuts, nil
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if height((shown:sub(1, cuts[mid]):gsub("%s+$", ""))) <= limit then
            best = mid; lo = mid + 1
        else
            hi = mid - 1
        end
    end
    if not best then return false end
    local cut = cuts[best]
    if cut >= #shown then return false end
    local ratio = cut / #shown
    local function splitAt(text, at)
        if not text or text == "" then return text, "" end
        if at == nil then
            at = math.floor(#text * ratio)
            local nxt = text:find("%s", math.max(at, 1))
            at = nxt or #text
        end
        return (text:sub(1, at):gsub("%s+$", "")), (text:sub(at + 1):gsub("^%s+", ""))
    end
    local showing_tr = self.tr_on and b.tr and b.tr.body
    local a_orig, r_orig, a_tr, r_tr
    if showing_tr then
        a_tr, r_tr = splitAt(b.tr.body, cut)
        a_orig, r_orig = splitAt(b.body)
    else
        a_orig, r_orig = splitAt(b.body, cut)
        if b.tr and b.tr.body then a_tr, r_tr = splitAt(b.tr.body) end
    end
    if not r_orig or r_orig == "" or not a_orig or a_orig == "" then return false end
    local nb = { kind = "text", body = r_orig, tr_failed = b.tr_failed }
    b.body = a_orig
    if a_tr then b.tr.body = a_tr; nb.tr = { body = r_tr } end
    table.insert(self.blocks, i + 1, nb)
    if self.base_n and i <= self.base_n then self.base_n = self.base_n + 1 end
    return true
end

---------------------------------------------------------------- page

function PostView:buildPage()
    self:freeImages()
    self.layout = {}
    local avail = self.height - self.title_h - self.footer_h

    -- mêmes dimensions que les boutons de l'écran d'accueil : icône de 38, cellule de 38 + 28
    local icon_sz = Screen:scaleBySize(38)
    local cell_w = icon_sz + Screen:scaleBySize(28)
    local cell_h = self.title_h - Screen:scaleBySize(10)
    local buttons = {}
    if self.loader and self.loader.translate then
        local glyph
        do
            local src = debug.getinfo(1, "S").source or ""
            local dir = src:match("^@(.*)/[^/]*$") or "."
            local iw = Style.iconWidget({ file = dir .. "/icons/translate.svg" }, icon_sz - 4, icon_sz - 4)
            glyph = iw or TextWidget:new{ text = "文A", face = Style.face("nav_big"), fgcolor = Style.color("text") }
        end
        local w = glyph
        if self.tr_on then       -- traduction active : le symbole est encadré (taille fixe)
            local fw = icon_sz + Screen:scaleBySize(10)
            w = FrameContainer:new{
                bordersize = 2, color = Style.color("text"), radius = Screen:scaleBySize(8),
                padding = 0, margin = 0, width = fw, height = icon_sz,
                CenterContainer:new{ dimen = Geom:new{ w = fw - 4, h = icon_sz - 4 }, glyph },
            }
        end
        table.insert(buttons, { tag = "translate", widget = w })
    end
    table.insert(buttons, { tag = "refresh",
        widget = Style.icon("cre.render.reload", "↻", icon_sz) })
    local title_bar, zones = Style.titleBar{
        width = self.width, height = self.title_h, pad = self.pad,
        title = self.title, subtitle = self:subtitleText(),
        buttons = buttons,
        cell_w = cell_w, cell_h = cell_h,
        close_widget = Style.icon("close", "×", icon_sz),
    }
    self.close_x0 = zones.close_x0
    self.refresh_x0 = zones.refresh_x0
    self.translate_x0 = zones.translate_x0
    local group = VerticalGroup:new{ align = "left", title_bar }

    local used, n = 0, 0
    local i = self.starts[self.page] or 1
    while i <= #self.blocks do
        local blk = self.blocks[i]
        local w = self:buildBlock(blk, avail, avail - used, n)
        local h = w:getSize().h
        if used + h > avail and n > 0 then
            -- un commentaire qui ne tient pas : au lieu de laisser du vide, on le tronque
            -- pour remplir la page (un appui dessus l'ouvre en entier)
            local room = avail - used
            if blk.kind == "comment" and room >= self.fill_min then
                local w2 = self:buildBlock(blk, room, room, n)
                if used + w2:getSize().h <= avail then w, h = w2, w2:getSize().h end
            elseif blk.kind == "text" and room >= self.text_min and self:splitTextBlock(i, room) then
                -- texte de l'auteur : on le coupe, la suite passe à la page suivante
                blk = self.blocks[i]
                local w2 = self:buildBlock(blk, avail, room, n)
                if used + w2:getSize().h <= avail then w, h = w2, w2:getSize().h end
            end
            if used + h > avail then break end
        end
        table.insert(group, w)
        table.insert(self.layout, { y0 = self.title_h + used, y1 = self.title_h + used + h, idx = i })
        used = used + h
        n = n + 1
        i = i + 1
    end
    if i <= #self.blocks then
        self.starts[self.page + 1] = i
        self.total = nil
    else
        self.starts[self.page + 1] = nil
        -- le nombre de pages n'est connu que lorsque tout est chargé
        if self.more_pending or self.detail_pending then
            self.total = nil
        else
            self.total = self.page
        end
    end

    Style.fillTo(group, self.height - self.footer_h)
    local footer = Style.footer(self.width, self.footer_h, self.page, self.total,
        self.page > 1, self.starts[self.page + 1] ~= nil, self:pageLabel(), nil, true)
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

function PostView:refresh()
    self:buildPage()
    -- « partial » : texte plus net que « ui » (le mode rapide laisse le texte pâle)
    UIManager:setDirty(self, function() return Power.refreshMode(), self.dimen end)
    self:scheduleAvatarPump()
end

function PostView:goTo(page)
    if page < 1 or not self.starts[page] or page == self.page then return true end
    self.page = page
    Async.cancelWaiting(self)        -- les photos de la page quittée n'ont plus de priorité
    self:refresh()
    self:startLoading()
    return true
end

--- Saut de plusieurs pages (flèches du pied de page). Vers l'avant, les pages
-- intermédiaires sont mises en page une à une pour connaître où commence la suivante.
function PostView:jumpPages(delta)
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

function PostView:onNextPage() return self:goTo(self.page + 1) end
function PostView:onPrevPage() return self:goTo(self.page - 1) end

function PostView:onClose()
    UIManager:close(self)
    return true
end

function PostView:onPostHold(_arg, ges)
    local pos = ges and ges.pos
    if pos and pos.y < self.title_h and self.on_title_hold then
        UI.safe(self.on_title_hold)
        return true
    end
    if pos and pos.y >= self.height - self.footer_h then
        if pos.x < self.width / 3 then return self:jumpPages(-100000) end
        if pos.x > self.width * 2 / 3 then return self:jumpPages(100000) end
    end
    return true
end

function PostView:onPostSwipe(_arg, ges)
    local step = Util.swipeStep(ges, self.width)
    if step then return self:goTo(self.page + step) end
    return false
end

--- Image suivante / précédente d'une galerie, sur place.
function PostView:stepImage(b, d)
    local n = b.count or 1
    if n < 2 then return end
    b.idx = ((b.idx or 1) - 1 + d) % n + 1
    b.url, b.path, b.w, b.h, b.failed = nil, nil, nil, nil, nil
    Async.cancelWaiting(self)
    self:refresh()
    self:startLoading()
end

--- Vrai si le toucher tombe sur un bouton ‹ / › du bloc (et change l'image).
function PostView:tapNav(b, pos, block_y0)
    local nav = b.nav
    if not nav then return false end
    local ry = pos.y - block_y0
    if ry < nav.y0 or ry > nav.y1 then return false end
    if pos.x >= nav.l0 and pos.x <= nav.l1 then
        self:stepImage(b, -1)
        return true
    elseif pos.x >= nav.r0 and pos.x <= nav.r1 then
        self:stepImage(b, 1)
        return true
    end
    return false
end

function PostView:onPostTap(_arg, ges)
    local pos = ges and ges.pos
    if not pos then return true end
    if pos.y < self.title_h then
        if pos.x < Style.logoRight() then
            require("reddit_nav").goHome()
        elseif pos.x >= (self.close_x0 or self.width) then
            self:onClose()
        elseif self.refresh_x0 and pos.x >= self.refresh_x0 then
            self:reload()
        elseif self.translate_x0 and pos.x >= self.translate_x0 then
            self:toggleTranslate()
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
            local b = self.blocks[l.idx]
            if b and b.retry_more then
                b.retry_more = nil
                b.text = _("Loading more comments…")
                self.more_pending = true
                self:refresh()
                self:startLoading()
            elseif b and b.retry then
                -- erreur de chargement : on réessaie (en levant la pause « Redlib indisponible »)
                pcall(function() require("reddit_redlib").resetDown() end)
                b.retry = nil
                b.pending = true
                b.kind = "section"
                b.text = _("Loading comments…")
                self.detail_pending = true
                self:refresh()
                self:startLoading()
            elseif b and b.kind == "image" and b.nav and self:tapNav(b, pos, l.y0) then
                -- bouton ‹ / › : change d'image sur place (pas de plein écran)
            elseif b and b.kind ~= "label" and b.kind ~= "section" and self.on_block then
                UI.safe(self.on_block, b, self.tr_on)
            end
            break
        end
    end
    return true
end

--- Bouton actualiser : on garde l'en-tête, l'image et le texte déjà connus, et on
-- recharge tout ce qui vient ensuite (texte complet, galerie, commentaires).
function PostView:reload()
    if not (self.loader and self.loader.detail) then return true end
    Async.cancelWaiting(self)
    local keep = {}
    for _i, b in ipairs(self.blocks) do
        if b.pending then break end
        table.insert(keep, b)
    end
    -- si le chargement est déjà fini, les blocs « détail » ont remplacé la ligne d'attente :
    -- on se rabat sur les blocs présents à l'ouverture
    if self.base_n and self.base_n < #keep then
        for k = #keep, self.base_n + 1, -1 do table.remove(keep, k) end
    end
    for _i, b in ipairs(keep) do
        if b.kind == "image" and not b.path then b.failed = nil end
    end
    table.insert(keep, { kind = "section", text = _("Loading comments…"), pending = true })
    self.blocks = keep
    self.page = 1
    self.starts = { 1 }
    self.detail_pending = true
    self.more_pending = false
    self.subtitle = _("Loading…")
    self.loading = false
    self:refresh()
    self:startLoading()
    return true
end

---------------------------------------------------------------- traduction

local TR_FIELDS = { header = { "title" }, text = { "body" }, comment = { "body" } }

local function hasLetters(t)
    return type(t) == "string" and (t:find("%a") ~= nil or t:find("[\195-\225\227-\237]") ~= nil)
end

--- Texte affiché d'un champ : la traduction si elle est active et disponible.
function PostView:shown(b, field)
    if self.tr_on and b.tr and b.tr[field] then return b.tr[field] end
    return b[field]
end

--- (traduits, à traduire) sur l'ensemble du post.
function PostView:translationProgress()
    local total, done = 0, 0
    for _i, b in ipairs(self.blocks) do
        local fields = TR_FIELDS[b.kind]
        if fields and not b.tr_failed then
            for _j, f in ipairs(fields) do
                if hasLetters(b[f]) then
                    total = total + 1
                    if b.tr and b.tr[f] then done = done + 1 end
                end
            end
        end
    end
    return done, total
end

function PostView:translationStatus()
    if not self.tr_on then return nil end
    local s
    if self.tr_halted then
        s = _("Translation interrupted")
    else
        local done, total = self:translationProgress()
        if total > 0 and done < total then
            s = string.format(_("Translating %d %%"), math.floor(done * 100 / total))
        else
            s = _("Translated")
        end
    end
    if (self.tr_failed or 0) > 0 then
        s = s .. " · " .. string.format(_("%d text(s) could not be translated"), self.tr_failed)
    end
    return s
end

--- Sous-titre de la barre : source des données, puis avancement de la traduction.
function PostView:subtitleText()
    local parts = {}
    if self.subtitle and self.subtitle ~= "" then table.insert(parts, self.subtitle) end
    local st = self:translationStatus()
    if st then table.insert(parts, st) end
    return table.concat(parts, " · ")
end

--- Prochain lot de textes à traduire (10 au plus, ~1800 caractères) : ceux de la
-- page affichée d'abord, puis le reste du post dans l'ordre.
function PostView:translationBatch(visible_only)
    local order, seen = {}, {}
    for _i, l in ipairs(self.layout) do
        table.insert(order, l.idx)
        seen[l.idx] = true
    end
    if not visible_only then
        for i = 1, #self.blocks do
            if not seen[i] then table.insert(order, i) end
        end
    end
    local items, chars = {}, 0
    for _i, idx in ipairs(order) do
        local b = self.blocks[idx]
        local fields = b and TR_FIELDS[b.kind]
        if fields and not b.tr_failed then
            for _j, f in ipairs(fields) do
                local text = b[f]
                if hasLetters(text) and not (b.tr and b.tr[f]) then
                    if #items > 0 and (#items >= 10 or chars + #text > 1800) then return items end
                    table.insert(items, { block = b, field = f, text = text })
                    chars = chars + #text
                end
            end
        end
    end
    return items
end

--- Une étape de traduction. Retourne true si du travail a été fait.
function PostView:translateStep(visible_only)
    if not self.tr_on or self.tr_halted or not (self.loader and self.loader.translate) then return false end
    local items = self:translationBatch(visible_only)
    if #items == 0 then return false end
    local texts = {}
    for k, it in ipairs(items) do texts[k] = it.text end
    local ok, results = pcall(self.loader.translate, texts)
    local failures = 0
    for k, it in ipairs(items) do
        local r = ok and results and results[k]
        if r then
            it.block.tr = it.block.tr or {}
            it.block.tr[it.field] = r
        else
            it.block.tr_failed = true
            self.tr_failed = (self.tr_failed or 0) + 1
            failures = failures + 1
        end
    end
    -- tout a échoué : réseau ou quota, inutile d'insister sur le reste du post
    if failures == #items then self.tr_halted = true end
    local visible = false
    for _i, it in ipairs(items) do
        for _j, l in ipairs(self.layout) do
            if self.blocks[l.idx] == it.block then visible = true end
        end
    end
    if visible or self.tr_halted or #self:translationBatch(false) == 0 then self:refresh() end
    return true
end

--- Bouton Traduire / Original.
function PostView:toggleTranslate()
    if not (self.loader and self.loader.translate) then return end
    if self.tr_on then
        self.tr_on = false
        self:refresh()
        return
    end
    self.tr_on = true
    self.tr_failed = 0
    self.tr_halted = false
    for _i, b in ipairs(self.blocks) do b.tr_failed = nil end   -- on réessaie ce qui avait échoué
    self:refresh()
    self:startLoading()
end

---------------------------------------------------------------- chargement en arrière-plan

local function isTop(self)
    local ok, top = pcall(function() return UIManager:getTopmostVisibleWidget() end)
    if not ok or not top then return true end
    return top == self
end

--- Redessine la page UNE fois pour plusieurs arrivées proches (icône, photos de profil).
function PostView:scheduleRefresh()
    if self.refresh_pending then return end
    self.refresh_pending = true
    local function go()
        if self.closed then self.refresh_pending = false; return end
        if not isTop(self) then return UIManager:scheduleIn(1.5, go) end   -- un écran est ouvert dessus
        self.refresh_pending = false
        self:refresh()
    end
    UIManager:nextTick(go)
end

--- Photos de profil : on y pense juste après chaque affichage de page.
function PostView:scheduleAvatarPump()
    if self.pump_pending or self.closed or not (self.loader and self.loader.avatar_fetch) then return end
    self.pump_pending = true
    UIManager:scheduleIn(0.05, function()
        self.pump_pending = false
        if not self.closed then self:pumpAvatars() end
    end)
end

--- Remplace SUR PLACE l'initiale d'un auteur par sa photo, dans les commentaires
-- affichés : même taille, donc pas de page à reconstruire ; seul le carré de l'avatar
-- est redessiné. (Reconstruire toute la page à chaque photo coûtait cher.)
-- Retourne vrai si tout a pu être fait sur place.
function PostView:applyAvatar(name)
    local all_ok = true
    for _i, l in ipairs(self.layout or {}) do
        local b = self.blocks[l.idx]
        if b and b.avatar_name == name and b.icon_path then
            local slot = b.slot
            if slot and slot.row and slot.row[1] == slot.box and not slot.photo then
                local box, is_photo = self:avatarBox(b)
                local ns, os_ = box:getSize(), slot.box:getSize()
                if is_photo and ns.w == os_.w and ns.h == os_.h then
                    slot.row[1] = box
                    slot.box = box
                    slot.photo = true
                    local region = Geom:new{ x = slot.dx - 2, y = l.y0 + slot.dy - 2, w = self.av + 4, h = self.av + 4 }
                    UIManager:setDirty(self, function() return "ui", region end)
                else
                    all_ok = false                      -- taille différente : on reconstruit la page
                end
            elseif not (slot and slot.photo) then
                all_ok = false
            end
        end
    end
    return all_ok
end

--- Pour chaque auteur de commentaire : photo déjà sur le disque -> on la pose ;
-- sinon téléchargement en arrière-plan. Les auteurs de la page affichée passent en
-- premier ; ceux des commentaires suivants sont préparés derrière, pour qu'ils
-- soient déjà prêts quand on tourne la page. Sans photo : l'initiale reste.
function PostView:pumpAvatars()
    local l = self.loader
    if not (l and l.avatar_fetch and l.avatar_state) then return end

    local function mark(name, field, value)
        for _j, o in ipairs(self.blocks) do
            if o.avatar_name == name then o[field] = value end
        end
    end
    local need_rebuild = false

    local function handle(b, front)
        local name = b.avatar_name
        local state = l.avatar_state(name)
        if state then
            for _j, o in ipairs(self.blocks) do
                if o.avatar_name == name and not o.icon_path then o.icon_path = state end
            end
            if not self:applyAvatar(name) then need_rebuild = true end
        elseif state == false then
            mark(name, "avatar_done", true)                      -- cet auteur n'a pas de photo
        else
            mark(name, "avatar_busy", true)
            local ok = pcall(l.avatar_fetch, name, function(path)
                mark(name, "avatar_busy", nil)
                mark(name, "avatar_done", true)
                if self.closed or not path then return end
                for _j, o in ipairs(self.blocks) do
                    if o.avatar_name == name and not o.icon_path then o.icon_path = path end
                end
                if not self:applyAvatar(name) then self:scheduleRefresh() end
            end, self, function() mark(name, "avatar_busy", nil) end, front)  -- annulée : on réessaiera
            if not ok then mark(name, "avatar_busy", nil); mark(name, "avatar_done", true) end
        end
    end

    local function wanted(b)
        return b and b.kind == "comment" and b.avatar_name and not b.icon_path
            and not b.avatar_busy and not b.avatar_done
    end

    -- 1) page affichée, en partant du bas : chaque demande « passe devant », donc
    --    l'auteur du haut de la page est servi en premier
    local last_idx = 0
    for i = #(self.layout or {}), 1, -1 do
        local idx = self.layout[i].idx
        if idx > last_idx then last_idx = idx end
        local b = self.blocks[idx]
        if wanted(b) then handle(b, true) end
    end
    -- 2) les commentaires suivants (une page ou deux d'avance), derrière les autres
    local ahead = 0
    for i = last_idx + 1, #self.blocks do
        if ahead >= 14 then break end
        local b = self.blocks[i]
        if b and b.kind == "comment" then
            ahead = ahead + 1
            if wanted(b) then handle(b, false) end
        end
    end
    if need_rebuild then self:scheduleRefresh() end
end

function PostView:isVisible(i)
    for _j, l in ipairs(self.layout) do
        if l.idx == i then return true end
    end
    return false
end

--- Remplace la ligne « Chargement… » par les blocs arrivés (texte, commentaires…)
-- ou par un message d'erreur sur lequel on peut toucher pour réessayer.
function PostView:applyDetail(new_blocks, subtitle_or_err, has_more)
    local at
    for i, b in ipairs(self.blocks) do
        if b.pending then at = i; break end
    end
    if not at then return end
    if new_blocks then
        table.remove(self.blocks, at)
        for k, nb in ipairs(new_blocks) do table.insert(self.blocks, at + k - 1, nb) end
        if subtitle_or_err and subtitle_or_err ~= "" then self.subtitle = subtitle_or_err end
        if has_more and self.loader and self.loader.more then
            -- bloc de fin : tient la place de la suite, qui s'insèrera avant lui
            table.insert(self.blocks, { kind = "label", tail = true,
                text = _("Loading more comments…") })
            self.more_pending = true
        end
        -- les pages après l'affichée sont à recalculer
        for k = #self.starts, self.page + 2, -1 do self.starts[k] = nil end
    else
        local b = self.blocks[at]
        b.pending = nil
        b.kind = "label"
        b.retry = true
        b.text = _("Loading failed: ") .. tostring(subtitle_or_err or "?") .. "  —  " .. _("tap to retry")
    end
    self:refresh()
end

--- Charge le lot suivant de commentaires et l'insère avant le bloc de fin.
-- Rien n'est réordonné : la suite s'ajoute à la fin. La page affichée n'est
-- redessinée que si le bloc de fin y est visible.
function PostView:fetchMore()
    local tail
    for i, b in ipairs(self.blocks) do
        if b.tail then tail = i; break end
    end
    if not tail then self.more_pending = false; return end
    local ok, new_blocks, done = pcall(self.loader.more)
    if ok and new_blocks then
        for k, nb in ipairs(new_blocks) do table.insert(self.blocks, tail + k - 1, nb) end
        if done then
            for i, b in ipairs(self.blocks) do
                if b.tail then table.remove(self.blocks, i); break end
            end
            self.more_pending = false
        end
    else
        local b = self.blocks[tail]
        b.retry_more = true
        b.text = _("Could not load more comments: ") .. tostring(ok and done or new_blocks or "?")
            .. "  —  " .. _("tap to retry")
        self.more_pending = false
    end
    -- le bloc de fin (ou ce qui le remplace) est-il sur la page affichée ?
    for _i, l in ipairs(self.layout) do
        local b = self.blocks[l.idx]
        if not b or b.tail or b.retry_more or l.idx >= tail then
            self:refresh()
            return
        end
    end
    -- le bloc de fin n'est pas sur la page affichée : si elle était la dernière,
    -- elle ne l'est plus et le bouton « Suiv. » doit s'activer
    if self.starts[self.page + 1] == nil then self:refresh() end
end

--- Une étape à la fois (l'interface reste utilisable entre deux) : d'abord le
-- contenu (texte, premier lot de commentaires), puis l'icône du subreddit, puis
-- images et lots suivants de commentaires. Priorité : l'image de la page
-- affichée, puis la suite des commentaires si on est au bout de ce qui est
-- chargé, puis les autres images, puis le reste des commentaires.
function PostView:startLoading()
    if not self.loader or self.loading then return end

    local function nextImage(visible_only)
        if not self.loader.image then return nil end
        local later
        for i, b in ipairs(self.blocks) do
            if b.kind == "image" and not b.path and not b.failed then
                if self:isVisible(i) then return i end
                later = later or i
            end
        end
        if visible_only then return nil end
        return later
    end

    local function loadImage(i)
        local b = self.blocks[i]
        local ok, path, w, h = pcall(self.loader.image, b)
        if ok and path then
            b.path, b.w, b.h = path, w, h
        else
            b.failed = true
        end
        if self:isVisible(i) then self:refresh() end
    end

    local step
    step = function()
        if self.closed then self.loading = false; return end
        -- un autre écran (une image en plein écran, un commentaire) est ouvert : on patiente
        if not isTop(self) then return UIManager:scheduleIn(1.5, step) end

        if self.detail_pending then
            self.detail_pending = false
            local ok, new_blocks, extra, has_more = pcall(self.loader.detail)
            if ok and new_blocks then
                self:applyDetail(new_blocks, extra, has_more)
            else
                self:applyDetail(nil, ok and extra or new_blocks)
            end
            return UIManager:scheduleIn(0.01, step)
        end
        if self.icon_pending then
            self.icon_pending = false
            if self.loader.icon_async then
                pcall(self.loader.icon_async, function(path)
                    if self.closed or not path or not self.blocks[1] then return end
                    self.blocks[1].icon_path = path
                    if self.page == 1 then self:scheduleRefresh() end
                end, self)
            else
                local ok, path = pcall(self.loader.icon)
                if ok and path and self.blocks[1] then
                    self.blocks[1].icon_path = path
                    if self.page == 1 then self:refresh() end
                end
            end
            return UIManager:scheduleIn(0.01, step)
        end

        local visible_image = nextImage(true)
        if visible_image then
            loadImage(visible_image)
        elseif self:translateStep(true) then
            -- textes de la page affichée traduits
        elseif self.more_pending and self.starts[self.page + 1] == nil then
            self:fetchMore()                    -- on est au bout du contenu chargé
        else
            local any = nextImage(false)
            if any then
                loadImage(any)
            elseif self:translateStep(false) then
                -- reste du post traduit
            elseif self.more_pending then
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

return PostView
