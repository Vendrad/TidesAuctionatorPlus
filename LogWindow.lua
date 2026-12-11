local _, ns = ...

-- A window with two tabs, opened with /tap:
--   Sales log: every recorded sale and return, newest first.
--   Items: every item with sales or returns, with its counts and previous sale prices.

local DATE_FORMAT = "%d %b %Y %H:%M"
local SHORT_DATE_FORMAT = "%d %b %Y"
local ROW_HEIGHT = 20
local CELL_GAP = 8
local CELL_LEFT = 6 -- from the row's left edge to the first cell
local MAX_TOOLTIP_SALES = 15

local frame
local detailsTooltip
local views
local currentView

local function FormatMoney(amount)
  if amount then
    return GetMoneyString(amount, true)
  end
  return GRAY_FONT_COLOR:WrapTextInColorCode("-")
end

local function GetPriceEach(event)
  return event.price and math.floor(event.price / event.count + 0.5)
end

local function MatchesAny(filter, ...)
  if filter == "" then
    return true
  end
  for i = 1, select("#", ...) do
    local text = select(i, ...)
    if text and text:lower():find(filter, 1, true) then
      return true
    end
  end
  return false
end

local function AddDetail(label, value)
  detailsTooltip:AddDoubleLine(label, value, 1, 0.82, 0, 1, 1, 1)
end

local function AddNote(text)
  detailsTooltip:AddLine(text, 0.6, 0.6, 0.6, true)
end

local function NumberRows(rows)
  for index, row in ipairs(rows) do
    row.index = index
  end
  return rows
end

--------------------------------------------------------------------------------
-- Sales log tab
--------------------------------------------------------------------------------

local salesLog = {
  title = "Sales log",
  searchHint = "Search item, character or buyer",
  emptyText = "No sales or returns recorded yet.",
  columns = {
    { key = "date", title = "Date", width = 115 },
    { key = "item", title = "Item", width = 240 },
    { key = "result", title = "Result", width = 55 },
    { key = "count", title = "Qty", width = 35, justify = "RIGHT" },
    { key = "each", title = "Price each", width = 110, justify = "RIGHT" },
    { key = "money", title = "Received", width = 110, justify = "RIGHT" },
    { key = "character", title = "Character", width = 135 },
  },
}

-- Returns the matching events, newest first, as { name, event, index } rows.
function salesLog.GetRows(filter)
  local rows = {}
  for name, entry in pairs(TidesAuctionatorPlusDB.history) do
    for _, event in ipairs(entry.log or {}) do
      if MatchesAny(filter, name, event.character, event.buyer) then
        table.insert(rows, { name = name, event = event })
      end
    end
  end

  table.sort(rows, function(a, b)
    return a.event.time > b.event.time
  end)
  return NumberRows(rows)
end

function salesLog.GetSummary(rows)
  local sales, returns, received = 0, 0, 0
  for _, row in ipairs(rows) do
    if row.event.type == "sold" then
      sales = sales + 1
      received = received + (row.event.money or 0)
    else
      returns = returns + 1
    end
  end
  return ("Sales: %d    Returns: %d    Received: %s"):format(sales, returns, GetMoneyString(received, true))
end

function salesLog.FillRow(cells, data)
  local event = data.event
  cells.date:SetText(date(DATE_FORMAT, event.time))
  cells.item:SetText(data.name)
  cells.count:SetText(event.count)
  cells.character:SetText(event.character or "")
  if event.type == "sold" then
    cells.result:SetText(GREEN_FONT_COLOR:WrapTextInColorCode("Sold"))
    cells.each:SetText(FormatMoney(GetPriceEach(event)))
    cells.money:SetText(FormatMoney(event.money))
  else
    cells.result:SetText(RED_FONT_COLOR:WrapTextInColorCode("Unsold"))
    cells.each:SetText("")
    cells.money:SetText("")
  end
end

