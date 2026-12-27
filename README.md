# WSI-Luau

White Sands agent player for Roblox. Your game describes an NPC in Luau: what it can see and what it can do. The White Sands platform runs the model and picks one action per turn. The model and its API keys stay on the platform, so the game only holds a platform key.

It speaks protocol version 1, the same contract as the Node, Python, .NET and C++ SDKs. It connects to `wss://api.whitesandsint.com` with Roblox's built-in WebSocket client (`HttpService:CreateWebStreamClient`), so you don't need a bridge server.

## Setup

1. Turn on **File → Experience Settings → Security → Allow HTTP Requests**.
2. Put the module in `ServerScriptService` as a ModuleScript named `WSI`, with the other files in `src/` as its children. You can copy `src/` in by hand, sync it with Rojo (`default.project.json`), or install it with Wally (`wally.toml`).
3. Create a platform key in the White Sands web app. Store it where only the server can read it, such as a `StringValue` at `ServerStorage.WSIPlatformKey`.

WSI runs on the server only. Requiring it from a LocalScript raises an error.

> Roblox Secrets (`HttpService:GetSecret`) can't hold the key yet. A Secret can only go into HTTP headers and URLs, and the platform reads the key from the first WebSocket message. Anyone with edit access to the place can read a key stored in `ServerStorage`, so use one key per game and revoke it if it leaks.

## Usage

```lua
local WSI = require(game.ServerScriptService.WSI)

local client = WSI.new({ platformKey = game.ServerStorage.WSIPlatformKey.Value })

local agent, err = client:start({
	name = "Guide",
	playerId = "3f6c2d1e-8b7a-4c5d-9e0f-1a2b3c4d5e6f", -- the character ID from the web app
	goal = "Greet players and answer their questions.",
	see = function()
		return { players = nearbyPlayers(), heard = recentChat() }
	end,
	actions = {
		{
			name = "say",
			description = "Say one short line in a speech bubble.",
			params = { { name = "text", type = "string" } },
			run = function(text)
				showBubble(text)
				return { said = text }
			end,
		},
		{
			name = "walk_to",
			description = "Walk to a place.",
			params = { { name = "place", type = "string", enum = { "spawn", "shop" } } },
			run = function(place)
				walkTo(place)
			end,
		},
	},
})
assert(agent, err)
-- On failure start also returns a code: "AUTH" for a bad or revoked key,
-- "PROTOCOL" for an unsupported version, nil for a network failure.

-- Yields until the platform has played one action.
local result = agent:turn()
-- { ok = true, action = "say", args = { text = "Hi!" }, result = { said = "Hi!" }, attempts = 1, usage = {...} }
```

### `see`

`see` returns the NPC's view as a table. It must be JSON-safe. A `Vector3` becomes `{x, y, z}`, a `CFrame` becomes its position, and an `EnumItem` or `Instance` becomes its name. Keep the view small: it's sent to the model on every turn, so its size sets your token cost.

The SDK adds a `done` list with the NPC's last 20 actions (`doneLimit` changes this, and `0` turns it off). Older ones fold into one first entry that counts them, `{ summary = { move = 12 }, lastError = "..." }`. The list lives in the server's memory and ends with the session.

### Actions

| Field | |
| --- | --- |
| `name` | Tool name. `see` and `wait` are reserved. |
| `description` | Tells the model when to use it. |
| `params` | List of `{ name, type, description?, optional?, enum?, items? }`. `type` is `string`, `number`, `integer`, `boolean`, `array`, `object` or `any`. `items` is the type of each item in an `array`. |
| `run` | Gets the arguments in `params` order, then the whole args table. Return a JSON-safe value, or nothing for `{ ok = true }`. |

To reject an action, call `error("reason", 0)`. The platform shows the reason to the model, and the model gets one retry. Arguments are checked against `params` before `run` is called.

Return from `run` quickly. While `run` is running the turn is still open, so start long behaviour (walking, following) and return. Report when it finishes on the next turn.

### Turns

The game decides when the NPC acts. The platform decides what it does.

| Call | |
| --- | --- |
| `agent:turn(timeout?)` | Grants one turn and yields until it's played. Returns a result with `ok`, `action`, `args`, `result`, `error`, `attempts` and `usage`. It doesn't throw. A failed turn has `ok = false` and a `code`. The timeout defaults to 60 seconds. |
| `agent:requestTurn(callback?)` | Same, but returns at once. Returns `false` if a turn is already running. |
| `agent:isBusy()` | `true` while a turn is running. |
| `agent:cancelTurn(reason?)` | Stops waiting for the running turn. Its result has the code `CANCELLED`. Returns `false` when no turn is running. |
| `agent:subgoals()` | A copy of the subgoals the model is working on, each with `id`, `objective` and `progress`. |
| `agent:on(fn)` | Events: `action`, `retry`, `subgoal`, `turnFailed`, `memory`, `relationship` and `sessionEnded`. Returns an unsubscribe function. |
| `agent:stop()` | Ends the session and yields until the platform confirms it. Returns `true`, or `false` and an error. |

