-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Décompression gzip des réponses HTTP.

Les pages Redlib (100 Ko à 1 Mo de HTML) et les réponses de l'archive se
compressent environ 5 à 8 fois : demander du gzip réduit fortement le temps de
transfert, surtout sur le wifi d'une liseuse. KOReader n'offre que
compress/uncompress pour zlib (taille connue d'avance) ; on appelle donc
directement « inflate » de la zlib qu'il embarque.

Aucune confiance aveugle : au premier usage, un petit fichier gzip connu est
décompressé et comparé. Au moindre doute (bibliothèque absente, structure
différente sur cet appareil, résultat faux), la compression est désactivée et
le plugin fonctionne exactement comme avant.

@module koplugin.reddit.gzip
]]

local _ = require("arrodes_gettext")
local Gzip = {}

local ffi, libz
local ready              -- nil : pas encore testé ; true / false ensuite
local MAX_OUT = 48 * 1024 * 1024    -- garde-fou contre une « bombe » de décompression

-- gzip de "reddit-gzip-selftest " répété 40 fois
local SAMPLE_GZ = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x03\x2b\x4a\x4d\x49\xc9\x2c\xd1\x4d\xaf\xca\x2c\xd0\x2d\x4e\xcd\x49\x2b\x49\x2d\x2e\x51\x28\x1a\x15\x1c\x15\x1c\x15\x24\x45\x10\x00\xeb\x1c\x77\xf2\x48\x03\x00\x00"
local SAMPLE_PLAIN = string.rep("reddit-gzip-selftest ", 40)

local function setup()
    local ok, f = pcall(require, "ffi")
    if not ok or not f then return false end
    ffi = f
    if not pcall(ffi.typeof, "reddit_z_stream") then
        -- noms uniques + __asm__ : aucun conflit avec les déclarations de KOReader
        local okdef = pcall(ffi.cdef, [[
            typedef struct reddit_z_stream_s {
                const unsigned char *next_in;
                unsigned int avail_in;
                unsigned long total_in;
                unsigned char *next_out;
                unsigned int avail_out;
                unsigned long total_out;
                const char *msg;
                void *state;
                void *zalloc;
                void *zfree;
                void *opaque;
                int data_type;
                unsigned long adler;
                unsigned long reserved;
            } reddit_z_stream;
            int reddit_inflateInit2(reddit_z_stream *strm, int windowBits, const char *version, int stream_size) __asm__("inflateInit2_");
            int reddit_inflate(reddit_z_stream *strm, int flush) __asm__("inflate");
            int reddit_inflateEnd(reddit_z_stream *strm) __asm__("inflateEnd");
            const char *reddit_zlibVersion(void) __asm__("zlibVersion");
        ]])
        if not okdef then return false end
    end
    local lib
    if ffi.loadlib then
        local okl, l = pcall(ffi.loadlib, "z", 1)
        if okl then lib = l end
    end
    if not lib then
        for _i, name in ipairs({ "z", "libz.so.1", "libs/libz.so.1" }) do
            local okl, l = pcall(ffi.load, name)
            if okl and l then lib = l; break end
        end
    end
    if not lib then return false end
    libz = lib
    return true
end

--- Décompresse des octets gzip (ou zlib). Retourne le texte, ou nil + raison.
local function inflate(data)
    if not (ffi and libz) then return nil, "indisponible" end
    local strm = ffi.new("reddit_z_stream")
    local version = libz.reddit_zlibVersion()
    -- 15 + 32 : fenêtre maximale, en-tête gzip ou zlib détecté automatiquement
    if libz.reddit_inflateInit2(strm, 15 + 32, version, ffi.sizeof(strm)) ~= 0 then
        return nil, "init"
    end
    local src = data                                   -- garde la chaîne en vie pendant l'appel
    strm.next_in = src
    strm.avail_in = #src
    local CHUNK = 65536
    local buf = ffi.new("unsigned char[?]", CHUNK)
    local out, total = {}, 0
    local rc
    repeat
        strm.next_out = buf
        strm.avail_out = CHUNK
        rc = libz.reddit_inflate(strm, 0)
        if rc ~= 0 and rc ~= 1 then              -- ni « continue » ni « fin » : flux abîmé/tronqué
            libz.reddit_inflateEnd(strm)
            return nil, "flux invalide (" .. tostring(rc) .. ")"
        end
        local n = CHUNK - strm.avail_out
        if n > 0 then
            total = total + n
            if total > MAX_OUT then
                libz.reddit_inflateEnd(strm)
                return nil, "trop gros"
            end
            out[#out + 1] = ffi.string(buf, n)
        elseif rc == 0 and strm.avail_in == 0 then
            libz.reddit_inflateEnd(strm)               -- plus de données mais pas de fin : tronqué
            return nil, _("truncated")
        end
    until rc == 1
    libz.reddit_inflateEnd(strm)
    return table.concat(out)
end

--- Le gzip est-il utilisable sur cet appareil ? (test fait une seule fois)
function Gzip.available()
    if ready == nil then
        ready = false
        local ok, res = pcall(function()
            if not setup() then return false end
            local plain = inflate(SAMPLE_GZ)
            return plain == SAMPLE_PLAIN
        end)
        ready = (ok and res) and true or false
    end
    return ready
end

--- À appeler si une réponse compressée n'a pas pu être lue : on n'en demande plus.
function Gzip.disable() ready = false end

--- Texte décompressé, ou nil + raison.
function Gzip.inflate(data)
    if not Gzip.available() then return nil, "indisponible" end
    local ok, res, err = pcall(inflate, data)
    if ok then return res, err end
    return nil, tostring(res)
end

return Gzip
