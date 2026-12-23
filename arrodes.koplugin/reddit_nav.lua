-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--- Écrans ouverts du plugin : toucher « Arrodes » ramène à l'accueil.
local UIManager = require("ui/uimanager")

local Nav = {}
local open = {}   -- du plus ancien au plus récent

function Nav.add(widget)
    local previous = widget.onCloseWidget
    widget.onCloseWidget = function(self, ...)
        for i = #open, 1, -1 do
            if open[i] == self then table.remove(open, i) end
        end
        if previous then return previous(self, ...) end
    end
    table.insert(open, widget)
end

function Nav.goHome()
    local home
    for i = #open, 1, -1 do
        if open[i].is_home then home = open[i] break end
    end
    local others = {}
    for i = #open, 1, -1 do
        if open[i] ~= home then table.insert(others, open[i]) end
    end
    for _i, w in ipairs(others) do
        UIManager:close(w)
        if w.is_arrodes then require("reddit_power").closed() end
    end
    if home then
        if home.tab ~= home.home_tab then
            home:switchTab(home.home_tab)
        else
            home:goTo(1)
        end
        UIManager:setDirty(home, "full")
    end
end

--- Message d'aide, une seule fois : à la toute première ouverture du plugin.
function Nav.welcome(store)
    if store:get("welcomed", false) then return end
    store:set("welcomed", true)
    local InfoMessage = require("ui/widget/infomessage")
    local popup = InfoMessage:new{
        text = "Welcome to Arrodes!\n\nTo quit, swipe down from the top (middle of the screen).\nTap “Arrodes” to go back to the home page.",
    }
    popup.is_hint = true    -- le fil continue de charger derrière
    UIManager:show(popup)
    UIManager:forceRePaint()
end

return Nav