function salesLog.FillTooltip(data)
  local event = data.event
  if event.type == "sold" then
    AddDetail("Sold", date(DATE_FORMAT, event.time))
    AddDetail("Quantity", event.count)
    AddDetail("Sale price", FormatMoney(event.price))
    if event.count > 1 then
      AddDetail("Price each", FormatMoney(GetPriceEach(event)))
    end
    AddDetail("Deposit returned", FormatMoney(event.deposit))
    AddDetail("Auction house cut", FormatMoney(event.cut))
    AddDetail("Received", FormatMoney(event.money))
    AddDetail("Buyer", event.buyer or "-")
  else
    AddDetail("Returned unsold", date(DATE_FORMAT, event.time))
    AddDetail("Quantity", event.count)
  end
  AddDetail("Character", event.character or "-")
  if event.type == "sold" and not event.price then
    AddNote("The sale details hadn't loaded when this mail was collected.")
  end
end

--------------------------------------------------------------------------------
-- Items tab
--------------------------------------------------------------------------------

local items = {
  title = "Items",
  searchHint = "Search items",
  emptyText = "No items have sold or come back unsold yet.",
  -- sortBy names the row field a column's header sorts by. Numbers sort highest first on
  -- the first click, and names A to Z.
  columns = {
    { key = "item", title = "Item", width = 270, sortBy = "name" },
    { key = "sales", title = "Sales", width = 55, justify = "RIGHT", sortBy = "salesCount" },
    { key = "itemsSold", title = "Items sold", width = 70, justify = "RIGHT", sortBy = "itemsSold" },
    { key = "returns", title = "Returns", width = 55, justify = "RIGHT", sortBy = "returns" },
    { key = "rate", title = "Sell rate", width = 65, justify = "RIGHT", sortBy = "rate" },
    { key = "lastPrice", title = "Last price each", width = 120, justify = "RIGHT", sortBy = "lastPriceEach" },
    { key = "lastSold", title = "Last sold", width = 120, sortBy = "lastSoldTime" },
  },
}
items.sortColumn = items.columns[1]
items.sortDescending = false

-- Returns the item's logged sales, newest first.
local function GetSales(entry)
  local sales = {}
  local log = entry.log or {}
  for i = #log, 1, -1 do
    if log[i].type == "sold" then
      table.insert(sales, log[i])
    end
  end
  return sales
end

-- Returns the matching items, sorted by name.
function items.GetRows(filter)
  local rows = {}
  for name, entry in pairs(TidesAuctionatorPlusDB.history) do
    -- Some entries only hold a saved link.
    if (entry.sold or entry.unsold) and MatchesAny(filter, name) then
      local sales = GetSales(entry)
      local lastPriced
      for _, sale in ipairs(sales) do
        if sale.price then
          lastPriced = sale
          break
        end
      end
      local row = {
        name = name,
        entry = entry,
        sales = sales,
        lastPriced = lastPriced,
        salesCount = entry.sold and entry.sold.times or 0,
        itemsSold = entry.sold and entry.sold.items or 0,
        returns = entry.unsold and entry.unsold.times or 0,
        -- Unknown values are -1, so they sort below every known one.
        lastPriceEach = lastPriced and GetPriceEach(lastPriced) or -1,
        lastSoldTime = sales[1] and sales[1].time or -1,
      }
      local auctions = row.salesCount + row.returns
      row.rate = auctions > 0 and row.salesCount / auctions or -1
      table.insert(rows, row)
    end
  end

  local field, descending = items.sortColumn.sortBy, items.sortDescending
  table.sort(rows, function(a, b)
    if a[field] ~= b[field] then
      if descending then
        return a[field] > b[field]
      end
      return a[field] < b[field]
    end
    return a.name < b.name
  end)
  return NumberRows(rows)
end

