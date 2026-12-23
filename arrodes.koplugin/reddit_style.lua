-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Style commun : polices, couleurs, barre de titre, pied de page à boutons,
ligne d'infos (pseudo en gras, le reste en gris).

Tout ce qui touche à l'apparence est ici, pour que les écrans restent cohérents.

@module koplugin.reddit.style
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local Size = require("ui/size")
local lfs = require("libs/libkoreader-lfs")
local TextWidget = require("ui/widget/textwidget")
local Util = require("reddit_util")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("arrodes_gettext")
local Screen = Device.screen

local Style = {}

---------------------------------------------------------------- couleurs

--- Gris de 0 (noir) à 255 (blanc), avec repli sur les constantes de KOReader.
function Style.gray(v)
    v = math.max(0, math.min(255, math.floor(v)))
    if Blitbuffer.Color8 then
        local ok, c = pcall(Blitbuffer.Color8, v)
        if ok and c then return c end
    end
    if v < 64 then return Blitbuffer.COLOR_BLACK end
    if v < 110 then return Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK end
    if v < 180 then return Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_BLACK end
    if v < 235 then return Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_WHITE end
    return Blitbuffer.COLOR_WHITE
end

-- Contraste élevé (Réglages) : gris plus sombres, pour les écrans e-ink pâles.
local strict = false
function Style.setContrast(key) strict = (key == "high") end
function Style.isStrict() return strict end

local COLORS = {
    text = function() return Blitbuffer.COLOR_BLACK end,
    muted = function() return Style.gray(strict and 0x18 or 0x44) end,      -- infos secondaires
    read = function() return Style.gray(strict and 0x78 or 0x66) end,       -- post déjà lu
    border = function() return Style.gray(strict and 0x30 or 0x88) end,     -- contour des images
    line = function() return Style.gray(strict and 0x60 or 0xB0) end,       -- séparateurs, fils de discussion
    band = function() return Style.gray(strict and 0xD4 or 0xE6) end,       -- bandeau de section
    highlight = function() return Style.gray(strict and 0xB0 or 0xD0) end,  -- ligne touchée
    white = function() return Blitbuffer.COLOR_WHITE end,
}

-- Densité de l'affichage (Réglages) : espaces entre les éléments des cartes.
local density = 1
local DENSITIES = { compact = 0.55, normal = 1, airy = 1.5 }
function Style.setDensity(key) density = DENSITIES[key] or 1 end
--- Espace vertical/horizontal adapté à la densité choisie.
function Style.space(n) return math.max(1, Screen:scaleBySize(n * density)) end
--- Facteur léger pour la taille des vignettes (0,9 serré … 1,1 aéré).
function Style.imgScale() return 0.75 + 0.25 * density end

function Style.color(name)
    return (COLORS[name] or COLORS.text)()
end

---------------------------------------------------------------- polices

local FACES = {
    title = { "tfont", 22 },
    title_big = { "tfont", 25 },
    logo = { "tfont", 34 },
    body = { "cfont", 21 },
    author = { "tfont", 17 },
    meta = { "cfont", 16 },
    small = { "cfont", 15 },
    nav = { "cfont", 19 },
    nav_big = { "tfont", 30 },
    button = { "cfont", 18 },
}

-- Taille du texte réglable (Réglages) : 1 = normale
local text_scale = 1

function Style.setScale(f)
    f = tonumber(f) or 1
    if f < 0.7 then f = 0.7 elseif f > 1.8 then f = 1.8 end
    text_scale = f
end

function Style.getScale()
    return text_scale
end

local FACE_CACHE = {}
function Style.face(role)
    local key = tostring(role) .. "|" .. tostring(text_scale)
    local hit = FACE_CACHE[key]
    if hit then return hit end
    local f = FACES[role] or FACES.body
    -- les boutons de navigation (×) gardent leur taille : ils servent de cibles tactiles
    local size = (role == "nav_big") and f[2] or math.floor(f[2] * text_scale + 0.5)
    local face = Font:getFace(f[1], size)
    FACE_CACHE[key] = face
    return face
end

---------------------------------------------------------------- éléments

--- Ligne d'infos : parts = { { text, bold }, ... } séparées par " · ".
-- Le texte en gras est noir, le reste gris ; tout est tronqué à `max_w`.
function Style.metaRow(parts, max_w)
    local group = HorizontalGroup:new{ align = "center" }
    local used = 0
    for _i, part in ipairs(parts) do
        local text = part.text
        if text and text ~= "" then
            if #group > 0 then
                local sep = TextWidget:new{ text = "  ·  ", face = Style.face("meta"), fgcolor = Style.color("muted") }
                local sw = sep:getSize().w
                if max_w - used - sw < Screen:scaleBySize(30) then break end
                table.insert(group, sep)
                used = used + sw
            end
            local w = TextWidget:new{
                text = text,
                face = Style.face(part.bold and "author" or "meta"),
                fgcolor = part.bold and Style.color("text") or Style.color("muted"),
                max_width = max_w - used,
            }
            table.insert(group, w)
            used = used + w:getSize().w
            if used >= max_w then break end
        end
    end
    return group
