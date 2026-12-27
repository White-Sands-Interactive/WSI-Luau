--!nonstrict
-- White Sands agent player for Roblox. Server only.
--
-- The game opens one WebSocket to the platform, logs in with a platform key,
-- and serves each NPC's see() and actions as MCP tools. The platform holds the
-- model and picks one action per turn. The game decides when a turn happens.
--
--   local WSI = require(ServerScriptService.WSI)
--   local client = WSI.new({ platformKey = key })
--   local agent = client:start({ name = "Guide", playerId = characterId, goal = "...", see = see, actions = { ... } })
--   local result = agent:turn()

local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")

local Json = require(script.Json)
local Testing = require(script.Testing)

local WSI = {}
WSI.Json = Json
WSI.Testing = Testing
WSI.SDK_VERSION = "0.6.1"
WSI.PROTOCOL_VERSION = 1
WSI.DEFAULT_URL = "wss://api.whitesandsint.com"

local MCP_PROTOCOL_VERSION = "2025-06-18"
local HEARTBEAT_SECONDS = 15
local PONG_TIMEOUT_SECONDS = 10
local RESUME_GRACE_SECONDS = 30
local MAX_RECONNECT_ATTEMPTS = 8
local SESSION_REPLY_TIMEOUT = 15
local DEFAULT_TURN_TIMEOUT = 60
local DEFAULT_DONE_LIMIT = 20
local MAX_ACTIONS = 4
local MAX_SUBGOAL_NOTES = 5
-- The args these events also carry directly, as in the other SDKs.
local EVENT_FIELDS: { [string]: { string } } = {
	memory = { "about", "note" },
	relationship = { "about", "affinity", "label", "change", "because" },
}

local SEE_DESCRIPTION = "Read the current game view for this player. Prefer wait, which returns this after the game grants a turn."
local WAIT_DESCRIPTION = "Block until the game calls turn() for this session, then return the current see() view."

WSI.DEFAULT_INSTRUCTIONS = table.concat({
	"You are a remote game agent. Tools are provided by the game.",
	"On every turn: call wait first. It blocks until the game grants your turn and then returns the current view from see.",
	"After wait returns, call exactly one action tool (not see, not wait).",
	"The view's done list is what this character has already called in this session, oldest first. Use it when choosing the next action.",
	"If an action tool returns an error, retry once with a corrected action. A second failure ends the turn as failed.",
}, "\n")

-- "array" and "object" accept any contents, and "any" accepts any JSON value.
export type ParamType = "string" | "number" | "integer" | "boolean" | "array" | "object" | "any"

local PARAM_TYPES = { "string", "number", "integer", "boolean", "array", "object", "any" }

export type Param = {
	name: string,
	type: ParamType,
	description: string?,
	optional: boolean?,
	enum: { string }?,
	-- For an array: the type of each item.
	items: ParamType?,
}

export type Action = {
	name: string,
	description: string?,
	params: { Param }?,
	-- Arguments arrive in params order, then the whole args table last.
	-- Return a JSON-safe value. Call error("reason", 0) to reject the action.
	run: (...any) -> any,
}

export type AgentDefinition = {
	name: string,
	-- Character to play, by its character ID from the web app. One key and one
	-- connection run several characters. Required, except with an inline platform.
	playerId: string?,
	goal: string?,
	instructions: string?,
	see: () -> any,
	actions: { Action },
	-- Turn on the character's long-term memory and relationships. They are kept
	-- on the platform between sessions and servers. The view's done list is
	-- left out, because the platform remembers what the character did.
	memory: boolean?,
	-- How many actions one turn may play, 1 to 4. Defaults to 1. Anything else is an error.
	maxActions: number?,
	-- false takes the platform's subgoal tools away. Fewer model calls.
	subgoals: boolean?,
	-- true sends only this definition's instructions, without the client's base instructions.
	ownInstructions: boolean?,
}

export type Relationship = { about: string, affinity: number, label: string, note: string? }

export type Subgoal = { id: string, objective: string, progress: { string } }

-- Why a turn failed. The other SDKs raise an error type for each of these.
--   TURN_FAILED      the action and its retry both failed, or the platform could not play the turn
--   TURN_TIMEOUT     the platform did not finish in time
--   SESSION_ENDED    the platform ended this session. Start a new one to keep playing
--   CONNECTION_LOST  the SDK stopped trying to reconnect. Every session has ended
--   CANCELLED        the game called cancelTurn()
--   STOPPED          the game stopped this session
--   BUSY             a turn is already being played
export type TurnCode =
	"TURN_FAILED"
	| "TURN_TIMEOUT"
	| "SESSION_ENDED"
	| "CONNECTION_LOST"
	| "CANCELLED"
	| "STOPPED"
	| "BUSY"

export type TurnResult = {
	ok: boolean,
	-- Set when ok is false.
	code: TurnCode?,
	action: string?,
	args: { [string]: any }?,
	result: any,
	error: string?,
	attempts: number,
	-- Each failed action of a failed turn.
	attemptDetails: { { action: string, args: { [string]: any }, error: string } }?,
	usage: { promptTokens: number, completionTokens: number }?,
	-- Every action played, when the turn played more than one.
	steps: { { action: string, args: { [string]: any }, result: any, error: string? } }?,
}

export type Event = {
	type: string,
	sessionId: string?,
	action: string?,
	args: { [string]: any }?,
	error: string?,
}

