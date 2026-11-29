--[[
	SCOPE

	Purpose:
		Scope is a lifetime and cleanup manager for Roblox objects and asynchronous tasks.
		It allows instances, connections, tweens, child scopes, and running threads to be
		grouped under a single scope and cleaned up together.

		Scope also provides scope-bound task helpers such as Delay, Defer, Spawn, Interval,
		and Wait. Tasks registered through ScopeTasks are tied to the scope's lifetime and
		can be automatically cancelled when the scope is cleaned up or destroyed.

		This is useful for managing temporary systems such as UI controllers, AI behaviors,
		abilities, effects, and other logic that should stop running once its owning scope
		no longer exists.

	Author:
		TheRoyalDrew
]]

local gs = require(game.ReplicatedStorage.EventHandlers.GoodSignal)


local Scope = {}
Scope.__index = Scope


local ScopeTasks = {}
ScopeTasks.__index = ScopeTasks


-- NOTE: a thread cant cancel itself (or a thread that resumed it), that cancel is deferred to after it yields or ends
local function cancel_thread(thread: thread)
	local coroutine_status = coroutine.status(thread)

	if coroutine_status == "running" or coroutine_status == "normal" then
		task.defer(task.cancel, thread)
	elseif coroutine_status ~= "dead" then
		task.cancel(thread)
	end
end

local function generate_locked_index(task_object): number
	if not task_object.index then
		task_object.index = 0
	end

	task_object.index += 1
	return task_object.index
end

function ScopeTasks:Delay(time : number, fn : (...any) -> (), ...)
	local index = generate_locked_index(self)
	self.items[index] =
		task.delay(time, function(...)
			fn(...)
			self.items[index] = nil
		end, ...)

	return index
end



-- NOTE: Registers the current coroutine to this scope, then waits for `time` seconds.
-- If the scope is destroyed before the wait finishes, this thread will be
-- cancelled via ScopeTasks:CleanUp(), preventing any code after this from running.
function ScopeTasks:Wait(time : number)
	local index = generate_locked_index(self)
	self.items[index] = coroutine.running()


	task.wait(time)
	self.items[index] = nil
end

function ScopeTasks:Defer(fn : (...any) -> (), ...)
	local index = generate_locked_index(self)
	self.items[index] =
		task.defer(function(...)
			fn(...)
			self.items[index] = nil
		end, ...)

	return index
end


function ScopeTasks:Interval(time: number, fn: () -> ())
	local index
	index = self:Spawn(function()
		while true do
			task.wait(time)
			fn()
		end
	end)

	return index
end

function ScopeTasks:Wrap(fn : (...any) -> (), ...)
	return function(...)
		self:Spawn(fn, ...)
	end
end

function ScopeTasks:Spawn(fn : (...any) -> (), ...)
	local index = generate_locked_index(self)

	-- NOTE: task.spawn runs fn right away, a fn that finishes without yielding clears its slot before
	-- task.spawn returns, so the dead thread is only stored if fn is still running
	local finished = false
	local thread = task.spawn(function(...)
		fn(...)
		finished = true
		self.items[index] = nil
	end, ...)

	if not finished then
		self.items[index] = thread
	end

	return index
end

function ScopeTasks:CleanUp()
	for _, item in pairs(self.items) do
		cancel_thread(item)
	end

	-- NOTE: index is never reset, a task that finishes after clean up clears its own old
	-- slot, if indexes were reused it would clear the slot of a newer task
	table.clear(self.items)
end


function Scope:NewSignal()
	local signal = gs.new()
	self:Add(signal, "Destroy")

	return signal
end


-- stores the univerisal defaults for
-- "destroy" methods to prevent adding method
-- method name for every add call
local DEFAULTS = {
	Instance = "Destroy",
	RBXScriptConnection = "Disconnect",
}

-- NOTE: use ["function"] to bypass the
-- keyword for function
local INVALID_DEFAULTS = {
	["function"] = true,
	thread = true
}

-- determines the method to use to clean up an object
-- defualts to "Destroy" if no method is found
local function determine_method_for_scope_removal(object : any): string
	local object_type = typeof(object)

	if object_type == "Instance" and object:IsA("TweenBase") then
		return "Cancel"
	end

	local method_call = DEFAULTS[object_type]

	if method_call then
		return method_call
	end

	local is_invaild = INVALID_DEFAULTS[object_type]
	if is_invaild then
		return false
	else
		return "Destroy"
	end
end

function Scope:OnCleanUp(fn : () -> (), once : boolean)
	if not self.CleanUpSignal then
		self.CleanUpSignal = gs.new()
	end

	if once then
		return self.CleanUpSignal:Once(fn)
	else
		return self.CleanUpSignal:Connect(fn)
	end
