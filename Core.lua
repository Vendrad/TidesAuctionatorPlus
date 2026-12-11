local ADDON_NAME, ns = ...

ns.DEFAULT_THRESHOLD = 120

local DOT_SIZE = 8
local CIRCLE_MASK = "Interface\\CharacterFrame\\TempPortraitAlphaMask"

-- Distance of the dot from the row's right edge.
local AUCTIONATOR_OFFSET = -4 -- inside the empty margin after the last column
local BLIZZARD_BROWSE_OFFSET = -20 -- just left of the favourite star
local BLIZZARD_AUCTIONS_OFFSET = -1 -- inside the last column's 10px right padding

-- row frame -> { itemID, price, dot }. Rows are pooled and reused by the scroll lists.
local rows = setmetatable({}, { __mode = "k" })

-- itemID -> true while we wait for the client to load the item.
local pending = {}

-- Returns what a vendor pays for one of the item, or nil if it isn't loaded yet. Takes an
-- item ID or link.
function ns.GetVendorPrice(item)
  return (select(11, C_Item.GetItemInfo(item)))
end

local function IsBelowThreshold(price, vendorPrice)
  return price > 0 and vendorPrice > 0
    and price * 100 < vendorPrice * TidesAuctionatorPlusDB.thresholdPercent
end

local function CreateDot(row, offset)
  -- A raised child frame, because the table cells are drawn above the row's own textures.
  local dot = CreateFrame("Frame", nil, row)
  dot:SetSize(DOT_SIZE, DOT_SIZE)
  dot:SetPoint("RIGHT", row, "RIGHT", offset, 0)
  dot:SetFrameLevel(row:GetFrameLevel() + 10)
  dot:Hide()

  local texture = dot:CreateTexture(nil, "OVERLAY")
  texture:SetAllPoints()
  texture:SetColorTexture(1, 0.1, 0.1)

  local mask = dot:CreateMaskTexture()
  mask:SetAllPoints(texture)
  mask:SetTexture(CIRCLE_MASK, "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
  texture:AddMaskTexture(mask)

  return dot
end

local function RefreshRow(state)
  local vendorPrice = state.itemID and ns.GetVendorPrice(state.itemID)
  state.dot:SetShown(vendorPrice ~= nil and IsBelowThreshold(state.price, vendorPrice))
  return vendorPrice ~= nil
end

-- itemID and price (for one item) are nil when there is nothing to compare, for example
-- on "none available" rows and bid-only auctions.
local function UpdateRow(row, offset, itemID, price)
  local state = rows[row]
  if not state then
    state = { dot = CreateDot(row, offset) }
    rows[row] = state
  end

  state.itemID = price and itemID or nil
  state.price = price or 0

  if not RefreshRow(state) and state.itemID and not pending[state.itemID] then
    pending[state.itemID] = true
    C_Item.RequestLoadItemDataByID(state.itemID)
  end
end

-- Re-checks known rows: all of them, or only those showing the given item.
function ns.RefreshRows(itemID)
  for _, state in pairs(rows) do
    if itemID == nil or state.itemID == itemID then
      RefreshRow(state)
    end
  end
end

-- The functions below return the itemID and price of one row's data. Every price is for a
-- single item: on listings with a quantity, buyoutAmount and unitPrice are still per item.

-- Search results, which have the same fields in Auctionator and the default UI.
local function GetSearchResult(rowData)
  if rowData.itemKey and (rowData.totalQuantity or 0) > 0 then
    return rowData.itemKey.itemID, rowData.minPrice
  end
end

-- Auctionator's auction rows don't include an item ID, so use the item being viewed.
local function GetAuctionatorItemAuction(rowData)
  local itemKey = AuctionatorBuyItemFrame and AuctionatorBuyItemFrame.expectedItemKey
  return itemKey and itemKey.itemID, rowData.price
end

local function GetAuctionatorCommodityAuction(rowData)
  return AuctionatorBuyCommodityFrame and AuctionatorBuyCommodityFrame.expectedItemID, rowData.price
end

local function GetBlizzardItemAuction(rowData)
  return rowData.itemKey and rowData.itemKey.itemID, rowData.buyoutAmount
end

local function GetBlizzardCommodityAuction(rowData)
  return rowData.itemID, rowData.unitPrice
end

-- Rows copy their mixin when they are created, which only happens once the auction
-- house is opened, so hooking the mixin at load time is enough.
local function HookAuctionatorRows(mixin, getItemAndPrice)
  if mixin then
    hooksecurefunc(mixin, "Populate", function(row, rowData)
      if rowData then
        UpdateRow(row, AUCTIONATOR_OFFSET, getItemAndPrice(rowData))
      else
        UpdateRow(row, AUCTIONATOR_OFFSET)
      end
    end)
  end
end

local function HookBlizzardList(frame, offset, getItemAndPrice)
  local itemList = frame and frame.ItemList
  if not itemList or not itemList.ScrollBox then
    return
  end

  -- Each row's element data is its index into the results.
  ScrollUtil.AddInitializedFrameCallback(itemList.ScrollBox, function(_, row, index)
    local rowData = itemList.getEntry and itemList.getEntry(index)
    if rowData then
      UpdateRow(row, offset, getItemAndPrice(rowData))
    else
      UpdateRow(row, offset)
    end
  end, ns)
end

-- Auctionator's Shopping tab: search results, then the auctions for a clicked item.
local function HookAuctionator()
  HookAuctionatorRows(AuctionatorShoppingResultsRowMixin, GetSearchResult)
  HookAuctionatorRows(AuctionatorBuyItemRowMixin, GetAuctionatorItemAuction)
  HookAuctionatorRows(AuctionatorBuyCommodityRowMixin, GetAuctionatorCommodityAuction)
end

-- The default auction house's Buy tab (the same three lists), and the Auctions tab's totals.
local function HookBlizzard()
  if AuctionHouseFrame then
    HookBlizzardList(AuctionHouseFrame.BrowseResultsFrame, BLIZZARD_BROWSE_OFFSET, GetSearchResult)
    HookBlizzardList(AuctionHouseFrame.ItemBuyFrame, BLIZZARD_AUCTIONS_OFFSET, GetBlizzardItemAuction)
    HookBlizzardList(AuctionHouseFrame.CommoditiesBuyFrame, BLIZZARD_AUCTIONS_OFFSET, GetBlizzardCommodityAuction)
    ns.InitTotals()
  end
end

local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:RegisterEvent("ITEM_DATA_LOAD_RESULT")
events:SetScript("OnEvent", function(_, event, arg1)
  if event == "ITEM_DATA_LOAD_RESULT" then
    if pending[arg1] then
      pending[arg1] = nil
      ns.RefreshRows(arg1)
    end
  elseif arg1 == ADDON_NAME then
    TidesAuctionatorPlusDB = TidesAuctionatorPlusDB or {}
    if type(TidesAuctionatorPlusDB.thresholdPercent) ~= "number" then
      TidesAuctionatorPlusDB.thresholdPercent = ns.DEFAULT_THRESHOLD
    end

    ns.RegisterOptions()
    ns.InitHistory()
    ns.InitScanner()
    HookAuctionator()
    if C_AddOns.IsAddOnLoaded("Blizzard_AuctionHouseUI") then
      HookBlizzard()
    end
  elseif arg1 == "Blizzard_AuctionHouseUI" then
    HookBlizzard()
  end
end)
