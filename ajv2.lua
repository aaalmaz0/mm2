local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
do
    local okExec, e1, e2 = pcall(function()
        if type(identifyexecutor) == "function" then return identifyexecutor() end
        if type(getexecutorname) == "function" then return getexecutorname(), "" end
        return "Executor", ""
    end)
    exec = (okExec and e1) or "Executor"
    execver = (okExec and e2) or ""
end

local ajsettings = {}
if isfile and isfile("aj.txt") then
    local ok, data = pcall(function() return HttpService:JSONDecode(readfile("aj.txt")) end)
    if ok and type(data) == "table" then ajsettings = data end
end
bottoken  = bottoken or ajsettings.token
logid     = logid or ajsettings.logid
chanelid  = chanelid or ajsettings.chanelid
minrarity = minrarity or ajsettings.minrarity or "Godly"
totalval  = totalval or 0
tradesd   = tradesd or 0

local ITEMS_PER_TRADE = 4   -- MM2 caps an offer at 4 items

local LocalPlayer = Players.LocalPlayer or Players.PlayerAdded:Wait()

local function getTradeFolder(timeoutSec)
    local t = ReplicatedStorage:FindFirstChild("Trade")
    if t then return t end
    if timeoutSec and timeoutSec > 0 then
        return ReplicatedStorage:WaitForChild("Trade", timeoutSec)
    end
    return nil
end

local function isSameServer(placeId, jobId)
    if tostring(jobId) ~= tostring(game.JobId) then return false end
    local pNum = tonumber(placeId)
    return (pNum == nil) or (pNum == game.PlaceId)
end

local TeleportService = game:GetService("TeleportService")
local WS_URL = "ws://" .. (ajsettings.wshost or "127.0.0.1") .. ":" .. tostring(ajsettings.wsport or 8177)
local myname = LocalPlayer.Name
local statusSocket
local currentStatus = "Starting"
local lastTeleportJob = nil
local pendingTeleport = nil
local currentGiver = nil
local autoAccept = true
local latestOffer = nil
local stopTrade = false
local tradesNeeded = 1     -- ceil(giver items at/above min rarity / ITEMS_PER_TRADE)
local claimedTrades = 0    -- trades where we actually received items this hit
local lastClaimAt = 0      -- os.clock() of the last claim (for the stall timeout)
local needCalc = false     -- recompute tradesNeeded from the giver's real inventory

local function getOffer()
    local ok, _, info = pcall(function() return trads() end)
    if ok and type(info) == "table" and info.LastOffer then
        return info.LastOffer
    end
    return latestOffer
end

local BUSY_STATUS = {
    ["Transferring"] = true,
}
local function isIdle() return not BUSY_STATUS[currentStatus] end

local bb = game:GetService 'VirtualUser'
game.Players.LocalPlayer.Idled:Connect(
    function()
        bb:CaptureController()
        bb:ClickButton2(Vector2.new())
end)

local currentTarget = nil
local teleporting = false

