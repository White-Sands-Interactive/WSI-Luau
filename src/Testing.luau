--!nonstrict
-- An offline platform for tests. It plays turns from a script, or with your own
-- model, in place of the White Sands platform. No key, no socket, no cost.
--
--   local client = WSI.new({ inline = WSI.Testing.platform({
--       WSI.Testing.call("move", { dx = 1 }),
--       { WSI.Testing.call("say", { text = "Hi" }), WSI.Testing.call("wave") }, -- one turn, needs maxActions = 2
--   }) })
--
-- The limits and texts match the hosted loop, so a script behaves the same there.

local Testing = {}

local MAX_ACTIVE = 8
local MAX_CHARACTERS = 240
local MAX_NOTES = 5
local MAX_CALLS_PER_TURN = 4

local SUBGOAL_INSTRUCTIONS =
	"Subgoals last until you complete them, and only while this session is alive. The session goal stays for the whole session. Call add_subgoal to add one, update_subgoal to record progress, and complete_subgoal to retire it. Those calls are not a game move. After them, call exactly one game action."

export type Call = { name: string, args: { [string]: any } }

export type Request = {
	instructions: string,
	tools: { { [string]: any } },
	messages: { { role: string, content: string, name: string?, isError: boolean? } },
}

-- Returns one call or a list of calls. Raising an error fails the turn, not the session.
export type Model = (Request) -> any

--- One tool call for a script or a model.
function Testing.call(name: string, args: { [string]: any }?): Call
	return { name = name, args = args or {} }
end

local function isSubgoalTool(name: string): boolean
	return name == "add_subgoal" or name == "update_subgoal" or name == "complete_subgoal"
end

local function isStateTool(name: string): boolean
	return name == "wait" or name == "see"
end

local function trim(text: string): string
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Models sometimes send an id as a number.
local function argText(args: { [string]: any }, name: string): string
	local value = args[name]
	if type(value) == "string" then
		return trim(value)
	end
	if type(value) == "number" and value >= 0 and value % 1 == 0 then
		return string.format("%d", value)
	end
	return ""
end

local function characters(text: string): number
	return utf8.len(text) or #text
end

----------------------------------------------------------------------------
-- One session's active subgoals

local Board = {}
Board.__index = Board

local function newBoard()
	return setmetatable({ items = {}, nextId = 0, calls = 0 }, Board)
end

function Board.isOpen(self): boolean
	return self.calls < MAX_CALLS_PER_TURN
end

