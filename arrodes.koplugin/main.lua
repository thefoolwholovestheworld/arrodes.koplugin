-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Arrodes : lire Reddit avec KOReader.

Sources de données (comme Red3D), sans compte ni clé API :
  1. Redlib (miroirs de Reddit) : contenu récent
  2. Archive Arctic Shift (https://arctic-shift.photon-reddit.com) : secours,
     décalage possible (~36-48 h) sur les posts récents.

Organisation :
  main.lua          point d'entrée et entrée du menu Outils
  reddit_config.lua constantes, listes par langue et thème
  reddit_util.lua   utilitaires texte / URL / dates
  reddit_net.lua    requêtes JSON / HTML et téléchargements
  reddit_html.lua   outils HTML (entités, texte, balises équilibrées)
  reddit_redlib.lua lecture des pages Redlib (liste, post, commentaires)
  reddit_comments.lua mise en forme des commentaires
  reddit_store.lua  réglages et abonnements
  reddit_api.lua    Redlib puis archive : posts, commentaires, fil d'accueil
  reddit_images.lua détection, cache et affichage des images
  reddit_ui.lua     menus, messages, saisie de texte
  reddit_style.lua     polices, couleurs, barre de titre, pied de page
  reddit_avatar.lua    avatars générés (initiale du pseudo)
  reddit_translate.lua traduction (Google puis MyMemory) des posts et commentaires
  reddit_thumblist.lua liste de posts / subreddits avec miniatures
  reddit_feedview.lua  accueil en fil de cartes (onglets Pour toi / Suivies)
  reddit_postview.lua  vue d'un post avec avatars
  reddit_async.lua     téléchargements en arrière-plan (sous-processus, 3 en parallèle)
  reddit_power.lua     économie de batterie : coupe le Wi-Fi après inactivité
  reddit_gzip.lua      décompression gzip des réponses (testée au premier usage)
  reddit_views.lua  tous les écrans

Rapidité : KOReader instancie ce plugin à chaque ouverture d'un livre ou du
gestionnaire de fichiers. Seul le menu est donc enregistré ici ; les autres
modules ne sont chargés qu'au premier clic sur « Reddit ».

@module koplugin.arrodes
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("arrodes_gettext")

local Reddit = WidgetContainer:extend{
    name = "arrodes",
    is_doc_only = false,
}

-- Partagé entre les instances du plugin : réglages, API et écrans ne sont
-- construits qu'une fois par session.
local shared

local function getViews()
    if not shared then
        local Store = require("reddit_store")
        local Api = require("reddit_api")
        local Views = require("reddit_views")
        local Style = require("reddit_style")
        local store = Store.new()
        Style.setScale(store:get("text_scale", 1))
        Style.setDensity(store:get("density", "normal"))
        Style.setContrast(store:get("contrast", "normal"))
        local plugin = { store = store, api = Api.new(store) }
        require("reddit_power").setStore(store)
        plugin.views = Views.new(plugin)
        shared = plugin
    end
    return shared.views
end

function Reddit:init()
    self.ui.menu:registerToMainMenu(self)
end

-- Réglages en attente d'écriture : on les enregistre à la fermeture / mise en veille.
function Reddit:onFlushSettings()
    if shared and shared.store then shared.store:flush() end
end

function Reddit:addToMainMenu(menu_items)
    menu_items.arrodes = {
        text = _("Arrodes"),
        sorting_hint = "tools",
        callback = function()
            local ok, views = pcall(getViews)
            if not ok then
                -- un message plutôt qu'un plugin muet : l'erreur aide à la corriger
                local InfoMessage = require("ui/widget/infomessage")
                local UIManager = require("ui/uimanager")
                UIManager:show(InfoMessage:new{
                    text = _("Arrodes: failed to load\n") .. tostring(views):sub(1, 400),
                })
                return
            end
            views:showHome()
        end,
    }
end

return Reddit
