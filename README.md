# Arrodes

Arrodes is a read-only Reddit client for [KOReader](https://github.com/koreader/koreader), made for e-readers. No account or API key is needed.

> Work in progress (version 0.1). Arrodes is not affiliated with Reddit.

## Screenshots

| Home |
|:---:|
| <img src="screenshots/home.jpg" width="250" alt="Home feed"> |

| Subreddit | Post search | Subreddit search |
|:---:|:---:|:---:|
| <img src="screenshots/subreddit-koreader.jpg" width="250" alt="Posts of r/koreader"> | <img src="screenshots/search-posts.jpg" width="250" alt="Post search results"> | <img src="screenshots/search-subreddits.jpg" width="250" alt="Subreddit search results"> |

| Post | Comments | Another subreddit |
|:---:|:---:|:---:|
| <img src="screenshots/post.jpg" width="250" alt="A post"> | <img src="screenshots/comments.jpg" width="250" alt="Comments of a post"> | <img src="screenshots/subreddit-lotm.jpg" width="250" alt="Posts of r/LordofTheMysteries"> |

| Settings (1/3) | Settings (2/3) | Settings (3/3) |
|:---:|:---:|:---:|
| <img src="screenshots/settings-1.jpg" width="250" alt="Settings, page 1"> | <img src="screenshots/settings-2.jpg" width="250" alt="Settings, page 2"> | <img src="screenshots/settings-3.jpg" width="250" alt="Settings, page 3"> |

## Features

- Card-based home feed, subreddits, comments and images
- Post search and subreddit search
- Custom feeds, personal filters and NSFW content hiding
- Saved posts and offline download
- Translation of posts and comments
- Plugin interface in English or French
- Adjustable text size, display density, contrast and image quality
- Automatic Wi-Fi shutdown when idle, to save battery

## Installation

1. Download this repository.
2. Copy the `arrodes.koplugin` folder into the `koreader/plugins/` folder of your device.
3. Restart KOReader.
4. Open Arrodes from the Tools menu.

## Usage

| Action | Effect |
|---|---|
| Tap “Arrodes” (feed and post screens) | Go back to the home page |
| Swipe down from the top (middle of the screen) on the home page | Quit the plugin |
| Swipe left or right | Change page |
| Magnifier icon | Search |
| Gear icon | Open the menu and settings |
| Long press a subreddit in search results | Subscribe |

## Data sources and privacy

Arrodes relies on third-party services:

- [Redlib](https://github.com/redlib-org/redlib) instances for recent content;
- the [Arctic Shift](https://arctic-shift.photon-reddit.com) archive as a fallback (recent posts may be delayed);
- Google Translate, then MyMemory, for translation.

These services receive the requests they need to work (for example your searches, or the text to translate). They may change or stop working.

## Credits

- This project was started thanks to [Red3D](https://github.com/xxlplay37/Red3D), a Reddit client for the Nintendo 3DS by xxlplay37.
- The plugin was built with the help of [Claude](https://claude.com), an AI model by Anthropic.
- Some icons come from [Bootstrap Icons](https://icons.getbootstrap.com) (MIT license, see `arrodes.koplugin/icons/LICENSE-bootstrap-icons.txt`).

## License

Arrodes is released under the [GNU General Public License v3.0](LICENSE). Bundled Bootstrap Icons keep their MIT license.
