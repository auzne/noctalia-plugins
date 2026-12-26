--!nonstrict

-- Auto Move: Noctalia background service that moves newly opened windows
-- to configured workspaces based on app_id / window class rules.

type Rule = {
	matcher: string,
	matcherLower: string,
	workspace: string,
}

local compositor = noctalia.compositor.name()
local subscriptionId: number? = nil

-- Cached configuration
local enabled: boolean = true
local matchMode: string = "contains"
local defaultWorkspace: string = ""
local followFocus: boolean = false
local notifyOnMove: boolean = false
local compiledRules: { Rule } = {}

-- Niri state tracking
local niriInitialized: boolean = false
local niriSeenWindows: { [number]: string } = {} -- windowId -> "handled" | "pending_app_id"
local niriWorkspacesById: { [number]: { idx: number?, name: string? } } = {}

local function trim(value: string): string
	return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function loadConfig()
	local cfgEnabled = noctalia.getConfig("enabled")
	enabled = if cfgEnabled == nil then true else (cfgEnabled == true)

	local cfgMode = noctalia.getConfig("match_mode")
	if cfgMode == "exact" or cfgMode == "contains" or cfgMode == "pattern" then
		matchMode = cfgMode
	else
		matchMode = "contains"
	end

	local cfgDefaultWorkspace = noctalia.getConfig("default_workspace")
	if type(cfgDefaultWorkspace) == "string" or type(cfgDefaultWorkspace) == "number" then
		defaultWorkspace = trim(tostring(cfgDefaultWorkspace))
	else
		defaultWorkspace = ""
	end

	local cfgFollow = noctalia.getConfig("follow_focus")
	followFocus = cfgFollow == true

	local cfgNotify = noctalia.getConfig("notify")
	notifyOnMove = cfgNotify == true

	local rawRules = noctalia.getConfig("rules")
	local nextRules: { Rule } = {}

	if type(rawRules) == "table" then
		for key, value in pairs(rawRules) do
			if type(key) == "string" and (type(value) == "string" or type(value) == "number") then
				local matcher = trim(key)
				local workspace = trim(tostring(value))
				if matcher ~= "" and workspace ~= "" then
					table.insert(nextRules, {
						matcher = matcher,
						matcherLower = string.lower(matcher),
						workspace = workspace,
					})
				end
			end
		end
	end

	-- Prefer more specific (longer) matchers first, then alphabetical order.
	table.sort(nextRules, function(a, b)
		if #a.matcher ~= #b.matcher then
			return #a.matcher > #b.matcher
		end
		return a.matcherLower < b.matcherLower
	end)

	compiledRules = nextRules
end

local function findTargetWorkspace(appId: string): string?
	if not enabled then
		return nil
	end

	if appId ~= "" and #compiledRules > 0 then
		local appLower = string.lower(appId)

		for _, rule in ipairs(compiledRules) do
			if matchMode == "exact" then
				if appLower == rule.matcherLower then
					return rule.workspace
				end
			elseif matchMode == "pattern" then
				local ok, matched = pcall(string.find, appId, rule.matcher)
				if ok and matched ~= nil then
					return rule.workspace
				elseif not ok then
					noctalia.log("auto-move: invalid Luau pattern '" .. rule.matcher .. "': " .. tostring(matched))
				end
			else
				-- Default: case-insensitive substring match
				if string.find(appLower, rule.matcherLower, 1, true) ~= nil then
					return rule.workspace
				end
			end
		end
	end

	if defaultWorkspace ~= "" then
		return defaultWorkspace
	end

	return nil
end

local function isNiriWindowOnWorkspace(workspaceId: number?, target: string): boolean
	if workspaceId == nil then
		return false
	end

	local ws = niriWorkspacesById[workspaceId]
	if not ws then
		return false
	end

	if ws.name ~= nil and ws.name == target then
		return true
	end

	if ws.idx ~= nil and tostring(ws.idx) == target then
		return true
	end

	return false
end

local function moveNiriWindow(windowId: number, appId: string, targetWorkspace: string)
	local argv = {
		"niri",
		"msg",
		"action",
		"move-window-to-workspace",
		"--window-id",
		tostring(windowId),
		"--focus",
		if followFocus then "true" else "false",
		targetWorkspace,
	}

	noctalia.log("auto-move: moving niri window " .. tostring(windowId) .. " (" .. appId .. ") -> workspace " .. targetWorkspace)

	noctalia.runAsync(argv, function(result)
		if result and result.exitCode ~= 0 then
			noctalia.log("auto-move: niri move failed (exit " .. tostring(result.exitCode) .. "): " .. tostring(result.stderr))
			return
		end

		if notifyOnMove then
			noctalia.notify("Auto Move", "Moved " .. appId .. " to workspace " .. targetWorkspace)
		end
	end)
end

