-- SPDX-License-Identifier: GPL-3.0-only
-- Arrodes, a Reddit reader for KOReader. Built with the help of Claude (Anthropic).
--[[--
Constantes et listes de subreddits du plugin Reddit.
Les listes par langue sont propres à Arrodes.

@module koplugin.reddit.config
]]

local Config = {}

Config.BASE = "https://arctic-shift.photon-reddit.com"
Config.UA = "koreader-reddit-plugin/0.4"
Config.VERSION = "0.1"   -- affichée dans les réglages (doit suivre _meta.lua)

Config.HOME_MAX_SUBS = 10   -- subreddits fusionnés dans le fil d'accueil
Config.HOME_PER_SUB = 15    -- posts récupérés par subreddit pour l'accueil
Config.HOME_TTL = 600       -- durée du cache du fil d'accueil (secondes)
Config.HOME_ARCHIVE_SUBS = 6 -- subreddits fusionnés quand on passe par l'archive (1 requête chacun)
Config.DETAIL_TTL = 900     -- durée du cache des posts ouverts (secondes)
Config.DETAIL_KEEP = 20     -- nombre de posts ouverts gardés en mémoire
Config.CACHE_KEEP = 60      -- images conservées dans le cache disque
Config.GALLERY_MAX = 20     -- images d'une galerie affichées dans le post
Config.HOME_DISK_TTL = 1800  -- le fil de la session précédente reste utilisable (secondes)
Config.TEXT_SCALES = { "0.9", "1", "1.2", "1.4" }
Config.TEXT_SCALE_LABELS = { ["0.9"] = "Small", ["1"] = "Normal", ["1.2"] = "Large", ["1.4"] = "Very large" }
Config.COMMENTS_STREAM_MIN = 150 -- au-delà, les commentaires arrivent par tranches
Config.COMMENTS_FIRST = 40       -- premier lot : de quoi remplir les deux premières pages
Config.COMMENTS_CHUNK = 100      -- lots suivants, chargés en arrière-plan
Config.DENSITY_ORDER = { "compact", "normal", "airy" }
Config.DENSITY_LABELS = { compact = "Compact", normal = "Normal", airy = "Airy" }
Config.CONTRAST_ORDER = { "normal", "high" }
Config.CONTRAST_LABELS = { normal = "Normal", high = "High (black and white)" }

Config.TEXT_CHUNK = 1200    -- taille (caractères) des morceaux du texte d'un post
Config.THUMB_KEEP = 400     -- miniatures conservées dans le cache disque

-- Champs demandés pour les posts (liste légère : pas de galerie complète ici)
-- Seuls ces champs sont acceptés par le paramètre "fields" de l'API (sinon : erreur 400).
-- Les champs d'image (preview, galerie…) ne sont donc lus que sur demande, post par post.
Config.POST_FIELDS = "id,title,author,score,num_comments,created_utc,selftext,url,over_18,"
    .. "subreddit,post_hint"

Config.LANG_ORDER = { "all", "fr", "en", "es", "de", "it", "pt" }
Config.LANG_LABELS = {
    all = "Everything (large English-language subreddits)",
    fr = "Français", en = "English", es = "Español",
    de = "Deutsch", it = "Italiano", pt = "Português",
}
Config.LANG_FEEDS = {
    all = "AskReddit+explainlikeimfive+books+technology+askscience+history+movies+Games",
    fr = "france+AskFrance+Livres+vosfinances+cinema+Quebec+Suisse+jeuxvideo",
    en = "books+explainlikeimfive+technology+askscience+history+movies+Games+DIY",
    es = "es+askspain+libros+ciencia+mexico+argentina+chile+PERU",
    de = "de+FragReddit+buecher+de_EDV+Finanzen+zocken+Austria+Switzerland",
    it = "italy+Libri+cucina+ItalyInformatica+ItaliaPersonalFinance+ItaliaCareerAdvice",
    pt = "brasil+portugal+livros+tecnologia+filmes+investimentos",
}

Config.THEME_ORDER = { "lang", "gaming", "nintendo", "tech", "science", "news", "fun",
    "livres", "cinema", "anime", "histoire", "diy", "musique", "cuisine", "finance" }
