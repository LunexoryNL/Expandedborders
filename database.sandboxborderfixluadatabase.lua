-- Park boundary set to the map limit, plus an in-game group recovery window.
local global = _G
local api = global.api
local pcall = global.pcall
local type = global.type
local ipairs = global.ipairs
local table = global.table
local tostring = global.tostring
local ImGui = global.require("ImGui")

local SandboxBorderFix = module(...)
-- Planet Zoo 2 maps are 1 km x 1 km. This is a HALF size in metres.
-- A larger value only moves the boundary beyond the editable terrain.
local TARGET_HALF_SIZE = 500
local boundaryHookInstalled = false
local requireHookInstalled = false
local baseEditModePatched = false
local groupWindow
local groups = {}
local groupSearchID = -1
local pendingDeleteID
local activeJob
local statusText = "Open de lijst in het venster Expanded Borders."
local manager = {}

local function trace(message)
	pcall(function() api.debug.Trace("[ExpandedBorders] " .. message) end)
end

local function getComponent(vector, getter, field)
	local value
	pcall(function()
		if type(vector[getter]) == "function" then value = vector[getter](vector)
		else value = vector[field] end
	end)
	return value
end

local function withComponent(vector, method, value)
	if type(vector[method]) == "function" then return vector[method](vector, value) end
	return vector
end

local function expandPark(park)
	if park == nil or type(park.GetParkBoundary) ~= "function" or type(park.SetParkBoundary) ~= "function" then return end
	local ok, position, halfSize = pcall(park.GetParkBoundary, park)
	if not ok or position == nil or halfSize == nil then return end
	local x = getComponent(halfSize, "GetX", "x")
	local z = getComponent(halfSize, "GetY", "y")
	if type(x) ~= "number" or type(z) ~= "number" then return end
	local px = getComponent(position, "GetX", "x")
	local pz = getComponent(position, "GetY", "y")
	if x == TARGET_HALF_SIZE and z == TARGET_HALF_SIZE and px == 0 and pz == 0 then return end
	local okBuild, centered, expanded = pcall(function()
		local newPosition = withComponent(position, "WithX", 0)
		newPosition = withComponent(newPosition, "WithY", 0)
		local newHalfSize = withComponent(halfSize, "WithX", TARGET_HALF_SIZE)
		newHalfSize = withComponent(newHalfSize, "WithY", TARGET_HALF_SIZE)
		return newPosition, newHalfSize
	end)
	if okBuild and centered ~= nil and expanded ~= nil then
		local okSet = pcall(park.SetParkBoundary, park, centered, expanded)
		if okSet then trace("parkgrens ingesteld op de kaartlimiet +/-500 m (was " .. tostring(x) .. " x " .. tostring(z) .. ")")
		else trace("SetParkBoundary is mislukt") end
	else
		trace("parkgrens kon niet worden aangepast: boundary vector mist WithX/WithY")
	end
end

local function getWorld()
	if api == nil or api.world == nil or type(api.world.GetWorldAPIs) ~= "function" then return nil end
	local ok, world = pcall(api.world.GetWorldAPIs)
	if ok then return world end
	return nil
end