export type ClientOptions = {
	-- Required, except with an inline platform.
	platformKey: string?,
	-- Defaults to WSI.DEFAULT_URL.
	platformUrl: string?,
	-- Play turns with WSI.Testing.platform(...) instead of connecting.
	inline: any,
	-- Replaces the default agent instructions for every session.
	instructions: string?,
	-- How many recent actions each view carries in its done list. 0 turns it off.
	doneLimit: number?,
	turnTimeout: number?,
	onEvent: ((Event) -> ())?,
	-- Print connection and turn details to the output window.
	debug: boolean?,
}

-- One waiting thread, resumed once with (ok, value).
type Waiter = { thread: thread, done: boolean, waiting: boolean, ok: boolean?, value: any }

local function newWaiter(): Waiter
	return { thread = coroutine.running(), done = false, waiting = false }
end

local function settle(waiter: Waiter?, ok: boolean, value: any)
	if waiter and not waiter.done then
		waiter.done = true
		if waiter.waiting then
			task.spawn(waiter.thread, ok, value)
		else
			-- Settled before await: an offline turn can finish while turn() is still starting it.
			waiter.ok, waiter.value = ok, value
		end
	end
end

-- Yield until settle() is called, or until timeout seconds pass.
local function await(waiter: Waiter, timeout: number?, timeoutMessage: string?): (boolean, any)
	if waiter.done then
		return waiter.ok, waiter.value
	end
	waiter.waiting = true
	if timeout then
		task.delay(timeout, function()
			settle(waiter, false, timeoutMessage or "timed out")
		end)
	end
	return coroutine.yield()
end

local function errorText(err: any): string
	local text = tostring(err)
	-- Drop the "Script:12: " prefix Roblox adds when error() is called with a level.
	return (text:gsub("^[^\n]-:%d+: ", ""))
end

----------------------------------------------------------------------------
-- Tools

local function paramSchema(param: Param): { [string]: any }
	-- An empty schema accepts any JSON value.
	local schema: { [string]: any } = Json.object({ type = if param.type == "any" then nil else param.type })
	if param.items and param.items ~= "any" then
		schema.items = { type = param.items }
	end
	if param.description then
		schema.description = param.description
	end
	if param.enum then
		schema.enum = param.enum
	end
	return schema
end

local function toolDescriptor(name: string, description: string, params: { Param }): { [string]: any }
	local properties = Json.object()
	local required = {}
	for _, param in params do
		properties[param.name] = paramSchema(param)
		if not param.optional then
			table.insert(required, param.name)
		end
	end
	local schema: { [string]: any } = Json.object({ type = "object", properties = properties })
	if #required > 0 then
		schema.required = required
	end
	return { name = name, description = description, inputSchema = schema }
end

-- JSON arrays and objects both decode to tables, and an empty one could be either.
local function isList(value: { [any]: any }): boolean
	return next(value) == nil or #value > 0
end

local function matches(kind: ParamType, value: any): boolean
	if kind == "any" then
		return true
	elseif kind == "integer" then
		return type(value) == "number" and value % 1 == 0
	elseif kind == "array" then
		return type(value) == "table" and isList(value)
	elseif kind == "object" then
		return type(value) == "table" and (next(value) == nil or not isList(value))
	end
	return type(value) == kind
end

local function checkArgs(args: { [string]: any }, params: { Param }): string?
	local problems = {}
	for _, param in params do
		local value = args[param.name]
		if value == nil then
			if not param.optional then
				table.insert(problems, param.name .. ": required")
			end
			continue
		end
		if not matches(param.type, value) then
			table.insert(problems, param.name .. ": expected " .. param.type)
		elseif param.type == "array" and param.items then
			for i, item in value do
				if not matches(param.items, item) then
					table.insert(problems, param.name .. "[" .. i .. "]: expected " .. param.items)
				end
			end
		elseif param.enum and not table.find(param.enum, value) then
			table.insert(problems, param.name .. ": must be one of " .. table.concat(param.enum, ", "))
		end
	end
	if #problems == 0 then
		return nil
	end
	return table.concat(problems, "; ")
end