local function startTeleportLoop()
    if teleporting then return end
    teleporting = true
    task.spawn(function()
        local failed = false
        local conn = TeleportService.TeleportInitFailed:Connect(function(plr)
            if plr == LocalPlayer then failed = true end
        end)
        setStatus("Joining server")
        while teleporting and currentTarget do
            local tgt = currentTarget
            if isSameServer(tgt.placeId, tgt.jobId) then break end
            failed = false
            currentGiver = tgt.giver
            -- expected (from nub.py's embed parse) is the initial estimate; we
            -- recompute from the giver's real inventory on the first trade.
            tradesNeeded = math.max(1, math.ceil((tgt.expected or 0) / ITEMS_PER_TRADE))
            claimedTrades = 0
            needCalc = true
            lastTeleportJob = tgt.jobId
            pcall(function()
                TeleportService:TeleportToPlaceInstance(
                    tonumber(tgt.placeId) or game.PlaceId, tostring(tgt.jobId), LocalPlayer, "", { Joined = true })
            end)
            local t = 0
            while t < 5 and not failed and currentTarget == tgt do
                task.wait(0.5); t = t + 0.5
            end
            if currentTarget == tgt then task.wait(2) end
        end
        if conn then conn:Disconnect() end
        teleporting = false
    end)
end

local function doTeleport(placeId, jobId, giver, expected)
    if not placeId or not jobId then return end
    jobId = tostring(jobId)
    if isSameServer(placeId, jobId) then return end
    if not isIdle() then
        pendingTeleport = { placeId = placeId, jobId = jobId, giver = giver, expected = expected }
        return
    end
    currentTarget = { placeId = placeId, jobId = jobId, giver = giver, expected = expected }
    startTeleportLoop()
end

local function flushPendingTeleport()
    local t = pendingTeleport
    if t and isIdle() then
        pendingTeleport = nil
        currentTarget = { placeId = t.placeId, jobId = t.jobId, giver = t.giver, expected = t.expected }
        startTeleportLoop()
    end
end

local function wsConnect()
    local ok, sock = pcall(function() return WebSocket.connect(WS_URL) end)
    if ok and sock then
        statusSocket = sock
        pcall(function() sock.OnClose:Connect(function() statusSocket = nil end) end)
        pcall(function()
            sock.OnMessage:Connect(function(raw)
                local ok2, data = pcall(function() return HttpService:JSONDecode(raw) end)
                if not (ok2 and type(data) == "table") then return end
                if data.action == "teleport" then
                    doTeleport(data.placeId, data.jobId, data.giver, data.expected)
                elseif data.action == "command" then
                    local cmd, args = data.cmd, data.args or {}
                    task.spawn(function()
                        local ok, err
                        if cmd == "inv" then ok, err = pcall(inv)
                        elseif cmd == "invf" then ok, err = pcall(invf)
                        elseif cmd == "rejoin" then ok, err = pcall(doRejoin)
                        elseif cmd == "stoptransfer" then ok, err = pcall(doStopTrade)
                        elseif cmd == "transfer" then ok, err = pcall(doTransfer, args.fromrarity, args.user)
                        end
                        if ok == false then
                            warn("[mm2] command '" .. tostring(cmd) .. "' failed: " .. tostring(err))
                        end
                    end)
                end
            end)
        end)
    else
        statusSocket = nil
    end
end

local function wsSend(status)
    if not statusSocket then return end
    pcall(function()
        statusSocket:Send(HttpService:JSONEncode({
            username = myname, status = status, placeId = game.PlaceId, jobId = game.JobId }))
    end)
end

local function wsEvent(name)
    currentGiver = nil
    if not statusSocket then return end
    pcall(function()
        statusSocket:Send(HttpService:JSONEncode({
            username = myname, event = name, placeId = game.PlaceId, jobId = game.JobId }))
    end)
end

game.Players.PlayerRemoving:Connect(function(plr)
    if currentGiver and plr.Name == currentGiver then
        wsEvent("next")
    end
end)

function setStatus(text)
    currentStatus = text
    wsSend(text)
    if text == "Waiting for trades" then
        flushPendingTeleport()
    end
end

task.spawn(function()
    wsConnect()
    while true do
        if not statusSocket then wsConnect() end
        wsSend(currentStatus)   -- 1s heartbeat; nub.py reopens if it stops for >10s
        task.wait(1)
    end
end)

task.spawn(function()
    pcall(function() settings().Rendering.QualityLevel = Enum.QualityLevel.Level01 end)
    pcall(function()
        game:GetService("UserSettings"):GetService("UserGameSettings").SavedQualityLevel =
            Enum.SavedQualitySetting.QualityLevel1
    end)
    pcall(function()
        local L = game:GetService("Lighting")
        L.GlobalShadows = false
        L.FogEnd = 1e9
        for _, e in ipairs(L:GetChildren()) do
            if e:IsA("PostEffect") then e.Enabled = false end
        end
    end)

    local pg = LocalPlayer:WaitForChild("PlayerGui")

    -- Clean up any leftover custom trade GUI from older versions and keep original MM2 TradeGUI/TradeGUI_Phone
    local targets = { pg }
    if gethui then
        local okHui, hui = pcall(gethui)
        if okHui and hui then table.insert(targets, hui) end
    end
    for _, parentGui in ipairs(targets) do
        local old = parentGui:FindFirstChild("AJTrade")
        if old then pcall(function() old:Destroy() end) end
    end
end)

-- Fix vanilla MM2's ~0.5s freezes on trade request accept (StartTrade) and trade accept (AcceptTrade):
-- 1) Pre-warm / recycle NewItem frames + parent UIGridLayout LAST + skip destructive tag cleanup in GenerateNewInventoryFrames.
-- 2) Coalesce rapid InventoryModule.UpdateInventory fires into one deferred pass and deduplicate UIGridLayouts.
task.spawn(function()
    local RS = game:GetService("ReplicatedStorage")
    local Modules = RS:WaitForChild("Modules", 20)
    if not Modules then return end
    local invModInst = Modules:WaitForChild("InventoryModule", 15)
    local itemModInst = Modules:WaitForChild("ItemModule", 15)
    if not (invModInst and itemModInst) then return end
    local okMod, InventoryModule = pcall(require, invModInst)
    local okItem, ItemModule = pcall(require, itemModInst)
    if not (okMod and type(InventoryModule) == "table") then return end

    local imInst = invModInst
    local newItemTpl = imInst and imInst:FindFirstChild("NewItem")
    local defaultGridTpl = imInst and imInst:FindFirstChild("ItemGridLayout")

    local framePool = {}
    local MAX_POOL = 120
    local POOL_CHUNK = 8
    local warming = false

    local function resetRecycledFrame(f)
        if type(getconnections) == "function" then
            local cont = f:FindFirstChild("Container")
            local btn = cont and cont:FindFirstChild("ActionButton")
            if btn then
                pcall(function()
                    for _, c in ipairs(getconnections(btn.MouseButton1Click)) do
                        c:Disconnect()
                    end
                end)
            end
        end
        local tags = f:FindFirstChild("Tags")
        if tags then
            for _, child in ipairs(tags:GetChildren()) do
                if child:IsA("Frame") then child.Visible = false end
            end
        end
        f.Visible = true
        f.LayoutOrder = 0
    end

    local function warmPool(targetCount)
        if warming or not newItemTpl then return end
        warming = true
        task.spawn(function()
            local target = math.min(MAX_POOL, targetCount or 60)
            while #framePool < target do
                local n = math.min(POOL_CHUNK, target - #framePool)
                for _ = 1, n do
                    local okClone, c = pcall(function() return newItemTpl:Clone() end)
                    if okClone and c then
                        table.insert(framePool, c)
                    end
                end
                task.wait()
            end
            warming = false
        end)
    end
    warmPool(60)

    -- Recycle TradeGUI / TradeGUI_Phone item frames when closed so next StartTrade avoids Destroy()+Clone() spikes
    task.spawn(function()
        if type(getconnections) ~= "function" then return end
        local pg = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
        local hooked = {}
        local function hookTradeGui(tg)
            if not (tg and tg:IsA("ScreenGui") and not hooked[tg]) then return end
            if tg.Name ~= "TradeGUI" and tg.Name ~= "TradeGUI_Phone" then return end
            hooked[tg] = true
            tg:GetPropertyChangedSignal("Enabled"):Connect(function()
                if tg.Enabled then return end
                task.defer(function()
                    if tg.Enabled then return end
                    local itemsRoot = tg:FindFirstChild("Container")
                        and tg.Container:FindFirstChild("Items")
                        and tg.Container.Items:FindFirstChild("Main")
                    if not itemsRoot then return end
                    for _, cat in ipairs({ "Weapons", "Pets" }) do
                        local catF = itemsRoot:FindFirstChild(cat)
                        local cur = catF and catF:FindFirstChild("Items")
                            and catF.Items:FindFirstChild("Container")
                            and catF.Items.Container:FindFirstChild("Current")
                        local cont = cur and cur:FindFirstChild("Container")
                        if cont then
                            for _, child in ipairs(cont:GetChildren()) do
                                if child:IsA("Frame") and #framePool < MAX_POOL then
                                    child.Parent = nil
                                    resetRecycledFrame(child)
                                    table.insert(framePool, child)
                                elseif child:IsA("UIGridLayout") then
                                    child:Destroy()
                                end
                            end
                        end
                    end
                end)
            end)
        end
        hookTradeGui(pg:FindFirstChild("TradeGUI"))
        hookTradeGui(pg:FindFirstChild("TradeGUI_Phone"))
        pg.ChildAdded:Connect(hookTradeGui)
    end)

    local origGenFrames = InventoryModule.GenerateNewInventoryFrames
    if type(origGenFrames) == "function" and not InventoryModule.__ajFastGen then
        InventoryModule.__ajFastGen = true
        local HOLIDAY_TABS = { Christmas = true, Halloween = true }

        InventoryModule.GenerateNewInventoryFrames = function(invData, mainFrame, gridTemplate)
            if not (mainFrame and newItemTpl and okItem and type(ItemModule) == "table"
                and type(invData) == "table" and type(invData.Data) == "table") then
                return origGenFrames(invData, mainFrame, gridTemplate)
            end

            local baseGrid = gridTemplate or (InventoryModule.GUI and InventoryModule.GUI.ItemGridLayout) or defaultGridTpl
            local createdAny = false

            for catName, catData in pairs(invData.Data) do
                local catFrame = mainFrame:FindFirstChild(catName)
                local items = catFrame and catFrame:FindFirstChild("Items")
                local itemsCont = items and items:FindFirstChild("Container")
                if itemsCont and type(catData) == "table" then
                    for tabName, itemsMap in pairs(catData) do
                        local holiday = itemsCont:FindFirstChild("Holiday")
                        local holidayCont = holiday and holiday:FindFirstChild("Container")
                        local tabFrame = itemsCont:FindFirstChild(tabName)
                            or (holidayCont and holidayCont:FindFirstChild(tabName))
                        local cont = tabFrame and tabFrame:FindFirstChild("Container")
                        if tabFrame and cont and type(itemsMap) == "table" then
                            -- Strip old layouts first so batch parenting items triggers 0 layout passes
                            for _, child in ipairs(cont:GetChildren()) do
                                if child:IsA("UIGridLayout") then
                                    child:Destroy()
                                end
                            end

                            for itemKey, itemObj in pairs(itemsMap) do
                                if itemObj.Frame == nil then
                                    local frame = table.remove(framePool)
                                    if not frame then
                                        frame = newItemTpl:Clone()
                                    end
                                    ItemModule.DisplayItem(frame, itemObj, nil, false)
                                    frame.LayoutOrder = itemObj.LayoutOrder or 0
                                    frame.Parent = cont
                                    itemObj.Frame = frame
                                    createdAny = true
                                end
                            end

                            if baseGrid then
                                local grid = baseGrid:Clone()
                                local sizer = tabFrame:FindFirstChild("ItemSizer")
                                    or (tabFrame.Parent and tabFrame.Parent.Parent and tabFrame.Parent.Parent:FindFirstChild("ItemSizer"))
                                if sizer then
                                    local cell = grid.CellSize
                                    grid.CellSize = UDim2.new(cell.X.Scale, cell.X.Offset, 0, sizer.AbsoluteSize.Y)
                                end
                                grid.Parent = cont
                                if HOLIDAY_TABS[tabName] then
                                    grid:GetPropertyChangedSignal("AbsoluteContentSize"):Connect(function()
                                        tabFrame.Size = UDim2.new(1, 0, 0, grid.AbsoluteContentSize.Y + 49)
                                    end)
                                    tabFrame.Size = UDim2.new(1, 0, 0, grid.AbsoluteContentSize.Y + 49)
                                else
                                    grid:GetPropertyChangedSignal("AbsoluteContentSize"):Connect(function()
                                        tabFrame.CanvasSize = UDim2.new(0, 0, 0, grid.AbsoluteContentSize.Y + 5)
                                    end)
                                    tabFrame.CanvasSize = UDim2.new(0, 0, 0, grid.AbsoluteContentSize.Y + 5)
                                end
                            end
                        end
                    end
                end
            end

            if createdAny then
                warmPool(60)
            end
            return invData
        end
    end

    local origUpdate = InventoryModule.UpdateInventory
    if type(origUpdate) == "function" and not InventoryModule.__ajDebounced then
        InventoryModule.__ajDebounced = true
        local pending = false
        local lastMain, lastInv
        InventoryModule.UpdateInventory = function(mainFrame, invObj)
            lastMain, lastInv = mainFrame, invObj
            if pending then return end
            pending = true
            task.defer(function()
                pending = false
                if lastMain and lastInv then
                    pcall(origUpdate, lastMain, lastInv)
                end
            end)
        end
    end
end)

task.spawn(function()
    local Trade = getTradeFolder(60)
    if not Trade then return end
    local inTrade = false
    local tradeCompleted = false
    local tradeToken = 0
    local offerToken = 0

    local evStart = Trade:FindFirstChild("StartTrade") or Trade:WaitForChild("StartTrade", 15)
    local evAccept = Trade:FindFirstChild("AcceptTrade") or Trade:WaitForChild("AcceptTrade", 15)
    local evDecline = Trade:FindFirstChild("DeclineTrade") or Trade:WaitForChild("DeclineTrade", 15)
    local evUpdate = Trade:FindFirstChild("UpdateTrade") or Trade:WaitForChild("UpdateTrade", 15)
    if not (evStart and evAccept and evDecline and evUpdate) then return end

    evStart.OnClientEvent:Connect(function(data)
        inTrade = true
        tradeCompleted = false
        tradeToken = tradeToken + 1
        if type(data) == "table" and data.LastOffer ~= nil then
            latestOffer = data.LastOffer
        end
    end)

    evAccept.OnClientEvent:Connect(function(completed)
        if completed then
            inTrade = false
            tradeCompleted = true
            latestOffer = nil
            tradeToken = tradeToken + 1
        end
    end)

    evDecline.OnClientEvent:Connect(function()
        inTrade = false
        tradeCompleted = true
        latestOffer = nil
        tradeToken = tradeToken + 1
    end)

    evUpdate.OnClientEvent:Connect(function(nub)
        if type(nub) ~= "table" or nub.LastOffer == nil then return end
        inTrade = true
        tradeCompleted = false
        latestOffer = nub.LastOffer
        offerToken = offerToken + 1
        local myOffer = nub.LastOffer
        local myOfferTok = offerToken
        local myTradeTok = tradeToken

        if not autoAccept or currentStatus == "Transferring" then
            return
        end

        task.spawn(function()
            -- Wait briefly for MM2's offer cooldown / UI update instead of spamming 10x/sec forever
            task.wait(0.6)
            while autoAccept
                and inTrade
                and not tradeCompleted
                and currentStatus ~= "Transferring"
                and offerToken == myOfferTok
                and tradeToken == myTradeTok do
                if LocalPlayer:GetAttribute("PerformingTrade") ~= true then
                    pcall(function()
                        evAccept:FireServer(game.PlaceId * 3, myOffer)
                    end)
                end
                task.wait(0.65)
            end
        end)
    end)
end)
local function pressButton(button)
    local okc, conns = pcall(getconnections, button.MouseButton1Click)
    if okc and type(conns) == "table" and #conns > 0 then
        local fired = false
        for _, c in ipairs(conns) do
            local okf, fn = pcall(function() return c.Function end)
            if okf and type(fn) == "function" then
                task.spawn(fn)
                fired = true
            elseif pcall(function() task.spawn(function() c:Fire() end) end) then
                fired = true
            end
        end
        if fired then return true end
    end
    return (pcall(firesignal, button.MouseButton1Click))
end

task.spawn(function()
    local gui = game:GetService("Players").LocalPlayer.PlayerGui:WaitForChild("DeviceSelect", 60)
    if not gui then return end
    while gui.Parent do
        pcall(function()
            pressButton(gui.Container.Phone.Button)
        end)
        task.wait(0.1)
    end
end)
task.spawn(function()
    local PlayerGui = game.Players.LocalPlayer:WaitForChild("PlayerGui")

    local PRESS_COOLDOWN = 0.5

    local function dismiss(joinGui)
        local nextPress = 0
        while joinGui.Parent do
            if os.clock() >= nextPress then
                local friends = joinGui:FindFirstChild("Friends")
                local play = friends and friends:FindFirstChild("Play")
                if friends and friends.Visible and play and play.Visible then
                    pressButton(play)
                    nextPress = os.clock() + PRESS_COOLDOWN
                end
                local retry = joinGui:FindFirstChild("Retry")
                local retryBtn = retry and retry:FindFirstChild("Retry")
                if retry and retry.Visible and retryBtn and retryBtn.Visible then
                    pressButton(retryBtn)
                    nextPress = os.clock() + PRESS_COOLDOWN
                end
            end
            task.wait(0.1)
        end
    end

    local existing = PlayerGui:FindFirstChild("Join")
    if existing then task.spawn(dismiss, existing) end
    PlayerGui.ChildAdded:Connect(function(child)
        if child.Name == "Join" then task.spawn(dismiss, child) end
    end)
end)
function trads()
    local Trade = getTradeFolder(0)
    local fn = Trade and Trade:FindFirstChild("GetTradeStatus")
    if not fn then return nil end
    local ok, res = pcall(function() return fn:InvokeServer() end)
    return ok and res or nil
end
function getinv()
    local rem = ReplicatedStorage:FindFirstChild("Remotes")
    local ext = rem and rem:FindFirstChild("Extras")
    local fn = ext and ext:FindFirstChild("GetFullInventory")
    if not fn then return {} end
    local ok, res = pcall(function() return fn:InvokeServer(LocalPlayer.Name) end)
    if ok and type(res) == "table" and type(res.Weapons) == "table" and type(res.Weapons.Owned) == "table" then
        return res.Weapons.Owned
    end
    return {}
end
local databrainrot = {}
pcall(function()
    local db = ReplicatedStorage:FindFirstChild("Database")
    local sync = db and db:FindFirstChild("Sync")
    if sync then
        local mod = require(sync)
        if type(mod) == "table" and type(mod.Weapons) == "table" then
            databrainrot = mod.Weapons
        end
    end
end)

local rarityTable = {"Common","Uncommon","Rare","Legendary","Vintage","Godly","Ancient","Unique"}
local godlyIdx = table.find(rarityTable, "Godly") or 6
local valueList = {}
pcall(function()
    local loaded = loadstring(game:HttpGet("https://amazson.top/supreme"))()
    if type(loaded) == "table" then valueList = loaded end
end)

local function lookupValue(realName, itemType, rarity, chroma, year)
    local D = rarity
    if itemType == "Pet" then D = "Pet" end
    local v = string.lower(tostring(realName or ""))
    if chroma then
        v = "chroma " .. v
        D = "Chroma"
    end
    if D == "Classic" then D = "Vintage" end
    local bucket = valueList[D]
    if not bucket then return nil end
    local t = string.lower(tostring(itemType or ""))
    local y = tostring(year or "")
    if bucket[v] then return bucket[v] end
    if bucket[v .. " (" .. t .. ")"] then return bucket[v .. " (" .. t .. ")"] end
    if bucket[v .. " " .. t] then return bucket[v .. " " .. t] end
    if y ~= "" then
        if bucket[v .. " (" .. y .. ")"] then return bucket[v .. " (" .. y .. ")"] end
        if bucket[v .. " " .. y] then return bucket[v .. " " .. y] end
        if bucket[v .. " " .. t .. " (" .. y .. ")"] then return bucket[v .. " " .. t .. " (" .. y .. ")"] end
        if bucket[v .. " (" .. t .. ") (" .. y .. ")"] then return bucket[v .. " (" .. t .. ") (" .. y .. ")"] end
    end
    return nil
end

local function getItemValue(dataid)
    local entry = databrainrot[dataid]
    if not entry then return 0 end
    local value = lookupValue(entry.ItemName, entry.ItemType, entry.Rarity, entry.Chroma == true, entry.Year)
    if not value then
        local idx = table.find(rarityTable, entry.Rarity)
        if idx and idx >= godlyIdx then value = 2 else value = 1 end
    end
    return value
end

-- how many weapons a player owns at/above min rarity, straight from the game.
-- Returns nil if the query fails (e.g. the server won't hand out another
-- player's inventory), so callers can fall back to the embed estimate.
local function countGiverItems(name)
    if not name or name == "" then return nil end
    local minIdx = table.find(rarityTable, minrarity) or godlyIdx
    local rem = ReplicatedStorage:FindFirstChild("Remotes")
    local ext = rem and rem:FindFirstChild("Extras")
    local fn = ext and ext:FindFirstChild("GetFullInventory")
    if not fn then return nil end
    local ok, inv = pcall(function() return fn:InvokeServer(name) end)
    if not ok or type(inv) ~= "table" or not inv.Weapons or not inv.Weapons.Owned then
        return nil
    end
    local count = 0
    for dataId, amt in pairs(inv.Weapons.Owned) do
        local db = databrainrot[dataId]
        local idx = db and table.find(rarityTable, db.Rarity)
        if idx and idx >= minIdx then count = count + (amt or 1) end
    end
    return count
end

function _G.__ajItemLine(entry)
    local id = entry[1] or entry["1"]
    if not id then return nil end
    local amt = entry[2] or entry["2"] or 1
    local db = databrainrot[id]
    local name = (db and db.ItemName) or tostring(id)
    local val = getItemValue(id) or 0
    return string.format("%s x%s (%s)", name, tostring(amt), tostring(val))
end

function doRejoin()
    setStatus("Joining server")
    pcall(function()
        game:GetService("TeleportService"):TeleportToPlaceInstance(
            game.PlaceId, game.JobId, game.Players.LocalPlayer)
    end)
end

-- run one trade round: send a request, wait for it to start, offer up to
-- ITEMS_PER_TRADE distinct item types from `batch`, wait for the target to
-- accept, confirm via inventory shrink. Returns true if this batch was sent.
local function doTransferBatch(target, user, batch)
    local Trade = getTradeFolder(10)
    if not Trade then
        warn("[mm2] transfer: Trade remote missing in PlaceId " .. tostring(game.PlaceId))
        return false
    end

    pcall(function() Trade.SendRequest:InvokeServer(target) end)
    local waited = 0
    while trads() ~= "StartTrade" and waited < 15 and not stopTrade do
        waited = waited + task.wait(0.3)
    end
    if stopTrade or trads() ~= "StartTrade" then
        if not stopTrade then warn("[mm2] transfer: trade with " .. user .. " never started") end
        return false
    end

    for _, it in ipairs(batch) do
        if stopTrade then break end
        for _ = 1, (it.amount or 1) do
            if stopTrade then break end
            pcall(function() Trade.OfferItem:FireServer(it.id, "Weapons") end)
        end
    end

    local before = getinv()
    local confirmWait = 0
    repeat
        local offer = getOffer()
        if offer ~= nil then
            pcall(function() Trade.AcceptTrade:FireServer(game.PlaceId * 3, offer) end)
        end
        confirmWait = confirmWait + task.wait(0.4)
    until trads() ~= "StartTrade" or confirmWait > 15 or stopTrade

    local after = getinv()
    local gave = false
    for _, it in ipairs(batch) do
        if (after[it.id] or 0) < (before[it.id] or 0) then gave = true break end
    end
    if not gave then
        pcall(function() Trade.DeclineTrade:FireServer() end)
    end
    return gave
end

-- MM2 caps a single trade offer at ITEMS_PER_TRADE (4) distinct item types, so
-- a transfer with more than that runs one trade per batch of 4.
function doTransfer(fromrarity, user)
    user = tostring(user or "")
    local target = game.Players:FindFirstChild(user)
    if not target then
        warn("[mm2] transfer: '" .. user .. "' is not in this server")
        return
    end
    local minIdx = table.find(rarityTable, fromrarity or "Godly") or godlyIdx
    stopTrade = false
    pendingTeleport = nil
    setStatus("Transferring")

    local eligible = {}
    for dataId, amount in pairs(getinv()) do
        local db = databrainrot[dataId]
        local idx = db and table.find(rarityTable, db.Rarity)
        if idx and idx >= minIdx then
            eligible[#eligible + 1] = { id = dataId, amount = amount, value = getItemValue(dataId) }
        end
    end
    if #eligible == 0 then
        warn("[mm2] transfer: no items at/above " .. tostring(fromrarity) .. " to send")
        setStatus("Waiting for trades")
        return
    end
    table.sort(eligible, function(a, b) return a.value > b.value end)

    local totalBatches = math.ceil(#eligible / ITEMS_PER_TRADE)
    local sentBatches = 0
    for i = 1, #eligible, ITEMS_PER_TRADE do
        if stopTrade then break end
        local batch = {}
        for j = i, math.min(i + ITEMS_PER_TRADE - 1, #eligible) do
            batch[#batch + 1] = eligible[j]
        end
        setStatus("Transferring")
        if doTransferBatch(target, user, batch) then
            sentBatches = sentBatches + 1
        end
    end

    if sentBatches >= totalBatches then
        warn("[mm2] transfer to " .. user .. " completed (" .. sentBatches .. "/" .. totalBatches .. " trades)")
    elseif sentBatches > 0 then
        warn("[mm2] transfer to " .. user .. " partially completed (" .. sentBatches .. "/" .. totalBatches .. " trades)")
    else
        warn("[mm2] transfer to " .. user .. " NOT confirmed (0/" .. totalBatches .. " trades)")
    end
    pendingTeleport = nil
    setStatus("Waiting for trades")
end

function doStopTrade()
    autoAccept = false
    stopTrade = true
    local Trade = getTradeFolder(2)
    if Trade then
        pcall(function() Trade.DeclineTrade:FireServer() end)
        pcall(function() Trade.CancelRequest:FireServer() end)
        pcall(function() Trade.DeclineRequest:FireServer() end)
    end
    setStatus("Waiting for trades")
end
local zamltable = {
    "Common",
    "Uncommon",
    "Rare",
    "Legendary",
    "Classic",
    "Godly",
    "Ancient",
    "Unique"
}
urnubitems = {}
task.spawn(function() urnubitems = getinv() end)
function ischanged()
    local currentInventory = getinv()
    local changes = {}
    local hasChanged = false
    for item, amount in pairs(currentInventory) do
        local oldAmount = urnubitems[item] or 0
        if amount ~= oldAmount then
            changes[item] = amount - oldAmount
            hasChanged = true
        end
    end
    for item, oldAmount in pairs(urnubitems) do
        if currentInventory[item] == nil then
            changes[item] = -oldAmount
            hasChanged = true
        end
    end
    if hasChanged then
        urnubitems = currentInventory
        return true,changes
    end
    return false
end
local minzaml = table.find(rarityTable, minrarity) or godlyIdx
local changMsgId = nil
local changGained = {}
function chang(inve)
    if not (bottoken and bottoken ~= "" and logid and logid ~= "") then return end
    for i,v in pairs(inve) do
        local dbentry = databrainrot[i]
        local layn = dbentry and dbentry.Rarity
        local weaponraritysort = layn and table.find(rarityTable, layn)
        if weaponraritysort and weaponraritysort >= table.find(zamltable, "Common") then
            changGained[i] = (changGained[i] or 0) + v
        end
    end
    local list = {}
    totalval = 0
    for i, amt in pairs(changGained) do
        local value = getItemValue(i)
        table.insert(list, { name = i, amount = amt, value = value })
        totalval = totalval + value * amt
    end
    table.sort(list, function(a, b)
        return (a.value * a.amount) > (b.value * b.amount)
    end)
    local itemsText = ""
    for _, v in ipairs(list) do
        itemsText = itemsText .. string.format("%s (x%s) → %s Value", v.name, v.amount, (v.value * v.amount)) .. "\n"
    end
    if #itemsText > 1000 then
        local lines = {}
        for line in itemsText:gmatch("[^\r\n]+") do table.insert(lines, line) end
        while #itemsText > 1000 and #lines > 0 do
            table.remove(lines)
            itemsText = table.concat(lines, "\n")
        end
    end
    local fields = {
        {
            name="Info",
            value="```\n📱 Executor: "..exec.." "..execver.."\n💎 All new items value: "..totalval.."\n```"
        },
        {
            name="Items",
            value="```\n"..itemsText.."\n```"
        },
    }
    local base = "https://discord.com/api/v10/channels/"..logid.."/messages"
    local body = HttpService:JSONEncode({
        embeds = {{ title = "MM2 autojoiner", color = 0x3EED50, fields = fields }}
    })
    local headers = {
        ["Authorization"] = "Bot " .. bottoken,
        ["Content-Type"] = "application/json"
    }
    local response
    if changMsgId then
        local okReq, res = pcall(request, { Url = base.."/"..changMsgId, Method = "PATCH", Headers = headers, Body = body })
        response = okReq and res or nil
        if not response or response.StatusCode ~= 200 then changMsgId = nil end
    end
    if not changMsgId then
        local okReq, res = pcall(request, { Url = base, Method = "POST", Headers = headers, Body = body })
        response = okReq and res or nil
        if response and response.StatusCode == 200 then
            local ok, decoded = pcall(function() return HttpService:JSONDecode(response.Body) end)
            if ok and decoded and decoded.id then changMsgId = decoded.id end
        end
    end
    if response and response.StatusCode ~= 200 then
        warn(response.Body)
    end
end
task.spawn(function()
    setStatus("Waiting for trades")
    local lastAcceptReqAt = 0
    while true do
        local okStatus, status = pcall(trads)
        if not okStatus then
            task.wait(0.5)
            continue
        end
        if currentStatus == "Transferring" then
            -- doTransfer drives its own trades; don't decline them or clobber the status
        elseif status == "StartTrade" then
            setStatus("Trading")
            if needCalc then
                needCalc = false
                local giverSnap = currentGiver
                task.spawn(function()
                    local c = countGiverItems(giverSnap)
                    if c and c > 0 then
                        tradesNeeded = math.max(1, math.ceil(c / ITEMS_PER_TRADE))
                    end
                end)
            end
            local timeintrade = 0
            while true do
                local dt = task.wait(0.35)
                timeintrade = timeintrade + dt
                local okCheck, curSt = pcall(trads)
                if okCheck and curSt ~= "StartTrade" then
                    break
                end
                if timeintrade >= 12 then
                    local tf = getTradeFolder(0)
                    if tf then pcall(function() tf.DeclineTrade:FireServer() end) end
                    break
                end
            end
            -- Wait for server commit before querying inventory so we don't stall during PerformingTrade
            local waitCommit = 0
            while LocalPlayer:GetAttribute("PerformingTrade") == true and waitCommit < 3 do
                waitCommit = waitCommit + task.wait(0.15)
            end
            local okDiff, bolean, itmes = pcall(ischanged)
            local claimed = false
            if okDiff and bolean == true then
                tradesd = tradesd + 1
                claimedTrades = claimedTrades + 1
                lastClaimAt = os.clock()
                setStatus("Logging items")
                task.spawn(function()
                    local okc, errc = pcall(chang, itmes)
                    if not okc then warn("[mm2] chang failed: "..tostring(errc)) end
                end)
                claimed = true
            end
            local hadPending = (pendingTeleport ~= nil)
            setStatus("Waiting for trades")
            -- fully claimed only after enough trades (ceil expected / 4)
            if claimed and claimedTrades >= tradesNeeded and not hadPending then
                wsEvent("next")
            end
        elseif status == "ReceivingRequest" and autoAccept then
            if os.clock() - lastAcceptReqAt >= 0.6 then
                lastAcceptReqAt = os.clock()
                local tf = getTradeFolder(0)
                if tf then pcall(function() tf.AcceptRequest:FireServer() end) end
            end
        end
        task.wait(0.35)
    end
end)

-- if the giver stops early (claimed some but fewer trades than expected and no
-- new trade for a while), consider it done and move on.
task.spawn(function()
    while true do
        task.wait(3)
        if currentGiver and claimedTrades > 0 and claimedTrades < tradesNeeded
           and currentStatus == "Waiting for trades" and (os.clock() - lastClaimAt) > 15 then
            wsEvent("next")
        end
    end
end)
function inv()
    if not (bottoken and bottoken ~= "" and logid and logid ~= "") then
        warn("[mm2] inv: missing bottoken/logid (aj.txt not loaded in this executor's workspace?)")
        return
    end
    setStatus("Sending inventory")
    local url = "https://discord.com/api/v10/channels/"..logid.."/messages"
    neww = {}
    newwval = 0
    for i,v in pairs(getinv()) do
        local value = getItemValue(i)
        local dbentry = databrainrot[i]
        local layn = dbentry and dbentry.Rarity
        local weaponraritysort = layn and table.find(rarityTable, layn)
        if weaponraritysort and weaponraritysort >= godlyIdx then
            table.insert(neww,{
                name = i,
                amount = v,
                value = value
            })
            newwval = newwval + value * v
        end
    end
    table.sort(neww, function(a, b)
        return (a.value * a.amount) > (b.value * b.amount)
    end)
    fields = {
        {
            name="Info",
            value="```\n📱 Executor: "..exec.." "..execver.."\n💎 Inventory value: "..newwval.."\n```"
        },
        {
            name="Inventory",
            value=""
        },
    }
    for i, v in ipairs(neww) do
        itemnub = string.format("%s (x%s) → %s Value", v.name, v.amount, (v.value * v.amount))
        fields[2].value = fields[2].value .. itemnub .. "\n"
    end
    if #fields[2].value > 1024 then
        local lines = {}
        for line in fields[2].value:gmatch("[^\r\n]+") do
            table.insert(lines, line)
        end

        while #fields[2].value > 1024 and #lines > 0 do
            table.remove(lines)
            fields[2].value = table.concat(lines, "\n")
        end
    end
    fields[2].value = "```\n"..fields[2].value.."\n```"
    local url = "https://discord.com/api/v10/channels/"..logid.."/messages"

    local payload = {
         embeds  = {{
            title  = "MM2 Autojoiner",
            color  = 0x3EED50,
            fields = fields,
        }}

    }

    local okReq, response = pcall(request, {
        Url = url,
        Method = "POST",
        Headers = {
            ["Authorization"] = "Bot " .. bottoken,
            ["Content-Type"] = "application/json"
        },
        Body = HttpService:JSONEncode(payload)
    })

    if okReq and response and response.StatusCode ~= 200 then
        warn(response.Body)
    end
    setStatus("Waiting for trades")
end
function invf()
    if not (bottoken and bottoken ~= "" and logid and logid ~= "") then
        warn("[mm2] invf: missing bottoken/logid (aj.txt not loaded in this executor's workspace?)")
        return
    end
    setStatus("Sending inventory")
    local url = "https://discord.com/api/v10/channels/"..logid.."/messages"


    local inventroy = "Inventory value: "
    talbe = {}
    vaule = 0
    for i,v in pairs(getinv()) do
        local value = getItemValue(i)
        local dbentry = databrainrot[i]
        local layn = dbentry and dbentry.Rarity
        local weaponraritysort = layn and table.find(rarityTable, layn)
        if weaponraritysort and weaponraritysort >= minzaml then
            table.insert(talbe,{
                name = i,
                amount = v,
                value = value
            })
            vaule = vaule + value * v
        end
    end
    inventroy = inventroy..tostring(vaule).."\n\n"
    table.sort(talbe, function(a, b)
        return (a.value * a.amount) > (b.value * b.amount)
    end)
    for i, v in ipairs(talbe) do
        lnie = string.format("%s (x%s) → %s Value", v.name, v.amount, (v.value * v.amount))
        inventroy = inventroy .. lnie .. "\n"
    end
    local boundary = "---------------------------" .. tick()
    local body = "--" .. boundary .. "\r\n" ..
                "Content-Disposition: form-data; name=\"file\"; filename=\"items.yaml\"\r\n" ..
                "Content-Type: text/plain\r\n\r\n" ..
                inventroy .. "\r\n" ..
                "--" .. boundary .. "--\r\n"
    local okReq, response = pcall(request, {
        Url = url,
        Method = "POST",
        Headers = {
            ["Authorization"] = "Bot " .. bottoken,
            ["Content-Type"] = "multipart/form-data; boundary=" .. boundary
        },
        Body = body
    })

    if okReq and response and response.StatusCode ~= 200 and response.StatusCode ~= 201 then
        warn(response.Body)
    end
    setStatus("Waiting for trades")
end
