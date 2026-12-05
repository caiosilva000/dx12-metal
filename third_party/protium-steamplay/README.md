# Protium's Steam Play launcher (vendored)

Unmodified copies of `Contents/Resources/steamplay` from Protium 0.6.1 (github.com/0xLeathery/protium, by Ethan Hurst),
GPL-3.0-or-later (`LICENSE.protium`; Proton's parts: `LICENSE.proton`). They are separate programs that the Tessera
Steam tool runs (`steamplay-launch` → `steamplay-run.sh`: prefix, Valve's Windows client DLLs, Proton's `steam.exe`,
install scripts), not linked with Tessera's LGPL code. `tools/install.sh` copies them to `<root>/steamplay`, so a game
no longer needs `Protium.app`.