local function refreshGroups()
	local world = getWorld()
	if world == nil or world.placement == nil or world.scenery_group == nil then
		groups = {}
		statusText = "Geen geladen zoo gevonden. Open eerst je zoo."
		return
	end
	local ok, ids = pcall(world.placement.GetAllPlacementPartHolderIDs, world.placement)
	if not ok or type(ids) ~= "table" then
		groups = {}
		statusText = "De game kon de groepenlijst niet uitlezen."
		return
	end
	local found = {}
	for _, id in ipairs(ids) do
		local committed = false
		pcall(function() committed = world.placement:HasCommittedData(id) end)
		if committed then
			local memberList
			local okMembers = pcall(function() memberList = world.scenery_group:GetEntitiesFromGroup(id) end)
			if okMembers and type(memberList) == "table" and #memberList > 0 then
				local name
				pcall(function() name = world.scenery_group:GetGroupName(id) end)
				found[#found + 1] = {id = id, name = name or "Groep", count = #memberList}
			end
		end
	end
	table.sort(found, function(a, b) return a.id < b.id end)
	groups = found
	pendingDeleteID = nil
	statusText = tostring(#groups) .. " groepen gevonden."
	trace(statusText)
end

local function waitFor(token)
	while token ~= nil and not api.undo.IsOperationComplete(token) do global.coroutine.yield() end
end

local function forcedDeleteGroup(groupID)
	local world = getWorld()
	if world == nil then error("Geen geladen zoo") end
	if not world.placement:HasCommittedData(groupID) then error("Groep bestaat niet meer") end
	local helper = global.require("Editors.Scenery.SceneryEditHelper")
	local hierarchy = world.editors:CreateUndoOperationsHierarchy()
	local composite = hierarchy:CreateCompositeObject({})
	local partSet = world.scenery:CreateBuildingPartSet()
	partSet:Add(groupID)
	pcall(function() composite:SetShouldIgnoreParkBoundary() end)
	helper.NonYielding_AddSelectionToDestroyIntoCompositeObject(hierarchy, composite, partSet)
	helper.Yielding_DestroyCompositeContents(world, hierarchy, composite)

	local changeList = hierarchy:GetFullUndoChangeList()
	local busyToken, previewToken = api.undo.PreviewChangeList(changeList)
	while previewToken == nil do
		waitFor(busyToken)
		global.coroutine.yield()
		busyToken, previewToken = api.undo.PreviewChangeList(changeList)
	end
	waitFor(busyToken)
	local canCommit = api.undo.CanCommitPreview(previewToken)
	while canCommit == nil do
		global.coroutine.yield()
		canCommit = api.undo.CanCommitPreview(previewToken)
	end
	-- Deliberately commit even when the game's boundary validation says no.
	-- This is only reached from the user's explicit Confirm forced delete click.
	local commitToken = api.undo.CommitPreview(previewToken)
	waitFor(commitToken)
	api.undo.Checkpoint({})
	local deleted = not world.placement:HasCommittedData(groupID)
	refreshGroups()
	if deleted then
		statusText = "Groep " .. tostring(groupID) .. " geforceerd verwijderd."
	else
		statusText = "De game blokkeerde ook de geforceerde verwijdering van groep " .. tostring(groupID) .. "."
	end
end

local function startDelete(groupID)
	if activeJob ~= nil then return end
	statusText = "Groep " .. tostring(groupID) .. " wordt verwijderd..."
	activeJob = global.coroutine.create(function() forcedDeleteGroup(groupID) end)
end

local function startMove(groupID)
	local world = getWorld()
	if world == nil then statusText = "Geen geladen zoo gevonden."; return end
	local ok, err = pcall(function()
		local request = global.require("Editors.Scenery.ModeChangeRequestScenery"):new()
		request:Init()
		local partSet = world.scenery:CreateBuildingPartSet()
		partSet:Add(groupID)
		request:StartMovingProps(partSet, nil, groupID, false, true)
		request:PerformModeChange()
		statusText = "Verplaats groep " .. tostring(groupID) .. "; plaats hem op een veilige plek en bevestig."
	end)
	if not ok then statusText = "Verplaatsen mislukt: " .. tostring(err) end
end

function manager.Draw(self)
	local imgui = ImGui
	if imgui == nil then return end
	imgui.Text("Groepenbeheer")
	imgui.Text("Verplaatsen start de normale plaatsmodus. Geforceerd verwijderen vraagt eerst om bevestiging.")
	if imgui.Button("Vernieuw groepenlijst") then refreshGroups() end
	imgui.SameLine()
	local changed, newID = imgui.InputInt("Zoek groep-ID", groupSearchID)
	if changed then groupSearchID = newID end
	imgui.Separator()
	imgui.Text(statusText)
	if activeJob ~= nil then
		local ok, err = global.coroutine.resume(activeJob)
		if not ok then
			statusText = "Verwijderen mislukt: " .. tostring(err)
			trace(statusText)
			activeJob = nil
		elseif global.coroutine.status(activeJob) == "dead" then
			activeJob = nil
		end
	end
	for _, row in ipairs(groups) do
		if groupSearchID <= 0 or row.id == groupSearchID then
			imgui.Text("Groep " .. tostring(row.id) .. " — " .. tostring(row.name) .. " (" .. tostring(row.count) .. " objecten)")
			if pendingDeleteID == row.id then
				if imgui.Button("BEVESTIG GEFORCEERD VERWIJDEREN##" .. tostring(row.id)) then startDelete(row.id) end
				imgui.SameLine()
				if imgui.Button("Annuleer##" .. tostring(row.id)) then pendingDeleteID = nil end
			else
				if imgui.Button("Verplaatsen##" .. tostring(row.id)) then startMove(row.id) end
				imgui.SameLine()
				if imgui.Button("Verwijderen...##" .. tostring(row.id)) then pendingDeleteID = row.id end
			end
		end
	end
end

local function ensureWindow()
	if groupWindow ~= nil or api == nil or api.debugui == nil or type(api.debugui.CreateMethodWindow) ~= "function" then return end
	local ok, window = pcall(api.debugui.CreateMethodWindow, "Expanded Borders — Groepen", "Game", "Expanded Borders", manager, manager.Draw)
	if ok then
		groupWindow = window
		refreshGroups()
		trace("Groepenvenster geopend")
	else
		trace("Groepenvenster kon niet worden geopend")
	end
end

local function patchBaseEditMode(baseEditMode)
	if baseEditModePatched or type(baseEditMode) ~= "table" or type(baseEditMode.Init) ~= "function" then return end
	local originalInit = baseEditMode.Init
	baseEditMode.Init = function(self, ...)
		local result = originalInit(self, ...)
		pcall(ensureWindow)
		return result
	end
	baseEditModePatched = true
end

local function patchWorldApi()
	if boundaryHookInstalled or api == nil or api.world == nil or type(api.world.GetWorldAPIs) ~= "function" then return end
	local original = api.world.GetWorldAPIs
	local ok = pcall(function()
		api.world.GetWorldAPIs = function(...)
			local world = original(...)
			if world ~= nil then expandPark(world.park) end
			return world
		end
	end)
	boundaryHookInstalled = ok
end

local function onRequiredModule(name, loaded)
	if name == "editors.shared.baseeditmode" or name == "Editors.Shared.BaseEditMode" then patchBaseEditMode(loaded) end
	return loaded
end

local function install()
	if not requireHookInstalled and global.package ~= nil then
		requireHookInstalled = true
		local originalRequire = global.require
		if type(originalRequire) == "function" then
			global.require = function(name, ...)
				return onRequiredModule(name, originalRequire(name, ...))
			end
		end
		local originalTryRequire = global.tryrequire
		if type(originalTryRequire) == "function" then
			global.tryrequire = function(name, ...)
				return onRequiredModule(name, originalTryRequire(name, ...))
			end
		end
		local loaded = global.package.loaded
		patchBaseEditMode(loaded["editors.shared.baseeditmode"] or loaded["Editors.Shared.BaseEditMode"])
	end
	patchWorldApi()
end

SandboxBorderFix.Install = install
SandboxBorderFix.AddContentToCall = function(_contentToCall) install() end
install()
