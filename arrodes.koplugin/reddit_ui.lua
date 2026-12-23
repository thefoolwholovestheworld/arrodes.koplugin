-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Petits outils d'interface partagés par les écrans du plugin.

@module koplugin.reddit.ui
]]

local Power = require("reddit_power")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local _ = require("arrodes_gettext")
local Screen = Device.screen

local UI = {}

--- Exécute fn ; si elle plante, affiche l'erreur au lieu de ne rien faire.
function UI.safe(fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        require("logger").warn("Reddit plugin error:", err)
        UIManager:show(InfoMessage:new{
            text = _("Error in the Reddit plugin:\n") .. tostring(err):sub(1, 400),
        })
    end
    return ok
end

--- Affiche un message pendant que fn() tourne ; retourne ses deux résultats.
function UI.withLoading(msg, fn)
    local info = InfoMessage:new{ text = msg }
    UIManager:show(info)
    UIManager:forceRePaint()
    local a, b = fn()
    UIManager:close(info)
    return a, b
end

function UI.showError(msg)
    UIManager:show(InfoMessage:new{ text = msg })
end

--- Menu plein écran. Les callbacks (touche) et hold_callback (appui long)
-- sont gérés ici pour fonctionner pareil sur toutes les versions de KOReader.
function UI.showMenu(title, items)
    local menu
    menu = Menu:new{
        -- « Arrodes » en grand, nom de l'écran en petit en dessous
        title = "Arrodes",
        subtitle = (title ~= "Arrodes") and title or nil,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        covers_fullscreen = true,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        close_callback = function() UIManager:close(menu); Power.closed() end,
    }
    menu.is_arrodes = true
    menu.onMenuSelect = function(_self, item)
        if item and item.callback then UI.safe(item.callback) end
        return true
    end
    menu.onMenuHold = function(_self, item)
        if item and item.hold_callback then UI.safe(item.hold_callback) end
        return true
    end
    require("reddit_nav").add(menu)
    UIManager:show(menu)
    return menu
end

function UI.askText(title, hint, on_ok, initial)
    local dlg
    dlg = InputDialog:new{
        title = title,
        input = initial or "",
        input_hint = hint,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dlg) end },
            { text = _("OK"), is_enter_default = true, callback = function()
                local t = dlg:getInputText()
                UIManager:close(dlg)
                if t and t ~= "" then on_ok(t) end
            end },
        }},
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

--- Saisie directe avec plusieurs boutons d'action (comme la barre de recherche du site).
-- actions = { { text, default = bool, callback = function(texte) }, ... }
function UI.askTextActions(title, hint, actions)
    local dlg
    local row = {
        { text = _("Cancel"), id = "close", callback = function() UIManager:close(dlg) end },
    }
    for _i, a in ipairs(actions) do
        table.insert(row, {
            text = a.text,
            is_enter_default = a.default and true or nil,
            callback = function()
                local t = dlg:getInputText()
                UIManager:close(dlg)
                if t and t ~= "" then a.callback(t) end
            end,
        })
    end
    dlg = InputDialog:new{ title = title, input = "", input_hint = hint, buttons = { row } }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

return UI