Config.THEME_LABELS = {
    lang = "By language", gaming = "Video games", nintendo = "Nintendo / 3DS",
    tech = "Tech", science = "Science", news = "News", fun = "Humor",
    livres = "Books & e-readers", cinema = "Movies & TV", anime = "Anime & manga",
    histoire = "History", diy = "DIY", musique = "Music",
    cuisine = "Cooking", finance = "Money & finance",
}
Config.THEME_FEEDS = {
    gaming = "gaming+pcgaming+Games+nintendo+indiegaming+retrogaming",
    nintendo = "nintendo+3DS+3dshacks+NintendoSwitch+Gameboy+emulation",
    tech = "technology+programming+gadgets+linux+ereader+koreader",
    science = "science+askscience+space+Physics+chemistry+biology",
    news = "worldnews+news+UpliftingNews+europe",
    fun = "funny+todayilearned+interestingasfuck+Showerthoughts+AskReddit+memes",
    livres = "books+Fantasy+printSF+suggestmeabook+kindle+ereader+koreader+litrpg+WebNovels+bookclub",
    cinema = "movies+television+MovieSuggestions+criterion+TrueFilm+horror+boxoffice",
    anime = "anime+manga+LightNovels+OnePiece+attackontitan+manhwa+MyHeroAcademia",
    histoire = "history+AskHistorians+HistoryMemes+badhistory+MilitaryHistory+AncientHistory",
    diy = "DIY+electronics+woodworking+3Dprinting+arduino+raspberry_pi+homeautomation",
    musique = "Music+indieheads+hiphopheads+listentothis+WeAreTheMusicMakers+vinyl",
    cuisine = "Cooking+recipes+EatCheapAndHealthy+MealPrepSunday+AskCulinary+Baking",
    finance = "personalfinance+investing+Bogleheads+financialindependence+Frugal+PersonalFinanceEurope",
}

Config.SOURCE_ORDER = { "suggestions", "subs", "both" }
Config.SOURCE_LABELS = {
    suggestions = "Suggestions",
    subs = "My subscriptions",
    both = "Subscriptions + suggestions",
}

-- Serveurs Redlib (miroirs de Reddit), tirés de la liste publique officielle
-- https://github.com/redlib-org/redlib-instances (relevée le 23/12/2026), placés
-- en premier, puis d'autres serveurs publics gardés en secours.
Config.REDLIB_HOSTS = {
    -- liste officielle (Cloudflare en dernier)
    "redlib.nadeko.net", "redlib.privadency.com", "redlib.tiekoetter.com",
    "redlib.hbubli.cc", "redlib.r4fo.com", "redlib.cow.rip", "redlib.utilibre.org",
    -- secours
    "redlib.reallyaweso.me", "safereddit.com", "redlib.catsarch.com",
    "reddit.jeremyh.xyz", "r.naa.gg", "redlib.thepixora.com", "reddit.nerdvpn.de",
    "redlib.freedit.eu", "redlib.miningtcup.me", "redlib.zanity.net",
}
-- Liste publique des serveurs, tenue par le projet Redlib
Config.REDLIB_LIST_URL = "https://raw.githubusercontent.com/redlib-org/redlib-instances/main/instances.json"
Config.REDLIB_LIST_DELAY = 6 * 3600  -- au plus une recherche automatique par période
Config.REDLIB_MAX_TRIES = 3     -- serveurs essayés avant de passer à l'archive
Config.REDLIB_HOST_PAUSE = 180  -- un serveur en échec est ignoré pendant ce délai (secondes)
Config.REDLIB_DOWN_SECONDS = 60  -- pause avant de réessayer Redlib après un échec total

Config.DATA_SOURCE_ORDER = { "auto", "redlib", "archive" }
Config.DATA_SOURCE_LABELS = {
    auto = "Auto (Redlib, then archive)",
    redlib = "Redlib only",
    archive = "Archive only",
}

Config.SORT_ORDER = { "hot", "new", "top", "rising" }
Config.SORT_LABELS = {
    hot = "Hot", new = "New", top = "Top today", rising = "Rising",
}

Config.SEARCH_SORT_ORDER = { "relevance", "new", "top" }
Config.SEARCH_SORT_LABELS = { relevance = "Relevance", new = "New", top = "Top" }

-- Nombre de pages affichées avant le bouton « Charger plus » (puis autant à chaque appui)
Config.MAX_PAGES = 10

-- Wi-Fi coupé après inactivité (secondes ; seulement s'il a été allumé par le plugin)
Config.WIFI_IDLE_ORDER = { "60", "120", "300", "600", "off" }
Config.WIFI_IDLE_LABELS = {
    ["60"] = "1 minute",
    ["120"] = "2 minutes",
    ["300"] = "5 minutes",
    ["600"] = "10 minutes",
    off = "Never",
}

-- Préchargement en arrière-plan : page suivante d'une liste, et (option) premiers posts
Config.PREFETCH_ORDER = { "next", "posts", "off" }
Config.PREFETCH_LABELS = {
    next = "Next page",
    posts = "Next page + posts (faster, more data)",
    off = "No",
}

Config.QUALITY_ORDER = { "small", "screen", "original" }
Config.QUALITY_LABELS = {
    small = "Small (fast)",
    screen = "Screen size",
    original = "Original (heavy)",
}

return Config