function Board.listText(self): string
	if #self.items == 0 then
		return "Active subgoals: none."
	end
	local lines = { "Active subgoals:" }
	for _, item in self.items do
		table.insert(lines, item.id .. ". " .. item.objective)
		table.insert(lines, "   progress: " .. (if #item.notes == 0 then "none" else table.concat(item.notes, "; ")))
	end
	return table.concat(lines, "\n")
end

-- The active ids are listed, so a model can only pick a real one.
function Board.tools(self): { any }
	local id: { [string]: any } = { type = "string" }
	if #self.items > 0 then
		id.enum = {}
		for _, item in self.items do
			table.insert(id.enum, item.id)
		end
	end
	local function tool(name: string, description: string, properties: { [string]: any }, required: { string })
		return {
			name = name,
			description = description,
			inputSchema = { type = "object", properties = properties, required = required, additionalProperties = false },
		}
	end
	return {
		tool("add_subgoal", "Add a subgoal for this session. It stays until you complete it. This is not a game move.", {
			objective = { type = "string", description = "What this subgoal is, in one sentence." },
		}, { "objective" }),
		tool("update_subgoal", "Record progress on an active subgoal. This is not a game move.", {
			id = id,
			progress = { type = "string", description = "What has happened toward this subgoal." },
		}, { "id", "progress" }),
		tool("complete_subgoal", "Complete an active subgoal and drop it. This is not a game move.", { id = id }, { "id" }),
	}
end

-- Run one subgoal call. A refused call still counts toward the cap.
-- Returns the text for the model, the subgoal's id, and an error when it was refused.
function Board.apply(self, name: string, args: { [string]: any }): (string, string?, string?)
	local function refuse(message: string, id: string?): (string, string?, string?)
		return message, id, message
	end
	self.calls += 1
	if name == "add_subgoal" then
		local objective = argText(args, "objective")
		if objective == "" then
			return refuse("objective is required")
		elseif characters(objective) > MAX_CHARACTERS then
			return refuse("objective must be " .. MAX_CHARACTERS .. " characters or less")
		elseif #self.items >= MAX_ACTIVE then
			return refuse(MAX_ACTIVE .. " active subgoals is the maximum. Complete one before adding another.")
		end
		self.nextId += 1
		local id = tostring(self.nextId)
		table.insert(self.items, { id = id, objective = objective, notes = {} })
		return "Added subgoal " .. id .. ": " .. objective .. ".", id, nil
	end

	local id = argText(args, "id")
	if id == "" then
		return refuse("id is required")
	end
	local index, item
	for i, candidate in self.items do
		if candidate.id == id then
			index, item = i, candidate
		end
	end
	if name == "update_subgoal" then
		local progress = argText(args, "progress")
		if progress == "" then
			return refuse("progress is required")
		elseif characters(progress) > MAX_CHARACTERS then
			return refuse("progress must be " .. MAX_CHARACTERS .. " characters or less")
		elseif not item then
			return refuse("no active subgoal with id " .. id, id)
		end
		table.insert(item.notes, progress)
		if #item.notes > MAX_NOTES then
			table.remove(item.notes, 1)
		end
		return "Updated subgoal " .. id .. ".", id, nil
	end
	if not item then
		return refuse("no active subgoal with id " .. id, id)
	end
	table.remove(self.items, index)
	return "Completed subgoal " .. id .. " (" .. item.objective .. "). It is no longer active.", id, nil
end

----------------------------------------------------------------------------
-- The loop for one session. `session` is what the client passes in:
--   json, tools, instructions, goal, maxActions, subgoals,
--   callTool(name, args) -> ok, value,  emit(event),  finish(report),  stopped() -> boolean

local Platform = {}
Platform.__index = Platform

--- Plays turns from a script, in order, shared by every session. An entry is one
--- call, or a list of calls played in one turn. Pass a function to choose calls in code.
function Testing.platform(scriptOrModel: { any } | Model)
	local model = scriptOrModel
	if type(scriptOrModel) == "table" then
		local index = 0
		model = function()
			index += 1
			return scriptOrModel[index] or Testing.call("wait")
		end
	end
	assert(type(model) == "function", "Testing.platform: pass a list of calls or a function")
	return setmetatable({ _model = model }, Platform)
end

function Platform._decide(self, session, board, messages, usage): (boolean, any)
	local parts = { session.instructions }
	if session.goal and session.goal ~= "" then
		table.insert(parts, "Your goal: " .. session.goal)
	end
	if session.subgoals then
		table.insert(parts, SUBGOAL_INSTRUCTIONS)
	end
	if session.maxActions > 1 then
		table.insert(
			parts,
			"You may call up to "
				.. session.maxActions
				.. " action tools in one reply. They run in the order you call them, so you can speak and then act."
		)
	end
	local tools = {}
	for _, tool in session.tools do
		if not isStateTool(tool.name) and not (session.subgoals and isSubgoalTool(tool.name)) then
			table.insert(tools, tool)
		end
	end
	if session.subgoals and board:isOpen() then
		table.move(board:tools(), 1, 3, #tools + 1, tools)
	end
	local ok, answer = pcall(self._model, {
		instructions = table.concat(parts, "\n\n"),
		tools = tools,
		messages = table.clone(messages),
	})
	if not ok then
		return false, "model request failed: " .. session.errorText(answer)
	end
	usage.promptTokens += 1
	usage.completionTokens += 1
	local calls = {}
	for _, call in if type(answer) == "table" and answer.name == nil then answer else { answer } do
		table.insert(calls, { name = call.name, args = call.args or {} })
	end
	return true, if #calls > 0 then calls else { Testing.call("wait") }
end

-- One turn: subgoal calls are free, and the first action gets one retry.
function Platform._playTurn(self, session, board, view: string): { [string]: any }
	local usage = { promptTokens = 0, completionTokens = 0 }
	local attempts = {}
	board.calls = 0

	local function failed(message: string): { [string]: any }
		return { ok = false, error = message, attempts = #attempts, attemptDetails = attempts, usage = usage }
	end
	local function called(call: Call): string
		return "Called " .. call.name .. "(" .. session.json.encode(session.json.object(table.clone(call.args))) .. ")"
	end
	local function isMove(name: string): boolean
		return not isStateTool(name) and not (session.subgoals and isSubgoalTool(name))
	end
	local function play(call: Call): (string?, any)
		if isStateTool(call.name) then
			return call.name .. " is not an action", nil
		elseif not isMove(call.name) then
			return "subgoal tools are closed for this turn", nil
		end
		session.emit({ event = "action", action = call.name, args = call.args })
		local ok, value = session.callTool(call.name, call.args)
		if ok then
			return nil, value
		end
		return tostring(value), nil
	end

	local prompt = if session.subgoals
		then table.concat({
			"It is your turn. Current view:",
			view,
			"",
			board:listText(),
			"",
			"You may call add_subgoal, update_subgoal, or complete_subgoal. Those are not a move.",
			"Otherwise call exactly one action tool.",
		}, "\n")
		else "It is your turn. Current view:\n" .. view .. "\nCall exactly one action tool."
	local messages: { any } = { { role = "user", content = prompt } }

	while true do
		local ok, calls = self:_decide(session, board, messages, usage)
		if not ok then
			return failed(calls)
		end
		local moves = {}
		for _, call in calls do
			if session.subgoals and isSubgoalTool(call.name) and board:isOpen() then
				local text, id, problem = board:apply(call.name, call.args)
				local args = table.clone(call.args)
				args.id = id or args.id
				session.emit({ event = "subgoal", action = call.name, args = args, error = problem })
				table.insert(messages, { role = "assistant", content = called(call) })
				table.insert(messages, {
					role = "tool",
					name = call.name,
					content = text .. "\n\n" .. board:listText(),
					isError = problem ~= nil,
				})
				if not board:isOpen() then
					table.insert(messages, {
						role = "user",
						content = "Subgoal tools are closed for this turn. Call exactly one game action. Do not call wait or see.",
					})
				end
			else
				table.insert(moves, call)
			end
		end
		local first = moves[1]
		if not first then
			continue
		end

		local problem, result = play(first)
		if not problem then
			local steps = { { action = first.name, args = first.args, result = result } }
			-- A later action that fails ends the turn. The ones before it stand.
			for i = 2, math.min(#moves, session.maxActions) do
				local stepProblem, stepResult = play(moves[i])
				table.insert(steps, { action = moves[i].name, args = moves[i].args, result = stepResult, error = stepProblem })
				if stepProblem then
					break
				end
			end
			return {
				ok = true,
				action = first.name,
				args = first.args,
				result = result,
				attempts = #attempts + 1,
				usage = usage,
				steps = if #steps > 1 then steps else nil,
			}
		end

		if #attempts > 0 and not isMove(first.name) then
			local message = "Retry returned " .. first.name .. " instead of an action (after: " .. attempts[1].error .. ")"
			session.emit({ event = "turnFailed", error = message })
			return failed(message)
		end
		table.insert(attempts, { action = first.name, args = first.args, error = problem })
		if #attempts > 1 then
			session.emit({ event = "turnFailed", action = first.name, args = first.args, error = problem })
			return failed(problem :: string)
		end
		session.emit({ event = "retry", action = first.name, args = first.args, error = problem })
		table.insert(messages, { role = "assistant", content = called(first) })
		table.insert(messages, { role = "tool", name = first.name, content = problem, isError = true })
		table.insert(messages, {
			role = "user",
			content = table.concat({
				"Action " .. first.name .. " failed: " .. tostring(problem),
				"Retry once with a different legal action (or different arguments).",
				"Do not repeat the same failing call. Do not call wait or see.",
				"Current view was:\n" .. view,
			}, "\n"),
		})
	end
end

-- Runs until the session stops. The client spawns it.
function Platform._run(self, session)
	local board = newBoard()
	while not session.stopped() do
		local ok, view = session.callTool("wait", {})
		if session.stopped() then
			return
		end
		if ok then
			session.finish(self:_playTurn(session, board, session.json.encode(view)))
		else
			session.finish({ ok = false, error = tostring(view), attempts = 0 })
		end
	end
end

return Testing
