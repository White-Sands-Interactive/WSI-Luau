# Changelog

## 0.6.1

- `memory` events have `about` and `note`, and `relationship` events have `about`, `affinity`, `label`, `change` and `because`, as in the other SDKs. They were only inside `args`, which is still there.
- `agent:turn()` with an offline platform returns. In 0.6.0 it hung forever when the model answered without yielding, as a script does.
- `agent:subgoals()` trims spaces around each objective and progress note, as in the other SDKs.

## 0.6.0

- **`playerId` is required** and checked before connecting. The platform already refused a session without one. `start` returns `nil` and the reason, as before.
- A failed turn has a `code`: `TURN_FAILED`, `TURN_TIMEOUT`, `SESSION_ENDED`, `CONNECTION_LOST`, `CANCELLED`, `STOPPED` or `BUSY`. `attemptDetails` lists each failed action.
- `agent:cancelTurn(reason?)` stops waiting for a turn. `client:interrupt()` closes the connection at once and for good.
- A session the platform ends now fails its running turn and every later one at once, and emits `sessionEnded`. Before, its turns waited for the full timeout. `sessionLost` is still sent, right after it.
- `connectionLost` is also sent when the platform refuses the login during a reconnect. Every session has then ended.
- A resume that gets no answer is tried again on a new socket. Before, the session was given up.
- `maxActions` outside 1 to 4 is an error, raised before connecting.
- Params can be `array` (with `items`), `object` or `any`.
- Actions older than `doneLimit` fold into one first entry of `done`, `{ summary = { move = 12 }, lastError = "..." }`. They used to be dropped.
- `client:on` returns an unsubscribe function. `agent:subgoals()` returns a copy.
- `WSI.World` gives a character a new session when its own ended or its last 3 turns timed out, and emits `restarted`. `world:pause()` closes every session and `world:resume()` opens new ones. When the connection is lost for good, it stops giving turns.
- `WSI.World`: a thing's name defaults to its id with spaces for underscores, a custom action can replace a standard one, and a long line is never cut inside a character.
- `WSI.Testing.platform` plays turns offline from a script or your own model. Pass it as `inline` to `WSI.new`.

## 0.5.0

Doing things together, and fewer ways for a character to get stuck. Everything is in `WSI.World` and `WSI.RobloxBody`; the client and protocol are unchanged.

- **Shared activities:** an activity with `shared = true` can be done by several people at once. `world:personActivity(name, thing, activity)` tells World what a player is doing; nearby characters see it, and a character doing the same shared activity is told they are doing it together. World emits `together { character, person, thing, activity }`.
- **New actions:** `join` (do the shared activity a player is doing), `invite` (go and start a shared activity and invite a player; World emits `invite { from, to, thing, activity, place }`), and `follow` (walk with someone for `followSeconds`, default 120; emits `follow { character, person, on }`).
- `give` walks over to the person by itself, so it no longer takes two turns.
- A failed turn is retried after `retrySeconds` (default 3), backing off three times each time it fails again, up to `idleSeconds`. Before, it waited at least 20 seconds.
- `pauseWhenEmpty` (default on): no turns while no player is in the world.
- The guide tells characters how to do things together and when to invite.
- `RobloxBody`: an emote with seconds loops for that long (an activity), `walkToward` for smooth short walks, a jump when stuck on a prop, and `teleportWhenStuck` (default on) when a walk ends far from its goal.
- `tests/Together.spec.luau` covers all of it under Lune.

## 0.3.0

Fixes found by checking the SDK against the platform's contract scenario. The SDK now passes that scenario in Platform CI (`contract-luau`).

- `client:connect()` and `client:start()` return the login failure code as a third value: `"AUTH"` for a bad or revoked key, `"PROTOCOL"` for an unsupported version, and `nil` for network failures. Before, a game couldn't tell a bad key from a network problem.
- `agent:stop()` yields until the platform confirms with `session_stopped`, and returns `true`, or `false` and an error.
- A session the platform can't resume after a reconnect now ends: it emits `sessionLost`, and `turn()` fails at once. Before, its next turn waited for the full timeout.

## 0.2.0

- `client:start{}` takes an optional `playerId`: the character ID from the web app's Players page. One key and one connection can now run several characters, each on its own model and persona. Roblox allows at most 4 WebSocket clients per game server, so a game with more NPCs than that needs this. It needs a platform with WSI-211; an older platform ignores `playerId` and uses the key's own character.

## 0.1.0

First release of the Roblox SDK. It speaks protocol version 1, like the Node, Python, .NET and C++ SDKs.

- Connects to `wss://api.whitesandsint.com` with Roblox's built-in WebSocket client (`HttpService:CreateWebStreamClient`). No bridge server is needed.
- Agents are described in Luau: `client:start({ name, goal, see, actions })`. This matches the shape of the Luanti `wsi_npc` mod.
- Each action declares typed params (`string`, `number`, `integer`, `boolean`, optional, `enum`). Arguments are checked before `run` is called.
- `agent:turn()` yields until the turn is played. `agent:requestTurn()` returns at once and takes a callback.
- Each view gets a `done` list of the last 20 actions, kept in memory per session.
- Subgoals the model adds are tracked and available from `agent:subgoals()`.
- Heartbeat, reconnect with backoff, and session resume within 30 seconds.
- The client closes itself on server shutdown.
- Includes an example Guide NPC (`examples/Guide.server.luau`). It talks, follows, stays, jumps and walks to places with pathfinding. It plays a turn only when something happens.

### Tested

Tested in Roblox Studio playtests against the hosted platform:

- logging in, and the error for a rejected key
- starting a session
- greeting, chat-triggered turns, and an action that finishes on a later turn

### Not yet tested

- live Roblox servers, as opposed to Studio
- reconnect and resume after a dropped connection
- several NPCs on one client

There are no automated tests yet.

### Known limits

- The platform key can't be kept in Roblox Secrets yet, because the platform reads it from the `hello` message (WSI-209).
- `doneLimit` keeps actions in memory only. Other SDKs keep them in SQLite.
