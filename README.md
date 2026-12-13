# SHProtect AntiCheat

> **Note:** This project is 100% vibe-coded, and the client side (`SHPClient.client.lua`) is unfinished. Licensed under [Sorrel Hub Source License 1.0](./LICENSE).

SHProtect AntiCheat is a server-first anti-cheat foundation for Roblox experiences by Sorrel Hub.
It combines movement validation, remote-event rate limiting, client watchdog signals, safe-position history, and configurable corrective actions.

The project is designed to keep important enforcement decisions on the server. Client checks provide additional signals and restore a small set of obvious local property changes, but they are not treated as a security boundary.

## Included checks

- CFrame-based movement anomalies
- speed and teleport anomalies
- fly, hover, and infinite-jump patterns
- noclip and wall-crossing checks
- fling and abnormal physics impulses
- RemoteEvent burst, spam, and sustained-rate limits
- client heartbeat, watchdog integrity, and basic character-property monitoring

## Repository layout

```text
ServerScriptService/
├─ AntiCheat/
│  ├─ Detectors/
│  ├─ Actions.lua
│  ├─ ClientWatchdog.lua
│  ├─ Config.lua
│  ├─ Core.lua
│  ├─ State.lua
│  └─ Main.server.lua
└─ ChatLogger.server.lua

StarterPlayer/
└─ StarterPlayerScripts/
   └─ SHPClient.client.lua
```

## Installation

Copy the `ServerScriptService` and `StarterPlayer` contents into the matching services in Roblox Studio or your Rojo project. Keep `Main.server.lua` in `ServerScriptService/AntiCheat` and `SHPClient.client.lua` in `StarterPlayerScripts`.

Review `ServerScriptService/AntiCheat/Config.lua` before enabling enforcement in a live experience. Movement, teleport, dash, knockback, and other intentional scripted actions should use the configured exemption tags so legitimate gameplay is not mistaken for abuse.

Start with conservative thresholds and test every detector against your own movement systems, vehicles, launch pads, tools, and respawn flow. No anti-cheat can guarantee perfect detection, and false positives are a gameplay bug that should be measured and corrected.

## Configuration

`Config.lua` contains the central settings for:

- detector intervals and thresholds;
- score, warning, rollback, and kick behavior;
- client watchdog timing and report limits;
- safe-position and collision probing;
- per-remote spam limits.

The default configuration keeps direct kicking disabled for the basic score threshold. Enable punitive actions only after testing the experience's legitimate movement and networking behavior.

## Test place

Use the SHProtect test experience for in-game validation:

[Open the test place in Roblox](https://www.roblox.com/share?code=5cf22fa91e3b4642a06c3e2689b92cff&type=ExperienceDetails&stamp=1785773691432)

## License

No open-source license has been selected yet. Until a license is added, the repository is publicly viewable but the source is not automatically licensed for reuse.

## Project

Part of the [Sorrel Hub](https://sorrelhub.xyz) ecosystem.