local function handleNiriEvent(event: string, data: any)
	if event == "reset" then
		niriInitialized = false
		niriSeenWindows = {}
		niriWorkspacesById = {}
		return
	end

	if event == "error" then
		noctalia.log("auto-move: compositor stream error: " .. tostring(data))
		return
	end

	if event == "WorkspacesChanged" then
		if type(data) == "table" and type(data.workspaces) == "table" then
			local nextWorkspaces: { [number]: { idx: number?, name: string? } } = {}
			for _, ws in ipairs(data.workspaces) do
				if type(ws) == "table" and type(ws.id) == "number" then
					nextWorkspaces[ws.id] = {
						idx = if type(ws.idx) == "number" then ws.idx else nil,
						name = if type(ws.name) == "string" then ws.name else nil,
					}
				end
			end
			niriWorkspacesById = nextWorkspaces
		end
		return
	end

	if event == "WindowsChanged" then
		local windows = if type(data) == "table" and type(data.windows) == "table" then data.windows else nil
		if windows then
			local nextSeen: { [number]: string } = {}
			for _, win in ipairs(windows) do
				if type(win) == "table" and type(win.id) == "number" then
					local existing = niriSeenWindows[win.id]
					nextSeen[win.id] = existing or "handled"
				end
			end
			niriSeenWindows = nextSeen
			niriInitialized = true
		end
		return
	end

	if event == "WindowClosed" then
		if type(data) == "table" and type(data.id) == "number" then
			niriSeenWindows[data.id] = nil
		end
		return
	end

	if event == "WindowOpenedOrChanged" then
		local win = if type(data) == "table" and type(data.window) == "table" then data.window else nil
		if not win or type(win.id) ~= "number" then
			return
		end

		local winId = win.id
		local prevState = niriSeenWindows[winId]

		-- Ignore windows that already existed at startup or were already processed.
		if prevState == "handled" then
			return
		end

		-- If we haven't seen the initial snapshot yet, treat as already existing.
		if not niriInitialized then
			niriSeenWindows[winId] = "handled"
			return
		end

		local appId = if type(win.app_id) == "string" then trim(win.app_id) else ""
		if appId == "" and #compiledRules > 0 then
			-- Some apps populate app_id in a follow-up WindowOpenedOrChanged event.
			niriSeenWindows[winId] = "pending_app_id"
			return
		end

		niriSeenWindows[winId] = "handled"

		local targetWorkspace = findTargetWorkspace(appId)
		if not targetWorkspace then
			return
		end

		if isNiriWindowOnWorkspace(win.workspace_id, targetWorkspace) then
			return
		end

		local displayLabel = if appId ~= "" then appId else (if type(win.title) == "string" and trim(win.title) ~= "" then trim(win.title) else "window")
		moveNiriWindow(winId, displayLabel, targetWorkspace)
	end
end

local function moveHyprlandWindow(address: string, windowClass: string, targetWorkspace: string)
	local normalizedAddr = if string.sub(address, 1, 2) == "0x" then address else ("0x" .. address)
	local dispatcher = if followFocus then "movetoworkspace" else "movetoworkspacesilent"
	local targetArg = targetWorkspace .. ",address:" .. normalizedAddr

	noctalia.log("auto-move: moving hyprland window " .. normalizedAddr .. " (" .. windowClass .. ") -> workspace " .. targetWorkspace)

	noctalia.runAsync({ "hyprctl", "dispatch", dispatcher, targetArg }, function(result)
		if result and result.exitCode ~= 0 then
			noctalia.log("auto-move: hyprctl move failed (exit " .. tostring(result.exitCode) .. "): " .. tostring(result.stderr))
			return
		end

		if notifyOnMove then
			noctalia.notify("Auto Move", "Moved " .. windowClass .. " to workspace " .. targetWorkspace)
		end
	end)
end

local function handleHyprlandEvent(event: string, data: any)
	if event == "reset" then
		return
	end

	if event == "error" then
		noctalia.log("auto-move: compositor stream error: " .. tostring(data))
		return
	end

	if event ~= "openwindow" or type(data) ~= "string" then
		return
	end

	-- Format: ADDRESS,WORKSPACENAME,WINDOWCLASS,WINDOWTITLE
	local address, workspaceName, windowClass = string.match(data, "^([^,]+),([^,]*),([^,]*),")
	if not address or not windowClass then
		return
	end

	windowClass = trim(windowClass)
	if windowClass == "" and defaultWorkspace == "" then
		return
	end

	local targetWorkspace = findTargetWorkspace(windowClass)
	if not targetWorkspace then
		return
	end

	if workspaceName == targetWorkspace then
		return
	end

	local displayLabel = if windowClass ~= "" then windowClass else "window"
	moveHyprlandWindow(address, displayLabel, targetWorkspace)
end

local function startSubscription()
	if compositor ~= "niri" and compositor ~= "hyprland" then
		noctalia.log("auto-move: unsupported compositor '" .. tostring(compositor) .. "' (supported: niri, hyprland)")
		return
	end

	subscriptionId = noctalia.compositor.subscribe({
		events = { "workspaces", "windows" },
	}, function(event, data)
		if compositor == "niri" then
			handleNiriEvent(event, data)
		elseif compositor == "hyprland" then
			handleHyprlandEvent(event, data)
		end
	end)

	if subscriptionId == nil then
		noctalia.log("auto-move: failed to subscribe to compositor '" .. tostring(compositor) .. "'")
	else
		noctalia.log("auto-move: watching '" .. tostring(compositor) .. "' window events (" .. tostring(#compiledRules) .. " rule(s))")
	end
end

function onConfigChanged()
	loadConfig()
	noctalia.log("auto-move: reloaded config (enabled=" .. tostring(enabled) .. ", rules=" .. tostring(#compiledRules) .. ")")
end

function onExit(_signal: any, _reason: any)
	if subscriptionId ~= nil then
		noctalia.compositor.unsubscribe(subscriptionId)
		subscriptionId = nil
	end
end

loadConfig()
startSubscription()
