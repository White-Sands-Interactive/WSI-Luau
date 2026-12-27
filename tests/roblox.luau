--!nonstrict
-- Loads the SDK under Lune with a stand-in for the Roblox APIs it uses, and a
-- fake platform in place of the socket. Test scaffolding only.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local serde = require("@lune/serde")
local task = require("@lune/task")

local Roblox = {}

-- The platform every client in this process talks to. Tests change these fields.
local Platform = {}
Platform.__index = Platform

function Roblox.newPlatform()
	return setmetatable({
		urls = {},
		sockets = {},
		received = {},
		helloError = nil, -- { code, message }
		startError = nil, -- message
		dropResumes = 0, -- close this many sockets when they ask to resume
		ignoreResumes = 0, -- leave this many resumes unanswered
		refuseResumes = false,
	}, Platform)
end

function Platform.send(self, envelope)
	self.sockets[#self.sockets]:_receive(envelope)
end

function Platform.drop(self)
	self.sockets[#self.sockets]:Close()
end

function Platform._answer(self, socket, envelope)
	local kind = envelope.type
	local function reply(answer)
		answer.sessionId = envelope.sessionId
		socket:_receive(answer)
	end
	if kind == "hello" then
		if self.helloError then
			reply({ type = "hello_err", code = self.helloError.code, message = self.helloError.message })
		else
			reply({ type = "hello_ok", accountName = "fake", protocolVersion = 1 })
		end
	elseif kind == "start_session" then
		if self.startError then
			reply({ type = "error", message = self.startError })
		else
			reply({ type = "session_started" })
		end
	elseif kind == "resume_session" then
		if self.dropResumes > 0 then
			self.dropResumes -= 1
			socket:Close()
		elseif self.ignoreResumes > 0 then
			self.ignoreResumes -= 1
		elseif self.refuseResumes then
			reply({ type = "resume_err", message = "Session cannot be resumed" })
		else
			reply({ type = "session_resumed" })
		end
	elseif kind == "stop_session" then
		reply({ type = "session_stopped" })
	end
end

local function newSignal()
	local listeners = {}
	return {
		Connect = function(_, fn)
			table.insert(listeners, fn)
		end,
		_fire = function(_, ...)
			for _, fn in table.clone(listeners) do
				task.spawn(fn, ...)
			end
		end,
	}
end

local function newSocket(platform, url: string)
	local socket = {
		Opened = newSignal(),
		MessageReceived = newSignal(),
		Error = newSignal(),
		Closed = newSignal(),
		closed = false,
	}
	table.insert(platform.urls, url)
	table.insert(platform.sockets, socket)
	function socket.Send(_, text: string)
		assert(not socket.closed, "WebStreamClient is not open")
		local envelope = serde.decode("json", text)
		table.insert(platform.received, envelope)
		task.defer(platform._answer, platform, socket, envelope)
	end
	function socket.Close(_)
		if not socket.closed then
			socket.closed = true
			task.defer(socket.Closed._fire, socket.Closed)
		end
	end
	function socket._receive(_, envelope)
		if not socket.closed then
			socket.MessageReceived:_fire(serde.encode("json", envelope))
		end
	end
	task.defer(socket.Opened._fire, socket.Opened)
	return socket
end

--- Load the SDK from src/ and return the WSI module. Its sockets reach `platform`.
function Roblox.load(platform)
	local guids = 0
	local services = {
		HttpService = {
			GenerateGUID = function()
				guids += 1
				return string.format("%08x-0000-4000-8000-000000000000", guids)
			end,
			JSONDecode = function(_, text: string)
				return serde.decode("json", text)
			end,
			CreateWebStreamClient = function(_, _, options)
				return newSocket(platform, options.Url)
			end,
		},
		RunService = {
			IsServer = function()
				return true
			end,
		},
	}
	local env = {
		game = {
			GetService = function(_, name: string)
				return assert(services[name], "service not available outside Roblox: " .. name)
			end,
			BindToClose = function() end,
		},
		Enum = { WebStreamClientType = { WebSocket = "WebSocket" } },
		task = task,
		warn = function() end,
		require = function(module)
			return module.loaded
		end,
	}
	local function load(name: string, script)
		local path = "src/" .. name .. ".luau"
		local environment = table.clone(env)
		environment.script = script
		return luau.load(fs.readFile(path), { debugName = path, environment = environment })()
	end
	local children = {}
	for _, file in fs.readDir("src") do
		local name = file:match("^(.+)%.luau$")
		if name and name ~= "init" then
			children[name] = { loaded = load(name, {}) }
		end
	end
	return load("init", children)
end

return Roblox