end


function Scope:Add(object : any, method_name : string)
	local call = method_name or determine_method_for_scope_removal(object)
	if not call then
		warn(`{object} is not a valid object to add to scope`)
		return
	end

	if self.items[object] then
		warn(`{object} is already in scope`)
		return
	end

	self.items[object] = call
end

function Scope:Remove(object : any)
	if not self.items[object] then
		return
	end

	self.items[object] = nil
end


-- NOTE: not recommended to use this for anything but a Spawn call
-- that will not end, due to the nature of the scope
-- such as it will not know when it ends, thus leaving the
-- dead thread reference in memory for the duration of a
-- clean up call
function Scope:AddTask(thread: thread)
	local index = generate_locked_index(self.ScopeTasks)
	self.ScopeTasks.items[index] = thread

	return index
end


function Scope:CreateChild()
	local child = Scope.new()
	child.parent = self
	self:Add(child, "CleanUp")

	return child
end

function Scope:CancelScopeTask(index: number)
	if not index then return end

	if not self.ScopeTasks.items[index] then
		return
	end

	local item = self.ScopeTasks.items[index]
	cancel_thread(item :: thread)

	self.ScopeTasks.items[index] = nil
end

function Scope:DropScopeTask(index: number): thread
	if not index then return end

	if not self.ScopeTasks.items[index] then
		return
	end

	local thread = self.ScopeTasks.items[index]
	self.ScopeTasks.items[index] = nil

	return thread
end

local function clean_item(object: any, call: string)
	object[call](object)
end

function Scope:CleanUp()
	self.ScopeTasks:CleanUp()

	for object, call in pairs(self.items) do
		-- NOTE: protected per item, one failing clean up must not strand the rest
		local success, err = pcall(clean_item, object, call)
		if not success then
			warn(`[Scope]: failed to clean up {tostring(object)} with "{call}": {err}`)
		end
	end

	-- NOTE: an item's clean up is allowed to destroy this scope
	if not self.items then return end

	table.clear(self.items)

	if self.CleanUpSignal then
		self.CleanUpSignal:Fire()
	end
end

function Scope:HasItems(): boolean
	return next(self.items) ~= nil or next(self.ScopeTasks.items) ~= nil
end

-- will call :Cleanup()
function Scope:Destroy()
	-- NOTE: a child leaves its parent, or the parent's next clean up would call into this cleared table
	local parent = self.parent
	if parent and parent.items then
		parent.items[self] = nil
	end

	self:CleanUp()

	if self.CleanUpSignal then
		self.CleanUpSignal:Destroy()
	end

	table.clear(self)
	setmetatable(self, nil)

	return nil
end


function Scope.new(): Scope
	local self = setmetatable({
		items = {},
		parent = nil, -- set by CreateChild, the scope that cleans this one up
		ScopeTasks =
			setmetatable({
				items = {},
			}, ScopeTasks)
	}, Scope)

	return self
end

local Public = {}

function Public.New()
	return Scope.new()
end

export type ScopeTaskItem = {
	thread: thread,
}

export type ScopeObjectItem = {
	call: string,
}

export type ScopeTasks = {
	items: {[number]: ScopeTaskItem},

	Delay: (self: ScopeTasks, time: number, fn: (...any) -> (), ...any) -> number,
	Wait: (self: ScopeTasks, time: number) -> (),
	Defer: (self: ScopeTasks, fn: (...any) -> (), ...any) -> number,
	Interval: (self: ScopeTasks, time: number, fn: () -> ()) -> number,
	Wrap: (self: ScopeTasks, fn: (...any) -> (), ...any) -> (...any) -> (),
	Spawn: (self: ScopeTasks, fn: (...any) -> (), ...any) -> number,
	CleanUp: (self: ScopeTasks) -> (),
}

export type Signal = typeof(gs.new())

export type Scope = {
	ScopeTasks: ScopeTasks,

	Add: (self: Scope, object: any, method_name: string) -> (),
	AddTask: (self: Scope, thread: thread) -> (),
	CreateChild: (self: Scope) -> Scope,
	CleanUp: (self: Scope) -> (),
	CancelScopeTask: (self: Scope, index: number) -> (),
	Destroy: (self: Scope) -> (),
	DropScopeTask: (self: Scope, index: number) -> thread,
	HasItems: (self: Scope) -> boolean,
	Remove: (self: Scope, object: any) -> (),

	NewSignal: (self: Scope) -> Signal,
	OnCleanUp: (self: Scope, fn: () -> (), once : boolean) -> RBXScriptConnection,
}

export type ScopeModule = {
	new: () -> Scope,
}

return Public