end

--- Icône de KOReader si le thème l'a (on vérifie le fichier), sinon un symbole texte.
-- Les icônes (SVG) coûtent cher à dessiner : chaque taille n'est rendue qu'une fois.
local ICON_CACHE = {}
local ICON_EXISTS = {}

--- Widget d'icône mis en cache. spec : { icon = "nom" } ou { file = "chemin.svg" }.
function Style.iconWidget(spec, w, h)
    local key = tostring(spec.file or spec.icon) .. "|" .. w .. "x" .. h
    local hit = ICON_CACHE[key]
    if hit then return hit end
    local ok, IconWidget = pcall(require, "ui/widget/iconwidget")
    if not ok then return nil end
    local okw, widget = pcall(function()
        return IconWidget:new{ icon = spec.icon, file = spec.file, width = w, height = h }
    end)
    if okw and widget then ICON_CACHE[key] = widget; return widget end
    return nil
end

function Style.icon(name, fallback, size)
    size = size or Screen:scaleBySize(26)
    local exists = ICON_EXISTS[name]
    if exists == nil then
        exists = false
        for _i, theme in ipairs({ "mdlight", "mdlight_old" }) do
            if lfs.attributes("resources/icons/" .. theme .. "/" .. name .. ".svg", "mode") == "file" then
                exists = true
                break
            end
        end
        ICON_EXISTS[name] = exists
    end
    if exists then
        local w = Style.iconWidget({ icon = name }, size, size)
        if w then return w end
    end
    return TextWidget:new{ text = fallback, face = Style.face("nav_big"), fgcolor = Style.color("text") }
end

--- Fine ligne horizontale.
function Style.rule(width, color_name, thickness)
    return LineWidget:new{
        dimen = Geom:new{ w = width, h = thickness or Size.line.thin },
        background = Style.color(color_name or "line"),
    }
end

---------------------------------------------------------------- logo « Arrodes »

local APP_NAME = "Arrodes"

--- Marge à gauche du logo (augmenter pour le pousser vers la droite).
function Style.logoLeft() return Screen:scaleBySize(28) end

local function textHeight(role)
    local probe = TextWidget:new{ text = "Ag", face = Style.face(role) }
    local h = probe:getSize().h
    probe:free()
    return h
end

--- Bord droit (zone tactile) du mot « Arrodes ».
function Style.logoRight()
    local probe = TextWidget:new{ text = APP_NAME, face = Style.face("logo") }
    local w = probe:getSize().w
    probe:free()
    return Style.logoLeft() + w + Screen:scaleBySize(12)
end

--- Hauteur nécessaire : le logo et `lines` petites lignes en dessous.
function Style.brandHeight(lines)
    return textHeight("logo") + (lines or 0) * textHeight("small") + Screen:scaleBySize(10)
end

--- Logo « Arrodes » avec, en petit en dessous, le nom de l'écran (et un sous-titre).
function Style.brand(title, max_width, subtitle)
    local col = VerticalGroup:new{ align = "left",
        TextWidget:new{ text = APP_NAME, face = Style.face("logo"),
            fgcolor = Style.color("text"), max_width = max_width },
    }
    local function small(text, color)
        if text and text ~= "" and text ~= APP_NAME then
            table.insert(col, TextWidget:new{ text = Util.truncate(text, 110), face = Style.face("small"),
                fgcolor = Style.color(color), max_width = max_width })
        end
    end
    small(title, "text")
    small(subtitle, "muted")
    return col
end

