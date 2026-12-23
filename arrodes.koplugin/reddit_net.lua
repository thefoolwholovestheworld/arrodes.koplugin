-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Accès réseau : JSON et téléchargement de fichiers.

@module koplugin.reddit.net
]]

local JSON = require("json")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")
local Power = require("reddit_power")
local http = require("socket.http")
local Config = require("reddit_config")
local Gzip = require("reddit_gzip")
local _ = require("arrodes_gettext")

local Net = {}

-- rapidjson décode "null" en une valeur spéciale qui est "vraie" en Lua :
-- sans nettoyage, post.preview ou post.is_video valent quelque chose alors
-- qu'ils sont vides, et le moindre accès plante. On les remplace par nil.
local rapidjson_null
do
    local ok, rj = pcall(require, "rapidjson")
    if ok and rj then rapidjson_null = rj.null end
end

local function stripNulls(v)
    if type(v) ~= "table" then return v end
    for k, x in pairs(v) do
        if rapidjson_null ~= nil and x == rapidjson_null then
            v[k] = nil
        elseif type(x) == "table" then
            stripNulls(x)
        end
    end
    return v
end

-- Pas de "image/webp" ici : sans ça, preview.redd.it renvoie du JPEG/PNG
local IMAGE_ACCEPT = "image/jpeg, image/png, image/gif;q=0.9, */*;q=0.5"

local function clientFor(url)
    if url:match("^https") then
        local ok, https = pcall(require, "ssl.https")
        if ok and https then return https end
    end
    return http
end

--- GET avec compression gzip quand elle est disponible (les pages HTML et JSON
-- se compressent 5 à 8 fois : bien moins à transférer). Si la réponse compressée
-- ne peut pas être lue, on ne demande plus de gzip et on refait la requête telle
-- qu'avant. Retourne code, status, corps (décompressé).
local function fetch(url, headers, block, total, no_redirect)
    Power.touch()
    local use_gzip = Gzip.available()
    local code, status, body, resp_headers
    for _attempt = 1, 2 do
        local h = {}
        for k, v in pairs(headers) do h[k] = v end
        if use_gzip then h["Accept-Encoding"] = "gzip" end
        local sink = {}
        socketutil:set_timeout(block, total)
        local resp
        local req = {
            url = url,
            method = "GET",
            headers = h,
            sink = ltn12.sink.table(sink),
        }
        if no_redirect then req.redirect = false end
        code, resp, status = socket.skip(1, clientFor(url).request(req))
        socketutil:reset_timeout()
        body = table.concat(sink)
        local enc = type(resp) == "table" and resp["content-encoding"] or nil
        resp_headers = type(resp) == "table" and resp or nil
        if not (enc and tostring(enc):lower():find("gzip", 1, true)) then break end
        local plain = Gzip.inflate(body)
        if plain then body = plain; break end
        if not use_gzip then body = ""; break end
        Gzip.disable()               -- lecture impossible : on réessaie sans compression
        use_gzip = false
    end
    return code, status, body, resp_headers
end

-- L'archive Arctic Shift répond parfois « 422 Timeout. Maybe slow down a bit » quand
-- elle est chargée : la même requête repasse quelques secondes plus tard. On
-- réessaie donc (3 s puis 6 s) au lieu d'abandonner. Si ça échoue encore après les
-- réessais, on n'attend plus pendant une minute (sinon une boucle sur plusieurs
-- subreddits multiplierait l'attente).
local RETRY_DELAYS = { 3, 6 }
local no_retry_until = 0

local function isTransient(code, body)
    local n = tonumber(code)
    if n == 429 or (n and n >= 500 and n < 600) then return true end
    if n == 422 and tostring(body or ""):lower():find("timeout", 1, true) then return true end
    return false
end

--- GET JSON. Retourne la table décodée, ou nil + message d'erreur.
function Net.getJSON(url, block, total)
    local attempt = 0
    local code, status, body
    while true do
        code, status, body = fetch(url,
            { ["User-Agent"] = Config.UA, ["Accept"] = "application/json" }, block or 10, total or 30)
        if code == 200 then break end
        if not isTransient(code, body) then break end
        if attempt >= #RETRY_DELAYS or os.time() < no_retry_until then
            no_retry_until = os.time() + 60
            break
        end
        attempt = attempt + 1
        socket.sleep(RETRY_DELAYS[attempt])
    end
    if code ~= 200 then
        local detail = body:gsub("%s+", " "):sub(1, 120)
        return nil, tostring(status or code) .. (detail ~= "" and (" — " .. detail) or "")
    end
    local ok, data = pcall(JSON.decode, body)
    if not ok or type(data) ~= "table" then
        return nil, _("Invalid JSON response")
    end
    return stripNulls(data)
