# Soldat Reloaded

A work in progress rewrite of Soldat Reloaded in Odin.
Once completed, all future development will take place in this repo and the old C codebase will be archived.

Soldat is a fast 2D multiplayer shooter: soldiers with jet boots, a dozen weapons and
capture the flag. [Soldat Reloaded](https://github.com/soldatreloaded/old-soldatreloaded) is
its C port, played and tested by the community; this is that game rewritten, playing
exactly as it does.

## Why?

The Soldat Reloaded C codebase was used for rapid prototyping to add features/fix bugs while the community play tested it.
Now that the game is in a decent state, with most issues fixed, a refactor is due. Odin is my favorite language and has nice QOL features that C doesn't have. This lends itself to a cleaner, modular, readable codebase.

## Where it stands

- **The simulation** is ported and plays capture the flag exactly as the C game does,
  checked tick by tick against it (`tests/compare`).
- **Run and Rope Run:** two native mini-games on the normal game world and the ten
  default CTF maps, with versioned routes, a server-side timer and account-backed
  leaderboards. The client's **Mini-games** page starts local practice; official run
  servers submit signed-in finishes to the platform's Run boards.
- **Glide roll:** in the air, holding **Crouch + Left/Right + Jet** starts one forward or
  backward roll per airtime (`Roll` / `Roll_Back`), cutting the gostek's momentum to a
  low sideways drift and gentle fall; it resets on landing. The four tuning constants are
  at the top of `core/game/soldier_movement.odin` (`GLIDE_ROLL_SPEED`,
  `GLIDE_ROLL_START_FALL`, `GLIDE_ROLL_GRAVITY_SCALE`, `GLIDE_ROLL_MAX_FALL`). Servers
  enable or disable the move with `sv_downroll` in `server.config.mjson`; it is off by
  default, and the client's own **Glide roll (crouch + left/right + jet in the air)**
  option in Settings → Keybinds is off by default too, so a player opts into the move
  there (the server must allow it as well). Gather servers allow it.
- **The dedicated server** hosts games over the network, with bots, votes, admin
  commands, bans and mutes, a listing in the server browser and Lua scripts. Its
  **gather mode** (`-gather`) hosts one account-only 3v3 best-of-three at a time, with
  MMR-balanced teams (TrueSkill for 3v3), one-minute team map votes, a random decider and full per-map
  stats in SQLite. The deployment runs two standalone gather servers and four dedicated
  waiting servers — **Deathmatch**, **Run**, **Rope Run** and **Super Soldat Mates** —
  listed in the server browser and selectable from the gather queue's limbo popup.
  Deathmatch, Run and Rope Run hold five players each; Super Soldat Mates requires an
  account and holds six fighters plus its challenger queue. The gather servers own only
  the public queue and the 3v3; they no longer host the waiting deathmatch or SSM. The
  client keeps its queue connection while it plays on a waiting server; when six are
  ready, ACCEPT brings it back to the gather. A signed-in player's Run or Rope Run finish
  on those servers goes to the global leaderboards; offline practice stays unranked. The
  Deathmatch server runs a 10-minute free-for-all on Arena, Arena2, Arena3, Rok and
  Jungle; guests may join, and registered players' rounds, map stats and weapon stats
  are saved to the deathmatch tables.
  The gather queue opens a **20-second accept window** before the six enter the
  gather; every gather mode — public/standalone queues, friend parties and clan
  3v3 challenges — uses the same window and needs all six to accept before starting,
  with teams staying hidden so nobody drops from seeing their side. The queue posts its current
  six slots to the Discord webhook in `DISCORD_QUEUE_WEBHOOK` whenever a player joins or
  leaves; each player name links to its website profile and the embed links to How to
  play and Download. A player who lets the 20-second accept window run out is removed
  from the queue and cannot queue again for 30 seconds. Map votes show every candidate by name with its vote
  count, and the all-six decider shows each team's count by name (Alpha 2 · Bravo 1) and
  a summary using map names; a tie is decided at random. While the queue is open, signed-in players
  can also choose the dedicated Deathmatch, Run, Rope Run or Super Soldat Mates waiting
  server. The Deathmatch server's rotation is the
  ten-minute Arena, Arena2, Arena3, Rok and Jungle maps, with no kill limit, teamless,
  the top killer winning each map, rounds won, and a
  separate deathmatch TrueSkill MMR; each gather
  map starts with a 10-second `MAP STARTS IN N` countdown; weapon damage is unchanged
  (M79/LAW still one-shot a 150-health soldier), and gather and dedicated Deathmatch
  damage stats count effective damage (each hit counts at most the victim's health before
  it, so overkill is not recorded). The rope boots are available in the gather weapon
  selection. After a gather
  the six players give honour and dishonour on a gostek grid, then see a team and player
  stats screen with assists and an MVP; a separate Honour score appears on the
  leaderboard. The honour and stats screens each last 15 seconds and finish early when
  everyone gives both picks (or is ready); an assist needs at least 25% of a full life's
  damage; a unanimous map vote starts the map at once; and full-screen gather screens fade
  in capped at 90% opacity. Players can pause once per map with `!p` and only the pauser
  can `!up`; `!up` shows a 4-second resume countdown before the round resumes, and a
  player pause auto-unpauses after 45 seconds (admin pauses unchanged).
  Every completed gather has a `/gather/ID` page with its maps, stats and selectable-player
  heatmaps, and `/gathers` lists every completed gather so you can pick one to view.
  The random pool now includes Chispas and redshep. `ctf_Mint` is back to its original
  assets, with no custom memorial art; its description now carries a mental health
  reminder. The lobby bar can be hidden with `F7` (or Settings -> Interface); the bar shows its hide key.
  The client opens in its **hub** window on the **Gather** page: **100% of the display it is
  on** and **opaque** by default, both configurable (30–100% size, 20–100% opacity) in
  **Settings → Graphics → CLIENT HUB**, keeping the menu's 16:9 layout at any display shape.
  A game (offline, online, a mini-game or the gather) opens the same window at the
  Graphics settings (windowed or fullscreen) and is opaque. Joining the public gather from
  the hub keeps the hub up and shows the **limbo popup**: **WAIT & MINIMIZE TO WIDGET**
  turns the window into a compact always-on-top **queue bar** — a horizontal status line
  (queue, count, players) with **LEAVE QUEUE** and **OPEN** below it, 440×64 at 100% with
  its own size and opacity settings under **Settings → Graphics → QUEUE WIDGET**, dragged
  anywhere on the desktop; **PLAY DEATHMATCH**, **PLAY RUN**, **PLAY ROPE RUN** and **PLAY SUPER SOLDAT MATES**
  connect to the dedicated waiting servers while keeping the queue; **NOT NOW** stays in the client. When six are queued the game
  window returns by itself at the Graphics settings and shows ACCEPT; all six must accept
  before the gather starts. The queue widget
  replaces minimize-to-tray, and its system-tray icon is gone too (Ctrl+F7: the widget
  while queued in limbo, the taskbar otherwise; on Windows the borderless window is a
  normal taskbar/Alt+Tab window, so minimizing leaves it on the taskbar). On Linux the window is an XWayland X11 window: under **Hyprland** it is
  floated, moved, pinned and raised through Hyprland's IPC (drag included); under **sway**
  placement, resizing, sticky workspaces, opacity, fullscreen and drag use sway's IPC
  (desktop-absolute coordinates, so a right-hand monitor is placed correctly, and the
  client drags the bar itself rather than relying on an EWMH grab); Windows uses its
  native window calls, and its borderless window is a real taskbar/Alt+Tab window that
  stays on the taskbar when minimized. The hub and widget start in the usable area below
  top bars; the widget can be dragged between displays and stays on their usable areas.
  The Gather page puts **JOIN PUBLIC GATHER** first/top (solo, or a Friends party kept
  on one team in the MMR split), followed by **JOIN FRIEND QUEUE** (a party of up to
  three, with friend invites) and **JOIN CLAN QUEUE** (a clan party of three, fighting
  another clan's three in a 3v3); social chat covers friends, clan and faction, with
  `/f`, `/c`, `/faction`, `/w` in game and a shared Social page. Native voice chat is
  relayed too. **Super Soldat Mates** (SSM) has its own dedicated server: an
  up-to-six-player free-for-all on six real Soldat maps with real Soldat movement at
  native 60Hz speed, a 0.75% jet tank, 1.5×-smaller fight maps with native-size gosteks,
  weapon drops and bonus kits, mouse aim, offline practice against 1–3 bots and its own
  MMR. (The old gather-server waiting deathmatch and its `/dm` toggle are gone; the
  dedicated Deathmatch server replaces them.)
- **The client** has its main menu (including a **Super Soldat Mates** offline-practice entry below
  **Customize**), Offline Play against bots, and online play: the
  server browser, joining by address or by a link
  (`soldatreloaded://join/host:port[/password]`, which a release's game makes its own as
  it starts, on Windows and Linux), the chat, votes, the radio and spectating, with
  the HUD, sound and the full look of the game. Its **Gather** page creates or signs in
  to an account, shows the player's record and puts **JOIN PUBLIC GATHER** first/top, with
  **JOIN FRIEND QUEUE** and **JOIN CLAN QUEUE** below it; JOIN PUBLIC GATHER connects when
  needed and, for a signed-in player, automatically queues the public gather and shows the
  limbo popup (wait in the queue widget, join the dedicated Deathmatch, Run, Rope Run or
  Super Soldat Mates waiting server, or stay in the client); those dedicated
  choices keep the queue place and open their server once its map is in hand, and a
  gather ACCEPT returns the client to the gather. The other two buttons open friend and
  clan invite subviews (parties of
  up to three, kept on one team; clan wars 3v3). The same three buttons and invite
  subviews live in the in-game **Gather** tab under **Esc → Settings →
  Gather** — a clean, dark settings-style page over the game with **RETURN TO GAME**,
  also opened by **GATHER MENU** on the mini-game bar; the out-of-game Gather page has no
  waiting-server controls: the limbo popup and the in-game Gather tab's WAITING SERVERS
  section hold them, and while queued in limbo the Gather page also has **WAIT IN WIDGET**, **QUEUE
  OPTIONS** and **DISCONNECT**. The gather panel over a match runs the dark
  modal map picker (numbered maps, `1`–`9`/`0` hotkeys, visible pointer), the 10-second
  `MAP STARTS IN N` countdown before each map, the honour grid and the post-gather stats
  screen; the old top-centre gather score box is gone. The **waiting games**
  are secondary to the gather: the dedicated Deathmatch, Run and Rope Run servers (five
  players each, also in the server browser) and the dedicated **Super Soldat Mates**
  server (up to six fighters) stay playable while the public gather queue fills — at six
  the gather's ACCEPT pulls the client back and the gather starts. In game an
  always-visible mini-game bar headed `GATHER QUEUE` shows
  `PUBLIC GATHER QUEUE X/6 · N left` (or `you're in`), the queue player names separated by
  ` - `, and solid JOIN DEATHMATCH (Alt+1), JOIN MATES (Alt+3) and GATHER MENU (Alt+4)
  buttons (F7 hides/shows the whole bar); the first two open the dedicated waiting servers,
  and a pending invite shows below it. The Escape menu offers Leave Super Soldat Mates
  (forfeit during a rated fight), and Exit to menu leaves any dedicated waiting server
  while keeping the queue. **Super Soldat Mates** is a Smash-style free-for-all for
  **up to six fighters** on six real Soldat maps —
  **Peach's Castle, Sector Z, Dream Land, Hyrule Castle, Planet Zebes and Saffron City** —
  picked at random for every match and practice. The core fight simulation runs at **native
  Soldat 60Hz speed** (one world step per server tick), and the gosteks, hitboxes, bullets,
  trails, loose weapons and their collision reach are at **native Soldat 1× size**. The fight
  maps themselves — polygons, texture, scenery and spawn points — are scaled to **2/3× (1.5× smaller)** so
  gosteks read larger relative to the map. The ordinary world renderer draws the smaller map
  full-screen, and fighter positions are smoothed client-side so movement is fluid at any
  draw rate. Auto-zoom
  uses the spread of **all active fighters**,
  with no fixed zoom cap, so clustered fighters become large, detailed close-ups and
  spread-out ones shrink as the view pulls back; the camera follows faster when zoomed
  in. `Doesnt` polygons are backdrop art drawn behind the gosteks, and the
  `Bloody_Deadly`/`Deadly` floor kills instantly like Soldat, ending the round as a KO.
  Jets carry only **0.75% of the map's real jet fuel** (effectively none). Soldier gravity is
stock Soldat 1:1 with no map-scale compensation. The fight starts with everyone
  dropping in under a parachute while some guns already lie on the floor. A weapon falls
  from the sky every **171 ticks (about 2.9 seconds, 2× the previous rate)** — USSOCOM with
  12 bullets and no reload, Desert Eagles with 3 trigger pulls (a pair of 4.9% bullets each)
  and no reload, AK-74 with 10 bullets and no reload, Ruger 77 with 2 bullets and no reload,
  Barrett uncharged (R loads its one shot,
  gone after it), LAW uncharged (R loads its rocket), M79 uncharged (R loads its one
  grenade, gone after the shot), Spas-12 with 3 shells (gone after the last), Chainsaw with
  50 charges and no recharge, Knife, Shuriken and the Jedi/Sith **Lightsaber** (knife
  damage, triple effective melee reach, its blade and hitbox follow your aim; it swings at
  knife/punch speed, but a damaging hit starts a one-second cooldown; lightsaber
  ignition/hum/swing/hit sounds, and F drops it harmlessly like a normal gun instead of
  throwing a damaging blade). Loose guns tumble with physics under **1.2× gravity** and
  their rotation is rendered; every hit throws blood from the body part struck. Hit
  locations are 1.5× head, 1× torso and 0.5× legs/feet: Punch takes 7% of a life, knife
  and Lightsaber 10%, chainsaw 2.7% a hit (knife headshots are 3×); USSOCOM is 1/25 of
  normal, AK-74 3/25, Spas-12 keeps its one-fifth pellet scale, Desert Eagles 4.9% per
  bullet, Ruger 25% and Barrett 50%. M79 blasts hit for a flat **100% of a life (100 HP)**
  and LAW blasts for **50% (50 HP)**, each capped there. The round's winner is the fighter with the most points: +2 a kill, +1
  for the top damage dealer when a fighter selfkills, -1 for a selfkill; ties go to more
  kills, then more stocks, then less damage taken. A round timer sits at the top and each
  fighter's profile shows points, weapon and charges above the name, with stocks and life
  percentage below. Pickups fill the primary/secondary slots and Q switches between them;
  Each fighter is drawn in their own selected gostek — style, colours, hair, headgear, chain and
  eyewear — with team colours and the client's classic-soldier override disabled in the fight.
  Loose guns are drawn at the same native scale as the held ones, and dropped shurikens use
  their proper sprite so they are visible falling. F throws the held gun like Soldat;
  loose guns vanish after 10 seconds (knives stay), and a weapon whose last charge is spent
  disappears from the hand. A kit falls every **30 seconds**, cycling Berserk (4× damage
  for 7s, with the gostek visibly pouring blood) and Predator (invisible to enemies for
  14s, hiding only the body — its profile column and camera framing remain), drawn with
  Soldat's kit sprites. Super Soldat Mates always draws the fight map's own sky and
  polygon colours, ignoring the client's forced sky/polygon-colour settings. The map fills
  the screen with **no arcade HUD**: only each fighter's profile along the **bottom** and
  the round timer at the top, with small PRACTICE / JOIN / LEAVE buttons in a corner only
  while waiting, spectating or
  between bouts (never during a live round of your own, and not in offline training;
  Escape still works). There are no powers, starting guns, grenades or map pickups. The
  server steps the fighters with the core world on the map's own polygons, so running,
  jumping, crouch/roll, prone, jets, the glide roll and mouse-aimed shooting are real
  Soldat mechanics. Each match is a 3-stock free-for-all that starts with everyone dropping
  in under a parachute and some guns already on the floor: a death costs a stock, waits
  **5 seconds**, then respawns the fighter near the living opponents under a parachute with
  a **5-second spawn shield** (so the camera barely moves); the round is **1:30** and the
  fighter with the most points wins (+2 a kill, +1 top damage on a selfkill, -1 for a
  selfkill; ties go to kills, stocks and less damage taken). Deaths use the core Soldat
  ragdoll corpses: the gostek falls, tumbles, bleeds and stays on the stage until respawn;
  every hit throws blood, head/limb kills sever and heavy blasts gib. Two quick kills show
  DOUBLE KILL, three TRIPLE KILL and four or more MULTI KILL to the killer with a multi-kill sound;
  each kill also shows "You killed <player>" or "Killed by <player>" like the normal Soldat feed.
  Explosions draw Soldat's normal blast sparks. Fight sounds use the
  Soldat sample bank: gunfire, hits, deaths, explosions, wall knocks, pickups, respawns,
  jet loops, a managed chainsaw loop and the lightsaber hum/swing/hit. Footsteps, jumps and
  landings play at **5% volume**; shielded hits play a quiet shield tick instead of the
  loud hit samples. **Shield** (Block key, rebindable) blocks attack damage for 0.5s with
  a 2s cooldown, uses the electric_ring spark and is drawn at 0.25× its previous rendered size. The
  SSM server has solo **PRACTICE** against an idle Training Dummy (unrated,
  continuous, no round end). Online matches record every participant's kills, deaths,
  damage and shots and rate all of them with free-for-all TrueSkill from their kills — the
  same ladder mechanic as deathmatch — in a separate Super Soldat Mates MMR.
  The main menu's **Super Soldat Mates** page (under **MINI-GAME**, below Customize) explains the
  differences from Soldat, holds its own key/mouse bindings, and has a **PRACTICE** button
  with **1–3 simple AI bots** (they chase, aim, shoot, jet, shield and fight each other) on a
  random map, with no server, account, queue or rating. Use **BACK TO MENU** or Escape to
  leave. Weapons use the normal Soldat bindings: LMB fire, RMB jet, Q switch
  primary/secondary, R reload/charge (LAW loads its rocket), F drop/throw; WASD/arrows move
  and jump, S crouch, X prone; the shield is on the Super Soldat Mates Block key (Mouse 5 / L by
  default). All rebindable on that page and in **Settings → Keybinds**.
  The dedicated Super Soldat Mates and Deathmatch servers are separate; a player plays
  one at a time while the gather queue stays open. Native **voice chat** is configured in the Settings **Voice**
  tab (off, listen-only, push-to-talk or open mic, microphone and voice output devices, mic gain,
  sensitivity gate and voice volume, and a **Test microphone** button that plays your
  microphone back through the voice output locally — even with voice chat Off — so you
  can check it works; push-to-talk is `n` by default; `Shift+F1`–`Shift+F5` toggle your
  microphone, companion mutes, all-companion mute and deafen): in the gather waiting room
  and on the dedicated waiting servers (Super Soldat Mates and deathmatch) everyone joined
  hears you, while in team games and active gathers only your
  teammates do, and the game's own sound stays on the system default output. A transient
  mic/deafen icon appears beside each player's name in F1; your own local mute shows red,
  while a player's self-reported mute/deafen shows gray.
  banner and console line say when you move into the **team voice channel** and when you
  return to the **waiting-room voice channel** (and on a public CTF round's start and end).
  The gather
  vote screen shows teams, captains and a mic beside active voice speakers. The shared
  pause overlay notes the 45-second auto-unpause. A **Social** page above Customize shows friends
  (with direct messages), your clan and roster, and faction chat. The game opens on
  **News** (the week's news and the clip of the week); **Clips** lists your saved clips
  and the community's (play, edit, upload one clip per player, report or delete), and
  **Leaderboards** shows the website's ladders — Gather sortable by **MMR**, **Score** or
  **Honour**, Deathmatch, Super Soldat Mates — and player profile statistics; it is also
  available in-game under Esc → Settings → Leaderboards. The clip
  key saves the last `demos.clip_seconds` of a match as a demo with its **voice track**
  (your microphone and the voice you hear) as a WAV beside it; it does not capture or
  encode video during play. The **Clips** tab's **Clip length** chips (Off / 15s / 30s /
  1m / 2m) choose how much F5 keeps. A clip's video is made **on demand** from its demo:
  **RENDER VIDEO** on a local clip replays the demo at the chosen **Video quality**
  (**Low** 480 px wide/15 fps, **Medium** 720/20, **High** 960/30, **Very high** 1280/30
  or **Ultra** 1920/30; height follows the window's shape), captures the frames as an
  MJPEG AVI, rewrites the game's own sounds into a game-audio WAV, and encodes an
  H.264/AAC MP4 in the client itself (no ffmpeg on a player's machine). **EDIT** renders
  the video first when the clip doesn't have one, and **UPLOAD** renders or re-encodes it
  first when its video is missing or stale (as after an edit). A render shows its progress
  on the loading screen and the window title; Escape cancels it. The MP4 is written to a
  temporary file and renamed when whole, so a canceled or failed render never leaves a
  broken `.mp4`. The original MJPEG AVI and WAVs stay beside the demo for the editor and
  the in-game player; the AVI is trimmed from the start if it would exceed 128 MiB, and a
  rendered MP4 over 32 MiB is refused with a request to choose a lower quality or a
  shorter clip. An unedited clip with both files shows **RE-RENDER**, which replays the
  demo at the current quality and replaces the AVI and MP4; an edited clip keeps its cut
  AVI. **Clip length** is **Off** and **Video quality** is **Medium** by default.
  An old config's live-capture **Off** is carried to Medium. Clips from before on-demand
  rendering still open, and one with an AVI but no MP4 gets its MP4 from that AVI on
  EDIT/UPLOAD. The website plays the uploaded MP4; an older client's AVI-only upload is
  still transcoded by the platform's optional ffmpeg. In the game, a clip with video
  plays in a **windowed video player** — the clip-of-the-week boot popup shows its video
  with CLOSE / DON'T SHOW AGAIN THIS WEEK / TURN OFF POPUPS, and Play on the Clips tab opens
  the same player (local clips from their own `.avi`, community clips downloaded once and
  cached in `demos/` as `community_<id>.avi`, `.game.wav` and `.wav`, so they are not
  fetched again). Clips without a video keep the full-screen demo replay with synced
  voice. On the Clips tab, **EDIT** on a local clip opens an editor: the original plays
  as a preview above a timeline bar where several ranges can be selected (drag empty
  space to add a segment, drag its edges to trim, drag it to move, right-click or Delete
  to remove one, ALL resets to the
  whole clip), and **SAVE** asks for confirmation before overwriting the current local
  clip's `.avi`, voice `.wav` and game `.wav` with the selected ranges joined in order
  (the gaps cut out; the original `.srdm` demo stays full, and a copy already uploaded
  isn't changed); the MP4 made from the old video is removed and is encoded again from
  the edited files on upload. An edited clip is marked `edited` in the list, shows its
  edited length, and uploads with video and audio starting together and the edited
  duration. Older clips with an AVI but no MP4 get one from that AVI when edited or
  uploaded; older demo-only clips still upload and download as demos. The clip of the
  week is picked from the uploaded clips each ISO week and shown in the boot popup. The **News** page
  shows the official news and, for registered players, community posts; signed-in players
  can write news from the website's `/news` form or directly from the in-game News page
  (**WRITE NEWS**), and delete their own posts. Games are recorded as demos and played
  back.
  **Visual and audio options:** the old "show other players as the classic soldier"
  switch is gone; Settings → Graphics → **Hairstyles** instead lets you hide any
  built-in or custom POA haircut on other players (a hidden cut is drawn bald; your own
  soldier keeps yours). Settings → Sound adds a **Kill confirmation sound** (off by
  default) that plays a short cue when you kill an enemy, and the shuriken contact/deflection
  sound has its own **Shuriken contact** volume (and is quieter out of the box).
- **The platform** (`platform/`) is the website and account API: registration and login
  with salted password hashes and bearer sessions, MMR profiles and ratios, the
  tutorial, the leaderboards (gather sortable by **MMR**, **Score** or **Honour**, with
  the adapted soldat-stats-web 1–10 score, damage/objective lanes, a CTF role profile,
  record and honour, a compact
  table plus `/leaderboard/expanded` with every per-round stat, and the leaderboard tabs
  `ctf-gather`, `dm`, `run-mode`, `rope-mode` and `ssm`), overall `/stats` for
  gather and deathmatch maps and weapons as averages per round, downloads and the
  server-list lobby. The `/news` and `/clips` pages show the game's news and the
  community clips; the API (`/api/news`, `/api/clips`, `/api/clips/featured`, upload,
  demo/voice/video/source/game-audio download, report and delete) stores each clip's
  demo, voice, web MP4 video, original MJPEG AVI (`source`) and game-audio WAV
  (`game_audio`) in the shared database, lets a player keep at most 1 clip, and removes a
  clip automatically once 3 distinct players report it. New clients encode the H.264/AAC
  MP4 themselves and upload it as `mp4_base64`; the platform stores it as the website's
  video and the AVI as the in-game source, without running ffmpeg. An AVI-only upload
  from an older client still goes through the platform's optional **ffmpeg**
  (`FFMPEG_PATH`, default `ffmpeg`; a missing/failing ffmpeg still keeps the clip and its
  source, just without web video). The website uses the MP4; the game downloads
  `/api/clips/{id}/source`, `/game` and `/voice` to play the windowed video, and caches
  them in `demos/`. A clip upload may be a JSON request of up to 256 MiB (base64 expands
  the payloads): a new client sends at most a 128 MiB rendered AVI and a 32 MiB MP4, and
  the platform enforces those caps, the 10 MiB game-audio cap and the 6 MiB demo cap (an
  older AVI alone may be up to 128 MiB). Because source and game audio are kept, the
  database grows with video clips (up to 128 MiB of source AVI, 32 MiB of client MP4,
  10 MiB of game audio, 8 MiB of voice and 6 MiB of demo per clip, and a player keeps one
  clip); see `docs/deploy.md`.
  Registered accounts can write news (`POST /api/news`,
  `DELETE /api/news/{id}`, and the CSRF-protected website form); community and official
  news are merged newest first by exact publication day and hour. The clip of the week is chosen
  deterministically from the current ISO week's clips (newest overall when the week has
  none). It also
  has profile settings (faction, gender, hobbies and a picture), a `/social` page for
  clans and friends, combined clan and faction stats at `/clans`, and the unified
  social chat API. Profiles carry the deathmatch, Super Soldat Mates, weapon and map
  breakdowns; `/api/ssm` and `/api/stats` expose those tables. It shares one SQLite
  database with the gather server; `scripts/db-report.py` reports its growth and can
  checkpoint, vacuum or prune old heatmap points, and `scripts/backfill-gather-scoring.py`
  derives the historical flag stats from saved map events. A separate, password-protected
  `/admin` panel (enabled by `ADMIN_PASSWORD_HASH`) deletes gathers and bans or unbans
  accounts from playing; see `docs/deploy.md`.
- **Releases** are built and published by tagging (docs/git.md), each package with a
  manifest of its files. **The launcher** keeps a player's install at the newest
  release by them, then starts the client in its **hub** window (100% of the display and
  opaque by default) on the **Gather** page; there is no launcher page prompt, and every
  page is on the client's own rail.

The game has capture the flag and a dedicated teamless deathmatch server; the C game's
other modes, the bonus kits, the flamer and the bows are left out. The **shuriken**
secondary and the **rope** are in the game and enabled in gathers and on the public
server: the weapons menu's Movement section selects **Jets** or **Rope** with their own
icons (jetpack and hook) and hover explanations, and the shuriken secondary
is allowed and selectable with USSOCOM, Combat Knife, Chainsaw and LAW in the Gostek
page's Secondary loadout list. The dedicated **Super Soldat Mates** (SSM) server has a Smash-style free-for-all for **up to six fighters** on six real Soldat
maps — **Peach's Castle, Sector Z, Dream Land, Hyrule Castle, Planet Zebes and Saffron City** —
chosen at random each match. Each map's real polygons, texture and scenery are drawn
full-screen by the ordinary world renderer, with normal Soldat movement and stock gravity,
**0.75% jet fuel**, mouse aim, and gosteks at **native Soldat size** while the fight map's
geometry, scenery and spawns are scaled to **2/3× (1.5× smaller)**. Each round is a 1:30, three-stock free-for-all: the fight starts
with players dropping in under parachutes and some guns already on the floor; deaths
wait 5 seconds, then respawn near living fighters under a parachute with a 5-second
shield; ragdoll bodies stay until respawn and every hit throws blood. Points decide the
winner: +2 a kill, +1 to the top damage dealer when a fighter selfkills, -1 for a
selfkill, ties to kills, stocks and less damage. A round timer sits at the top and each
fighter's profile shows points, weapon and remaining life. The **Lightsaber**, **M79**,
**Spas-12**, **AK-74**, **Ruger 77**, **Barrett** and **Desert Eagles** join the sky drops
alongside USSOCOM, LAW, Chainsaw, Knife and Shuriken; loose guns tumble under 1.2×
gravity physics. Footsteps, jumps and landings are kept at 5% volume; shield rings are
drawn at 0.25× their previous size. Auto-zoom uses the spread of all active fighters (including a hidden
Predator). Lobby buttons appear only outside a live round; a weapon falls every 171
ticks (about 2.9 seconds) and Berserk/Predator kits every 30 seconds. Its key/mouse bindings live on the
main menu's **Super Soldat Mates** page and in Settings → Keybinds. There are no
starting guns, powers, grenades or map pickups. The waiting champion can also run solo **PRACTICE** against the idle
**Training Dummy** on a random fight map (unrated, no stats, continuous; **STOP
PRACTICE** returns, and a real join ends practice and starts a match). It has its own
MMR and leaderboard entry using the same free-for-all TrueSkill mechanic as deathmatch.
The dedicated Super Soldat Mates server is independent of the gather queue and of the
dedicated Deathmatch server.
 The waiting games are secondary to the gather queue:
**JOIN PUBLIC GATHER** connects and queues you automatically, and its limbo popup offers
the dedicated **Deathmatch**, **Run** and **Rope Run** servers (five players each, also
in the server browser) and the dedicated **Super Soldat Mates** server; picking a
dedicated server keeps your queue place, and at six **ACCEPT** brings you back to the
gather, while that server keeps running for everyone else. The client keeps the queue
line open while it plays there, an always-visible mini-game bar headed `GATHER QUEUE`
shows the queue and server state (JOIN DEATHMATCH, JOIN MATES, GATHER MENU; F7
hides/shows it), Super Soldat Mates keeps its own queue strip and chat over the overlay,
the in-game **Gather** tab (Esc → Settings → Gather) holds the queue, friend/clan invites
and the WAITING SERVERS shortcuts, and Escape → Exit to menu leaves a dedicated waiting
server while preserving the queue. **Voice chat** is native in the game on public and
gather servers: configure off, push-to-talk or open mic, devices, mic gain and voice
volume in the Settings **Voice** tab; push-to-talk holds `n` by default. Everyone joined
hears you in the gather waiting room and on the dedicated waiting servers (Super Soldat
Mates and deathmatch), while in team games and active gathers only your teammates do.
Normal game sound still uses the system default output, and voice is live
only. Gathers use the **WM-v4** weapon mod (`docs/wm-v4.weapons.ini`; the active numbers
are `res.GATHER_WEAPONS` and `assets/weapons.ini`).

**Two wire protocols.** A server speaks either **NMS** (this tree's current wire, the
default) or **Mach** (v0.14.0's wire) with `-protocol:nms` or `-protocol:mach`. The
deployment runs two standalone gather servers, one of each (Mach on 23074, NMS on 23076);
the Gather page's **PROTOCOL** row chooses which one **JOIN PUBLIC GATHER** joins, with
NMS the default. The client speaks both; a Mach server also accepts a v0.14.0 client.
See `docs/gather.md`.

The current tree uses wire **VERSION 58**: wire 58 adds the Run and Rope Run game modes to `Msg_Map` (NMS-only); wire 57 adds `auto_resume_seconds` to `Msg_Pause` for the last five seconds of a player's 45-second auto-unpause warning; wire 56 adds the players' self-reported voice mute/deafen state; wire 54 adds each gather roster entry's live voice activity to `Msg_Gather_State` and the soldat-stats-web rating and counted rounds to `Msg_Gather_Summary`; wire 53 adds the gather accept phase and accept actions plus per-team map-vote counts and the acceptance status to `Msg_Gather_State`; wire 52 adds `resume_seconds` to `Msg_Pause` for the 4-second `!up` resume countdown; wire 51 adds the queue player names to `Msg_Gather_State` for the lobby bar, and wire 50 adds the `queue_only` flag to `Msg_Hello` so JOIN PUBLIC GATHER connects and queues without entering the lobby deathmatch, while a direct public-server join enters and respawns in it; wire 49 adds the public lobby's gather redirect (`Msg_Gather_Redirect`), so queued players move automatically from the public deathmatch to a gather match server; wire 48 adds each Super Soldat Mates roster fighter's selected gostek look so remote players render their own skin; wire 47 restored native 1x Soldat movement, gosteks, hitboxes, bullets and weapon size in Super Soldat Mates while scaling the fight maps to 2/3× (1.5× smaller); wire 46 added Super Soldat Mates round points, weapon-drop rotation and hit-blood cues; wire 45 added the Super Soldat Mates killer/victim kill cue and raised the frame's sound-cue capacity; wire 44 added the shuriken-deflection cue; wire 43 added the lightsaber-hit and double/triple/multi-kill cues; wire 42 added the lightsaber weapon value; wire 41 added the corpse/death pose data; wire 40 added the Super Soldat Mates sound cues; wire 39 added the respawn parachute flag and the held weapon's ammo to the
Super Soldat Mates frame; wire 37 added each fighter's lives and shield state; wire 36 added the
weapon change/reload input bits; wire 35 added the six-fighter roster, aim input, weapons/kits/bullets/drops in
the Super Soldat Mates frame, wire 34 added
`Msg_SSM_State.map_name` for the randomly chosen map, wire 33 added `Msg_Map.downroll`
for the server's `sv_downroll` switch, and wire 32 added the glide-roll inputs/state
(`glide_roll_dir`, `glide_roll_used`) to the owned soldier controls, so v0.48.1 and older
clients must update. In v0.48.1 (wire **VERSION 31**), the Super Soldat Mates
pose/effect pass is corrected: light/heavy and all power bodies are back on Soldat's
original animations (`bije.poa`/`kolba.poa`/roll), and only the foot **kick** uses a
separate bounded leg POA (`ssm_kick.poa`, generated by `scripts/ssm_poa.py`; the earlier
generated body poses had a height-sign bug and were dropped). The oversized effects are
replaced by the **Brackeys VFX** sprites supplied in the `sparks` folder (`fire_point`,
`fire_blue`, `wavy_blue`, `electric_ring`, `electric_green`, `big_hit`, `blood_impact`),
converted to small transparent sheets by `scripts/ssm_sparks.py` and drawn at the old
footprints (~22-unit fireballs, ~18-24-unit power bursts, ~50-unit electric rings,
~30-unit hit impacts).

In v0.48.0 (wire **VERSION 30**, so v0.47.0 and older clients must update), Super Soldat Mates drops
the named fighters: every player picks a **primary special** and a **secondary power**
(Hadouken/Shoryuken/Electric Thunder/Yoga Fire and Shoryuken/Hadouken/Rolling
Attack/Yoga Flame), configured in the Super Soldat Mates overlay and the in-game Gather tab as well as
offline training, with the melee/throw ratios (x1.0/x0.8) applied online too. The custom
loadout drives the server simulation, damage, projectiles, sounds and the result screen;
the old named characters are gone from the UI, queue and results.

In v0.47.0 (wire **VERSION 29**, so v0.46.0 and older clients must update), the
waiting-room **deathmatch and Super Soldat Mates can run at the same time**: the deathmatch keeps its
own map, clock and players while Super Soldat Mates has its own arena and fighters, and a deathmatch
map can finish and rotate during a Super Soldat Mates fight. Joining Super Soldat Mates leaves only that player's
deathmatch place (the round continues for the others and pauses below two players);
joining the deathmatch is allowed while Super Soldat Mates runs, except for players currently in
Super Soldat Mates, who are asked to leave it first. Each client shows the screen for its player:
Super Soldat Mates participants/challengers keep the fighting overlay, deathmatch players and
spectators keep the normal HUD and mini-game bar (with **JOIN MATES**), and a gather
starting still ends both.

In v0.46.0 (wire **VERSION 28**, so v0.45.0 and older clients must update), Super Soldat Mates attacks
collide with the gostek's pose box: jumping and crouching dodge strikes, projectiles are
tested at their hand height and a new low foot **kick** (F/C by default) hits crouchers
and rolls but is cleared by jumping. Offline Super Soldat Mates training replaces the fighter picker
with a custom-character builder: mix a primary special and secondary power, see each
power's melee/throw damage ratio and the combined damage. Each gather draws a 15-map
pool: the ten fixed classic maps (Guardian, Rotten, IceBeam, Wretch, newLava, Mint, Pod,
Spark, Campeche and Blade) plus five random maps from the rest of the competitive CTF
pool; votes use 1-9/0/Q/W/E/R/T or the mouse.

In v0.45.0 (wire **VERSION 27**, unchanged since v0.44.0/v0.43.0 so those clients remain
compatible), the 3v3 gather ladder uses **TrueSkill** (per-account mean and uncertainty,
displayed on the existing 1000 MMR scale). The waiting-room deathmatch gets a separate
free-for-all **TrueSkill MMR**, with the top killer winning each map and rounds won
recorded. The leaderboard and profiles show the full end-of-round stats: K/D/A, effective
damage dealt/taken, captures, flag grabs/returns/drops/throws, headshot % (head hits over
all hits), accuracy (capped at 100%), win rate and honours. Assists are now persisted.
Headshots use real head hits, fixing the old blast-part check.

In v0.44.0 (wire **VERSION 27**, unchanged since v0.43.0 so v0.43.0 clients remain
compatible), Super Soldat Mates uses its final tuning: 2x horizontal motion, 6x gravity, jump force
2.88675, 4x side-jump lift and an 18.214 horizontal burst on the normal Soldat
jet/backflip move (Roll_Back); the invented air cannonball burst is gone.
Punches and powers keep the gostek's running/jumping/rolling pose instead of snapping to
a standing animation; projectiles spawn from the fighter's hand position (including
airborne/crouched/rolling height). Special inputs accept the directions in either order
or held together (and Blanka's held Down counts), and Ken/Blanka specials have visible
effects. The Super Soldat Mates message log is player chat only, timed and fading after five seconds;
the SELECT FIGHTER heading is gone. Offline Super Soldat Mates training is in the main menu under
TRAINING, below Customize.

In v0.43.0 (wire **VERSION 27**), Super Soldat Mates movement is 3x faster with 3x gravity and a
stronger jump so diagonal jumps still work; the jet has no fuel and no bar (it only
triggers movement moves, no flying); punches and powers combine with running, rolling,
prone and air; projectiles spawn from hand/chest height; the background is bottom-aligned with the fighter floor halfway between the old deck line and the image
bottom. Clan tags and names accept
special characters and internal spaces (e.g. `NT \` or `> K <`), and gather players are
shown as `<clan tag> <account name>` (the wire player name grew to 32 bytes). v0.42.0 and
older clients cannot join and must update.

In v0.42.0, Super Soldat Mates is rebuilt on the **real core Soldat movement**: both fighters are
core soldiers stepped on a flat enclosed core map, so gravity, running, jumping,
crouch/roll, prone, wall collisions and the fuel-limited jetpack, backflips and prone
glide are the game's own simulation; Super Soldat Mates adds its melee buttons, hit detection,
health, rounds and powers on top. The client draws the server's real Soldat legs/body
animations, jet flames and a fuel bar. The backdrop is fitted whole (contained, never
cropped) and the overlay is restyled in arcade neon colours; the movement guide is gone
(only the fighter picker and the selected fighter's superpower inputs remain), and the
superpowers and hits/KOs have dedicated sounds (`assets/mods/classic/sfx/ssm_*.wav`).
The wire moves to **VERSION 26** (frame fuel and Soldat animation ids/frames): v0.41.0
and older clients cannot join and must update.

In v0.41.0, Super Soldat Mates movement is reworked to Soldat's guide-style **jet movement with no jet
fuel**: the jet button is a movement trigger for full/half/aborted/side/back jumps,
rolls/jet rolls/hard rolls/glide rolls/inverse rolls, backflips (mini/late/reverse),
cannonballs (inverse/semi/reverse/backjump/chained) and the prone superman glide; the
flat stage cannot reproduce terrain-dependent guide tricks (kickjump on slopes, incline
roll, polycatch, ice slides, wall climbing). The default layout is now LMB light, RMB
jet, MMB secondary, M4 heavy, M5 block and X prone (all rebindable). The wire moves to **VERSION 25**
(the `Prone` state, jet/prone input bits and frame `jetting` flag): v0.40.0 and older
clients cannot join and must update. Solo practice, the gather queue, chat,
effective-damage stats and the rest of v0.40 are unchanged.

In v0.40.0, Super Soldat Mates adds solo **practice** — the waiting champion presses **PRACTICE** to
fight an idle **Training Dummy** (**STOP PRACTICE** returns; no rating, no stats, no
round timer, KO resets and practice continues; a real join ends practice and starts a
rated match) — and the **Ash-centre real-map playfield** (a 1600×1200 centre-of-Ash
render with the ground around 79% height, always Ash centre and independent of the
waiting-room map; replaced in v0.41.0 by the supplied map image). The wire moved to
**VERSION 24** (the practice action and state flag): v0.39.1 and older clients could
not join and had to update.

In v0.39.0, each gather map starts with a 10-second `MAP STARTS IN N` countdown, the map
picker is a dark modal with numbered maps and `1`–`9`/`0` hotkeys, a player's `!p`
auto-unpauses after 45 seconds, rope is available in the gather weapon selection, the old
top-centre gather score box is gone, and Super Soldat Mates got its own keybinds and mouse aim (its
map backdrop was later replaced by the Ash-centre render and then the supplied map
image; Ash joined the deathmatch pool). v0.39.1 is a server-side
hotfix: weapon damage and gameplay are back to pre-v0.39 behaviour (the M79 and LAW
one-shot a 150-health soldier again), and gather and waiting-room deathmatch damage
stats now count effective damage — each hit counts at most the victim's health before it
— so overkill is not recorded. The v0.39.0 release also reset the gather ladder after
the test gather: gather MMR returns to 1000 and rated games to 0, and all
gather/deathmatch/Super Soldat Mates history and ratings are cleared while accounts, sessions,
profiles, clans, friends and chat are kept; v0.39.1, v0.40.0, v0.41.0, v0.42.0, v0.43.0, v0.44.0 and v0.45.0 need
no new reset unless real data has accumulated.

## Running it

You need a recent nightly of [Odin](https://odin-lang.org/). Everything else (raylib,
ENet, Lua, curl, stb) comes with Odin's `vendor` collection, but SQLite, which the
server's scripts keep their databases in. It is developed on Windows; on Linux, a build
from the source links X11 and the system's ENet, curl, mbedTLS and SQLite (on Debian and
Ubuntu: `libx11-dev libenet-dev libcurl4-openssl-dev libmbedtls-dev libsqlite3-dev`). On
Windows the server links `sqlite3.lib`, built once from SQLite's
[amalgamation](https://www.sqlite.org/download.html) in a Visual Studio developer prompt
(`cl /c /O2 /MD sqlite3.c` and `lib sqlite3.obj`), its folder given to the linker:
`odin run ../apps/server -extra-linker-flags:/LIBPATH:C:\path\to\it`. A release links its
libraries in, so players install nothing (docs/git.md).

The client's voice chat links miniaudio (`vendor:miniaudio`, `-lminiaudio`). Raylib 6.0
also carries miniaudio v0.11.24 in `raudio`, so a static build has both copies; CI
builds miniaudio from Odin's own vendor source and lets the linker keep one copy
(Linux `--allow-multiple-definition`, Windows `/FORCE:MULTIPLE`), so releases carry
miniaudio inside the client. For a local Linux build, install a system libminiaudio if
your distribution has one, or build Odin's vendor source statically
(`cc -c -O2 -fPIC "$(odin root)/vendor/miniaudio/src/miniaudio.c"` then
`ar rcs libminiaudio.a miniaudio.o`) and give the folder to the linker with
`-extra-linker-flags:-L<folder>`; add the duplicate-definition flag above when linking
a static raylib.

Raylib 6.0 ships JPEG support off by default, and the clip video player and editor decode
their MJPEG frames with stb_image. A static raylib built that way carries a JPEG-less
stb_image that shadows Odin's own `stb_image.a`; CI builds raylib on every platform with
`SUPPORT_FILEFORMAT_JPG=1` (see `.github/actions/setup/action.yml`), and a system raylib
such as Arch's has JPEG on for local builds.

Every program runs from the install's root, which is `assets/` in this repository:

```bash
cd assets && odin run ../apps/client
```

```bash
cd assets && odin run ../apps/server
```

The client and the server each make their config beside them the first time they run,
with every setting at its default: `client.config.mjson` and `server.config.mjson`, each
setting with a comment saying what it does. The server's weapons are `weapons.ini`, as
Soldat's are. `assets/` holds the server's two at their defaults. The server takes
`-map:<name>`, `-port:<port>`, `-ip:<address>`, `-hostname:<name>`, `-lobby-ip:<IPv4>`,
`-rcon-ip:<address>`, `-deathmatch`, `-run`, `-rope`, `-time:<minutes>`, `-maxplayers:<n>` and `-maps:<csv>` over its config,
plus `-ssm` with `-gather-db:<path>` for the dedicated Super Soldat Mates server, `-gather` and `-gather-db:<path>` for a gather match server, `-gather-worker:<host:port>`
to make that server a lobby match worker, `-gather-lobby:<host:port>` for the public lobby
it returns players to, `-stats` with `-gather-db:<path>` for a public server that records
registered players' deathmatch rounds, `-lobby` to make it also own the gather queue and
redirect queued players, and `-public` and `-lobby-port:<port>` for a public server whose
advertised port differs from its listen port, and commands typed at its console
(`apps/server/console.odin` lists them).

### Run and Rope Run

The two run mini-games use the normal simulation and the normal CTF maps; nothing about
the map files changes. Run disables guns, grenades, kits and flags, keeps players on the
same team and puts them at the course's start. Rope Run is the same with the rope gear
forced instead of the jets. A runner's own timer starts on placement, passes the
checkpoints in order and resets at the finish, a death, `!fail` or the reload key, which
self-kills the runner on the server as well as locally now. The finish itself self-kills
too, as the old run scripts did. On a run server, **`!maps`** lists the maps available,
**`!vote <map>`** starts a map vote (the starter's yes counts, and a newly joined player
may start one at once; the usual two-minute cooldown applies after a vote), and **`!top`**
shows the five fastest signed-in times on the current map. A passed map vote changes the
map after the countdown; the admin `/map` command still works too.

Each map has one route per mode in `assets/data/routes/<map>.<run|rope>.json`, with the
start, ordered checkpoints and finish. A route's `revision` is part of the ranked board's
identity: bump it when changing the course or a map's geometry, and the new revision
starts a fresh board. The launch maps
are the ten default CTF maps (Guardian, Rotten, IceBeam, Wretch, newLava, Mint, Pod,
Spark, Campeche and Blade), with 20 routes in all.

Start a run server with `-run` or `-rope` (or `server.run` / `server.rope_run` in the
config); `-gather-db:<path>` names the shared account database, default `gather.db`.
Players may race as guests, but only signed-in accounts are saved. The server registers
its route revisions and writes `run_runs` and each account's best in `run_bests`; the
platform's `/leaderboard/run-mode` and `/leaderboard/rope-mode` pages show per-map top threes and
the global table. On each active map the current top three earn gold, silver and bronze
worth 3, 2 and 1 points; the global table sorts by points, then golds, silvers and
bronzes. Route changes hide the old revision's times from the active board.

The client's **Mini-games** page offers local practice on any of the ten maps with no
server and no leaderboard entry, and shows the current global board from the platform's
`/api/run` endpoint. The old Lua run-mode scripts remain an unranked practice option on
servers that choose to run them; they do not feed the native boards.

### Gathers and the website

The platform runs a website, account API, player profiles and server-list lobby:

```bash
cd platform && go run ./cmd/platform
```

The client encodes its clip videos itself with the static `clipmp4` library
(`third_party/clipmp4`, built from minih264, minimp4 and vo-aacenc on every platform by
CI's setup action and linked into the game), so players install no codec. For a local
build, `scripts/build-clipmp4.sh` builds the library and prints the linker flag to pass
to Odin. The platform's Docker image still carries `ffmpeg`, but only for the fallback
transcode of AVI-only uploads from older clients; set `FFMPEG_PATH` if you run the
platform outside the image.

The gather server shares its SQLite database:

```bash
odin build apps/server -out:build/soldatreloaded-server
cd assets && ../build/soldatreloaded-server -gather -gather-db:../build/gather.db
```

The client's **Gather** page defaults to `https://soldat.c0ns.gripe`, the NMS gather
server `soldat.c0ns.gripe:23076` and the Mach gather server `soldat.c0ns.gripe:23074`;
all can be changed there for a local run. The **PROTOCOL** row picks NMS (default) or
MACH, and **JOIN PUBLIC GATHER** connects to that protocol's server and queues there.
Each server owns its queue and runs one 3v3 at a time. A disconnected gather player
keeps their seat and team for that account to reconnect; no other account can join the
running gather. A running gather is cancelled only by `!cancel` from a majority of each
team (two of three); all three players of a team can concede the gather with `!ff` or the
current map with `!ffr` after one minute of round play. Accounts
are required for gathers and optional for public servers. The client opens in its hub window (100% of the display and
opaque by default, configurable under Settings → Graphics → CLIENT HUB) on its
**Gather** page; the launcher starts it there without a page prompt, and every page is on
the client's own rail. A game (offline, online, a mini-game or the gather) opens the
window at the Graphics settings, and the queue widget is the compact always-on-top 440×64
waiting bar (its size and opacity are under Settings → Graphics → QUEUE WIDGET).
The client also takes `-playdemo:<name>` to open a demo from `demos/` immediately (handy
for replaying or capturing a saved clip without clicking through the Demos page).
On the Gather page, **JOIN PUBLIC GATHER** connects and, when you are signed in,
automatically queues you in the public gather and shows the limbo popup (wait in the queue
  widget, join the dedicated Deathmatch, Run, Rope Run or Super Soldat Mates server, or
  stay in the client); it sits
  first/top, with **JOIN FRIEND QUEUE** and **JOIN CLAN QUEUE** below it opening the friend
and clan invite subviews. While the queue
fills, join the dedicated Deathmatch, Run, Rope Run or Super Soldat Mates server from the
limbo popup
or the in-match mini-game bar; **QUEUE OPTIONS** on the
Gather page reopens the limbo popup; **GATHER MENU** or Esc → Settings → Gather opens the
in-game Gather tab, and at six the game window returns for ACCEPT; the gather starts once
all six accept. The public queue strip, chat, invite bar and Escape-menu
leave keep the queue visible; your queue place is kept and at six the accept window opens.
The dedicated Super Soldat Mates and Deathmatch servers are independent. On the SSM
server, **PRACTICE** fights an idle Training Dummy, and its movement is the real Soldat
movement on the real fight maps. The v0.39.0 ladder reset was
`scripts/reset-gather-stats.sh`: dry-run by default; `--apply` takes a timestamped
backup, clears gather/deathmatch/Super Soldat Mates history and ratings, resets MMR/rated games, and
keeps accounts, sessions, profiles, clans, friends and chat. v0.39.1, v0.40.0, v0.41.0,
v0.42.0 through v0.48.0 need no new reset unless real data has accumulated.

Profile settings are at `https://soldat.c0ns.gripe/settings/profile`; clans, friends and
your faction are managed at `https://soldat.c0ns.gripe/social`, with clan and faction
stats at `https://soldat.c0ns.gripe/clans`, the five leaderboard tabs at `/leaderboard` and the
overall weapon and map breakdowns on `/stats`. In game, `!p`/`!up` pause and resume (once per
player per map; `!up` shows a 4-second resume countdown; a player pause auto-unpauses after 45 seconds), and voice chat is in the Settings **Voice** tab (hold `n` by default to
push-to-talk); `/f <message>` broadcasts to online friends,
`/w <user> <message>` DMs one friend, `/c <message>` talks to your clan and
`/faction <message>` to your faction. The client's Social page above Customize shows
the same chats and lets you DM friends from the menu.

The whole stack deploys with `docker compose up -d --build` behind Caddy on
`soldat.c0ns.gripe`; see [docs/deploy.md](docs/deploy.md) and
[docs/gather.md](docs/gather.md) for the format, schema, API and update/rebrand steps.

Admins run the admin commands (`/help` lists them) from the game's chat after
`/login <password>`, or from anywhere over rcon: with `admin_password` set, the server
listens on TCP on its game port's number (on the game's address, or `-rcon-ip`'s), as
OpenSoldat's admin server does, so its admin tools work, and so does telnet. Send the password as the first line, then a command a
line; what the server logs comes back. The password goes in the clear, so keep rcon to
networks you trust (`rcon: false` turns it off).

```bash
telnet my.server 23073
```

The website has its own `/admin` panel, separate from the game's `/login` and rcon
admin: set `ADMIN_PASSWORD_HASH` (generated with `platform/cmd/adminhash`) to enable it.
It can delete completed gathers and ban or unban accounts from playing. Bans are read by
every database-backed game server, which refuses the account at join and kicks it if it
is already connected; the account can still sign in to the website. Deleting a completed
TrueSkill-era gather rebuilds the surviving TrueSkill MMR, per-match MMRs and rated-game
counts; pre-TrueSkill gathers are refused and a live gather blocks deletion. See
[docs/deploy.md](docs/deploy.md) for the setup and the guest-play caveat.

## Tests

From the repository's root:

```bash
odin test tests/network
```

```bash
odin test tests/server -define:ODIN_TEST_THREADS=1
```

The other suites run the same way: `tests/bots`, `tests/configs`, `tests/lists`, `tests/lobby`, `tests/mods`,
`tests/script`, `tests/poahair`, `tests/glide-roll`, `tests/launcher` and `tests/client`.
The voice engine's rings and sensitivity gate are tested in `apps/client/sound`. The
server's and the client's tests use real sockets
on the loopback, so they run one at a time.

The gather flow has its own real-socket, real-database tests in the server package, and
the platform has Go tests:

```bash
odin test apps/server -define:ODIN_TEST_THREADS=1
cd platform && go test ./...
```

`tests/compare` plays the simulation against the C game, every field after every tick.
It needs the C game checked out beside this repository (`../bettersoldat`, or set
`BETTERSOLDAT`), clang and llvm-lib on the path, and miniz's source (found where xmake
left it when it built the C game, or set `MINIZ_SOURCE`):

```bash
tests/compare/build.sh
```

```bash
odin run tests/compare
```

## The code

```
core/utils       files, geometry, colours, fixed-size strings
core/resources   everything read from disk: configs, maps, animations, weapons, bots, mods
core/game        the simulation
core/network     the wire
core/bots        the bots
apps/server      the hosted game and the dedicated server
apps/client      the game a player runs
apps/launcher    what a player starts: updates the install, then starts the game
apps/resources   on Windows, the game's and the launcher's icon, manifest and version
assets/          the install: data/ and mods/
platform/        the website, account API, profiles and lobby (Go)
docs/            the design, netcode, scripting, gather and deployment guides
tests/           a package of tests each
```

[docs/design.md](docs/design.md) is the tour: the layers, the install, the simulation
and how the programs sit on it.

## Modding

`assets/mods/classic/` is how the game looks and sounds, and ships with it. A
player's own mod is a folder in `mods/`, holding only what it changes from Classic, from
one sound to every image, laid out as an OpenSoldat mod is; the Mods page makes one (an
empty folder, and says what to put in it), uses one at once, and deletes one. Its
`mod.ini` sets how big its images are in the world and where the soldier's parts are
pinned, and its `txt/font.ini` the HUD's fonts. Players' mods are shared at
[soldatreloaded-mods](https://github.com/soldatreloaded/soldatreloaded-mods), which says
how to add one; the Mods page lists them, and installs or updates one in a click.

A server is scripted in Lua: [docs/scripting.md](docs/scripting.md) is the API, and a
script is a `.lua` in the server's `scripts/`. None ship with it; examples, and the
community's, are at
[soldatreloaded-scripts](https://github.com/soldatreloaded/soldatreloaded-scripts).

## Docs

- [design.md](docs/design.md): how the code is laid out.
- [gather.md](docs/gather.md): accounts, the 3v3 format, parties and clan 3v3, Super Soldat Mates, voice chat, map votes, stats, MMR and the database.
- [deploy.md](docs/deploy.md): Docker, Caddy and soldat.c0ns.gripe, and moving to a new release repository.
- [netcode.md](docs/netcode.md): the network model.
- [porting.md](docs/porting.md): porting the simulation from C, and checking it.
- [scripting.md](docs/scripting.md): the server's Lua API.
- [git.md](docs/git.md): commit messages, branches and releases.

## Licence

The code is under the MIT licence ([license.md](license.md)). The game's data and
Classic's art and sounds are from [OpenSoldat's base
content](https://github.com/opensoldat/base), under CC BY 4.0, and the menu's fonts under
the SIL Open Font License. `assets/data/NOTICE.md` and `assets/mods/classic/NOTICE.md`
say what is whose.
