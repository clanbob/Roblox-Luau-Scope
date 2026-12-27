--------------------------------------------------------------------------------
--               Batched Yield-Safe Signal Implementation                     --
-- This is a Signal class which has effectively identical behavior to a       --
-- normal RBXScriptSignal, with the only difference being a couple extra      --
-- stack frames at the bottom of the stack trace when an error is thrown.     --
-- This implementation caches runner coroutines, so the ability to yield in   --
-- the signal handlers comes at minimal extra cost over a naive signal        --
-- implementation that either always or never spawns a thread.                --
--                                                                            --
-- API:                                                                       --
--   local Signal = require(THIS MODULE)                                      --
--   local sig = Signal.new()                                                 --
--   local connection = sig:Connect(function(arg1, arg2, ...) ... end)        --
--   sig:Fire(arg1, arg2, ...)                                                --
--   connection:Disconnect()                                                  --
--   local is_connected = connection.Connected                                --
--   sig:FireDefered(arg1, arg2, ...) for the listeners it has right now      --
--   sig:DisconnectAll()                                                      --
--   local arg1, arg2, ... = sig:Wait()                                       --
--   local is_heard = sig:HasListeners()                                      --
--                                                                            --
-- Licence:                                                                   --
--   Licenced under the MIT licence.                                          --
--                                                                            --
-- Authors:                                                                   --
--   stravant - July 31st, 2021 - Created the file.                           --
--------------------------------------------------------------------------------

-- * MODFIYED TO USE THREAD MODULE FOR BETTER OPTIMZTION *
-- the adapter pool keeps one runner ready for every memory category, and reuses the ones that yielded too
local adapter_pool = require(script.Parent.Parent.Thread).AdapterPool()


-- Connection class
local Connection = {}
Connection.__index = Connection

function Connection.new(signal, fn)
	return setmetatable({
		Connected = true,
		_signal = signal,
		_fn = fn,
		_lane = adapter_pool:GetLane(debug.getmemorycategory()), -- a handler's memory is counted under the code that connected it
		_next = false,
		_waiter = false,
	}, Connection)
end

function Connection:Disconnect()
	self.Connected = false
	self._fn = false

	-- Unhook the node, but DON'T clear it. That way any fire calls that are
	-- currently sitting on this node will be able to iterate forwards off of
	-- it, but any subsequent fire calls will not hit it, and it will be GCed
	-- when no more fire calls are sitting on it.
	if self._signal._handlerListHead == self then
		self._signal._handlerListHead = self._next
	else
		local prev = self._signal._handlerListHead
		while prev and prev._next ~= self do
			prev = prev._next
		end
		if prev then
			prev._next = self._next
		end
	end
end

-- ADDED
function Connection:Destroy()
	self:Disconnect()
end

-- Make Connection strict
setmetatable(Connection, {
	__index = function(tb, key)
		error(("Attempt to get Connection::%s (not a valid member)"):format(tostring(key)), 2)
	end,
	__newindex = function(tb, key, value)
		error(("Attempt to set Connection::%s (not a valid member)"):format(tostring(key)), 2)
	end
})

-- Signal class
local Signal = {}
Signal.__index = Signal

function Signal.new<T...>(): Signal<T...>
	return setmetatable({
		_handlerListHead = false,
	}, Signal) :: any
end

function Signal:Connect(fn)
	if type(fn) ~= "function" then
		error(`[GoodSignal]: Connect needs a function, got {typeof(fn)}`, 2)
	end

	local connection = Connection.new(self, fn)
	if self._handlerListHead then
		connection._next = self._handlerListHead
		self._handlerListHead = connection
	else
		self._handlerListHead = connection
	end
	return connection
end

-- *ADDED* a thread that was cancelled during Wait cant hear anything anymore
local function is_dead_waiter(item)
	return item._waiter and coroutine.status(item._waiter) == "dead"
end

-- *ADDED*
function Signal:HasListeners(): boolean
	local item = self._handlerListHead
	while item and is_dead_waiter(item) do
		item = item._next
	end
	return item ~= false
end

local function resume_waiter(waiter)
	if coroutine.status(waiter) == "suspended" then
		task.spawn(waiter)
	end
end

-- Disconnect all handlers.
function Signal:DisconnectAll()
	local item = self._handlerListHead
	self._handlerListHead = false
	while item do
		item.Connected = false
		item._fn = false
		if item._waiter then
			task.defer(resume_waiter, item._waiter)
		end
		item = item._next
	end
end

-- *ADDED*
function Signal:Destroy()
	self:DisconnectAll()
end

-- Signal:Fire(...) gives the whole list to one worker of the pool, which calls the handlers one after the other.
-- When a handler yields or errors, or the next one was connected under another memory category, another worker goes on.
function Signal:Fire(...)
	local head = self._handlerListHead
	if head then
		adapter_pool:SpawnList(head, ...)
	end
end

-- *ADDED* new handlers go in front of the list, so firing from the current head leaves out later ones
function Signal:FireDefered(...)
	local head = self._handlerListHead
	if not head then
		return
	end
	task.defer(Signal.Fire, {_handlerListHead = head}, ...)
end

-- Implement Signal:Wait() in terms of a temporary connection using
-- a Signal:Connect() which disconnects itself.
function Signal:Wait()
	local item = self._handlerListHead
	while item do
		if is_dead_waiter(item) then
			item:Disconnect()
		end
		item = item._next
	end

	local waitingCoroutine = coroutine.running()
	local cn;
	cn = self:Connect(function(...)
		cn:Disconnect()
		if coroutine.status(waitingCoroutine) ~= "suspended" then return end
		task.spawn(waitingCoroutine, ...)
	end)
	cn._waiter = waitingCoroutine
	return coroutine.yield()
end

-- Implement Signal:Once() in terms of a connection which disconnects
-- itself before running the handler.
function Signal:Once(fn)
	if type(fn) ~= "function" then
		error(`[GoodSignal]: Once needs a function, got {typeof(fn)}`, 2)
	end

	local cn;
	cn = self:Connect(function(...)
		if cn.Connected then
			cn:Disconnect()
		end
		fn(...)
	end)
	return cn
end

Signal.pool = adapter_pool

-- Make signal strict
setmetatable(Signal, {
	__index = function(tb, key)
		error(("Attempt to get Signal::%s (not a valid member)"):format(tostring(key)), 2)
	end,
	__newindex = function(tb, key, value)
		error(("Attempt to set Signal::%s (not a valid member)"):format(tostring(key)), 2)
	end
})

export type Connection = {
	Connected: boolean,
	Disconnect: (self: Connection) -> (),
	Destroy: (self: Connection) -> (),
}

export type Signal<T...> = {
	Connect: (self: Signal<T...>, fn: (T...) -> ()) -> Connection,
	Once: (self: Signal<T...>, fn: (T...) -> ()) -> Connection,
	Wait: (self: Signal<T...>) -> T...,
	Fire: (self: Signal<T...>, T...) -> (),
	FireDefered: (self: Signal<T...>, T...) -> (),
	HasListeners: (self: Signal<T...>) -> boolean,
	DisconnectAll: (self: Signal<T...>) -> (),
	Destroy: (self: Signal<T...>) -> (),
}

return Signal