local function validateDefinition(def: AgentDefinition)
	assert(type(def) == "table", "start: definition must be a table")
	assert(type(def.name) == "string" and def.name ~= "", "start: name is required")
	assert(def.playerId == nil or type(def.playerId) == "string", "start: playerId must be a string")
	local maxActions = def.maxActions
	assert(
		maxActions == nil
			or (type(maxActions) == "number" and maxActions % 1 == 0 and maxActions >= 1 and maxActions <= MAX_ACTIONS),
		"start: maxActions must be from 1 to " .. MAX_ACTIONS
	)
	assert(type(def.see) == "function", "start: see must be a function")
	assert(type(def.actions) == "table" and #def.actions > 0, "start: actions must list at least one action")
	local seen = {}
	for _, action in def.actions do
		assert(type(action.name) == "string" and action.name ~= "", "start: each action needs a name")
		assert(action.name ~= "see" and action.name ~= "wait", "start: \"" .. action.name .. "\" is reserved")
		assert(not seen[action.name], "start: duplicate action \"" .. action.name .. "\"")
		assert(type(action.run) == "function", "start: action \"" .. action.name .. "\" needs a run function")
		seen[action.name] = true
		for _, param in action.params or {} do
			assert(type(param.name) == "string" and param.name ~= "", "start: a param of \"" .. action.name .. "\" has no name")
			assert(
				table.find(PARAM_TYPES, param.type),
				"start: param \"" .. param.name .. "\" has unsupported type \"" .. tostring(param.type) .. "\""
			)
			assert(
				param.items == nil or (param.type == "array" and table.find(PARAM_TYPES, param.items)),
				"start: param \"" .. param.name .. "\" has unsupported items \"" .. tostring(param.items) .. "\""
			)
		end
	end
end

-- The character ID a start_session must send, or nil and why it is not one.
local function readPlayerId(value: string?): (string?, string?)
	local id = (value or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if id == "" then
		return nil, "playerId is required. Copy the character ID from the web app"
	end
	local hex = "%x%x%x%x"
	if not id:match("^" .. hex .. hex .. "%-" .. hex .. "%-" .. hex .. "%-" .. hex .. "%-" .. hex .. hex .. hex .. "$") then
		return nil, 'playerId "' .. id .. '" is not a character ID. Copy the ID from the character in the web app'
	end
	return id, nil
end

----------------------------------------------------------------------------
-- Agent: one session, one NPC

local Agent = {}
Agent.__index = Agent

export type Agent = typeof(setmetatable(
	{} :: {
		sessionId: string,
		name: string,
		_token: string,
		_client: any,
		_def: AgentDefinition,
		_tools: { { [string]: any } },
		_done: { { [string]: any } },
		-- Counts every action older than the ones in _done.
		_older: { summary: { [string]: number }, lastError: string? }?,
		_subgoals: { Subgoal },
		_released: boolean,
		_waitWaiter: Waiter?,
		_turnWaiter: Waiter?,
		_busy: boolean,
		_stopped: boolean,
		_stopError: string?,
		_stopCode: TurnCode?,
		_listeners: { (Event) -> () },
	},
	Agent
))

local function newAgent(client: any, def: AgentDefinition): Agent
	local tools = { toolDescriptor("see", SEE_DESCRIPTION, {}), toolDescriptor("wait", WAIT_DESCRIPTION, {}) }
	for _, action in def.actions do
		table.insert(tools, toolDescriptor(action.name, action.description or ("Action: " .. action.name), action.params or {}))
	end
	return setmetatable({
		sessionId = HttpService:GenerateGUID(false),
		name = def.name,
		_token = HttpService:GenerateGUID(false),
		_client = client,
		_def = def,
		_tools = tools,
		_done = {},
		_older = nil,
		_subgoals = {},
		_relationships = {},
		_released = false,
		_waitWaiter = nil,
		_turnWaiter = nil,
		_busy = false,
		_stopped = false,
		_stopError = nil,
		_stopCode = nil,
		_listeners = {},
	}, Agent)
end

function Agent._view(self: Agent): any
	local view = self._def.see()
	local limit = self._client._doneLimit
	if limit <= 0 or self._def.memory then
		return view
	end
	local done = table.clone(self._done)
	if self._older then
		table.insert(done, 1, self._older)
	end
	-- A dictionary view gets a done field. Anything else is wrapped.
	if type(view) == "table" and #view == 0 then
		local copy = table.clone(view)
		copy.done = done
		return copy
	end
	return { view = view, done = done }
end

function Agent._record(self: Agent, entry: { [string]: any })
	local limit = self._client._doneLimit
	if limit <= 0 or self._def.memory or self._stopped then
		return
	end
	table.insert(self._done, entry)
	while #self._done > limit do
		local old = table.remove(self._done, 1) :: { [string]: any }
		local older = self._older or { summary = {} }
		older.summary[old.action] = (older.summary[old.action] or 0) + 1
		older.lastError = old.error or older.lastError
		self._older = older
	end
end

-- Called by the platform's wait tool. Yields until turn() releases it.
function Agent._waitForTurn(self: Agent): boolean
	if self._released then
		self._released = false
		return true
	end
	if self._stopped then
		return false
	end
	local waiter = newWaiter()
	self._waitWaiter = waiter
	local ok = await(waiter)
	self._released = false
	return ok
end

function Agent._callTool(self: Agent, name: string, args: { [string]: any }): (boolean, any)
	if name == "see" then
		return pcall(self._view, self)
	end
	if name == "wait" then
		if not self:_waitForTurn() then
			return false, "session stopped"
		end
		return pcall(self._view, self)
	end
	local action: Action? = nil
	for _, candidate in self._def.actions do
		if candidate.name == name then
			action = candidate
			break
		end
	end
	if not action then
		return false, "unknown tool: " .. name
	end
	local params = action.params or {}
	local problem = checkArgs(args, params)
	if problem then
		self:_record({ action = name, args = args, ok = false, error = problem })
		return false, problem
	end
	local positional = table.create(#params + 1)
	for i, param in params do
		positional[i] = args[param.name]
	end
	positional[#params + 1] = args
	local ok, result = pcall(action.run, table.unpack(positional, 1, #params + 1))
	if ok then
		self:_record({ action = name, args = args, ok = true })
		if result == nil then
			result = { ok = true }
		end
		return true, result
	end
	local message = errorText(result)
	self:_record({ action = name, args = args, ok = false, error = message })
	return false, message
end

function Agent._handleMcp(self: Agent, message: any)
	if type(message) ~= "table" or type(message.method) ~= "string" or message.id == nil then
		return
	end
	local id = message.id
	local method: string = message.method
	local params = type(message.params) == "table" and message.params or {}
	local function reply(result: any)
		self._client:_send({ type = "mcp", sessionId = self.sessionId, message = { jsonrpc = "2.0", id = id, result = result } })
	end
	if method == "initialize" then
		reply({
			protocolVersion = type(params.protocolVersion) == "string" and params.protocolVersion or MCP_PROTOCOL_VERSION,
			capabilities = { tools = Json.object() },
			serverInfo = { name = "agent-player:" .. self.name, version = WSI.SDK_VERSION },
		})
	elseif method == "ping" then
		reply(Json.object())
	elseif method == "tools/list" then
		reply({ tools = self._tools })
	elseif method == "tools/call" then
		local args = type(params.arguments) == "table" and params.arguments or {}
		local ok, value = self:_callTool(tostring(params.name), args)
		local payload = ok and value or { error = value }
		local encodedOk, text = pcall(Json.encode, payload)
		if not encodedOk then
			ok, text = false, Json.encode({ error = "result is not JSON-safe: " .. errorText(text) })
		end
		reply({ isError = not ok, content = { { type = "text", text = text } } })
	else
		self._client:_send({
			type = "mcp",
			sessionId = self.sessionId,
			message = { jsonrpc = "2.0", id = id, error = { code = -32601, message = "method not found: " .. method } },
		})
	end
end

local function trim(value: any): string
	return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function Agent._applySubgoal(self: Agent, action: string?, args: { [string]: any }?)
	if not args then
		return
	end
	if action == "add_subgoal" and args.id then
		table.insert(self._subgoals, { id = tostring(args.id), objective = trim(args.objective), progress = {} })
		return
	end
	for i, subgoal in self._subgoals do
		if subgoal.id == tostring(args.id) then
			if action == "complete_subgoal" then
				table.remove(self._subgoals, i)
			elseif action == "update_subgoal" then
				table.insert(subgoal.progress, trim(args.progress))
				if #subgoal.progress > MAX_SUBGOAL_NOTES then
					table.remove(subgoal.progress, 1)
				end
			end
			return
		end
	end
end

function Agent._emit(self: Agent, event: Event)
	for _, listener in table.clone(self._listeners) do
		task.spawn(listener, event)
	end
	self._client:_emit(event)
end

function Agent._completeTurn(self: Agent, report: { [string]: any })
	local waiter = self._turnWaiter
	self._turnWaiter = nil
	settle(waiter, true, report)
end

--- Grant one turn and yield until the platform has played it.
--- Returns a TurnResult. A failed turn returns ok = false with error set; it does not throw.
function Agent.turn(self: Agent, timeout: number?): TurnResult
	if self._stopped then
		return { ok = false, error = self._stopError or "session stopped", code = self._stopCode or "STOPPED", attempts = 0 }
	end
	if self._busy then
		return { ok = false, error = "a turn is already in progress for this agent", code = "BUSY", attempts = 0 }
	end
	self._busy = true
	local waiter = newWaiter()
	self._turnWaiter = waiter
	self._released = true
	local release = self._waitWaiter
	self._waitWaiter = nil
	settle(release, true, nil)
	local ok, report = await(waiter, timeout or self._client._turnTimeout, "turn timed out")
	self._busy = false
	if self._turnWaiter == waiter then
		self._turnWaiter = nil
	end
	if not ok then
		return { ok = false, error = tostring(report), code = "TURN_TIMEOUT", attempts = 0 }
	end
	local code = nil
	if report.ok ~= true then
		code = report.code or (if report.connectionLost then "CONNECTION_LOST" else "TURN_FAILED")
	end
	return {
		ok = report.ok == true,
		code = code,
		action = report.action,
		args = report.args,
		result = report.result,
		error = report.error,
		attempts = report.attempts or 0,
		attemptDetails = report.attemptDetails,
		usage = report.usage,
		steps = report.steps,
	}
end

--- Stop waiting for the turn being played. Its turn() returns at once with code
--- "CANCELLED" and the reason. The platform may still finish that turn.
--- Returns false when no turn is being played.
function Agent.cancelTurn(self: Agent, reason: string?): boolean
	if not self._turnWaiter then
		return false
	end
	self:_completeTurn({ ok = false, error = reason or "turn cancelled", code = "CANCELLED" })
	return true
end

--- Tell the character about something that happened, without starting a turn.
--- It is kept in the character's memory and shown on its next turns.
--- about names who it concerns. Needs memory = true on the definition.
function Agent.observe(self: Agent, text: string, about: string?)
	if self._stopped or not self._def.memory or text == "" then
		return
	end
	pcall(self._client._send, self._client, { type = "observe", sessionId = self.sessionId, text = text, about = about })
end

--- How the character feels about each person it knows, by lower-case name.
--- affinity runs from -100 to 100. 0 is a stranger.
function Agent.relationships(self: Agent): { [string]: Relationship }
	local copy = {}
	for name, relationship in self._relationships do
		copy[name] = table.clone(relationship)
	end
	return copy
end

function Agent._setRelationship(self: Agent, relationship: Relationship)
	if type(relationship) == "table" and type(relationship.about) == "string" then
		self._relationships[string.lower(relationship.about)] = relationship
	end
end

--- Ask for a turn without yielding. Returns false if a turn is already running.
--- The optional callback receives the TurnResult.
function Agent.requestTurn(self: Agent, callback: ((TurnResult) -> ())?): boolean
	if self._busy or self._stopped then
		return false
	end
	task.spawn(function()
		local result = self:turn()
		if callback then
			callback(result)
		end
	end)
	return true
end

--- True while a turn is being played.
function Agent.isBusy(self: Agent): boolean
	return self._busy
end

--- A copy of the subgoals the model is working on. progress holds the newest notes, oldest first.
function Agent.subgoals(self: Agent): { Subgoal }
	local copy = {}
	if not self._stopped then
		for _, subgoal in self._subgoals do
			table.insert(copy, { id = subgoal.id, objective = subgoal.objective, progress = table.clone(subgoal.progress) })
		end
	end
	return copy
end

--- Listen for action, retry, subgoal, turnFailed, memory, relationship and sessionEnded events. Returns a function that unsubscribes.
function Agent.on(self: Agent, listener: (Event) -> ()): () -> ()
	table.insert(self._listeners, listener)
	return function()
		local index = table.find(self._listeners, listener)
		if index then
			table.remove(self._listeners, index)
		end
	end
end

--- End the session. Yields until the platform confirms it with session_stopped.
--- Returns true, or false and an error. Safe to call twice.
function Agent.stop(self: Agent): (boolean, string?)
	if self._stopped then
		return true, nil
	end
	self:_end("session stopped", "STOPPED")
	return self._client:_stopSession(self)
end

-- Mark the session ended, release anything waiting on it, and drop its history.
function Agent._end(self: Agent, reason: string, code: TurnCode)
	self._stopped = true
	self._stopError = reason
	self._stopCode = code
	self._done = {}
	self._older = nil
	settle(self._waitWaiter, false, reason)
	self._waitWaiter = nil
	self:_completeTurn({ ok = false, error = reason, code = code })
end

----------------------------------------------------------------------------
-- Client: one connection, many agents

local Client = {}
Client.__index = Client

export type Client = typeof(setmetatable(
	{} :: {
		accountName: string?,
		_url: string,
		_key: string,
		_clientId: string,
		_instructions: string,
		_doneLimit: number,
		_turnTimeout: number,
		_listeners: { (Event) -> () },
		_inline: any,
		_debug: boolean,
		_socket: any,
		_open: boolean,
		_closed: boolean,
		_closing: boolean,
		_interrupted: boolean,
		_reconnecting: boolean,
		_reconnectAttempt: number,
		_helloWaiter: Waiter?,
		_connectWaiters: { Waiter },
		_connecting: boolean,
		_sessions: { [string]: Agent },
		_replyWaiters: { [string]: Waiter },
		_outbox: { any },
		_pendingPong: string?,
		_heartbeat: thread?,
		_lastErrorCode: string?,
	},
	Client
))

--- Create a client. Nothing connects until the first start().
function WSI.new(options: ClientOptions): Client
	assert(RunService:IsServer(), "WSI runs on the server only. Require it from a Script, not a LocalScript.")
	assert(type(options) == "table", "WSI.new: options are required")
	assert(
		options.inline or (type(options.platformKey) == "string" and options.platformKey ~= ""),
		"WSI.new: platformKey is required"
	)
	local self = setmetatable({
		accountName = nil,
		_url = options.platformUrl or WSI.DEFAULT_URL,
		_key = options.platformKey,
		_clientId = HttpService:GenerateGUID(false),
		_instructions = options.instructions or WSI.DEFAULT_INSTRUCTIONS,
		_doneLimit = options.doneLimit or DEFAULT_DONE_LIMIT,
		_turnTimeout = options.turnTimeout or DEFAULT_TURN_TIMEOUT,
		_listeners = { options.onEvent },
		_inline = options.inline,
		_debug = options.debug == true,
		_socket = nil,
		_open = false,
		_closed = false,
		_closing = false,
		_interrupted = false,
		_reconnecting = false,
		_reconnectAttempt = 0,
		_helloWaiter = nil,
		_connectWaiters = {},
		_connecting = false,
		_sessions = {},
		_replyWaiters = {},
		_outbox = {},
		_pendingPong = nil,
		_heartbeat = nil,
		_lastErrorCode = nil,
	}, Client)
	game:BindToClose(function()
		self:close()
	end)
	return self
end

function Client._log(self: Client, ...: any)
	if self._debug then
		print("[WSI]", ...)
	end
end

function Client._emit(self: Client, event: Event)
	for _, listener in table.clone(self._listeners) do
		task.spawn(listener, event)
	end
end

function Client._send(self: Client, envelope: { [string]: any })
	if self._open and self._socket then
		self._socket:Send(Json.encode(envelope))
		return
	end
	if envelope.type == "mcp" or envelope.type == "ping" then
		table.insert(self._outbox, envelope)
		return
	end
	error("not connected to the platform", 0)
end

function Client._flushOutbox(self: Client)
	local pending = self._outbox
	self._outbox = {}
	for _, envelope in pending do
		self._socket:Send(Json.encode(envelope))
	end
end

-- Fail replies that start(), stop() and resuming are waiting for. An empty kind is all of them.
function Client._failReplies(self: Client, message: string, kind: string?)
	for key, waiter in table.clone(self._replyWaiters) do
		if not kind or key:sub(-#kind - 1) == ":" .. kind then
			self._replyWaiters[key] = nil
			settle(waiter, false, message)
		end
	end
end

-- The platform ended a session this client still holds.
function Client._endSession(self: Client, agent: Agent, reason: any)
	if self._sessions[agent.sessionId] ~= agent then
		return
	end
	self._sessions[agent.sessionId] = nil
	local text = if type(reason) == "string" then reason else ""
	local message = "The platform ended this session" .. (if text == "" then "" else ": " .. text)
	warn("[WSI] " .. agent.name .. ": " .. message)
	agent:_end(message, "SESSION_ENDED")
	agent:_emit({ type = "sessionEnded", sessionId = agent.sessionId, error = text })
	-- The name this event had before 0.6.0.
	agent:_emit({ type = "sessionLost", sessionId = agent.sessionId, error = message })
end

-- Reconnecting stopped for good, so no session on this connection can go on.
function Client._loseConnection(self: Client, reason: string)
	self._closed = true
	self:_failReplies(reason)
	local sessions = self._sessions
	self._sessions = {}
	for _, agent in sessions do
		agent:_end("Connection to the platform was lost: " .. reason, "CONNECTION_LOST")
	end
	self:_emit({ type = "connectionLost", error = reason })
end

-- Close a socket and stop listening to it.
function Client._dropSocket(self: Client)
	local socket = self._socket
	self._socket = nil
	self._open = false
	self._heartbeat = nil
	self._pendingPong = nil
	if socket then
		pcall(function()
			socket:Close()
		end)
	end
end

-- Open a socket and send hello. Yields until hello_ok or failure.
-- A hello_err code (AUTH, PROTOCOL) is kept in _lastErrorCode.
function Client._openSocket(self: Client): (boolean, string?)
	self._lastErrorCode = nil
	local created, socket = pcall(function()
		return HttpService:CreateWebStreamClient(Enum.WebStreamClientType.WebSocket, { Url = self._url })
	end)
	if not created then
		return false, "could not open a WebSocket: " .. errorText(socket) .. " (is Allow HTTP Requests on?)"
	end
	self._socket = socket
	local waiter = newWaiter()
	self._helloWaiter = waiter
	local helloDone = false

	socket.Opened:Connect(function()
		self:_log("socket open, sending hello")
		socket:Send(Json.encode({
			type = "hello",
			platformKey = self._key,
			clientId = self._clientId,
			protocolVersion = WSI.PROTOCOL_VERSION,
			sdkVersion = "luau-" .. WSI.SDK_VERSION,
		}))
	end)

	socket.MessageReceived:Connect(function(text: string)
		-- A replaced socket has nothing more to say.
		if self._socket ~= socket then
			return
		end
		local ok, envelope = pcall(Json.decode, text)
		if not ok or type(envelope) ~= "table" then
			self:_log("ignored a message that is not JSON")
			return
		end
		if not helloDone and (envelope.type == "hello_ok" or envelope.type == "hello_err") then
			helloDone = true
			if envelope.type == "hello_err" then
				self._lastErrorCode = if type(envelope.code) == "string" then envelope.code else nil
				if envelope.code == "AUTH" or envelope.code == "PROTOCOL" then
					self._closed = true
				end
				settle(waiter, false, tostring(envelope.message))
				pcall(function()
					socket:Close()
				end)
				return
			end
			self.accountName = envelope.accountName
			self._open = true
			settle(waiter, true, nil)
			return
		end
		self:_handle(envelope)
	end)

	socket.Error:Connect(function(code: number, message: string)
		self:_log("socket error", code, message)
		if not helloDone then
			helloDone = true
			settle(waiter, false, "platform connection failed: " .. tostring(message))
		end
	end)

	socket.Closed:Connect(function()
		if self._socket ~= socket then
			return
		end
		local wasOpen = self._open
		self._open = false
		self._socket = nil
		self._pendingPong = nil
		if not helloDone then
			helloDone = true
			settle(waiter, false, "platform closed the connection before hello")
		end
		if wasOpen then
			self:_log("socket closed")
			self:_onDisconnect()
		end
	end)

	local ok, err = await(waiter, SESSION_REPLY_TIMEOUT, "platform did not answer hello")
	self._helloWaiter = nil
	if not ok then
		if self._socket == socket then
			self._socket = nil
		end
		pcall(function()
			socket:Close()
		end)
		return false, err
	end
	self:_log("connected as", self.accountName)
	self:_startHeartbeat()
	self:_flushOutbox()
	return true, nil
end

--- Connect and log in. start() calls this for you.
--- Returns ok, error and code. code is the platform's reason for refusing the
--- login: "AUTH" for a bad or revoked key, "PROTOCOL" for an unsupported
--- version. It is nil for network failures.
function Client.connect(self: Client): (boolean, string?, string?)
	if self._closed then
		return false, "client is closed", self._lastErrorCode
	end
	if self._open or self._inline then
		return true, nil, nil
	end
	if self._connecting then
		local waiter = newWaiter()
		table.insert(self._connectWaiters, waiter)
		local ok, err = await(waiter)
		return ok, err, if ok then nil else self._lastErrorCode
	end
	self._connecting = true
	local ok, err = self:_openSocket()
	self._connecting = false
	if ok then
		self._reconnectAttempt = 0
	end
	local waiters = self._connectWaiters
	self._connectWaiters = {}
	for _, waiter in waiters do
		settle(waiter, ok, err)
	end
	return ok, err, if ok then nil else self._lastErrorCode
end

function Client._startHeartbeat(self: Client)
	local thread
	thread = task.spawn(function()
		while self._heartbeat == thread do
			task.wait(HEARTBEAT_SECONDS)
			if self._heartbeat ~= thread or not self._open then
				return
			end
			local id = HttpService:GenerateGUID(false)
			self._pendingPong = id
			pcall(self._send, self, { type = "ping", id = id })
			task.delay(PONG_TIMEOUT_SECONDS, function()
				if self._pendingPong == id and self._socket then
					self:_log("heartbeat timed out")
					pcall(function()
						self._socket:Close()
					end)
				end
			end)
		end
	end)
	self._heartbeat = thread
end

function Client._onDisconnect(self: Client)
	self._heartbeat = nil
	-- A resume that is waiting ends with its socket. The next attempt asks again.
	self:_failReplies("platform connection closed", "resume")
	self:_emit({ type = "disconnected" })
	self:_scheduleReconnect()
end

function Client._scheduleReconnect(self: Client)
	if self._closed or self._reconnecting then
		return
	end
	if self._reconnectAttempt >= MAX_RECONNECT_ATTEMPTS then
		self:_loseConnection("Could not reconnect to the platform")
		return
	end
	local delay = math.min(RESUME_GRACE_SECONDS, 0.25 * 2 ^ self._reconnectAttempt)
	self._reconnectAttempt += 1
	self._reconnecting = true
	warn(string.format("[WSI] platform connection dropped; retrying in %.2fs", delay))
	task.delay(delay, function()
		if self._closed then
			self._reconnecting = false
			return
		end
		local ok, err = self:_openSocket()
		self._reconnecting = false
		if self._interrupted then
			return
		end
		if not ok then
			self:_log("reconnect failed:", err)
			if self._lastErrorCode == "AUTH" or self._lastErrorCode == "PROTOCOL" then
				self:_loseConnection(err or "platform rejected the connection")
			else
				self:_scheduleReconnect()
			end
			return
		end
		self._reconnectAttempt = 0
		if self:_resumeSessions() then
			self:_emit({ type = "reconnected" })
		end
	end)
end

-- Ask the platform to resume every session. Returns false when this socket did not
-- last. Another attempt is then scheduled.
function Client._resumeSessions(self: Client): boolean
	local socket = self._socket
	local agents = {}
	for _, agent in self._sessions do
		table.insert(agents, agent)
	end
	for _, agent in agents do
		if self._sessions[agent.sessionId] ~= agent then
			continue
		end
		local resumed, problem = self:_request(agent.sessionId, "resume", {
			type = "resume_session",
			sessionId = agent.sessionId,
			sessionToken = agent._token,
		})
		if not resumed and type(problem) == "table" then
			-- The platform refused, so it no longer has this session. The others can still resume.
			self:_endSession(agent, problem.refused)
		elseif not resumed then
			self:_log("resume failed:", problem)
			if socket and self._socket == socket and not self._closed then
				self:_dropSocket()
				self:_scheduleReconnect()
			end
			return false
		end
	end
	return self._socket == socket and socket ~= nil
end

-- Send a session message and yield until the matching reply.
function Client._request(self: Client, sessionId: string, kind: string, envelope: { [string]: any }): (boolean, any)
	local key = sessionId .. ":" .. kind
	local waiter = newWaiter()
	self._replyWaiters[key] = waiter
	local sent, err = pcall(self._send, self, envelope)
	if not sent then
		self._replyWaiters[key] = nil
		return false, err
	end
	local ok, value = await(waiter, SESSION_REPLY_TIMEOUT, "timed out waiting for session " .. kind)
	if self._replyWaiters[key] == waiter then
		self._replyWaiters[key] = nil
	end
	return ok, value
end

function Client._reply(self: Client, sessionId: string?, kind: string, ok: boolean, value: any)
	if not sessionId then
		return
	end
	local key = sessionId .. ":" .. kind
	local waiter = self._replyWaiters[key]
	self._replyWaiters[key] = nil
	settle(waiter, ok, value)
end

function Client._handle(self: Client, envelope: { [string]: any })
	local kind = envelope.type
	local agent = envelope.sessionId and self._sessions[envelope.sessionId]
	if kind == "mcp" then
		if agent then
			task.spawn(agent._handleMcp, agent, envelope.message)
		end
	elseif kind == "turn_result" then
		if agent then
			if self._debug then
				self:_log(agent.name, "turn", envelope.ok and "ok" or "failed", envelope.action or envelope.error)
			end
			agent:_completeTurn(envelope)
		end
	elseif kind == "session_event" then
		if agent then
			if envelope.event == "subgoal" and not envelope.error then
				agent:_applySubgoal(envelope.action, envelope.args)
			elseif envelope.event == "relationship" and not envelope.error and type(envelope.args) == "table" then
				agent:_setRelationship({
					about = envelope.args.about,
					affinity = envelope.args.affinity,
					label = envelope.args.label,
					note = envelope.args.because,
				})
			end
			local event: { [string]: any } = {
				type = envelope.event,
				sessionId = envelope.sessionId,
				action = envelope.action,
				args = envelope.args,
				error = envelope.error,
			}
			local fields = EVENT_FIELDS[envelope.event]
			if fields and type(envelope.args) == "table" then
				for _, field in fields do
					event[field] = envelope.args[field]
				end
			end
			agent:_emit(event)
		end
	elseif kind == "pong" then
		if self._pendingPong == envelope.id then
			self._pendingPong = nil
		end
	elseif kind == "ping" then
		pcall(self._send, self, { type = "pong", id = envelope.id })
	elseif kind == "session_started" then
		if agent and type(envelope.relationships) == "table" then
			for _, relationship in envelope.relationships do
				agent:_setRelationship(relationship)
			end
		end
		self:_reply(envelope.sessionId, "start", true, nil)
	elseif kind == "session_stopped" then
		self:_reply(envelope.sessionId, "stop", true, nil)
		-- stop() lets go of its session first, so a stop for one still held was not asked for.
		if agent then
			self:_reply(envelope.sessionId, "start", false, envelope.error or "the platform ended this session")
			self:_endSession(agent, envelope.error)
		end
	elseif kind == "session_resumed" then
		self:_reply(envelope.sessionId, "resume", true, nil)
	elseif kind == "resume_err" then
		self:_reply(envelope.sessionId, "resume", false, { refused = envelope.message })
	elseif kind == "error" then
		warn("[WSI] platform error: " .. tostring(envelope.message))
		if envelope.sessionId then
			self:_reply(envelope.sessionId, "start", false, envelope.message)
		end
	end
end

--- Start an agent session. Yields until the platform accepts it.
--- Returns the Agent, or nil, an error message and the login code from connect().
function Client.start(self: Client, def: AgentDefinition): (Agent?, string?, string?)
	validateDefinition(def)
	local playerId, idProblem = readPlayerId(def.playerId)
	if idProblem and not (self._inline and def.playerId == nil) then
		return nil, idProblem
	end
	local connected, connectErr, code = self:connect()
	if not connected then
		return nil, connectErr, code
	end
	local agent = newAgent(self, def)
	self._sessions[agent.sessionId] = agent
	local instructions = self._instructions
	if def.ownInstructions then
		instructions = def.instructions or ""
	elseif def.instructions and def.instructions ~= "" then
		instructions ..= "\n\n" .. def.instructions
	end
	if self._inline then
		self:_startInline(agent, instructions)
		return agent, nil
	end
	local ok, err = self:_request(agent.sessionId, "start", {
		type = "start_session",
		sessionId = agent.sessionId,
		sessionToken = agent._token,
		name = def.name,
		playerId = playerId,
		tools = agent._tools,
		instructions = instructions,
		goal = def.goal,
		memory = def.memory == true or nil,
		maxActions = def.maxActions,
		subgoals = if def.subgoals == false then false else nil,
	})
	if not ok then
		self._sessions[agent.sessionId] = nil
		agent._stopped = true
		return nil, tostring(err)
	end
	self:_log("started", def.name, agent.sessionId)
	return agent, nil
end

-- Play this session with the offline platform instead of the socket.
function Client._startInline(self: Client, agent: Agent, instructions: string)
	local def = agent._def
	-- What crosses the wire online is JSON, so it is here too.
	local function wire(value: any): any
		if value == nil then
			return nil
		end
		return Json.decode(Json.encode({ value = value })).value
	end
	task.spawn(function()
		self._inline:_run({
			json = Json,
			errorText = errorText,
			tools = agent._tools,
			instructions = instructions,
			goal = def.goal,
			maxActions = def.maxActions or 1,
			subgoals = def.subgoals ~= false,
			callTool = function(name: string, args: { [string]: any }): (boolean, any)
				local ok, value = agent:_callTool(name, args)
				if not ok then
					return false, value
				end
				local encoded, result = pcall(wire, value)
				if not encoded then
					return false, "result is not JSON-safe: " .. errorText(result)
				end
				return true, result
			end,
			emit = function(event: { [string]: any })
				event.type = "session_event"
				event.sessionId = agent.sessionId
				self:_handle(event)
			end,
			finish = function(report: { [string]: any })
				agent:_completeTurn(report)
			end,
			stopped = function(): boolean
				return agent._stopped
			end,
		})
	end)
end

function Client._stopSession(self: Client, agent: Agent): (boolean, string?)
	if self._sessions[agent.sessionId] ~= agent then
		return true, nil
	end
	self._sessions[agent.sessionId] = nil
	if self._inline then
		return true, nil
	end
	if not self._open then
		return false, "not connected to the platform"
	end
	local ok, err = self:_request(agent.sessionId, "stop", { type = "stop_session", sessionId = agent.sessionId })
	return ok, if ok then nil else tostring(err)
end

--- Listen for events from every agent, plus disconnected, reconnected and connectionLost.
--- Returns a function that unsubscribes.
function Client.on(self: Client, listener: (Event) -> ()): () -> ()
	table.insert(self._listeners, listener)
	return function()
		local index = table.find(self._listeners, listener)
		if index then
			table.remove(self._listeners, index)
		end
	end
end

--- Close the connection for good, without waiting for anything. A start() or
--- connect() that is waiting returns an error at once. Sessions stay until close(),
--- and a turn that is waiting keeps waiting. No event is sent.
function Client.interrupt(self: Client)
	if self._inline or self._interrupted then
		return
	end
	self._interrupted = true
	self._closed = true
	self:_dropSocket()
	settle(self._helloWaiter, false, "platform connection closed")
	self:_failReplies("platform connection closed")
end

--- Stop every agent and close the connection.
function Client.close(self: Client)
	if self._closing then
		return
	end
	self._closing = true
	for _, agent in table.clone(self._sessions) do
		agent:stop()
	end
	self._closed = true
	self:_dropSocket()
	settle(self._helloWaiter, false, "client closed")
	self:_failReplies("client closed")
end

WSI.World = require(script.World)
WSI.RobloxBody = require(script.RobloxBody)

return WSI
