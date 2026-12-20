# Super Soldat Mates (SSF3) assets

- `kits/berserkerkit.png`, `kits/vestkit.png`, `kits/predatorkit.png` are Soldat's
  Berserk, Vest and Predator kit sprites (from the bundled Competitive mod). Super Soldat Mates draws them for its 30-second kit drops.
- `sparks/` holds the Brackeys VFX sheets used by the Super Soldat Mates effects
  (electric shield ring and the other sparks); their licence is in `sparks/LICENSE.txt`.
- `background.png` is the old supplied fighting backdrop from the earlier 1v1 build and
  is kept for history; the current Super Soldat Mates plays on six real Soldat maps
  (`SMB_PeachsCastle`, `SMB_SectorZ`, `SMB_DreamLand`, `SMB_HyruleCastle`, `SMB_PlanetZebes`,
  `SMB_SaffronCity`). Those map
  files carry no Soldat spawn points; the six arena starts live in `core/game/fight.odin`.
  The maps use the Classic mod's `furry.bmp` (with its edge) and `vtt26.bmp` textures.
