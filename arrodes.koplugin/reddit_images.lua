-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Images : détection dans les posts, choix de la bonne taille, téléchargement
dans un cache disque, affichage plein écran (zoom / déplacement via ImageViewer).

Les posts viennent de l'archive avec leurs champs Reddit bruts (preview,
is_gallery, media_metadata…), comme ceux que lit Red3D.

@module koplugin.reddit.images
]]

local DataStorage = require("datastorage")
local Device = require("device")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local Async = require("reddit_async")
local Config = require("reddit_config")
local Net = require("reddit_net")
local UI = require("reddit_ui")
local Util = require("reddit_util")
local _ = require("arrodes_gettext")
local Screen = Device.screen

local Images = {}

---------------------------------------------------------------- détection

local function isDirectImage(u)
    if type(u) ~= "string" then return false end
    local base = u:gsub("%?.*$", ""):lower()
    if base:match("%.jpe?g$") or base:match("%.png$") or base:match("%.gif$") then
        return true
    end
    return u:match("^https?://i%.redd%.it/") ~= nil
end

local function toCand(w, h, u)
    return { w = tonumber(w) or 0, h = tonumber(h) or 0, u = Util.unescapeUrl(u) }
end

local function byWidth(a, b) return a.w < b.w end

--- "gallery", "video", "image", "preview" (lien avec aperçu) ou nil.
local function firstPreview(post)
    local preview = post.preview
    if type(preview) ~= "table" or type(preview.images) ~= "table" then return nil end
    local pv = preview.images[1]
    if type(pv) ~= "table" then return nil end
    return pv
end

--- URL directe de l'image du post (i.redd.it, .jpg, .png…), ou nil.
function Images.directUrl(post)
    if isDirectImage(post.url) then return post.url end
    return nil
end

