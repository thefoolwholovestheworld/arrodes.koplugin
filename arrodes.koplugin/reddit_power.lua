-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Économie de batterie.

Le Wi-Fi est le premier poste de consommation d'une liseuse. Le plugin l'allume
quand il en a besoin (NetworkMgr:runWhenOnline) ; ce module l'éteint une fois
le plugin inactif depuis un moment, mais seulement si c'est le plugin qui l'a
allumé : un Wi-Fi que l'utilisateur avait déjà activé n'est jamais touché.

« Inactif » = aucune requête réseau récente (Power.touch) et aucune tâche en
arrière-plan en cours (Async.pending).

@module koplugin.reddit.power
]]

local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")

local Power = {}

-- Secondes d'inactivité avant de couper le Wi-Fi ; 0 = ne jamais le couper.
Power.DEFAULT_IDLE = 600

-- Quand plus aucun écran du plugin n'est ouvert, on ne garde le Wi-Fi que ce délai.
Power.LEAVE_DELAY = 30

local store                 -- réglages (fournis par Power.setStore)
local last = os.time()      -- dernière activité réseau
local we_enabled = false    -- vrai si c'est le plugin qui a allumé le Wi-Fi
local armed = false         -- une vérification est déjà planifiée

function Power.setStore(s) store = s end

local function idleSeconds()
    local v = store and store:get("wifi_idle", tostring(Power.DEFAULT_IDLE)) or tostring(Power.DEFAULT_IDLE)
    if v == "off" then return 0 end
    return tonumber(v) or Power.DEFAULT_IDLE
end

local function wifiIsOn()
    -- nil = on ne sait pas : on considère qu'il est allumé et on n'y touche pas
    local ok, on = pcall(function() return NetworkMgr:isWifiOn() end)
    if not ok or on == nil then return true end
    return on and true or false
end

local function turnOff()
    if NetworkMgr.disableWifi then
        pcall(NetworkMgr.disableWifi, NetworkMgr, nil, false)
    elseif NetworkMgr.turnOffWifi then
        pcall(NetworkMgr.turnOffWifi, NetworkMgr)
    end
end

--- Vrai si au moins un écran du plugin est encore affiché.
local function pluginOpen()
    local ok, res = pcall(function()
        for _i, w in ipairs(UIManager._window_stack or {}) do
            if w.widget and w.widget.is_arrodes and not w.widget.closed then return true end
        end
        return false
    end)
    if not ok then return true end      -- doute : on ne coupe pas trop tôt
    return res
end

local arm
local function check()
    armed = false
    if not we_enabled then return end
    local limit = idleSeconds()
    if limit <= 0 then return end                       -- réglage : ne jamais couper
    if not pluginOpen() then limit = math.min(limit, Power.LEAVE_DELAY) end
    if not wifiIsOn() then we_enabled = false; return end -- déjà éteint (par l'utilisateur ou KOReader)
    local pending = 0
    local ok, Async = pcall(require, "reddit_async")
    if ok and Async then pending = Async.pending() end
    local quiet = os.time() - last
    if pending > 0 or quiet < limit then
        if pending > 0 then last = os.time() end
        return arm(math.max(5, limit - quiet))
    end
    we_enabled = false
    turnOff()
end

arm = function(delay)
    if armed then UIManager:unschedule(check) end
    armed = true
    UIManager:scheduleIn(delay or idleSeconds(), check)
end

--- À appeler quand un écran du plugin se ferme : si c'était le dernier, le Wi-Fi
-- ne reste allumé que quelques secondes.
function Power.closed()
    if not we_enabled or idleSeconds() <= 0 then return end
    arm(Power.LEAVE_DELAY + 1)
end

--- Mode de rafraîchissement e-ink des changements de page : « ui » (rapide) ou
-- « partial » (texte plus net, mais environ une demi-seconde de plus).
function Power.refreshMode()
    if not store or store:get("fast_refresh", true) then return "ui" end
    return "partial"
end

--- Note une activité réseau (simple horodatage : sans danger dans un sous-processus).
function Power.touch() last = os.time() end

--- Comme NetworkMgr:runWhenOnline, en retenant si c'est le plugin qui allume le Wi-Fi.
function Power.runWhenOnline(callback)
    -- KOReader rallume souvent le Wi-Fi au démarrage : par défaut, le plugin le
    -- coupe aussi dans ce cas (réglage « Couper aussi un Wi-Fi déjà allumé »)
    local take_over = not store or store:get("wifi_cut_existing", true)
    if take_over or not wifiIsOn() then we_enabled = true end
    Power.touch()
    NetworkMgr:runWhenOnline(function()
        Power.touch()
        if we_enabled and idleSeconds() > 0 then arm() end
        callback()
    end)
end

return Power
