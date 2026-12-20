# Asset attribution

The game content here — the art, textures, scenery, interface and sounds — comes
from [opensoldat/base][base], the OpenSoldat base game content, and is licensed under
**Creative Commons Attribution 4.0 International (CC BY 4.0)**. The full licence text
is in [LICENSE.txt](LICENSE.txt). A mod made from these files carries that licence
with it, and this notice.

- **Source:** <https://github.com/opensoldat/base>
- **Licence:** CC BY 4.0, <https://creativecommons.org/licenses/by/4.0/>
- **Modifications:** the files were reorganised: what the game looks and sounds like
  is here, in `mods/classic/`, and what it plays by is in `data/`, which has its own
  notice. Upstream keeps them under `shared/`, `client/` and `server/configs/`.

Credits named in the upstream `Credits.md`:

- **AEfremov** — kit textures (berserker, flamer, predator, medkit)
- **pewpew** ([@BranDougherty](https://github.com/BranDougherty)) — interface
  icons (friend, microphone, connection)


## Super Soldat Mates lightsaber sounds

The lightsaber attack (`sfx/lightsaber-swing.wav`) and ignition
(`sfx/lightsaber-ignition.wav`) samples are converted from CC0 Freesound recordings,
also distributed on Pixabay:

- **lightsaber3.mp3** by **gyzhor** — <https://freesound.org/people/gyzhor/sounds/47125/>,
  <https://pixabay.com/sound-effects/film-special-effects-lightsaber3-87667/> — CC0.
- **Lightsaber Ignition** by **pip_** — <https://freesound.org/people/pip_/sounds/557194/>,
  <https://pixabay.com/sound-effects/film-special-effects-lightsaber-ignition-6816/> — CC0.

The shuriken-deflection sample (`sfx/sword-deflection.wav`) is converted from
**Sword Deflection - The Ballad of the Blades** by **VoiceBosch (SoundBiter)**,
<https://pixabay.com/sound-effects/film-special-effects-sword-deflection-the-ballad-of-the-blades-255962/>
(the "Deflect" sample from the Ballad of Blades pack), used under the Pixabay Content
License.

The continuous held-light-saber hum (`sfx/lightsaber-hum.wav`) and the hit sample are
the project's own synthesised samples.

## What here is not from base

The soldier's art the community has added since, in `gostek-gfx/`:

- **tin0ob** ([@tin0ob](https://github.com/tin0ob)): the mullet, wolfcut, baldcut, afro
  and emo haircuts (`hair7`–`hair11`, and their `team2/` and mirrored images)
- **Crasher**: the backwards cap (`backcap`) and the sunglasses (`sunglasses`)

And the art a community map brought with it:

- **ctf_Spark**, by Vauat: the barrier (`scenery-gfx/barriere.bmp`) and the texture
  (`textures/vtt16.bmp`, and its edge in `textures/edges/`)

The fonts sit in `fonts/` without being part of that content, and they are not
under CC BY 4.0. (The game's own configs, `*.config.mjson` at the install's root, under
the MIT licence in the game's `license.md`, sit apart from this directory.) Each is
licensed under the SIL Open Font License, Version 1.1, whose full text is in
[OFL.txt](OFL.txt); a modified version of a font may not be distributed under its
Reserved Font Names.

**`fonts/play-regular.ttf`** and **`fonts/play-bold.ttf`**:

> Copyright (c) 2011, Jonas Hecksher, Playtypes, e-types AS
> (lasse@e-types.com), with Reserved Font Name 'Play', 'Playtype',
> 'Playtype Sans'.

**`fonts/russo-one.ttf`**, the main menu's titles:

> Copyright (c) 2011-2012, Jovanny Lemonad (jovanny.ru), with Reserved Font
> Name "Russo".

**`fonts/black-ops-one.ttf`**, the game's name on the main menu:

> Copyright 2022 The Black-Ops Project Authors
> (https://github.com/googlefonts/googlefonts-project-template)

[base]: https://github.com/opensoldat/base
