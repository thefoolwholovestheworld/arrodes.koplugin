-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Avatars générés pour les auteurs : un rond gris avec l'initiale du pseudo.
La nuance est choisie d'après le pseudo (toujours la même pour un même auteur).

Pourquoi générés : ni Redlib ni l'archive ne fournissent les photos de profil
des auteurs sans une requête par utilisateur. Les icônes de subreddits, elles,
sont de vraies images (voir reddit_images.lua).

@module koplugin.reddit.avatar
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local TextWidget = require("ui/widget/textwidget")
local Style = require("reddit_style")
local Util = require("reddit_util")
local Screen = Device.screen

local Avatar = {}

local SHADES = { 0.12, 0.28, 0.42, 0.58, 0.72 }

--- Premier caractère alphanumérique du pseudo (UTF-8 entier), en majuscule.
function Avatar.initial(name)
    local ch = tostring(name or ""):match("[%w\194-\244][\128-\191]*")
    if not ch then return "?" end
    return ch:upper()
end

--- Nuance (0 = noir, 1 = blanc) associée à un pseudo.
function Avatar.shade(name)
    local h = tonumber(Util.hash(tostring(name or "")):sub(1, 8), 16) or 0
    return SHADES[h % #SHADES + 1]
end

--- Widget carré de côté `size` pixels.
function Avatar.new(name, size)
    local level = Avatar.shade(name)
    local bg = Style.gray(level * 255)
    local fg = (level <= 0.45) and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
    local unit = Screen:scaleBySize(100) / 100
    local pts = math.max(10, math.floor(size / unit * 0.5))
    return FrameContainer:new{
        radius = math.floor(size / 2),
        background = bg,
        bordersize = 0,
        padding = 0,
        margin = 0,
        width = size,
        height = size,
        CenterContainer:new{
            dimen = Geom:new{ w = size, h = size },
            TextWidget:new{
                text = Avatar.initial(name),
                face = Font:getFace("tfont", pts),
                fgcolor = fg,
            },
        },
    }
end

return Avatar
