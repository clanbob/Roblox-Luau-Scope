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

		Add takes an instance, a connection, a table with a clean up method, or a plain function
		that runs once when the scope is cleaned up. The same item is only added once. A table is
		cleaned up with Destroy, or Disconnect if it has no Destroy, unless Add is given another
		method name. A table without that method is an error right away. Add returns the item.

		Set(name, object) adds an object under a name and cleans up what the name held before.
		Without an object it only cleans up the old one. An object that is in the scope already
		moves to the name. Remove and a clean up free the name.

		IsDestroyed is true from the moment Destroy is called, and is the only method that still
		works on a destroyed scope. Check it after a yield.

		Once Destroy has finished, a ScopeTasks that is still held starts nothing and returns nil,
		and its Wait ends the thread that calls it.

	Author:
		TheRoyalDrew
]]

local gs = require(script.GoodSignal)


local Scope = {}
Scope.__index = Scope


local DestroyedScope = {}
DestroyedScope.__index = DestroyedScope


local ScopeTasks = {}
ScopeTasks.__index = ScopeTasks


-- NOTE: what a ScopeTasks turns into when its scope is destroyed, it can still be held after that.
-- Interval and Wrap start through Spawn, so they start nothing either
local DestroyedScopeTasks = setmetatable({}, ScopeTasks)
DestroyedScopeTasks.__index = DestroyedScopeTasks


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
	local bound = table.pack(...)

	return function(...)
		local called = table.pack(...)
		local args = table.move(called, 1, called.n, bound.n + 1, table.clone(bound))
		self:Spawn(fn, table.unpack(args, 1, bound.n + called.n))
	end
end

function ScopeTasks:Spawn(fn : (...any) -> (), ...)
	local index = generate_locked_index(self)

	-- NOTE: the thread is stored before it starts, so a clean up that fn triggers before its
	-- first yield still finds and cancels it, a fn that finishes clears only its own slot
	local thread
	thread = coroutine.create(function(...)
		fn(...)
		if self.items[index] == thread then
			self.items[index] = nil
		end
	end)

	self.items[index] = thread
	task.spawn(thread, ...)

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


function DestroyedScopeTasks:Delay()
	return nil
end

-- NOTE: the thread is cancelled once it has yielded, by then the scope's clean up may have done it already
function DestroyedScopeTasks:Wait()
	task.defer(cancel_thread, coroutine.running())
	coroutine.yield()
end

function DestroyedScopeTasks:Defer()
	return nil
end

function DestroyedScopeTasks:Spawn()
	return nil
end


function Scope:NewSignal()
	local signal = gs.new()
	self:Add(signal, "Destroy")

	return signal
end


-- stores the univerisal defaults for
-- "destroy" methods to prevent adding method
-- method name for every add call
-- NOTE: use ["function"] to bypass the
-- keyword for function
local DEFAULTS = {
	Instance = "Destroy",
	RBXScriptConnection = "Disconnect",
	["function"] = "Run",
}

local INVALID_DEFAULTS = {
	thread = true
}

local function read_key(object : any, key : string): any
	return object[key]
end

-- NOTE: protected, a strict table throws on a key it doesnt have
local function has_method(object : any, method_name : string): boolean
	local success, method = pcall(read_key, object, method_name)
	return success and type(method) == "function"
end

-- determines the method to use to clean up an object
-- defualts to "Destroy" if no method is found
-- NOTE: a table has to have the method, without it this returns nil
local function determine_method_for_scope_removal(object : any, method_name : string?): string?
	local object_type = typeof(object)

	if object_type == "table" then
		local table_method = method_name or "Destroy"
		if has_method(object, table_method) then
			return table_method
		elseif not method_name and has_method(object, "Disconnect") then
			return "Disconnect"
		end

		return nil
	elseif method_name then
		return method_name
	elseif object_type == "Instance" and object:IsA("TweenBase") then
		return "Cancel"
	end

	local method_call = DEFAULTS[object_type]

	if method_call then
		return method_call
	end

	local is_invaild = INVALID_DEFAULTS[object_type]
	if is_invaild then
		return nil
	else
		return "Destroy"
	end
end

function Scope:OnCleanUp(fn : () -> (), once : boolean?)
	if not self.CleanUpSignal then
		self.CleanUpSignal = gs.new()
	end

	if once then
		return self.CleanUpSignal:Once(fn)
	else
		return self.CleanUpSignal:Connect(fn)
	end
end


function Scope:Add(object : any, method_name : string?): any
	local call = determine_method_for_scope_removal(object, method_name)
	if not call then
		if type(object) == "table" then
			error(`[Scope]: Add was given a table without a "{method_name or "Destroy"}" method to clean it up with`, 2)
		end

		warn(`{object} is not a valid object to add to scope`)
		return object
	end

	if self.items[object] then
		warn(`{object} is already in scope`)
		return object
	end

	self.items[object] = call
	return object
end

function Scope:Remove(object : any)
	if not self.items[object] then
		return
	end

	self.items[object] = nil

	local name = self.slot_names and self.slot_names[object]
	if name then
		self.slot_names[object] = nil
		self.slots[name] = nil
	end
end


-- NOTE: not recommended to use this for anything but a Spawn call
-- that will not end, due to the nature of the scope
-- such as it will not know when it ends, thus leaving the
-- dead thread reference in memory for the duration of a
-- clean up call
function Scope:AddTask(thread: thread?): number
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

function Scope:CancelScopeTask(index: number?)
	if not index then return end

	if not self.ScopeTasks.items[index] then
		return
	end

	local item = self.ScopeTasks.items[index]
	cancel_thread(item :: thread)

	self.ScopeTasks.items[index] = nil