end

--- GET d'une page HTML. Retourne le texte, ou nil + message d'erreur.
-- opts.block / opts.total : délais en secondes (courts : on passe vite au serveur suivant).
function Net.getText(url, opts)
    opts = opts or {}
    local headers = { ["User-Agent"] = Config.UA, ["Accept"] = "text/html,application/xhtml+xml" }
    for k, v in pairs(opts.headers or {}) do headers[k] = v end
    local code, status, body = fetch(url, headers, opts.block or 6, opts.total or 20)
    if code ~= 200 then
        local n = tonumber(code)
        if n == 429 then return nil, _("too many requests (429)") end
        if n == 403 then return nil, _("access denied (403)") end
        if n and n >= 300 and n < 400 then return nil, _("redirect (instance moved?)") end
        return nil, tostring(status or code)
    end
    if body == "" then return nil, _("empty response") end
    return body
end

--- Télécharge une URL vers un fichier. Retourne true, ou false + erreur.
local BROWSER_UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"

--- GET d'une page web quelconque, en suivant les redirections (5 au plus).
-- Retourne le corps et l'URL finale, ou nil + message d'erreur.
function Net.getPage(url, total)
    local headers = {
        ["User-Agent"] = BROWSER_UA,
        ["Accept"] = "text/html,application/xhtml+xml;q=0.9,*/*;q=0.5",
        ["Accept-Language"] = "fr,en;q=0.8",
    }
    for _hop = 1, 6 do
        local code, status, body, resp = fetch(url, headers, 6, total or 25, true)
        local n = tonumber(code)
        if n and n >= 300 and n < 400 then
            local loc = type(resp) == "table" and resp.location
            if not loc then return nil, _("redirect without destination") end
            if loc:match("^//") then
                loc = (url:match("^(https?:)") or "https:") .. loc
            elseif loc:sub(1, 1) == "/" then
                loc = (url:match("^(https?://[^/]+)") or "") .. loc
            elseif not loc:match("^https?://") then
                loc = (url:match("^(.*/)") or url .. "/") .. loc
            end
            url = loc
        elseif n == 200 then
            local ctype = type(resp) == "table" and tostring(resp["content-type"] or ""):lower() or ""
            if ctype ~= "" and not (ctype:find("html", 1, true) or ctype:find("text", 1, true)
                or ctype:find("xml", 1, true)) then
                return nil, _("this link is not a web page")
            end
            if body == "" then return nil, _("empty response") end
            return body, url
        elseif n == 403 or n == 401 then
            return nil, _("access denied by the site")
        elseif n == 429 then
            return nil, _("too many requests (429)")
        else
            return nil, tostring(status or code)
        end
    end
    return nil, _("too many redirects")
end

function Net.download(url, path, block, total)
    local f = io.open(path, "wb")
    if not f then return false, _("cannot write file") end
    socketutil:set_timeout(block or socketutil.FILE_BLOCK_TIMEOUT or 15,
        total or socketutil.FILE_TOTAL_TIMEOUT or 120)
    local code, _headers, status = socket.skip(1, clientFor(url).request{
        url = url,
        method = "GET",
        headers = { ["User-Agent"] = Config.UA, ["Accept"] = IMAGE_ACCEPT },
        sink = ltn12.sink.file(f),
    })
    socketutil:reset_timeout()
    if code ~= 200 then
        os.remove(path)
        return false, tostring(status or code)
    end
    return true
end

---------------------------------------------------------------- dernières erreurs

-- Les 20 dernières requêtes en échec (dans l'interface), pour l'écran « Diagnostic » :
-- on y voit quel serveur répond quoi, sans fouiller un fichier de log.
local recent = {}

local function noteError(url, msg)
    local host = tostring(url):match("//([^/]+)") or tostring(url)
    table.insert(recent, 1, { t = os.time(), host = host, msg = tostring(msg or "?") })
    while #recent > 20 do table.remove(recent) end
end

for _i, name in ipairs({ "getText", "getJSON", "download" }) do
    local f = Net[name]
    Net[name] = function(url, ...)
        local a, b = f(url, ...)
        if a == nil or a == false then noteError(url, b) end
        return a, b
    end
end

function Net.recentErrors() return recent end

return Net
