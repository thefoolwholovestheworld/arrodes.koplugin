-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Tâches réseau en arrière-plan.

Chaque tâche s'exécute dans un sous-processus (comme le fait KOReader pour ses
propres téléchargements) : l'interface reste utilisable pendant que les images
arrivent, et jusqu'à Async.MAX tâches avancent en parallèle au lieu de
s'enchaîner l'une après l'autre en bloquant l'écran.

Le sous-processus ne communique que par des fichiers (image téléchargée, ou
fichier-marqueur « rien à trouver ») : il ne touche ni à l'interface ni aux
réglages. `done` est appelé dans l'interface, une fois la tâche terminée.

Si KOReader ne sait pas lancer de sous-processus, la tâche s'exécute
directement (l'écran attend, comme avant) : rien ne casse.

@module koplugin.reddit.async
]]

local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")
local Power = require("reddit_power")

local Async = {}

Async.MAX = 5            -- tâches en parallèle
local POLL_MIN = 0.1     -- secondes entre deux vérifications (juste après une arrivée)
local POLL_MAX = 0.4     -- ... puis on espace : moins de réveils du processeur
local poll = POLL_MIN

-- Combien de tâches ont réellement tourné en sous-processus, et combien en repli
-- direct (l'écran attend) : si « direct » augmente, les sous-processus ne marchent pas.
Async.stats = { forked = 0, direct = 0 }

local running = {}       -- tâches en cours (sous-processus lancé)
local waiting = {}       -- tâches en attente d'une place
local by_key = {}        -- key -> tâche (en cours ou en attente)
local ticking = false

local function finish(job)
    if job.key and by_key[job.key] == job then by_key[job.key] = nil end
    for _i, cb in ipairs(job.done) do pcall(cb) end
end

local function launch(job)
    local pid
    if ffiutil.runInSubProcess then
        local ok, res = pcall(ffiutil.runInSubProcess, function() pcall(job.fn) end)
        if ok and res then pid = res end
    end
    if not pid then
        -- repli : pas de sous-processus, on exécute ici (l'interface attend)
        Async.stats.direct = Async.stats.direct + 1
        pcall(job.fn)
        finish(job)
        return
    end
    Async.stats.forked = Async.stats.forked + 1
    job.pid = pid
    table.insert(running, job)
end

local function pump()
    while #running < Async.MAX and #waiting > 0 do
        launch(table.remove(waiting, 1))
    end
end

local tick
local function schedule()
    if ticking then return end
    ticking = true
    UIManager:scheduleIn(poll, tick)
end

tick = function()
    ticking = false
    Power.touch()
    local finished, still = {}, {}
    for _i, job in ipairs(running) do
        local ok, done = pcall(ffiutil.isSubProcessDone, job.pid)
        if ok and not done then table.insert(still, job) else table.insert(finished, job) end
    end
    running = still
    -- rien n'est arrivé : on espace les vérifications ; une arrivée les rapproche
    if #finished > 0 then poll = POLL_MIN else poll = math.min(POLL_MAX, poll * 1.5) end
    -- les rappels peuvent lancer d'autres tâches : on met d'abord `running` à jour
    for _i, job in ipairs(finished) do finish(job) end
    pump()
    if #running > 0 or #waiting > 0 then schedule() end
end

--- Met une tâche en file.
-- spec.fn     : exécutée dans le sous-processus (réseau, écriture de fichiers)
-- spec.done   : appelée ensuite dans l'interface
-- spec.key    : (facultatif) deux demandes de même clé ne lancent qu'une tâche
-- spec.owner  : (facultatif) écran propriétaire, pour annuler ses tâches en attente
-- spec.cancel : (facultatif) appelée si la tâche est annulée avant d'avoir démarré
-- spec.front  : (facultatif) vrai = passe devant les tâches en attente
function Async.queue(spec)
    local key = spec.key
    if key and by_key[key] then
        if spec.done then table.insert(by_key[key].done, spec.done) end
        return
    end
    local job = {
        fn = spec.fn, key = key, owner = spec.owner, cancel = spec.cancel,
        done = { spec.done },
    }
    if key then by_key[key] = job end
    Power.touch()
    if #running == 0 then poll = POLL_MIN end    -- nouvelle série : on redevient réactif
    if spec.front then table.insert(waiting, 1, job) else table.insert(waiting, job) end
    pump()
    if #running > 0 or #waiting > 0 then schedule() end
end

--- Annule les tâches de `owner` qui n'ont pas encore démarré (celles en cours
-- vont à leur terme). À appeler quand l'écran change de page ou se ferme.
function Async.cancelWaiting(owner)
    local keep = {}
    for _i, job in ipairs(waiting) do
        if job.owner == owner then
            if job.key and by_key[job.key] == job then by_key[job.key] = nil end
            if job.cancel then pcall(job.cancel) end
        else
            table.insert(keep, job)
        end
    end
    waiting = keep
end

--- Nombre de tâches (en cours + en attente) : pour les tests.
function Async.pending() return #running + #waiting end

return Async