end

function Scope:DropScopeTask(index: number?): thread?
	if not index then return end

	if not self.ScopeTasks.items[index] then
		return
	end

	local thread = self.ScopeTasks.items[index]
	self.ScopeTasks.items[index] = nil

	return thread
end

local function clean_item(object: any, call: string)
	if type(object) == "function" then
		object()
		return
	end

	object[call](object)
end

-- NOTE: protected per item, one failing clean up must not strand the rest
local function clean_item_protected(object: any, call: string)
	local success, err = pcall(clean_item, object, call)
	if not success then
		warn(`[Scope]: failed to clean up {tostring(object)} with "{call}": {err}`)
	end
end

local function clean_items(self)
	local items = self.items
	while next(items) ~= nil do
		for object, call in items do
			self:Remove(object)
			clean_item_protected(object, call)
		end
	end
end

function Scope:Set(name : string, object : any, method_name : string?): any
	if type(name) ~= "string" then
		error(`[Scope]: Set needs a name, got {typeof(name)}`, 2)
	end

	local call = determine_method_for_scope_removal(object, method_name)
	if not call then
		if type(object) == "table" then
			error(`[Scope]: Set was given a table without a "{method_name or "Destroy"}" method to clean it up with`, 2)
		end

		warn(`{object} is not a valid object to add to scope`)
		return object
	end

	if not self.slots then
		self.slots = {}
		self.slot_names = {}
	end

	local old = self.slots[name]
	if old == object then return object end

	if old ~= nil then
		local old_call = self.items[old]
		local was_added = self.items[object] ~= nil
		self:Remove(old)
		clean_item_protected(old, old_call)

		-- NOTE: an item's clean up is allowed to destroy this scope, the new object goes with it then
		if not self.items then
			if object ~= nil and not was_added then
				clean_item_protected(object, call)
			end
			return object
		end
	end

	-- NOTE: the old item's clean up is also allowed to set this name again. that one is cleaned up once
	-- the new object has its place, so a clean up that always sets the name again cant loop forever
	local late = self.slots[name]
	if object == nil or late == object then return object end

	local late_call = self.items[late]
	self:Remove(late)
	self:Remove(object)
	self.items[object] = call
	self.slots[name] = object
	self.slot_names[object] = name

	if late ~= nil then
		clean_item_protected(late, late_call)
	end

	return object
end

function Scope:CleanUp()
	self.ScopeTasks:CleanUp()
	clean_items(self)

	-- NOTE: an item's clean up is allowed to destroy this scope
	if not self.items then return end

	if self.CleanUpSignal then
		self.CleanUpSignal:Fire()
	end
end

function Scope:HasItems(): boolean
	local tasks = self.ScopeTasks.items
	for index, thread in tasks do
		if coroutine.status(thread) == "dead" then
			tasks[index] = nil
		end
	end

	return next(self.items) ~= nil or next(tasks) ~= nil
end

function Scope:IsDestroyed(): boolean
	return self.is_destroying
end

function DestroyedScope:IsDestroyed(): boolean
	return true
end

-- will call :Cleanup()
function Scope:Destroy()
	if self.is_destroying then return end
	self.is_destroying = true

	-- NOTE: a child leaves its parent, or the parent's next clean up would call into this cleared table
	local parent = self.parent
	if parent and parent.items then
		parent:Remove(self)
	end

	self:CleanUp()
	clean_items(self)
	self.ScopeTasks:CleanUp()
	setmetatable(self.ScopeTasks, DestroyedScopeTasks)

	if self.CleanUpSignal then
		self.CleanUpSignal:Destroy()
	end

	table.clear(self)
	setmetatable(self, DestroyedScope)

	return nil
end


function Scope.new(): Scope
	local self = setmetatable({
		items = {},
		slots = nil,
		slot_names = nil,
		parent = nil, -- set by CreateChild, the scope that cleans this one up
		is_destroying = false,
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

export type ScopeTasks = {
	items: {[number]: thread},

	Delay: (self: ScopeTasks, time: number, fn: (...any) -> (), ...any) -> number?,
	Wait: (self: ScopeTasks, time: number) -> (),
	Defer: (self: ScopeTasks, fn: (...any) -> (), ...any) -> number?,
	Interval: (self: ScopeTasks, time: number, fn: () -> ()) -> number?,
	Wrap: (self: ScopeTasks, fn: (...any) -> (), ...any) -> (...any) -> (),
	Spawn: (self: ScopeTasks, fn: (...any) -> (), ...any) -> number?,
	CleanUp: (self: ScopeTasks) -> (),
}

export type Signal = typeof(gs.new())

export type Connection = gs.Connection

export type Scope = {
	ScopeTasks: ScopeTasks,

	Add: <T>(self: Scope, object: T, method_name: string?) -> T,
	Set: <T>(self: Scope, name: string, object: T?, method_name: string?) -> T,
	AddTask: (self: Scope, thread: thread?) -> number,
	CreateChild: (self: Scope) -> Scope,
	CleanUp: (self: Scope) -> (),
	CancelScopeTask: (self: Scope, index: number?) -> (),
	Destroy: (self: Scope) -> (),
	DropScopeTask: (self: Scope, index: number?) -> thread?,
	HasItems: (self: Scope) -> boolean,
	IsDestroyed: (self: Scope) -> boolean,
	Remove: (self: Scope, object: any) -> (),

	NewSignal: (self: Scope) -> Signal,
	OnCleanUp: (self: Scope, fn: () -> (), once : boolean?) -> Connection,
}

export type ScopeModule = {
	New: () -> Scope,
}

return Public
