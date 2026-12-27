--!nonstrict
-- Checks WSI.World against the text every SDK shares, and how it replaces
-- sessions, pauses and resumes. Run from the repo's root:
--   lune run tests/Sessions.spec.luau
local fs = require("@lune/fs")
local serde = require("@lune/serde")
local process = require("@lune/process")
local task = require("@lune/task")
local World = require("../src/World")

-- Lune exits with success when every thread is stuck, so a stall has to fail here.
task.delay(60, function()
	print("Sessions.spec: stalled")
	process.exit(1)
end)

local function vec(x, z)
	return setmetatable({ X = x, Z = z }, {
		__sub = function(a, b)
			local d = vec(a.X - b.X, a.Z - b.Z)
			d.Magnitude = math.sqrt(d.X * d.X + d.Z * d.Z)
			return d
		end,
	})
end

local function newBody(x, z)
	return {
		getPosition = function()
			return vec(x, z)
		end,
		moveTo = function()
			return true
		end,
		stop = function() end,
		say = function() end,
	}
end

-- A client whose turns end with whatever report(starts) returns.
local function newClient(report)
	local client = { defs = {}, starts = 0, stops = 0, turns = 0, refuse = false }
	function client:start(def)
		if self.refuse then
			self.refuse = false
			return nil, "platform restarting"
		end
		self.defs[def.name] = def
		self.starts += 1
		local starts = self.starts
		local agent = {}
		function agent:isBusy()
			return false
		end
		function agent:observe() end
		function agent:relationships()
			return {}
		end
		function agent:on() end
		function agent:stop()
			client.stops += 1
			return true
		end
		function agent:requestTurn(callback)
			client.turns += 1
			task.spawn(callback, if report then report(starts, client.turns) else { ok = true })
			return true
		end
		return agent
	end
	return client
end

local function check(condition, message)
	if not condition then
		error(message, 0)
	end
end

local function waitFor(label, ready)
	local deadline = os.clock() + 8
	while not ready() do
		check(os.clock() < deadline, "timed out waiting for " .. label)
		task.wait(0.02)
	end
end

-- Compare to a table read from JSON, and name the first difference.
local function compare(actual, expected, path)
	if type(expected) ~= "table" then
		check(actual == expected, `{path}: expected {expected}, got {actual}`)
		return
	end
	check(type(actual) == "table", path .. ": expected a table")
	for key, value in expected do
		compare(actual[key], value, path .. "." .. tostring(key))
	end
	for key in actual do
		check(expected[key] ~= nil, path .. ": unexpected " .. tostring(key))
	end
end

-- The guide, actions and view match the other SDKs.
do
	local client = newClient()
	local world = World.new(client, {
		name = "Sandy Shores",
		about = "A small beach town.",
		rules = "Be kind.",
		clock = function()
			return "Tuesday 14:30"
		end,
		needs = { food = { perMinute = 1, start = 40 } },
	})
	world:addPlace("cafe", { description = "Mia's cafe", position = vec(0, 0) })
	world:addPlace("pier", { position = vec(200, 0) })
	world:addThing("juke_box", { place = "cafe", position = vec(2, 0), activities = {
		dance = { description = "Dance", status = "dancing", shared = true },
	} })
	world:addThing("stove", { place = "cafe", position = vec(4, 0), activities = {
		cook = { description = "Cook a meal", needs = "flour" },
		clean = { description = "Clean it" },
	} })
	local mia = world:addCharacter({
		id = "mia-id",
		name = "Mia",
		body = newBody(0, 0),
		home = "cafe",
		instructions = "Speak softly.",
		carrying = { "coffee" },
	})
	local finn = world:addCharacter({ id = "finn-id", name = "Finn", body = newBody(10.4, 0) })
	finn:setStatus("fishing")
	world.things.stove.usedBy = "Finn"
	world:addPerson({ name = "Alex", getPosition = function()
		return vec(0, 5)
	end })
	world:personActivity("Alex", "juke_box", "dance")
	local actions = {}
	for _, action in client.defs.Mia.actions do
		local args = {}
		for _, param in action.params do
			table.insert(args, { name = param.name, enum = param.enum })
		end
		table.insert(actions, { name = action.name, description = action.description, args = args })
	end
	local expected = serde.decode("json", fs.readFile("tests/world-fixture.json"))
	compare({ guide = client.defs.Mia.instructions, actions = actions, view = mia:_view() }, expected, "world")
end

-- A session the platform ends, or whose turns keep timing out, is replaced.
for _, code in { "SESSION_ENDED", "TURN_TIMEOUT" } do
	local client = newClient(function(starts)
		return if starts == 1 then { ok = false, code = code, error = "gone" } else { ok = true }
	end)
	local world = World.new(client, { name = "Test Town", idleSeconds = 0.01, retrySeconds = 0.01, pauseWhenEmpty = false })
	local restarted, played = 0, false
	world:on(function(event)
		if event.type == "restarted" then
			restarted += 1
		elseif event.type == "turn" and event.result.ok then
			played = true
		end
	end)
	local mia = world:addCharacter({ id = "mia-id", name = "Mia", body = newBody(0, 0) })
	mia._wake = 0
	-- The first new session is refused, so it is asked for again.
	client.refuse = true
	world:start()
	waitFor("a turn after " .. code, function()
		return played
	end)
	world:stop()
	check(restarted == 1 and client.starts == 2, code .. ": one new session")
end

-- A lost connection stops the world.
do
	local client = newClient(function()
		return { ok = false, code = "CONNECTION_LOST", error = "gone" }
	end)
	local world = World.new(client, { name = "Test Town", idleSeconds = 0.01, retrySeconds = 0.01, pauseWhenEmpty = false })
	world:addCharacter({ id = "mia-id", name = "Mia", body = newBody(0, 0) })._wake = 0
	world:start()
	task.wait(1.6)
	check(client.turns == 1, "no turns after the connection is lost, got " .. client.turns)
end

-- pause closes the sessions, and resume opens new ones.
do
	local client = newClient()
	local world = World.new(client, { name = "Test Town", idleSeconds = 0.01, turnsPerMinute = 6000, pauseWhenEmpty = false })
	world:addCharacter({ id = "mia-id", name = "Mia", body = newBody(0, 0) })._wake = 0
	world:start()
	waitFor("a turn", function()
		return client.turns > 0
	end)
	world:pause()
	local turns = client.turns
	task.wait(0.7)
	check(client.turns == turns and client.stops == 1 and client.starts == 1, "pause closes the session")
	world:resume()
	check(client.starts == 2, "resume opens a new session")
	waitFor("another turn", function()
		return client.turns > turns
	end)
	world:stop()
end

print("Sessions.spec: ok")
process.exit(0)