--- Type de média d'un post, déduit de son URL et de post_hint (les seuls
-- champs disponibles dans les listes) : "gallery", "video", "image",
-- "preview" (lien avec image d'aperçu) ou nil.
function Images.classify(post)
    local url = type(post.url) == "string" and post.url or ""
    -- pas de mode galerie : un post-galerie est traité comme un post à image seule
    -- (sa première image uniquement, sans étiquette ni visionneuse)
    if post.is_gallery == true or url:find("reddit%.com/gallery/") then return "image" end
    if post.is_video == true or url:match("^https?://v%.redd%.it/") or post.post_hint == "hosted:video" then
        return "video"
    end
    if isDirectImage(url) or post.post_hint == "image" then return "image" end
    if post.post_hint == "link" or post.post_hint == "rich:video" or firstPreview(post) or post.has_preview then
        return "preview"
    end
    return nil
end

--- Liste des tailles disponibles pour l'image d'un post (triée par largeur).
function Images.candidatesOf(post)
    local out = {}
    local pv = firstPreview(post)
    if pv then
        if type(pv.resolutions) == "table" then
            for _i, r in ipairs(pv.resolutions) do
                if type(r) == "table" and r.url then table.insert(out, toCand(r.width, r.height, r.url)) end
            end
        end
        if type(pv.source) == "table" and pv.source.url then
            table.insert(out, toCand(pv.source.width, pv.source.height, pv.source.url))
        end
    end
    if isDirectImage(post.url) then
        table.insert(out, { w = 1000000, h = 0, u = post.url })
    end
    table.sort(out, byWidth)
    return out
end

--- Images d'une galerie : liste de listes de tailles.
function Images.galleryEntries(doc)
    local entries = {}
    local items = doc.gallery_data and doc.gallery_data.items or {}
    local meta = doc.media_metadata or {}
    for _i, it in ipairs(items) do
        local m = meta[it.media_id]
        if type(m) == "table" and m.status ~= "failed" then
            local c = {}
            for _j, p in ipairs(m.p or {}) do
                if p.u then table.insert(c, toCand(p.x, p.y, p.u)) end
            end
            if m.s and (m.s.u or m.s.gif) then
                table.insert(c, toCand(m.s.x, m.s.y, m.s.u or m.s.gif))
            end
            table.sort(c, byWidth)
            if #c > 0 then table.insert(entries, c) end
        end
    end
    return entries
end

--- Choisit l'URL selon la qualité demandée.
function Images.pick(cands, quality)
    if not cands or #cands == 0 then return nil end
    if quality == "original" then return cands[#cands].u end
    local sw = Screen:getWidth()
    local target = (quality == "small") and math.floor(sw / 2) or sw
    for _i, c in ipairs(cands) do
        if c.w >= target then return c.u end
    end
    return cands[#cands].u
end

---------------------------------------------------------------- cache disque

local function cacheDir()
    local base = DataStorage:getDataDir() .. "/cache"
    local dir = base .. "/reddit"
    if lfs.attributes(dir, "mode") ~= "directory" then
        lfs.mkdir(base)
        lfs.mkdir(dir)
    end
    return dir
end

local trimCache
local trim_tick = 0

local function maybeTrim(dir, keep)
    trim_tick = trim_tick + 1
    if trim_tick % 25 == 1 then trimCache(dir, keep) end
end

function trimCache(dir, keep)
    local files = {}
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local p = dir .. "/" .. name
            local a = lfs.attributes(p)
            if a and a.mode == "file" then
                table.insert(files, { p = p, t = a.modification or 0 })
            end
        end
    end
    if #files <= keep then return end
    table.sort(files, function(a, b) return a.t > b.t end)
    for i = keep + 1, #files do os.remove(files[i].p) end
end

local function thumbDir()
    local dir = cacheDir() .. "/thumbs"
    if lfs.attributes(dir, "mode") ~= "directory" then lfs.mkdir(dir) end
    return dir
end

--- Vide les caches d'images et de miniatures. Retourne le nombre de fichiers supprimés.
function Images.clearCache()
    local n = 0
    for _i, dir in ipairs({ cacheDir(), thumbDir() }) do
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." then
                if os.remove(dir .. "/" .. name) then n = n + 1 end
            end
        end
    end
    return n
end

local function extOf(url)
    local e = url:gsub("%?.*$", ""):match("%.(%a%a%a%a?)$")
    e = e and e:lower()
    if e == "png" or e == "gif" or e == "jpeg" then return e end
    return "jpg"
end

local function sniff(path)
    local f = io.open(path, "rb")
    if not f then return "" end
    local head = f:read(12) or ""
    f:close()
    return head
end

---------------------------------------------------------------- miniatures

--- Adresse de la miniature d'un post déjà connu (Redlib : vignette ou aperçu).
function Images.thumbSource(post)
    return post.thumb_src or post.thumb_url or post.media_url
end

--- Miniature d'un post complet de l'archive : plus petite taille >= 140 px,
-- sinon le champ "thumbnail".
function Images.thumbSourceFromDoc(doc)
    for _i, c in ipairs(Images.candidatesOf(doc)) do
        if c.w >= 140 and c.w < 1000000 then return c.u end
    end
    local t = doc.thumbnail
    if type(t) == "string" and t:match("^https?://") then return Util.unescapeUrl(t) end
    return nil
end

--- Icône d'un subreddit depuis son document de l'archive (community_icon, sinon icon_img).
function Images.subIconFromDoc(doc)
    for _i, key in ipairs({ "community_icon", "icon_img" }) do
        local u = doc[key]
        if type(u) == "string" and u:match("^https?://") then return Util.unescapeUrl(u) end
    end
    return nil
end

--- Image de carte d'un post de l'archive : plus petite taille >= 600 px (sinon la
-- plus grande), et les proportions de l'original. Retourne src, largeur, hauteur.
function Images.cardSourceFromDoc(doc)
    local pv = doc.preview and type(doc.preview) == "table" and doc.preview.images and doc.preview.images[1]
    local w, h
    if type(pv) == "table" and type(pv.source) == "table" then
        w, h = tonumber(pv.source.width), tonumber(pv.source.height)
    end
    local best, biggest
    for _i, c in ipairs(Images.candidatesOf(doc)) do
        if c.w < 1000000 then
            biggest = c.u
            if not best and c.w >= 600 then best = c.u end
        end
    end
    return best or biggest, w, h
end

--- Image d'un post pour sa carte du fil : (adresse, largeur, hauteur) ou nil.
function Images.cardMedia(post)
    local src = post.card_src or post.media_url or nil
    return src, post.media_w, post.media_h
end

--- Télécharge (avec cache) une miniature. Retourne le chemin du fichier, ou nil.
function Images.ensureThumb(url)
    local dir = thumbDir()
    local path = dir .. "/" .. Util.hash(url) .. "." .. extOf(url)
    if lfs.attributes(path, "mode") == "file" and (lfs.attributes(path, "size") or 0) > 200 then
        return path
    end
    maybeTrim(dir, Config.THUMB_KEEP)
    local ok = Net.download(url, path, 6, 15)
    if ok and (lfs.attributes(path, "size") or 0) > 200 then return path end
    os.remove(path)
    return nil
end

--- Nombre de fichiers et octets d'un dossier (hors sous-dossiers).
function Images.dirStats(dir)
    local n, bytes = 0, 0
    local ok = pcall(function()
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." then
                local a = lfs.attributes(dir .. "/" .. name)
                if a and a.mode == "file" then n = n + 1; bytes = bytes + (a.size or 0) end
            end
        end
    end)
    return ok and n or 0, ok and bytes or 0
end

--- { thumbs = { n, octets }, images = { n, octets } }
function Images.cacheStats()
    local tn, tb = Images.dirStats(thumbDir())
    local bn, bb = Images.dirStats(cacheDir())
    return { thumbs = { tn, tb }, images = { bn, bb } }
end

---------------------------------------------------------------- téléchargements en arrière-plan

local function valid(path)
    return lfs.attributes(path, "mode") == "file" and (lfs.attributes(path, "size") or 0) > 200
end
Images.valid = valid

--- Les premiers octets sont-ils ceux d'un format que KOReader sait lire ? (JPEG, PNG,
-- GIF, WebP). Évite de ranger une page HTML d'erreur comme si c'était une image.
function Images.looksLikeImage(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local head = f:read(16) or ""
    f:close()
    if #head < 12 then return false end
    return head:sub(1, 8) == "\137PNG\r\n\26\n"
        or (head:byte(1) == 0xFF and head:byte(2) == 0xD8)
        or head:sub(1, 3) == "GIF"
        or (head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP")
end

--- Télécharge `url` vers `path` : fichier temporaire puis renommé, donc jamais de
-- fichier à moitié écrit. Fait pour tourner dans un sous-processus. Retourne vrai si bon.
function Images.downloadInto(url, path, block, total)
    local tmp = path .. ".part"
    local ok = Net.download(url, tmp, block or 6, total or 15)
    if ok and (lfs.attributes(tmp, "size") or 0) > 200 and Images.looksLikeImage(tmp)
        and os.rename(tmp, path) then
        return true
    end
    os.remove(tmp)           -- page d'erreur, anti-robots, format inconnu : on ne garde rien
    return false
end

--- Miniature en arrière-plan. done(chemin | nil) est appelé dans l'interface (tout
-- de suite si le fichier est déjà en cache). cancel : appelé si la tâche est annulée.
function Images.thumbAsync(url, owner, done, cancel)
    local dir = thumbDir()
    local path = dir .. "/" .. Util.hash(url) .. "." .. extOf(url)
    if valid(path) then return done(path) end
    maybeTrim(dir, Config.THUMB_KEEP)
    Async.queue{
        key = "t:" .. path, owner = owner, cancel = cancel,
        fn = function() Images.downloadInto(url, path, 6, 15) end,
        done = function() done(valid(path) and path or nil) end,
    }
end

--- Grande image (cache des images) en arrière-plan. done(chemin | nil).
function Images.fileAsync(url, owner, done, cancel)
    local dir = cacheDir()
    local path = dir .. "/" .. Util.hash(url) .. "." .. extOf(url)
    if valid(path) then return done(path) end
    maybeTrim(dir, Config.CACHE_KEEP)
    Async.queue{
        key = "f:" .. path, owner = owner, cancel = cancel,
        fn = function() Images.downloadInto(url, path, 15, 120) end,
        done = function() done(valid(path) and path or nil) end,
    }
end

-- Icônes de subreddits et photos de profil : le sous-processus doit chercher
-- l'adresse (requête) PUIS télécharger. Résultat dans deux fichiers possibles :
-- <base>.img (l'image) ou <base>.none (« il n'y en a pas », valable 7 jours).
function Images.iconBase(kind, name)
    return thumbDir() .. "/" .. kind .. "_" .. Util.hash(tostring(name):lower())
end

--- chemin de l'image | false (pas d'image) | nil (pas encore cherché)
function Images.iconState(base)
    if valid(base .. ".img") then return base .. ".img" end
    local m = lfs.attributes(base .. ".none")
    if m and m.mode == "file" and os.time() - (m.modification or 0) < 7 * 86400 then return false end
    return nil
end

function Images.markNone(base)
    local f = io.open(base .. ".none", "wb")
    if f then f:write("-"); f:close() end
end

--- Lance `fetch` (dans un sous-processus : il écrit <base>.img ou <base>.none) puis
-- appelle done(chemin | nil). Tout de suite si la réponse est déjà sur le disque.
function Images.iconAsync(base, fetch, owner, done, cancel, front)
    local state = Images.iconState(base)
    if state ~= nil then return done(state or nil) end
    maybeTrim(thumbDir(), Config.THUMB_KEEP)
    Async.queue{
        key = "i:" .. base, owner = owner, cancel = cancel, front = front,
        fn = fetch,
        done = function() done(Images.iconState(base) or nil) end,
    }
end

---------------------------------------------------------------- décodage sûr

-- Au-delà, même décoder l'image (une seule fois) saturerait la mémoire d'une liseuse
local MAX_PIXELS = 16000000
-- Petits bitmaps déjà prêts, partagés entre les écrans (octets approximatifs)
-- Cache LRU : les images les plus anciennes sortent en premier, ce qui rend
-- instantané le retour sur une page déjà vue (aucun nouveau décodage).
local KEEP_ONE_MAX = 3000000
local KEEP_TOTAL_MAX = 16000000
local kept, kept_bytes = {}, 0
local kept_order = {}               -- clés, de la plus ancienne à la plus récente

local function keptTouch(key)
    for i = #kept_order, 1, -1 do
        if kept_order[i] == key then table.remove(kept_order, i); break end
    end
    table.insert(kept_order, key)
end
local fail_reason = {}

--- Pourquoi la dernière lecture de ce fichier a échoué (texte court), ou nil.
function Images.failReason(path) return path and fail_reason[path] or nil end

--- Décode l'image `path` et la RÉDUIT pour qu'elle tienne dans w x h (jamais
-- agrandie). Retourne un BlitBuffer et `shared` (vrai : le bitmap est gardé ici,
-- l'ImageWidget ne doit pas le libérer) ; ou nil si l'image est illisible ou démesurée.
--
-- Pourquoi pas ImageWidget{ file = ... } : il décode l'image à sa taille d'ORIGINE
-- et la range dans le cache d'images de KOReader. Si ce bitmap est plus gros que le
-- cache (une capture d'écran en pleine taille utilisée comme miniature, par
-- exemple), KOReader plante : « ffi/lru.lua: not enough storage for cache ».
function Images.fitted(path, w, h)
    w, h = math.max(1, math.floor(w)), math.max(1, math.floor(h))
    local key = path .. "|" .. w .. "x" .. h
    local hit = kept[key]
    if hit ~= nil then
        if hit then keptTouch(key); return hit, true end
        return nil
    end
    local result = false
    local iw, ih = Images.dimensions(path)
    local oversize = iw and ih and iw * ih > MAX_PIXELS
    if not Images.looksLikeImage(path) then
        fail_reason[path] = _("not an image")
    else
        local ok, bb = pcall(function()
            local RenderImage = require("ui/renderimage")
            local bb
            if not oversize then bb = RenderImage:renderImageFile(path, false, w, h) end
            if not bb then
                -- décodeur de secours : MuPDF directement, qui décode DIRECTEMENT à la
                -- taille demandée (sert aussi aux images démesurées sans saturer la mémoire)
                local okm, Mupdf = pcall(require, "ffi/mupdf")
                if okm and Mupdf and Mupdf.renderImage then
                    local fh = io.open(path, "rb")
                    local data = fh and fh:read("*a")
                    if fh then fh:close() end
                    if data and #data > 0 then
                        local okr, res = pcall(Mupdf.renderImage, data, #data, w, h)
                        if okr then bb = res end
                    end
                end
            end
            if not bb then return nil end
            local bw, bh = bb:getWidth(), bb:getHeight()
            local f = math.min(w / bw, h / bh)
            if f < 0.98 then
                local nw, nh = math.max(1, math.floor(bw * f + 0.5)), math.max(1, math.floor(bh * f + 0.5))
                local small
                if RenderImage.scaleBlitBuffer then
                    small = RenderImage:scaleBlitBuffer(bb, nw, nh, true)
                else
                    small = bb:scale(nw, nh)
                    bb:free()
                end
                bb = small
            end
            return bb
        end)
        if ok and bb then
            result = bb
        else
            fail_reason[path] = ok and (oversize and string.format("trop grande %dx%d", iw, ih) or _("decoding refused"))
                or (_("error ") .. tostring(bb):sub(1, 40))
        end
    end
    if not result then
        kept[key] = false
        return nil
    end
    local bytes = result:getWidth() * result:getHeight() * 4
    if bytes > KEEP_ONE_MAX then return result, false end   -- trop gros pour être gardé
    while kept_bytes + bytes > KEEP_TOTAL_MAX and #kept_order > 0 do
        local old = table.remove(kept_order, 1)
        local ob = kept[old]
        if ob then kept_bytes = kept_bytes - ob:getWidth() * ob:getHeight() * 4 end
        kept[old] = nil               -- pas de free() : un écran peut encore l'afficher
    end
    kept[key] = result
    keptTouch(key)
    kept_bytes = kept_bytes + bytes
    return result, true
end

---------------------------------------------------------------- affichage

local function openFile(path, title, quality)
    local ImageViewer = require("ui/widget/imageviewer")
    local bb
    local ok_ri, RenderImage = pcall(require, "ui/renderimage")
    if ok_ri and RenderImage then
        -- décodage directement à la taille de l'écran (économise la mémoire)
        local k = (quality == "original") and 2 or 1
        local okr, res = pcall(RenderImage.renderImageFile, RenderImage, path, false,
            Screen:getWidth() * k, Screen:getHeight() * k)
        if okr then bb = res end
    end
    local ok, viewer = pcall(function()
        if bb then
            return ImageViewer:new{
                image = bb,
                image_disposable = true,
                fullscreen = true,
                with_title_bar = true,
                title_text = title,
            }
        end
        return ImageViewer:new{
            file = path,
            fullscreen = true,
            with_title_bar = true,
            title_text = title,
        }
    end)
    if ok and viewer then
        UIManager:show(viewer)
        return true
    end
    local head = sniff(path)
    os.remove(path)
    if head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then
        UI.showError(_("WebP image: not supported by this version of KOReader."))
    else
        UI.showError(_("Cannot display this image."))
    end
    return false
end

--- Télécharge (avec cache disque) une image. Retourne le chemin, ou nil + erreur.
function Images.fetchFile(url)
    local dir = cacheDir()
    local path = dir .. "/" .. Util.hash(url) .. "." .. extOf(url)
    if lfs.attributes(path, "mode") == "file" and (lfs.attributes(path, "size") or 0) > 200 then
        return path
    end
    maybeTrim(dir, Config.CACHE_KEEP)
    local ok, err = Net.download(url, path)
    if not ok then return nil, err end
    if (lfs.attributes(path, "size") or 0) <= 200 then
        os.remove(path)
        return nil, _("empty file")
    end
    return path
end

local function be16(s, i) return s:byte(i) * 256 + s:byte(i + 1) end
local function be32(s, i) return ((s:byte(i) * 256 + s:byte(i + 1)) * 256 + s:byte(i + 2)) * 256 + s:byte(i + 3) end

--- Largeur et hauteur d'une image PNG, JPEG ou GIF lues dans son en-tête
-- (sans la décoder), pour réserver la bonne place dans la page. nil si inconnu.
function Images.dimensions(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local head = f:read(262144)
    f:close()
    if not head or #head < 24 then return nil end
    if head:sub(1, 8) == "\137PNG\r\n\26\n" then
        return be32(head, 17), be32(head, 21)
    elseif head:sub(1, 3) == "GIF" then
        return head:byte(7) + head:byte(8) * 256, head:byte(9) + head:byte(10) * 256
    elseif head:byte(1) == 0xFF and head:byte(2) == 0xD8 then
        local i = 3
        while i < #head - 9 do
            if head:byte(i) ~= 0xFF then
                i = i + 1
            else
                local m = head:byte(i + 1)
                if m == 0xFF then
                    i = i + 1
                elseif m >= 0xC0 and m <= 0xCF and m ~= 0xC4 and m ~= 0xC8 and m ~= 0xCC then
                    return be16(head, i + 7), be16(head, i + 5)
                elseif m == 0xD8 or m == 0x01 or (m >= 0xD0 and m <= 0xD7) then
                    i = i + 2
                else
                    i = i + 2 + be16(head, i + 2)
                end
            end
        end
    end
    return nil
end

--- Télécharge (avec cache) puis affiche une image en plein écran.
function Images.show(url, title, quality)
    local path, err = UI.withLoading(_("Downloading image…"), function()
        return Images.fetchFile(url)
    end)
    if not path then
        return UI.showError(_("Could not download image: ") .. tostring(err))
    end
    openFile(path, title, quality)
end

---------------------------------------------------------------- galerie

-- Visionneuse de KOReader + balayage gauche/droite pour changer d'image. Elle sait
-- déjà passer d'une image à l'autre par un toucher sur le tiers gauche ou droit de
-- l'écran (ou les touches de page), mais utilise le balayage pour déplacer l'image :
-- on ne le détourne que lorsque l'image est entière à l'écran (rien à déplacer).
local gallery_class
local function galleryViewerClass()
    if gallery_class then return gallery_class end
    local ImageViewer = require("ui/widget/imageviewer")
    gallery_class = ImageViewer:extend{}
    function gallery_class:onSwipe(arg, ges)
        local dir = ges and ges.direction
        if self._images_list and self.scale_factor == 0 and (dir == "west" or dir == "east") then
            if dir == "west" then self:onShowNextImage() else self:onShowPrevImage() end
            return true
        end
        return ImageViewer.onSwipe(self, arg, ges)
    end
    return gallery_class
end

--- Image blanche portant un message, pour une image de la galerie qui n'a pas pu
-- être chargée (la visionneuse a besoin d'un bitmap, jamais de nil).
local function placeholderImage(msg)
    local Blitbuffer = require("ffi/blitbuffer")
    local w, h = Screen:getWidth(), math.floor(Screen:getHeight() / 3)
    local ok, bb = pcall(function()
        local bb = Blitbuffer.new(w, h, Screen.bb and Screen.bb:getType() or nil)
        bb:fill(Blitbuffer.COLOR_WHITE)
        local TextWidget = require("ui/widget/textwidget")
        local Font = require("ui/font")
        local tw = TextWidget:new{ text = msg, face = Font:getFace("cfont", 22), max_width = w - 40 }
        local sz = tw:getSize()
        tw:paintTo(bb, math.floor((w - sz.w) / 2), math.floor((h - sz.h) / 2))
        tw:free()
        return bb
    end)
    if ok and bb then return bb end
    local tiny = Blitbuffer.new(1, 1)
    tiny:fill(Blitbuffer.COLOR_WHITE)
    return tiny
end

--- Plusieurs images dans UNE visionneuse : balayage gauche/droite ou toucher sur
-- le bord gauche/droit pour changer d'image. Chaque image est téléchargée quand on
-- y arrive, et la voisine est préparée en arrière-plan pour que le passage soit rapide.
function Images.showMany(urls, title, quality)
    local n = #urls
    if n == 0 then return false end
    local RenderImage = require("ui/renderimage")
    local k = (quality == "original") and 2 or 1
    local W, H = Screen:getWidth() * k, Screen:getHeight() * k

    local function load(i)
        local path, err = UI.withLoading(string.format(_("Image %d / %d…"), i, n), function()
            return Images.fetchFile(urls[i])
        end)
        local bb
        if path then
            local ok, res = pcall(RenderImage.renderImageFile, RenderImage, path, false, W, H)
            if ok and res then bb = res else os.remove(path) end
        end
        -- les images voisines arrivent pendant qu'on regarde celle-ci
        for _j, d in ipairs({ i + 1, i - 1 }) do
            if urls[d] then Images.fileAsync(urls[d], nil, function() end) end
        end
        return bb or placeholderImage(string.format(_("Image %d / %d unavailable"), i, n)),
            bb ~= nil, err
    end

    -- la première image est chargée avant d'ouvrir : sans réseau, on le dit tout de suite
    local first, ok_first, err = load(1)
    if not ok_first then
        if first and first.free then first:free() end
        return UI.showError(_("Could not download image: ") .. tostring(err))
    end
    local list = { image_disposable = true }
    for i = 1, n do
        list[i] = function()
            if i == 1 and first then
                local b = first
                first = nil                  -- la visionneuse libère l'image en la quittant
                return b
            end
            return (load(i))
        end
    end
    local ok, viewer = pcall(function()
        return galleryViewerClass():new{
            image = list,
            image_disposable = true,
            images_list_nb = n,
            fullscreen = true,
            with_title_bar = true,
            title_text = string.format(_("%s · %d images"), title or "", n),
        }
    end)
    if ok and viewer then
        UIManager:show(viewer)
        return true
    end
    -- repli : la première image seule
    if first and first.free then first:free() end
    return Images.show(urls[1], title, quality)
end

return Images
