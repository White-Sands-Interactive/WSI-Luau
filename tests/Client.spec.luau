--!nonstrict
-- Checks the client against a fake platform, and the offline platform. The same
-- checks exist in the other four SDKs. Run from the repo's root:
--   lune run tests/Client.spec.luau
local fs = require("@lune/fs")
local process = require("@lune/process")
local task = require("@lune/task")
local Roblox = require("./roblox")

-- Lune exits with success when every thread is stuck, so a stall has to fail here.
task.delay(60, function()
	print("Client.spec: stalled")
	process.exit(1)
end)

local ADA = "3f6c2d1e-8b7a-4c5d-9e0f-1a2b3c4d5e6f"
local failed = 0

local function test(name: string, run: () -> ())
	local ok, err = pcall(run)
	print((if ok then "ok   " else "FAIL ") .. name)
	if not ok then
		failed += 1
		print("  " .. tostring(err))
	end
end

local function same(actual: any, expected: any): boolean
	if type(actual) ~= "table" or type(expected) ~= "table" then
		return actual == expected
	end
	for key, value in expected do
		if not same(actual[key], value) then
			return false
		end
	end
	for key in actual do
		if expected[key] == nil then
			return false
		end
	end
	return true
end

local function equal(actual: any, expected: any, label: string)
	if not same(actual, expected) then
		error(`{label}: expected {expected}, got {actual}`, 2)
	end
end

local function waitFor(label: string, ready: () -> boolean)
	local deadline = os.clock() + 5
	while not ready() do
		if os.clock() > deadline then
			error("timed out waiting for " .. label, 2)
		end
		task.wait(0.01)
	end
end

-- A counter the model can move.
local function counter(changes: { [string]: any }?)
	local world = { x = 0 }
	local def: { [string]: any } = {
		name = "Counter",
		playerId = ADA,
		see = function()
			return { x = world.x }
		end,
		actions = {
			{
				name = "move",
				params = { { name = "dx", type = "integer" } },
				run = function(dx)
					world.x += dx
					return { x = world.x }
				end,
			},
			{
				name = "crash",
				run = function()
					error("crashed", 0)
				end,
			},
		},
	}
	for key, value in changes or {} do
		def[key] = value
	end
	return def, world
end

local function online(options: { [string]: any }?)
	local platform = Roblox.newPlatform()
	local WSI = Roblox.load(platform)
	local events = {}
	local settings: { [string]: any } = {
		platformKey = "pk_test",
		onEvent = function(event)
			table.insert(events, event)
		end,
	}
	for key, value in options or {} do
		settings[key] = value
	end
	local function count(kind: string): number
		local total = 0
		for _, event in events do
			total += if event.type == kind then 1 else 0
		end
		return total
	end
	return WSI.new(settings), platform, events, count, WSI
end

local WSI = Roblox.load(Roblox.newPlatform())
local call = WSI.Testing.call

local function offline(scriptOrModel: any, events: { any }?)
	return WSI.new({
		inline = WSI.Testing.platform(scriptOrModel),
		onEvent = function(event)
			if events then
				table.insert(events, event)
			end
		end,
	})
end

test("the reported version is the package version", function()
	equal(fs.readFile("wally.toml"):match('\nversion = "([^"]+)"'), WSI.SDK_VERSION, "version")
end)

test("the address is ours unless the game passes one", function()
	process.env.WSI_PLATFORM_URL = "ws://127.0.0.1:1"
	local client, platform = online()
	assert(client:connect())
	equal(platform.urls, { "wss://api.whitesandsint.com" }, "default address")
	local other, otherPlatform = online({ platformUrl = "ws://127.0.0.1:9" })
	assert(other:connect())
	equal(otherPlatform.urls, { "ws://127.0.0.1:9" }, "passed address")
	client:close()
	other:close()
end)

