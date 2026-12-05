local _, ns = ...

-- Shows the total vendor value and total buyout price of the player's active auctions, at
-- the bottom of the default auction house's Auctions tab.

local TEXT_FORMAT = NORMAL_FONT_COLOR:WrapTextInColorCode("Vendor total:") .. " %s    "
  .. NORMAL_FONT_COLOR:WrapTextInColorCode("Buyout total:") .. " %s"

local frame

-- itemID -> true while we wait for the client to load the item.
local pending = {}

-- Also returns the IDs of items whose vendor price isn't loaded yet, as a set. Those aren't
-- included in the vendor total.
local function GetTotals()
  local vendorTotal, buyoutTotal = 0, 0
  local missing = {}

  for index = 1, C_AuctionHouse.GetNumOwnedAuctions() do
    local info = C_AuctionHouse.GetOwnedAuctionInfo(index)
    -- Sold auctions stay in the list until their gold is delivered.
    if info and info.status ~= Enum.AuctionStatus.Sold then
      local itemID = info.itemKey.itemID
      if info.itemLink then
        ns.RememberLink(info.itemLink)
      end
      local vendorPrice = ns.GetVendorPrice(info.itemLink or itemID)
      if vendorPrice then
        vendorTotal = vendorTotal + vendorPrice * info.quantity
      else
        missing[itemID] = true
      end

      -- buyoutAmount is for one item, and is nil on bid-only auctions.
      buyoutTotal = buyoutTotal + (info.buyoutAmount or 0) * info.quantity
    end
  end

  return vendorTotal, buyoutTotal, missing
end

local function UpdateTotals()
  if C_AuctionHouse.GetNumOwnedAuctions() == 0 then
    frame.Text:SetText("")
    return {}
  end

  local vendorTotal, buyoutTotal, missing = GetTotals()
  local vendorText = GetMoneyString(vendorTotal, true)
  if next(missing) then
    vendorText = vendorText .. "+" -- some vendor prices are still to be added
  end
  frame.Text:SetText(TEXT_FORMAT:format(vendorText, GetMoneyString(buyoutTotal, true)))

  return missing
end

-- Only used when the tab or its auctions change. Requesting again after each load result
-- would repeat forever if an item can't be loaded.
local function UpdateTotalsAndLoadItems()
  for itemID in pairs(UpdateTotals()) do
    if not pending[itemID] then
      pending[itemID] = true
      C_Item.RequestLoadItemDataByID(itemID)
    end
  end
end

local function OnEvent(self, event, itemID)
  if event == "ITEM_DATA_LOAD_RESULT" then
    if not pending[itemID] then
      return
    end
    pending[itemID] = nil
    if self:IsVisible() then
      UpdateTotals()
    end
  elseif self:IsVisible() then
    UpdateTotalsAndLoadItems()
  end
end

-- Must run after Blizzard_AuctionHouseUI has loaded.
function ns.InitTotals()
  local auctionsFrame = AuctionHouseFrame.AuctionsFrame
  local cancelButton = auctionsFrame and auctionsFrame.CancelAuctionButton
  if frame or not cancelButton then
    return
  end

  -- The cancel button is hidden on the Bids tab, which has its own controls in this space,
  -- so being its child hides the totals there too.
  frame = CreateFrame("Frame", nil, cancelButton)
  frame:SetSize(1, 1)
  frame:SetPoint("RIGHT", cancelButton, "LEFT", -10, 0)

  frame.Text = frame:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  frame.Text:SetPoint("RIGHT")

  frame:SetScript("OnShow", UpdateTotalsAndLoadItems)
  frame:SetScript("OnEvent", OnEvent)
  frame:RegisterEvent("OWNED_AUCTIONS_UPDATED")
  frame:RegisterEvent("ITEM_DATA_LOAD_RESULT")
end