--- Barre de titre : logo, nom de l'écran en petit, sous-titre gris, à droite (optionnels)
-- indicateur de page, bouton encadré, croix de fermeture.
-- o = { width, height, pad, title, subtitle, pager, buttons = { { tag, text }, ... } }
-- (ou button = "texte" pour un seul bouton, de tag "button").
-- Retourne le widget et les zones tactiles : <tag>_x0 pour chaque bouton (de
-- gauche à droite), pager_x0 et close_x0.
function Style.titleBar(o)
    local pad = o.pad
    local cell_w = o.cell_w          -- optionnel : chaque bouton dans une cellule de taille fixe
    local gap = cell_w and 0 or pad * 2
    local close = o.close_widget or TextWidget:new{ text = "×", face = Style.face("nav_big") }
    local items = {}
    if o.pager then
        table.insert(items, { tag = "pager", w = TextWidget:new{
            text = o.pager, face = Style.face("meta"), fgcolor = Style.color("muted") } })
    end
    local buttons = o.buttons or (o.button and { { tag = "button", text = o.button } }) or {}
    for _i, bt in ipairs(buttons) do
        if bt.widget then
            table.insert(items, { tag = bt.tag, w = bt.widget })
        else
        table.insert(items, { tag = bt.tag, w = FrameContainer:new{
            bordersize = 1, color = Style.color("border"), radius = Screen:scaleBySize(8),
            padding = Screen:scaleBySize(4), margin = 0,
            TextWidget:new{ text = bt.text, face = Style.face("button") },
        } })
        end
    end
    table.insert(items, { tag = "close", w = close })

    local right_w = 0
    for i, it in ipairs(items) do
        if cell_w and it.tag ~= "pager" then
            it.w = CenterContainer:new{ dimen = Geom:new{ w = cell_w, h = o.cell_h or cell_w }, it.w }
        end
        it.size = it.w:getSize()
        right_w = right_w + it.size.w + (i > 1 and gap or 0)
    end
    local left = Style.logoLeft()
    local title = Style.brand(o.title, math.max(1, o.width - left - right_w - pad * 2), o.subtitle)
    local spacer = math.max(0, o.width - left - pad - title:getSize().w - right_w)

    local zones = {}
    local x = o.width - pad - right_w
    local line = HorizontalGroup:new{ align = "center", HorizontalSpan:new{ width = left }, title,
        HorizontalSpan:new{ width = spacer } }
    for i, it in ipairs(items) do
        zones[it.tag .. "_x0"] = x - (i > 1 and 0 or 0)
        if i > 1 then table.insert(line, HorizontalSpan:new{ width = gap }) end
        table.insert(line, it.w)
        x = x + it.size.w + gap
    end
    -- la croix prend un peu de marge tactile à gauche
    if zones.close_x0 and not cell_w then zones.close_x0 = zones.close_x0 - pad end
    table.insert(line, HorizontalSpan:new{ width = pad })

    local bar = VerticalGroup:new{
        align = "left",
        LeftContainer:new{ dimen = Geom:new{ w = o.width, h = o.height - Size.line.thin * 2 }, line },
        Style.rule(o.width, "text", Size.line.thin * 2),
    }
    return bar, zones
end

--- Pied de page : [ ‹ Préc. ]   2 / 5   [ Suiv. › ]
-- Un bouton encadré = disponible ; sans cadre et grisé = indisponible.
--- Complète `group` (VerticalGroup) par du vide jusqu'à `target_h`. Sans ça, le
-- pied de page se collait juste sous le dernier contenu (au milieu de l'écran) et
-- le fond blanc ne couvrait pas tout l'écran : l'ancien écran restait visible dessous.
function Style.fillTo(group, target_h)
    local ok, size = pcall(function() return group:getSize() end)
    if not ok or not size then return end
    local missing = math.floor(target_h - size.h)
    if missing > 0 then
        table.insert(group, VerticalSpan:new{ width = missing })
        -- IMPORTANT : getSize() a mis la taille et les positions en cache ; sans cette
        -- remise à zéro, l'élément ajouté n'a pas de position et le dessin plante.
        if group.resetLayout then
            group:resetLayout()
        else
            group._size, group._offsets = nil, nil
        end
    end
end

function Style.footer(width, height, page, total, has_prev, has_next, label_override, plain_arrows, minimal)
    local cell_w = math.floor(width / 3)
    local edge = Screen:scaleBySize(10)
    -- flèche seule, collée au bord de l'écran ; grisée si indisponible
    local function arrow(text, enabled, right)
        local label = TextWidget:new{
            text = text,
            face = Style.face("nav_big"),
            fgcolor = enabled and Style.color("text") or Style.color("line"),
        }
        local Container = right and require("ui/widget/container/rightcontainer") or LeftContainer
        return Container:new{
            dimen = Geom:new{ w = cell_w, h = height },
            HorizontalGroup:new{
                align = "center",
                right and label or HorizontalSpan:new{ width = edge },
                right and HorizontalSpan:new{ width = edge } or label,
            },
        }
    end
    local label = label_override or (total and string.format("%d / %d", page, total) or tostring(page))
    if minimal then
        -- juste « 1/8 » au centre (les tiers gauche / droit du pied de page restent tactiles)
        return CenterContainer:new{
            dimen = Geom:new{ w = width, h = height },
            TextWidget:new{ text = label_override or (total and string.format("%d/%d", page, total) or tostring(page)),
                face = Style.face("nav"), fgcolor = Style.color("muted") },
        }
    end
    return HorizontalGroup:new{
        align = "center",
        arrow(plain_arrows and "<" or "‹", has_prev, false),
        CenterContainer:new{
            dimen = Geom:new{ w = width - cell_w * 2, h = height },
            TextWidget:new{ text = label, face = Style.face("nav"), fgcolor = Style.color("muted") },
        },
        arrow(plain_arrows and ">" or "›", has_next, true),
    }
end

return Style