function items.GetSummary(rows)
  local sales, returns = 0, 0
  for _, row in ipairs(rows) do
    sales = sales + row.salesCount
    returns = returns + row.returns
  end
  return ("Items: %d    Sales: %d    Returns: %d"):format(#rows, sales, returns)
end

function items.FillRow(cells, data)
  cells.item:SetText(data.name)
  cells.sales:SetText(data.salesCount)
  cells.itemsSold:SetText(data.itemsSold)
  cells.returns:SetText(data.returns)

  cells.rate:SetText(data.rate >= 0 and ("%d%%"):format(math.floor(data.rate * 100 + 0.5)) or "")

  cells.lastPrice:SetText(FormatMoney(data.lastPriced and GetPriceEach(data.lastPriced)))
  cells.lastSold:SetText(data.sales[1] and date(SHORT_DATE_FORMAT, data.sales[1].time)
    or GRAY_FONT_COLOR:WrapTextInColorCode("-"))
end

function items.FillTooltip(data)
  AddDetail("Sales", data.itemsSold ~= data.salesCount
    and ("%d (%d items)"):format(data.salesCount, data.itemsSold) or data.salesCount)
  AddDetail("Returns", data.returns)

  -- The average is per item, so stacks count by their size.
  local pricedItems, pricedTotal = 0, 0
  for _, sale in ipairs(data.sales) do
    if sale.price then
      pricedItems = pricedItems + sale.count
      pricedTotal = pricedTotal + sale.price
    end
  end
  if pricedItems > 0 then
    AddDetail("Average price each", FormatMoney(math.floor(pricedTotal / pricedItems + 0.5)))
  end

  if #data.sales == 0 then
    AddNote(data.salesCount > 0 and "Sales from before version 1.5.0 have no prices recorded." or "Not sold yet.")
    return
  end

  detailsTooltip:AddLine(" ")
  detailsTooltip:AddLine("Previous sales (price each)", 1, 0.82, 0)
  for i = 1, math.min(#data.sales, MAX_TOOLTIP_SALES) do
    local sale = data.sales[i]
    local when = date(SHORT_DATE_FORMAT, sale.time)
    if sale.count > 1 then
      when = ("%s  x%d"):format(when, sale.count)
    end
    detailsTooltip:AddDoubleLine(when, FormatMoney(GetPriceEach(sale)), 1, 1, 1, 1, 1, 1)
  end
  if #data.sales > MAX_TOOLTIP_SALES then
    AddNote(("And %d earlier sales, in the Sales log tab."):format(#data.sales - MAX_TOOLTIP_SALES))
  end
end

views = { salesLog, items }

--------------------------------------------------------------------------------
-- Shared list code
--------------------------------------------------------------------------------

-- Sold mail has no item link, so use one saved earlier, or the game's cache.
local function GetItemLink(name)
  local entry = TidesAuctionatorPlusDB.history[name]
  return entry and entry.link or select(2, C_Item.GetItemInfo(name))
end

-- Shows the row's details, with the item's own tooltip below them. Both go beside the
-- window, on whichever side has more room.
local function ShowRowTooltip(row)
  local onRight = UIParent:GetRight() - frame:GetRight() >= frame:GetLeft()
  local point, relativePoint, x = "TOPLEFT", "TOPRIGHT", 2
  if not onRight then
    point, relativePoint, x = "TOPRIGHT", "TOPLEFT", -2
  end

  local tooltip = detailsTooltip
  tooltip:SetOwner(row, "ANCHOR_NONE")
  tooltip:ClearAllPoints()
  tooltip:SetPoint(point, frame, relativePoint, x, 0)
  tooltip:SetText(row.data.name, 1, 1, 1)
  row.view.FillTooltip(row.data)
  tooltip:Show()

  local link = GetItemLink(row.data.name)
  if link then
    local belowPoint = point:gsub("TOP", "BOTTOM")
    GameTooltip:SetOwner(row, "ANCHOR_NONE")
    GameTooltip:ClearAllPoints()
    GameTooltip:SetPoint(point, tooltip, belowPoint, 0, -2)
    GameTooltip:SetHyperlink(link)
    GameTooltip:Show()
  end
end

local function HideRowTooltip()
  detailsTooltip:Hide()
  GameTooltip:Hide()
end

local function SetUpRow(row, view)
  row.view = view
  row.cells = {}
  local x = CELL_LEFT
  for _, column in ipairs(view.columns) do
    local cell = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    cell:SetPoint("LEFT", x, 0)
    cell:SetWidth(column.width)
    cell:SetJustifyH(column.justify or "LEFT")
    cell:SetWordWrap(false)
    row.cells[column.key] = cell
    x = x + column.width + CELL_GAP
  end

  row.Stripe = row:CreateTexture(nil, "BACKGROUND")
  row.Stripe:SetAllPoints()
  row.Stripe:SetColorTexture(1, 1, 1, 0.04)

  local highlight = row:CreateTexture(nil, "HIGHLIGHT")
  highlight:SetAllPoints()
  highlight:SetColorTexture(1, 1, 1, 0.1)

  row:SetScript("OnEnter", ShowRowTooltip)
  row:SetScript("OnLeave", HideRowTooltip)
end

local Refresh

-- Marks the sorted column's header with an arrow-like ^ or v.
local function UpdateHeaders(view)
  for _, column in ipairs(view.columns) do
    local text = column.title
    if column == view.sortColumn then
      text = WHITE_FONT_COLOR:WrapTextInColorCode(text .. (view.sortDescending and " v" or " ^"))
    end
    column.header:SetText(text)
  end
end

local function OnHeaderClick(button)
  local view, column = button.view, button.column
  if view.sortColumn == column then
    view.sortDescending = not view.sortDescending
  else
    view.sortColumn = column
    view.sortDescending = column.sortBy ~= "name"
  end
  PlaySound(SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON)
  UpdateHeaders(view)
  Refresh()
end

-- Adds the view's column headers and scrolling list, filling the window's inset.
local function CreateList(view)
  local inset = frame.Inset
  local list = CreateFrame("Frame", nil, inset)
  list:SetAllPoints()
  list:Hide()
  view.list = list

  local x = 4 + CELL_LEFT -- the scroll box starts 4px inside the inset
  for _, column in ipairs(view.columns) do
    local header = list:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    header:SetPoint("TOPLEFT", x, -8)
    header:SetWidth(column.width)
    header:SetJustifyH(column.justify or "LEFT")
    header:SetText(column.title)
    column.header = header

    if column.sortBy then
      local button = CreateFrame("Button", nil, list)
      button:SetPoint("TOPLEFT", header, "TOPLEFT", -2, 4)
      button:SetPoint("BOTTOMRIGHT", header, "BOTTOMRIGHT", 2, -4)
      button.view, button.column = view, column
      button:SetScript("OnClick", OnHeaderClick)
      local highlight = button:CreateTexture(nil, "HIGHLIGHT")
      highlight:SetAllPoints()
      highlight:SetColorTexture(1, 1, 1, 0.1)
    end
    x = x + column.width + CELL_GAP
  end
  if view.sortColumn then
    UpdateHeaders(view)
  end

  list.ScrollBox = CreateFrame("Frame", nil, list, "WowScrollBoxList")
  list.ScrollBox:SetPoint("TOPLEFT", 4, -24)
  list.ScrollBox:SetPoint("BOTTOMRIGHT", -24, 4)

  list.ScrollBar = CreateFrame("EventFrame", nil, list, "WowTrimScrollBar")
  list.ScrollBar:SetPoint("TOPLEFT", list.ScrollBox, "TOPRIGHT", 4, 0)
  list.ScrollBar:SetPoint("BOTTOMLEFT", list.ScrollBox, "BOTTOMRIGHT", 4, 0)

  local scrollView = CreateScrollBoxListLinearView()
  scrollView:SetElementExtent(ROW_HEIGHT)
  scrollView:SetElementInitializer("Button", function(row, data)
    if not row.cells then
      SetUpRow(row, view)
    end
    row.data = data
    view.FillRow(row.cells, data)
    row.Stripe:SetShown(data.index % 2 == 0)
  end)
  ScrollUtil.InitScrollBoxListWithScrollBar(list.ScrollBox, list.ScrollBar, scrollView)

  list.Empty = list:CreateFontString(nil, "ARTWORK", "GameFontDisable")
  list.Empty:SetPoint("CENTER")
end

function Refresh()
  local view = currentView
  local filter = frame.SearchBox:GetText():lower()
  local rows = view.GetRows(filter)

  frame.Summary:SetText(view.GetSummary(rows))
  view.list.Empty:SetText(filter == "" and view.emptyText or "Nothing matches your search.")
  view.list.Empty:SetShown(#rows == 0)
  view.list.ScrollBox:SetDataProvider(CreateDataProvider(rows), true)
end

local function SelectView(index)
  currentView = views[index]
  PanelTemplates_SetTab(frame, index)
  for _, view in ipairs(views) do
    view.list:SetShown(view == currentView)
  end
  frame.SearchBox.Instructions:SetText(currentView.searchHint)
  HideRowTooltip()
  Refresh()
end

local function CreateLogFrame()
  frame = CreateFrame("Frame", "TidesAuctionatorPlusLogFrame", UIParent, "ButtonFrameTemplate")
  frame:Hide()
  ButtonFrameTemplate_HidePortrait(frame)
  ButtonFrameTemplate_HideButtonBar(frame)
  frame:SetTitle("Tides Auctionator Plus")
  frame:SetSize(900, 500)
  frame:SetPoint("CENTER")
  -- Above the options window, which it can be opened from.
  frame:SetFrameStrata("DIALOG")
  frame:SetToplevel(true)
  frame:SetClampedToScreen(true)
  frame:EnableMouse(true)
  frame:SetMovable(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", frame.StartMoving)
  frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
  frame:SetScript("OnShow", Refresh)
  -- Lets Escape close it.
  table.insert(UISpecialFrames, frame:GetName())

  -- A second tooltip, so the item's own tooltip can use GameTooltip.
  detailsTooltip = CreateFrame("GameTooltip", "TidesAuctionatorPlusLogTooltip", UIParent, "GameTooltipTemplate")
  detailsTooltip:SetFrameStrata("TOOLTIP")

  frame.SearchBox = CreateFrame("EditBox", nil, frame, "SearchBoxTemplate")
  frame.SearchBox:SetSize(220, 20)
  frame.SearchBox:SetPoint("TOPLEFT", 20, -32)
  frame.SearchBox:HookScript("OnTextChanged", function()
    if frame:IsShown() then
      Refresh()
    end
  end)

  frame.Summary = frame:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
  frame.Summary:SetPoint("TOPRIGHT", -16, -36)

  -- Tabs below the window, like the auction house's.
  frame.Tabs = {}
  for index, view in ipairs(views) do
    CreateList(view)

    local tab = CreateFrame("Button", frame:GetName() .. "Tab" .. index, frame, "PanelTabButtonTemplate")
    tab:SetID(index)
    tab:SetText(view.title)
    PanelTemplates_TabResize(tab, 15, nil, 70)
    if index == 1 then
      tab:SetPoint("TOPLEFT", frame, "BOTTOMLEFT", 12, 2)
    else
      tab:SetPoint("LEFT", frame.Tabs[index - 1], "RIGHT", -15, 0)
    end
    tab:SetScript("OnClick", function()
      PlaySound(SOUNDKIT.IG_CHARACTER_INFO_TAB)
      SelectView(index)
    end)
    frame.Tabs[index] = tab
  end
  PanelTemplates_SetNumTabs(frame, #views)

  currentView = views[1]
  PanelTemplates_SetTab(frame, 1)
  views[1].list:Show()
  frame.SearchBox.Instructions:SetText(views[1].searchHint)
end

function ns.ShowLog()
  if not frame then
    CreateLogFrame()
  end
  frame:Show()
  frame:Raise()
end

function ns.ToggleLog()
  if frame and frame:IsShown() then
    frame:Hide()
  else
    ns.ShowLog()
  end
end

-- Called when a sale or return is recorded.
function ns.RefreshLog()
  if frame and frame:IsShown() then
    Refresh()
  end
end

SLASH_TIDESAUCTIONATORPLUS1 = "/tap"
SLASH_TIDESAUCTIONATORPLUS2 = "/tides"
-- /tap opens the log. /tap scan ... runs or controls full auction house scans.
SlashCmdList.TIDESAUCTIONATORPLUS = function(message)
  local command, args = message:match("^%s*(%S*)%s*(.-)%s*$")
  if command:lower() == "scan" then
    ns.ScanCommand(args:lower())
  else
    ns.ToggleLog()
  end
end