Errors are return values here, where the other SDKs raise them. `code` says which one it is:

| `code` | |
| --- | --- |
| `TURN_FAILED` | The action and its retry both failed. `attemptDetails` lists both calls. |
| `TURN_TIMEOUT` | The platform didn't finish in time. |
| `SESSION_ENDED` | The platform ended this session, or refused to resume it. Start a new one to keep playing. |
| `CONNECTION_LOST` | The SDK stopped trying to reconnect. Every session has ended. |
| `CANCELLED`, `STOPPED`, `BUSY` | The game cancelled the turn, stopped the session, or asked for a second turn at once. |

### Several characters on one key

Roblox allows at most 4 WebSocket clients per game server, so don't create one client per NPC. Use one client, and give each NPC's session the **character ID** of its character with `playerId`. Copy the IDs from the Players page in the web app. Each session then runs on that character's model and persona, and its usage is charged to that character:

```lua
local client = WSI.new({ platformKey = key })
local bruno = client:start({ name = "Bruno", playerId = "3f6c2d1e-8b7a-4c5d-9e0f-1a2b3c4d5e6f", goal = "...", see = seeBruno, actions = brunoActions })
local zora = client:start({ name = "Madame Zora", playerId = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d", goal = "...", see = seeZora, actions = zoraActions })
```

- The character must be in the same game as the key.
- `playerId` is required. A missing one, or one that isn't a character ID, is refused before connecting.
- The ID never changes, so renaming a character in the web app doesn't break the game.
- If the ID doesn't match, `start` returns `nil` and an error that lists the characters this key can use, with their IDs.

Trigger turns from game events, such as a player chatting nearby, walking up, or a task finishing. Avoid triggering them on a timer. That way an idle server costs nothing.

### Memory, relationships, and several actions per turn

```lua
local agent = client:start({ name = "Mia", playerId = id, memory = true, maxActions = 3, see = see, actions = actions })
agent:observe('Alex said to you: "Morning!"', "Alex") -- kept in memory, does not start a turn
agent:relationships() -- { alex = { about = "Alex", affinity = 12, label = "acquaintance", note = "brought me coffee" } }
```

With `memory = true` the platform keeps what the character saw, did, and chose to remember, and how it feels about each person, between sessions and servers. `agent:on` also reports `memory` events (`about`, `note`) and `relationship` events (`about`, `affinity`, `label`, `change`, `because`). `maxActions` is 1 to 4, and anything else is an error. Above 1, a turn can play several actions (say, then walk); `result.steps` lists them.

### WSI.World

`WSI.World` builds a living world on top of this, so a game does not write a view or actions per character. Describe places, things with activities, and characters; World works out what each character sees, gives it `say`, `go_to`, `approach`, `use`, `give`, `join`, `follow`, `invite`, `emote` and `idle`, carries speech between characters and players, and decides when a character needs a turn. `WSI.RobloxBody` is a ready body: an R15 rig with pathfinding, emotes, a filtered speech bubble, and a status line.

```lua
local world = WSI.World.new(client, { name = "Sandy Shores", about = "A small beach town.", needs = { food = { perMinute = 2 } } })
world:addPlace("cafe", { description = "Mia's cafe", position = Vector3.new(60, 0, 0) })
world:addThing("espresso_machine", { place = "cafe", position = Vector3.new(64, 0, -4), activities = {
	make_coffee = { description = "Make a coffee", seconds = 6, gives = "coffee" },
} })
world:addCharacter({ id = miaCharacterId, name = "Mia", home = "cafe", body = WSI.RobloxBody.new({ name = "Mia", position = Vector3.new(60, 0, 4) }) })
world:addPerson({ name = player.DisplayName, getPosition = function() return rootPosition(player) end })
world:on(function(event) --[[ speech, relationship, status, give, thinking, turn ]] end)
world:start()

player.Chatted:Connect(function(message) world:say(player.DisplayName, message) end)
```

#### Doing things together

Mark an activity `shared = true` and several people can do it at once. Tell World when a player starts or stops one, and a character doing the same thing is told they are doing it together:

```lua
world:addThing("boombox", { place = "plaza", position = pos, activities = {
	dance = { description = "Dance to the music", seconds = 20, status = "dancing", emote = "dance", shared = true },
} })
world:personActivity(player.DisplayName, "boombox", "dance") -- the player started dancing
world:personActivity(player.DisplayName, nil)                -- and stopped
```

