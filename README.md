# Roblox Luau Scope

`Scope.luau` is a lifetime and cleanup manager for Roblox projects written in Luau.

You register **instances**, **connections**, **tweens**, **child scopes**, **signals**, **functions** and **scope-bound async tasks** with one scope, then clean all of them up together when the system that owns them goes away.

---

## Install

### Wally

```toml
[dependencies]
Scope = "clanbob/scope@0.2.0"
```

```luau
local ScopeModule = require(ReplicatedStorage.Packages.Scope)
```

### Rojo or by hand

Sync this repo with Rojo (`default.project.json` builds a ModuleScript named `Scope` with `GoodSignal` inside it) or recreate that layout by hand. Then put the [Thread](https://github.com/clanbob/Luau-Thread-Pool) module **next to** `Scope` under the name `Thread`.

### Bundled GoodSignal

`src/GoodSignal.luau` is a modified copy of [GoodSignal](https://devforum.roblox.com/t/lua-signal-class-comparison-optimal-goodsignal-class/1387063) by stravant (MIT). It runs handlers on the Thread pool and adds `Signal:Destroy()`, `Signal:HasListeners()` and `Signal:FireDefered()`. Scope relies on `Destroy`, so the official GoodSignal package can't be swapped in.

---

## Why use Scope?

Roblox gameplay code often creates temporary resources:

- UI screens and their event connections
- Character ability loops and timers
- VFX tweens and delayed callbacks
- Background threads started with `task.spawn`

Without one owner, these keep running after the feature that created them is gone. A scope groups ownership and teardown into one object.

---

## Quick start

```luau
local ScopeModule = require(path.To.Scope)

local scope = ScopeModule.New()

scope:Add(workspace.TempPart)
scope:Add(button.MouseButton1Click:Connect(function()
	print("clicked")
end))

scope:Add(function()
	print("runs when the scope is cleaned up")
end)

scope.ScopeTasks:Delay(1, function()
	print("Delayed work")
end)

local child = scope:CreateChild()
child.ScopeTasks:Interval(0.5, function()
	print("running in child")
end)

-- stop everything tracked by this scope and its children; the scope can be reused
scope:CleanUp()

-- final teardown, the scope can't be used after this
scope:Destroy()
```

---

## API reference

### Module

#### `ScopeModule.New(): Scope`
Creates a new scope.

### Scope methods

#### `scope:Add(object, method_name?): object`
Registers an object for cleanup and returns it. `method_name` is the method called on cleanup. Without it, the method is chosen by type:

- `Instance` → `Destroy`
- `Tween` → `Cancel`
- `RBXScriptConnection` → `Disconnect`
- table → `Destroy`, or `Disconnect` if it has no `Destroy`
- function → it is called once

A table without that method is an error right away. Raw threads are rejected with a warning (use `AddTask`). Adding the same object twice warns and does nothing.

#### `scope:Set(name, object?, method_name?): object`
Adds an object under a name and cleans up what the name held before. Without an object it only cleans up the old one. An object that is already in the scope moves to the name. `Remove` and `CleanUp` free the name.

```luau
scope:Set("Highlight", first_highlight)
scope:Set("Highlight", second_highlight) -- destroys the first one
scope:Set("Highlight", nil) -- destroys the second one
```

#### `scope:Remove(object)`
Stops tracking an object without cleaning it up.

#### `scope:AddTask(thread): number`
Registers a running thread so it is cancelled on cleanup, and returns its task index. Best kept for threads that never end on their own, since the scope can't tell when a thread has finished.

#### `scope:CancelScopeTask(index)`
Cancels one task by the index a task method returned, and stops tracking it.

#### `scope:DropScopeTask(index): thread?`
Stops tracking one task without cancelling it, and returns its thread.

#### `scope:CreateChild(): Scope`
Creates a child scope. Cleaning the parent cleans the child. Destroying the child removes it from its parent.

#### `scope:NewSignal(): Signal`
Creates a GoodSignal that is destroyed with the scope.

#### `scope:OnCleanUp(fn, once?): Connection`
Runs `fn` after each `CleanUp`, or only after the next one if `once` is `true`.

#### `scope:HasItems(): boolean`
`true` if the scope tracks any object, or a task that hasn't ended.

#### `scope:IsDestroyed(): boolean`
`true` from the moment `Destroy` is called. It is the only method that still works on a destroyed scope, so check it after a yield.

#### `scope:CleanUp()`
Cancels all scope tasks, then cleans up every tracked object. Each object is cleaned in a protected call, so one failing cleanup is warned and doesn't stop the rest. An object added while the scope is being cleaned up is cleaned up too. Fires the `OnCleanUp` listeners last. The scope stays usable.

#### `scope:Destroy()`
Leaves its parent scope (if any), calls `CleanUp()`, destroys the `OnCleanUp` signal, then clears the scope. After that every method except `IsDestroyed` errors.

A `ScopeTasks` you still hold starts nothing and returns `nil`, and its `Wait` ends the thread that calls it.

### `scope.ScopeTasks` methods

`Delay`, `Defer`, `Spawn` and `Interval` return the task's index, for use with `CancelScopeTask` or `DropScopeTask`.

| Method | What it does |
| --- | --- |
| `Delay(time, fn, ...) -> number` | Runs `fn(...)` after `time` seconds (`task.delay`). |
| `Defer(fn, ...) -> number` | Runs `fn(...)` deferred (`task.defer`). |
| `Spawn(fn, ...) -> number` | Runs `fn(...)` now (`task.spawn`). A `fn` that finishes without yielding isn't kept. |
| `Interval(time, fn) -> number` | Calls `fn()` every `time` seconds until the scope is cleaned up. |
| `Wrap(fn, ...) -> (...) -> ()` | Returns a function that runs `fn` through `Spawn` on each call. The arguments given to `Wrap` come first, then those of the call. |
| `Wait(time)` | Registers the current thread and waits `time` seconds. If the scope is cleaned up first, the thread is cancelled and the code after `Wait` never runs. |
| `CleanUp()` | Cancels every tracked task. |

A task that tries to cancel itself (or the thread that resumed it) during cleanup is cancelled right after it yields or ends.

---

## Recommended usage

- **One scope per controller or system** (UI controller, combat state, quest tracker, and so on).
- **Child scopes** for sub-features that should end with their parent.
- **`ScopeTasks`** instead of raw `task` calls for work that should stop on teardown.
- **`CleanUp()`** when reusing a controller, **`Destroy()`** when removing it for good.

---

## Example: controller lifetime

```luau
local ScopeModule = require(path.To.Scope)

local Controller = {}
Controller.__index = Controller

function Controller.new(gui)
	local self = setmetatable({}, Controller)
	self.scope = ScopeModule.New()
	self.gui = gui

	self.scope:Add(gui)
	self.scope:Add(gui.Button.MouseButton1Click:Connect(function()
		print("pressed")
	end))

	self.scope.ScopeTasks:Interval(1, function()
		print("heartbeat")
	end)

	return self
end

function Controller:Destroy()
	self.scope:Destroy()
end

return Controller
```

## License

MIT. See `LICENSE`. The bundled GoodSignal is MIT-licensed by stravant.

## Author

TheRoyalDrew
