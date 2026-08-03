-- Entry point for the server-side anti-cheat.
-- Keep this file thin: Core owns loading, state, and the single heartbeat loop.

local Core = require(script.Parent.Core)

Core.Start()