Characters can `join` a player's shared activity, `invite` a player to one (they go and start it; the game gets an `invite` event to show the player), and `follow` a player around for `followSeconds`. A character and a player doing a shared activity at the same time emit `together { character, person, thing, activity }`, which is the moment to reward in your game. `give` walks over to the person by itself.

#### Reliability and cost

A failed turn is retried after `retrySeconds` (3), then three times slower each time it fails again, up to `idleSeconds`. With `pauseWhenEmpty` (default on) a world with no players takes no turns, so an empty server costs nothing. `RobloxBody` jumps when stuck on a prop, and when a walk ends far from its goal it moves the character there (`teleportWhenStuck`, default on).

A failed turn is tried again after `retrySeconds`, then more slowly. A character whose session ended gets a new one before its next turn, and a `restarted` event is emitted. When the connection is lost for good, World stops giving turns.

No character takes a turn while no player is in the world, unless you set `pauseWhenEmpty = false`. `world:pause()` also closes every character's session, and `world:resume()` opens new ones.

Who each character is comes from its story in the web app. `src/World.luau` documents the options.

### Client

| Option | Default | |
| --- | --- | --- |
| `platformKey` | required | `pk_...` from the web app. Not needed with `inline`. |
| `platformUrl` | `wss://api.whitesandsint.com` | Set this only to use another platform. |
| `inline` | | Plays turns offline. See [Testing](#testing-without-a-platform). |
| `instructions` | SDK default | Replaces the base agent instructions. Per-NPC `instructions` are appended to it. |
| `doneLimit` | `20` | Actions kept in each view's `done` list. |
| `turnTimeout` | `60` | Seconds. |
| `onEvent` | | Receives every agent's events, plus `disconnected`, `reconnected` and `connectionLost`. |
| `debug` | `false` | Prints connection and turn details. |

One client holds one connection for any number of NPCs. A dropped connection reconnects with backoff and resumes sessions within 30 seconds, then emits `reconnected`. A session the platform ends, or can't resume, emits `sessionEnded`, and its `turn()` fails at once. After 8 failed attempts, or a login the platform refuses, the client gives up: every session ends and it emits `connectionLost`. The client closes itself on server shutdown.

`client:on(fn)` hears the same events as `onEvent` and returns an unsubscribe function. `client:interrupt()` closes the connection at once and for good: a `start` that is waiting returns an error, a turn that is waiting keeps waiting, and `client:close()` still ends the sessions.

`client:connect()` logs in without starting a session. `start()` calls it for you. It returns `ok, error, code`, with the same codes as `start`.

### Testing without a platform

`WSI.Testing.platform` plays turns from a script, with the same retry, subgoal and `maxActions` rules as the platform. No key, no socket and no `playerId`.

```lua
local call = WSI.Testing.call
local client = WSI.new({ inline = WSI.Testing.platform({
	call("walk_to", { place = "shop" }),
	{ call("say", { text = "Hi" }), call("walk_to", { place = "spawn" }) }, -- one turn, with maxActions = 2
}) })
```

Pass a function instead of a list to choose calls in code. It gets `{ instructions, tools, messages }` and returns one call or a list. An error in it fails that turn only.

## Differences from the other SDKs

- Action history isn't saved to disk, because a Roblox server has no file system. `memory = true` keeps it on the platform.
- There is no `WSI_PLATFORM_KEY`. Roblox has no environment variables, so the game passes the key.
- Actions are listed in the definition, not read from a class's methods.
- `turn()` returns errors with a `code` and doesn't raise them.

## Tests

With [Lune](https://github.com/lune-org/lune) installed, from this folder:

```bash
lune run tests/Client.spec.luau
```

```bash
lune run tests/World.spec.luau
```

```bash
lune run tests/Together.spec.luau
```

```bash
lune run tests/Sessions.spec.luau
```

## Contract test

The platform's SDK contract scenario (`platform/contract/README.md` in the Platform repo) runs against this SDK in Platform CI. It runs under [Lune](https://github.com/lune-org/lune), with a small stand-in for the Roblox APIs the SDK uses. To run it locally against a checkout of this repo:

```bash
DATABASE_URL=postgres://... WSI_LUAU_SRC=$PWD \
  path/to/Platform/platform/contract/run.sh -- path/to/Platform/platform/e2e/luau/run.sh
```

## Example

`examples/Guide.server.luau` is a Guide NPC for a spawn area. It:

- hears chat within 40 studs and greets players who walk up
- replies in a filtered speech bubble
- follows a player, stays put, walks to named places with pathfinding, and jumps

It plays a turn only when something happens.

Roblox requires text shown to players to be filtered. The example passes everything the NPC says through `TextService:FilterStringAsync`. Do the same in your own NPCs.
