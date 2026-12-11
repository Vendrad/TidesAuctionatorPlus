local _, ns = ...

-- Full auction house scans with C_AuctionHouse.ReplicateItems, saved listing by listing so
-- an exporter outside the game can archive them. The addon only ever adds scans; the
-- exporter removes them once they're archived.
--
-- TidesAuctionatorPlusScans = {
--   version = 2,
--   itemList = { "itemString\tname\tquality\tlevel\tclassID\tsubclassID", ... }
--     Every item seen in any stored scan. Scans refer to items by their position here, so
--     the exporter must clear this list only together with the scans.
--   scans = { {
--     format = 2
--     start, finish: time() when the scan was requested and saved.
--     serverSeconds, readSeconds: how long the server took to reply, and the read after.
--     realm, faction, character
--     complete: false if the auction house closed before every listing was read.
--     total: listings the server reported. listings: listings read.
--     rows: distinct listings after merging identical ones. items: distinct items.
--     skipped: listings that couldn't be read. uncached: listings whose item had to load.
--     bytes: total length of data.
--     data: strings of about 16 KB. Each holds whole lines, each ending in "\n":
--       itemIndex:listing;listing;...
--     An item has one line, or several when it has many listings.
--     A listing is these comma-separated fields, where an empty field means the default
--     and empty fields at the end are left out:
--       count (1), buyout (0), timeLeft (unknown), n (1), minBid (0), bidAmount (0),
--       saleStatus (0), mine (0)
--     Prices are in copper for the whole stack. mine is 1 when the API returned an owner,
--     which it only does for your own auctions. n counts identical listings.
--   }, ... },
-- }
--
-- Version 1 stored one tab-separated row per listing with the full itemString, and an
-- "items" table keyed by itemString. Those scans are converted to format 2 at login, which
-- keeps every field.
--
-- TidesAuctionatorPlusDB.lastScanTime, .autoScan and .scanInterval (minutes) live in the
-- other variable, which the exporter never changes.

local FORMAT_VERSION = 2
local SERVER_INTERVAL = 15 * 60 -- the server allows one ReplicateItems per 15 minutes
local DEFAULT_INTERVAL = 15 -- minutes between automatic scans
local BATCH_SIZE = 500 -- listings read per frame
local CHUNK_BYTES = 16000
local LINE_BYTES = 4000 -- an item's listings start a new line after this
local REPLY_TIMEOUT = 90 -- seconds to wait for the server's reply
local LOAD_TIMEOUT = 30 -- seconds to wait for uncached items once every index is read
local AUTO_DELAY = 2 -- seconds after the auction house opens

-- Listing fields, in saved order, with the value an empty field stands for.
local FIELD_DEFAULTS = { "1", "0", "", "1", "0", "0", "0", "0" }
local N_FIELD = 4

local PREFIX = "|cff33ff99Tides Auctionator Plus:|r "

local scans -- TidesAuctionatorPlusScans
local itemIndex = {} -- itemString -> position in scans.itemList
local scan -- the scan in progress, or nil
local auctionHouseOpen = false
local button

local events = CreateFrame("Frame")

local function Print(text, ...)
  print(PREFIX .. text:format(...))
end

local function Now()
  return debugprofilestop() / 1000
end

local function FormatBytes(bytes)
  if bytes >= 1024 * 1024 then
    return ("%.2f MB"):format(bytes / 1024 / 1024)
  end
  return ("%d KB"):format(math.floor(bytes / 1024 + 0.5))
end

local function FormatAgo(seconds)
  if seconds < 90 then
    return ("%d s"):format(seconds)
  elseif seconds < 90 * 60 then
    return ("%d min"):format(math.floor(seconds / 60 + 0.5))
  end
  return ("%.1f h"):format(seconds / 3600)
end

local function SecondsSinceLastScan()
  local last = TidesAuctionatorPlusDB.lastScanTime
  return last and time() - last
end

local function AutoInterval()
  return (TidesAuctionatorPlusDB.scanInterval or DEFAULT_INTERVAL) * 60
end

local function StoredBytes()
  local total = 0
  for _, saved in ipairs(scans.scans) do
    total = total + (saved.bytes or 0)
  end
  return total
end

local function UpdateButton()
  if button then
    button:SetText(scan and "Scanning..." or "Full scan")
    button:SetEnabled(scan == nil)
  end
end

--------------------------------------------------------------------------------
-- Format

local function AddItem(itemString, name, quality, level, classID, subclassID)
  table.insert(scans.itemList, table.concat({
    itemString, name or "", quality or "", level or "", classID or "", subclassID or "",
  }, "\t"))
  itemIndex[itemString] = #scans.itemList
  return #scans.itemList
end