test("bad options are refused before connecting", function()
	local client, platform = online()
	for _, maxActions in { 0, 5, 1.5 } do
		local ok, err = pcall(client.start, client, (counter({ maxActions = maxActions })))
		assert(not ok and tostring(err):find("maxActions must be from 1 to 4", 1, true), tostring(err))
	end
	local def = counter()
	def.playerId = nil
	local missing, missingErr = client:start(def)
	assert(not missing and missingErr:find("playerId is required", 1, true), missingErr)
	local bad, badErr = client:start((counter({ playerId = "ada" })))
	assert(not bad and badErr:find("is not a character ID", 1, true), badErr)
	equal(#platform.urls, 0, "sockets")
end)

test("a refused start returns the platform's reason", function()
	local client, platform = online()
	platform.startError = "this game has no such character"
	local agent, err = client:start((counter()))
	equal(agent, nil, "agent")
	equal(err, "this game has no such character", "reason")
	client:close()
end)

test("a stop nobody asked for ends the session at once", function()
	local client, platform, events, count = online()
	local agent = assert(client:start((counter())))
	local result
	assert(agent:requestTurn(function(turn)
		result = turn
	end))
	assert(agent:isBusy(), "busy")
	platform:send({ type = "session_stopped", sessionId = agent.sessionId, error = "out of allowance" })
	waitFor("the turn", function()
		return result ~= nil
	end)
	equal(result.code, "SESSION_ENDED", "code")
	equal(result.error, "The platform ended this session: out of allowance", "error")
	equal(agent:turn(5).code, "SESSION_ENDED", "next turn")
	equal({ count("sessionEnded"), count("sessionLost") }, { 1, 1 }, "events")

	local asked = assert(client:start((counter())))
	assert(asked:stop())
	equal(asked:turn(5).code, "STOPPED", "a stop the game asked for")
	equal(count("sessionEnded"), 1, "no event for it")
	client:close()
end)

test("a refused resume ends that session and keeps the connection", function()
	local client, platform, _, count = online()
	local agent = assert(client:start((counter())))
	platform.refuseResumes = true
	platform:drop()
	waitFor("reconnected", function()
		return count("reconnected") == 1
	end)
	equal(count("sessionEnded"), 1, "sessionEnded")
	equal(agent:turn(5).code, "SESSION_ENDED", "code")
	equal(#platform.sockets, 2, "sockets")
	client:close()
end)

test("a login refused on reconnect fails turns at once", function()
	local client, platform, events, count = online()
	local agent = assert(client:start((counter())))
	local result
	agent:requestTurn(function(turn)
		result = turn
	end)
	platform.helloError = { code = "AUTH", message = "key revoked" }
	platform:drop()
	waitFor("the turn", function()
		return result ~= nil
	end)
	equal(result.code, "CONNECTION_LOST", "code")
	equal(agent:turn(5).code, "CONNECTION_LOST", "next turn")
	waitFor("connectionLost", function()
		return count("connectionLost") == 1
	end)
	equal(events[#events].error, "key revoked", "reason")
end)

test("a socket that drops during a resume is retried once", function()
	local client, platform, _, count = online()
	assert(client:start((counter())))
	platform.dropResumes = 1
	platform:drop()
	waitFor("reconnected", function()
		return count("reconnected") == 1
	end)
	equal(count("disconnected"), 2, "disconnected")
	task.wait(0.6)
	equal(#platform.sockets, 3, "sockets")
	equal(count("sessionEnded"), 0, "sessionEnded")
	client:close()
end)

test("interrupt leaves a waiting turn unfinished, and close still ends it", function()
	local client, _, _, count = online()
	local agent = assert(client:start((counter())))
	local result
	agent:requestTurn(function(turn)
		result = turn
	end)
	client:interrupt()
	task.wait(0.3)
	equal(result, nil, "turn")
	equal({ count("disconnected"), count("connectionLost") }, { 0, 0 }, "events")
	client:close()
	equal(result.code, "STOPPED", "code")
end)

test("a game can cancel a turn", function()
	local client = online()
	local agent = assert(client:start((counter())))
	equal(agent:cancelTurn(), false, "nothing to cancel")
	local result
	agent:requestTurn(function(turn)
		result = turn
	end)
	equal(agent:cancelTurn("player left"), true, "cancelled")
	equal({ result.ok, result.code, result.error }, { false, "CANCELLED", "player left" }, "result")
	equal(agent:isBusy(), false, "busy")
	equal(agent:turn(0.05).code, "TURN_TIMEOUT", "a later turn runs")
	client:close()
end)

test("on returns an unsubscribe function", function()
	local client, platform = online()
	local heard = 0
	local off = client:on(function()
		heard += 1
	end)
	local agent = assert(client:start((counter())))
	local event = { type = "session_event", sessionId = agent.sessionId, event = "action", action = "move" }
	platform:send(event)
	equal(heard, 1, "heard")
	off()
	platform:send(event)
	equal(heard, 1, "after unsubscribing")
	client:close()
end)

test("memory and relationship events say who they are about", function()
	local client, platform = online()
	local agent = assert(client:start((counter({ memory = true }))))
	local heard = {}
	agent:on(function(event)
		heard[event.type] = event
	end)
	local function send(kind: string, action: string, args: { [string]: any })
		platform:send({ type = "session_event", sessionId = agent.sessionId, event = kind, action = action, args = args })
	end
	send("memory", "remember", { about = "Alex", note = "Says hello" })
	equal(heard.memory.about, "Alex", "memory about")
	equal(heard.memory.note, "Says hello", "memory note")
	equal(heard.memory.args.about, "Alex", "memory args")
	send("relationship", "feel", { about = "Alex", affinity = 10, label = "acquaintance", change = 10, because = "Kind" })
	local felt = heard.relationship
	equal(
		{ felt.about, felt.affinity, felt.label, felt.change, felt.because },
		{ "Alex", 10, "acquaintance", 10, "Kind" },
		"relationship"
	)
	equal(agent:relationships().alex.affinity, 10, "relationships")
	client:close()
end)

test("the handle keeps a copy of the active subgoals", function()
	local client, platform = online()
	local agent = assert(client:start((counter())))
	local function send(action: string, args: { [string]: any }, err: string?)
		platform:send({
			type = "session_event",
			sessionId = agent.sessionId,
			event = "subgoal",
			action = action,
			args = args,
			error = err,
		})
	end
	send("add_subgoal", { id = "1", objective = "Find wood" })
	send("add_subgoal", { id = "2", objective = "Build a raft" })
	for note = 1, 6 do
		send("update_subgoal", { id = "1", progress = "note " .. note })
	end
	send("complete_subgoal", { id = "2" })
	send("add_subgoal", { id = "3", objective = "refused" }, "too many")
	local expected =
		{ { id = "1", objective = "Find wood", progress = { "note 2", "note 3", "note 4", "note 5", "note 6" } } }
	local active = agent:subgoals()
	equal(active, expected, "subgoals")
	active[1].objective = "changed"
	table.clear(active[1].progress)
	equal(agent:subgoals(), expected, "after changing the copy")
	client:close()
end)

test("array, object and any arguments are described and checked", function()
	local got
	local client = offline({
		call("plan", { stops = { "spawn", 2 }, opts = { fast = true }, extra = 1 }),
		call("plan", { stops = { "spawn", "shop" }, opts = { fast = true }, extra = { 1 } }),
	})
	local agent = assert(client:start({
		name = "Planner",
		see = function()
			return {}
		end,
		actions = {
			{
				name = "plan",
				params = {
					{ name = "stops", type = "array", items = "string" },
					{ name = "opts", type = "object" },
					{ name = "extra", type = "any" },
				},
				run = function(stops, opts, extra)
					got = { stops, opts, extra }
				end,
			},
		},
	}))
	local properties = agent._tools[3].inputSchema.properties
	equal(properties.stops, { type = "array", items = { type = "string" } }, "array schema")
	equal(WSI.Json.encode(properties.extra), "{}", "any schema")
	equal(agent:turn().attempts, 2, "attempts")
	equal(got, { { "spawn", "shop" }, { fast = true }, { 1 } }, "arguments")
	client:close()
end)

test("actions past the limit fold into one summary, and are dropped at the end", function()
	local script = { call("crash"), call("crash") }
	for _ = 1, 4 do
		table.insert(script, call("move", { dx = 1 }))
	end
	local client = WSI.new({ inline = WSI.Testing.platform(script), doneLimit = 3 })
	local agent = assert(client:start((counter())))
	local failedTurn = agent:turn()
	equal({ failedTurn.code, failedTurn.error, #failedTurn.attemptDetails }, { "TURN_FAILED", "crashed", 2 }, "failed turn")
	for _ = 1, 4 do
		assert(agent:turn().ok)
	end
	local done = agent:_view().done
	equal(#done, 4, "entries")
	equal(done[1], { summary = { crash = 2, move = 1 }, lastError = "crashed" }, "summary")
	agent:stop()
	equal({ #agent._done, agent._older }, { 0 }, "after stop")
	client:close()
end)

test("offline subgoals are not a move", function()
	local events = {}
	local client = offline({
		call("add_subgoal", { objective = " Reach five " }),
		call("update_subgoal", { id = 1, progress = "started" }),
		call("complete_subgoal", { id = "7" }),
		call("move", { dx = 1 }),
		call("complete_subgoal", { id = "1" }),
		call("move", { dx = 2 }),
	}, events)
	local def, world = counter()
	def.playerId = nil
	local agent = assert(client:start(def))
	equal(agent:turn().attempts, 1, "attempts")
	equal(agent:subgoals(), { { id = "1", objective = "Reach five", progress = { "started" } } }, "subgoals")
	equal(events[3].error, "no active subgoal with id 7", "refused call")
	agent:turn()
	equal(agent:subgoals(), {}, "after completing it")
	equal(world.x, 3, "x")
	client:close()
end)

test("offline can leave subgoals out, and a model that raises fails only the turn", function()
	local offered = {}
	local client = offline(function(request)
		local names = {}
		for _, tool in request.tools do
			table.insert(names, tool.name)
		end
		table.insert(offered, table.concat(names, ","))
		if #offered == 1 then
			error("rate limited", 0)
		end
		return call("move", { dx = 1 })
	end)
	local plain = assert(client:start((counter({ subgoals = false }))))
	equal(plain:turn().error, "model request failed: rate limited", "error")
	equal(plain:turn().action, "move", "next turn")
	assert(client:start((counter()))):turn()
	equal(offered, {
		"move,crash",
		"move,crash",
		"move,crash,add_subgoal,update_subgoal,complete_subgoal",
	}, "tools")
	client:close()
end)

test("offline plays several actions and stops at the first that fails", function()
	local move = call("move", { dx = 1 })
	local client = offline({ { move, move, move }, { move, call("crash"), move }, { move } })
	local def, world = counter({ maxActions = 2 })
	local agent = assert(client:start(def))
	equal(#agent:turn().steps, 2, "steps")
	equal(world.x, 2, "x")
	local second = agent:turn()
	equal({ second.ok, second.action }, { true, "move" }, "second turn")
	equal(second.steps[2].error, "crashed", "failed step")
	equal(agent:turn().steps, nil, "one action")
	client:close()
end)

print(if failed == 0 then "all tests passed" else failed .. " test(s) failed")
process.exit(if failed == 0 then 0 else 1)