local function GetItemIndex(itemString, name, quality, level, itemID)
  return itemIndex[itemString]
    or AddItem(itemString, name, quality, level, select(6, C_Item.GetItemInfoInstant(itemID)))
end

-- fields holds the listing's values as strings, with n left out.
local function EncodeListing(fields, n)
  fields[N_FIELD] = n
  local last = 0
  for i, default in ipairs(FIELD_DEFAULTS) do
    if fields[i] == default then
      fields[i] = ""
    else
      last = i
    end
  end
  return table.concat(fields, ",", 1, last)
end

-- order: distinct listing keys in the order first seen, each "itemIndex:fields" with fields
-- joined by ",". counts: key -> how many identical listings. Returns the chunks, their total
-- length and the number of distinct items.
local function BuildChunks(order, counts)
  local groups, itemOrder = {}, {}
  for _, key in ipairs(order) do
    local item, rest = key:match("^(%d+):(.*)$")
    local fields = { strsplit(",", rest) }
    local listing = EncodeListing(fields, tostring(counts[key]))
    local group = groups[item]
    if group then
      group[#group + 1] = listing
    else
      groups[item] = { listing }
      itemOrder[#itemOrder + 1] = item
    end
  end

  local chunks, parts, size, total = {}, {}, 0, 0
  local function AddLine(line)
    parts[#parts + 1] = line
    size = size + #line
    if size >= CHUNK_BYTES then
      chunks[#chunks + 1] = table.concat(parts)
      total = total + size
      parts, size = {}, 0
    end
  end

  -- An item with many listings takes several lines, so no chunk gets much longer than
  -- CHUNK_BYTES.
  for _, item in ipairs(itemOrder) do
    local listings, first, length = groups[item], 1, 0
    for i, listing in ipairs(listings) do
      length = length + #listing + 1
      if length >= LINE_BYTES or i == #listings then
        AddLine(item .. ":" .. table.concat(listings, ";", first, i) .. "\n")
        first, length = i + 1, 0
      end
    end
  end
  if size > 0 then
    chunks[#chunks + 1] = table.concat(parts)
    total = total + size
  end
  return chunks, total, #itemOrder
end

-- Rewrites a version 1 scan in format 2. Every field is kept.
local function ConvertScan(saved, oldItems)
  local order, counts = {}, {}
  for _, chunk in ipairs(saved.data) do
    for row in chunk:gmatch("[^\n]+") do
      local itemString, count, buyout, minBid, bidAmount, timeLeft, saleStatus, mine, n =
        strsplit("\t", row)
      local index = itemIndex[itemString]
        or AddItem(itemString, strsplit("\t", oldItems[itemString] or ""))
      local key = table.concat({ index, ":", count, ",", buyout, ",", timeLeft, ",,", minBid, ",",
        bidAmount, ",", saleStatus, ",", mine })
      if counts[key] then
        counts[key] = counts[key] + tonumber(n)
      else
        counts[key] = tonumber(n)
        order[#order + 1] = key
      end
    end
  end
  saved.data, saved.bytes, saved.items = BuildChunks(order, counts)
  saved.format = 2
end

local function UpgradeScans()
  for index, entry in ipairs(scans.itemList) do
    itemIndex[entry:match("^[^\t]*")] = index
  end
  if scans.items then
    for _, saved in ipairs(scans.scans) do
      if not saved.format then
        ConvertScan(saved, scans.items)
      end
    end
    scans.items = nil
  end
  scans.version = FORMAT_VERSION
end

--------------------------------------------------------------------------------
-- Saving

local function Finish(complete)
  local current = scan
  if not current or current.done then
    return
  end
  current.done = true
  scan = nil
  if current.loadTimer then
    current.loadTimer:Cancel()
  end

  -- Listings whose item never loaded.
  local skipped = current.skipped + current.waiting
  local data, bytes, items = BuildChunks(current.order, current.counts)
  local readSeconds = Now() - current.readyAt

  table.insert(scans.scans, {
    format = FORMAT_VERSION,
    start = current.start,
    finish = time(),
    serverSeconds = current.serverSeconds,
    readSeconds = readSeconds,
    realm = GetRealmName(),
    faction = UnitFactionGroup("player"),
    character = UnitName("player"),
    complete = complete,
    total = current.total,
    listings = current.listings,
    rows = #current.order,
    items = items,
    skipped = skipped,
    uncached = current.uncached,
    bytes = bytes,
    data = data,
  })

  Print("%s scan saved: %d listings in %d rows, %s. Server replied in %.1f s, read took %.1f s.",
    complete and "Full" or "|cffff8000Partial|r", current.listings, #current.order,
    FormatBytes(bytes), current.serverSeconds, readSeconds)
  Print("Details: %d listings reported, %d skipped, %d had to load, %d had an owner, %d had no link."
    .. " Stored: %d scans, %s.", current.total, skipped, current.uncached, current.withOwner,
    current.noLink, #scans.scans, FormatBytes(StoredBytes()))
  UpdateButton()
end

local function Cancel(reason)
  if scan then
    scan.done = true
    if scan.replyTimer then
      scan.replyTimer:Cancel()
    end
    scan = nil
  end
  events:UnregisterEvent("REPLICATE_ITEM_LIST_UPDATE")
  Print(reason)
  UpdateButton()
end

--------------------------------------------------------------------------------
-- Reading

local function AddListing(current, index, retry)
  local name, _, count, quality, _, level, _, minBid, _, buyout, bidAmount, _, _, owner, _,
    saleStatus, itemID, hasAllInfo = C_AuctionHouse.GetReplicateItemInfo(index)

  if not itemID then
    current.skipped = current.skipped + 1
    return
  end

  local link = C_AuctionHouse.GetReplicateItemLink(index)
  if not retry and (not hasAllInfo or not link) then
    -- A known glitch lists IDs that don't exist, which would never load.
    if not C_Item.DoesItemExistByID(itemID) then
      current.skipped = current.skipped + 1
      return
    end
    current.waiting = current.waiting + 1
    current.uncached = current.uncached + 1
    Item:CreateFromItemID(itemID):ContinueOnItemLoad(function()
      if current.done then
        return
      end
      current.waiting = current.waiting - 1
      AddListing(current, index, true)
      if current.allRead and current.waiting == 0 then
        Finish(true)
      end
    end)
    return
  end

  local itemString = link and link:match("|H(item:[^|]+)|h")
  if not itemString then
    current.noLink = current.noLink + 1
    itemString = "item:" .. itemID
  end

  local mine = 0
  if owner and owner ~= "" then
    mine = 1
    current.withOwner = current.withOwner + 1
  end

  -- The fields of EncodeListing, with n left empty.
  local key = table.concat({
    GetItemIndex(itemString, name, quality, level, itemID), ":",
    count or 1, ",",
    buyout or 0, ",",
    C_AuctionHouse.GetReplicateItemTimeLeft(index) or "", ",,",
    minBid or 0, ",",
    bidAmount or 0, ",",
    saleStatus or 0, ",",
    mine,
  })

  local counts = current.counts
  if counts[key] then
    counts[key] = counts[key] + 1
  else
    counts[key] = 1
    current.order[#current.order + 1] = key
  end
  current.listings = current.listings + 1
end

local function ReadBatch(current)
  if current.done then
    return
  end
  local last = math.min(current.nextIndex + BATCH_SIZE, current.total) - 1
  for index = current.nextIndex, last do
    AddListing(current, index, false)
  end
  current.nextIndex = last + 1

  if current.nextIndex < current.total then
    C_Timer.After(0, function()
      ReadBatch(current)
    end)
  elseif current.waiting == 0 then
    Finish(true)
  else
    current.allRead = true
    current.loadTimer = C_Timer.NewTimer(LOAD_TIMEOUT, function()
      Finish(true)
    end)
  end
end

local function OnReply()
  local current = scan
  if not current or current.readyAt then
    return
  end
  events:UnregisterEvent("REPLICATE_ITEM_LIST_UPDATE")
  current.replyTimer:Cancel()

  current.readyAt = Now()
  current.serverSeconds = current.readyAt - current.requestedAt
  current.total = C_AuctionHouse.GetNumReplicateItems()
  if current.total == 0 then
    Cancel("The server replied with no listings, so nothing was saved.")
    return
  end
  Print("The server sent %d listings. Reading them...", current.total)
  ReadBatch(current)
end

--------------------------------------------------------------------------------
-- Starting

-- source is "auto", "button", "command" or "force".
function ns.StartScan(source)
  if scan then
    if source ~= "auto" then
      Print("A scan is already running.")
    end
    return
  end
  if not auctionHouseOpen then
    Print("Open the auction house first.")
    return
  end

  local since = SecondsSinceLastScan()
  if since and source == "auto" and since < math.max(AutoInterval(), SERVER_INTERVAL) then
    return
  end
  if since and since < SERVER_INTERVAL and source ~= "force" and source ~= "auto" then
    Print("The last scan was %s ago. The server allows one every 15 minutes, so try again in %s,"
      .. " or type /tap scan force to try anyway.", FormatAgo(since), FormatAgo(SERVER_INTERVAL - since))
    return
  end

  scan = {
    start = time(),
    requestedAt = Now(),
    order = {},
    counts = {},
    nextIndex = 0,
    listings = 0,
    skipped = 0,
    waiting = 0,
    uncached = 0,
    withOwner = 0,
    noLink = 0,
  }
  local current = scan
  current.replyTimer = C_Timer.NewTimer(REPLY_TIMEOUT, function()
    if scan == current and not current.readyAt then
      Cancel(("No reply from the server after %d seconds. It allows one full scan every 15"
        .. " minutes, and another addon may have used it."):format(REPLY_TIMEOUT))
    end
  end)

  TidesAuctionatorPlusDB.lastScanTime = current.start
  events:RegisterEvent("REPLICATE_ITEM_LIST_UPDATE")
  C_AuctionHouse.ReplicateItems()
  Print("Full scan requested. The server can take a minute, and the game may pause when the data arrives.")
  UpdateButton()
end

local function ShowStatus()
  local since = SecondsSinceLastScan()
  Print("Last scan: %s. Auto scan: %s, every %d min. Stored: %d scans, %s, %d items.",
    since and (FormatAgo(since) .. " ago") or "never",
    TidesAuctionatorPlusDB.autoScan == false and "off" or "on", AutoInterval() / 60,
    #scans.scans, FormatBytes(StoredBytes()), #scans.itemList)
  if scan then
    Print("A scan is running: %s.", scan.readyAt
      and ("%d of %d read"):format(scan.nextIndex, scan.total) or "waiting for the server")
  end
end

local USAGE = "Commands: /tap scan, /tap scan force, /tap scan status, /tap scan auto on|off,"
  .. " /tap scan every <minutes>"

-- /tap scan [force | status | auto on | auto off | every <minutes>]
function ns.ScanCommand(args)
  local minutes = tonumber(args:match("^every%s+(%d+)$"))
  if args == "" then
    ns.StartScan("command")
  elseif args == "force" then
    ns.StartScan("force")
  elseif args == "status" then
    ShowStatus()
  elseif args == "auto on" or args == "auto off" then
    TidesAuctionatorPlusDB.autoScan = args == "auto on"
    Print("Auto scan when the auction house opens is %s.", args == "auto on" and "on" or "off")
  elseif minutes then
    minutes = math.max(minutes, SERVER_INTERVAL / 60)
    TidesAuctionatorPlusDB.scanInterval = minutes
    Print("Automatic scans now run at most every %d minutes.", minutes)
  else
    Print(USAGE)
  end
end

-- Sits just above the auction house window's top right corner.
local function CreateButton()
  local parent = AuctionHouseFrame
  if button or not parent then
    return
  end
  button = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  button:SetSize(90, 22)
  button:SetPoint("BOTTOMRIGHT", parent, "TOPRIGHT", -4, 2)
  button:SetScript("OnClick", function()
    ns.StartScan("button")
  end)
  button:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:SetText("Full auction house scan")
    local since = SecondsSinceLastScan()
    GameTooltip:AddLine(since and ("Last scan " .. FormatAgo(since) .. " ago.") or "No scans yet.", 1, 1, 1)
    if since and since < SERVER_INTERVAL then
      GameTooltip:AddLine("Next one allowed in " .. FormatAgo(SERVER_INTERVAL - since) .. ".", 1, 1, 1)
    end
    GameTooltip:AddLine(("%d scans stored, %s."):format(#scans.scans, FormatBytes(StoredBytes())), 1, 1, 1)
    GameTooltip:Show()
  end)
  button:SetScript("OnLeave", GameTooltip_Hide)
  UpdateButton()
end

events:SetScript("OnEvent", function(_, event)
  if event == "REPLICATE_ITEM_LIST_UPDATE" then
    OnReply()
  elseif event == "AUCTION_HOUSE_SHOW" then
    auctionHouseOpen = true
    CreateButton()
    if TidesAuctionatorPlusDB.autoScan ~= false then
      C_Timer.After(AUTO_DELAY, function()
        if auctionHouseOpen then
          ns.StartScan("auto")
        end
      end)
    end
  elseif event == "AUCTION_HOUSE_CLOSED" then
    auctionHouseOpen = false
    if scan and scan.readyAt then
      Finish(false)
    elseif scan then
      Cancel("The auction house closed before the server replied, so the scan was cancelled.")
    end
  end
end)

-- Must run after saved variables have loaded.
function ns.InitScanner()
  TidesAuctionatorPlusScans = TidesAuctionatorPlusScans or {}
  scans = TidesAuctionatorPlusScans
  scans.scans = scans.scans or {}
  scans.itemList = scans.itemList or {}
  UpgradeScans()

  events:RegisterEvent("AUCTION_HOUSE_SHOW")
  events:RegisterEvent("AUCTION_HOUSE_CLOSED")
end
