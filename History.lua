local _, ns = ...

-- Records each auction that sells or comes back unsold, and shows a summary on tooltips.
--
-- Items are keyed by name, because the mail for a sold auction has no item ID or link.

-- TidesAuctionatorPlusDB.history: item name -> { sold, unsold, log, link, lastListing }.
--   sold, unsold: nil or { times, items }. "times" counts sales or returns and "items"
--     counts the items in them.
--   log: one event per sale or return, oldest first. Each has type ("sold" or "unsold"),
--     time, character and count. Sales also have money (what the mail paid out) and, when
--     the invoice was available, price (for all the items), deposit, cut and buyer.
--     Mails collected before version 1.5.0 are only in the counts.
--   link: the item's most recently seen link, used for its tooltip in the sales log. Saved
--     when it's posted, listed on the Auctions tab or returned, since sold mail has no link.
--   lastListing: the most recent post of the item, as { time, count, buyout, bid }. The
--     prices are for one item, and either can be nil.
-- Version 1.2.0 also saved "listed", which is no longer used.
local history

local TOOLTIP_LINES = {
  { key = "sold", label = "Times sold" },
  { key = "unsold", label = "Times returned unsold" },
}

local function GetCharacter()
  return ("%s-%s"):format(UnitName("player"), GetRealmName())
end

-- Adds a collected mail to the item's counts and log.
local function Record(mail)
  local entry = history[mail.name] or {}
  history[mail.name] = entry

  if mail.link then
    entry.link = mail.link
  end

  local stat = entry[mail.key] or { times = 0, items = 0 }
  entry[mail.key] = stat
  stat.times = stat.times + mail.times
  stat.items = stat.items + mail.items

  entry.log = entry.log or {}
  local event = entry.log[#entry.log]
  if mail.key == "unsold" and event and event.partial then
    -- The rest of a return that came back in several attachments.
    event.count = event.count + mail.items
  else
    event = {
      type = mail.key,
      time = time(),
      character = GetCharacter(),
      count = mail.items,
      price = mail.price,
      deposit = mail.deposit,
      cut = mail.cut,
      money = mail.money,
      buyer = mail.buyer,
    }
    table.insert(entry.log, event)
  end
  -- Marks a return whose other attachments are still in the mailbox.
  event.partial = mail.times == 0 or nil

  ns.RefreshLog()
end

-- The link's text includes any random suffix, such as "of the Bear".
local function GetNameFromLink(link)
  return link and link:match("%[(.-)%]")
end

function ns.RememberLink(link)
  local name = GetNameFromLink(link)
  if name and history then
    local entry = history[name] or {}
    history[name] = entry
    entry.link = link
  end
end

-- Saves the item's link and the price it was posted at. This runs when the post is sent,
-- before the server confirms it.
local function RememberListing(location, quantity, bid, buyout)
  if not location or not C_Item.DoesItemExist(location) then
    return
  end

  local link = C_Item.GetItemLink(location)
  ns.RememberLink(link)
  local entry = history[GetNameFromLink(link) or ""]
  if entry and (bid or buyout) then
    entry.lastListing = { time = time(), count = quantity, bid = bid, buyout = buyout }
  end
end

local function HookPosting()
  -- Both prices are for one item, even when several are posted.
  local function OnPostItem(location, _, quantity, bid, buyout)
    RememberListing(location, quantity, bid, buyout)
  end
  local function OnPostCommodity(location, _, quantity, unitPrice)
    RememberListing(location, quantity, nil, unitPrice)
  end

  -- The Confirm versions are used instead when the game asks for confirmation first.
  hooksecurefunc(C_AuctionHouse, "PostItem", OnPostItem)
  hooksecurefunc(C_AuctionHouse, "ConfirmPostItem", OnPostItem)
  hooksecurefunc(C_AuctionHouse, "PostCommodity", OnPostCommodity)
  hooksecurefunc(C_AuctionHouse, "ConfirmPostCommodity", OnPostCommodity)
end

--------------------------------------------------------------------------------
-- Sold and unsold auctions, counted when their mail is collected
--------------------------------------------------------------------------------

-- Turns a format such as "Auction expired: %s" into a pattern that captures the name.
local function CreateSubjectPattern(subjectFormat)
  if not subjectFormat then
    return nil
  end
  local pattern = subjectFormat:gsub("%%1%$s", "%%s")
  pattern = pattern:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
  pattern = pattern:gsub("%%%%s", "(.+)")
  return "^" .. pattern .. "$"
end

local SOLD_PATTERN = CreateSubjectPattern(AUCTION_SOLD_MAIL_SUBJECT)
local EXPIRED_PATTERN = CreateSubjectPattern(AUCTION_EXPIRED_MAIL_SUBJECT)

-- Returns the subject and money of a mail, or nil if it's from a player, since a player
-- could send a mail with the same subject.
local function GetSystemMail(index)
  local _, _, _, subject, money, _, _, _, _, _, _, canReply = GetInboxHeaderInfo(index)
  if subject and not canReply then
    return subject, money or 0
  end
end

-- "Sale Pending" mails aren't counted: they have no money, and the sale mail follows later.
local function ReadSoldMail(index)
  local subject, money = GetSystemMail(index)
  if not subject or money <= 0 then
    return nil
  end

  -- The mail window shows "bid" as the sale price, and pays out bid + deposit - cut.
  local invoiceType, name, buyer, bid, _, deposit, cut, _, _, _, count = GetInboxInvoiceInfo(index)
  if invoiceType == "seller" and name then
    return {
      key = "sold",
      name = name,
      times = 1,
      items = math.max(count or 1, 1),
      price = bid,
      deposit = deposit,
      cut = cut,
      money = money,
      buyer = buyer ~= "" and buyer or nil,
    }
  end

  -- The invoice may not have loaded yet, so fall back to the subject. This can end with
  -- the stack size, such as "Linen Cloth (20)".
  name = SOLD_PATTERN and subject:match(SOLD_PATTERN)
  if name then
    local baseName, stackSize = name:match("^(.-) %((%d+)%)$")
    return {
      key = "sold",
      name = baseName or name,
      times = 1,
      items = tonumber(stackSize) or 1,
      money = money,
    }
  end
end

-- Reads one attachment, or all of them if attachment is nil.
local function ReadExpiredMail(index, attachment)
  local subject = GetSystemMail(index)
  if not subject or not EXPIRED_PATTERN or not subject:match(EXPIRED_PATTERN) then
    return nil
  end

  local name, link
  local items, attachments = 0, 0
  for i = 1, ATTACHMENTS_MAX_RECEIVE or 16 do
    local itemName, _, _, count = GetInboxItem(index, i)
    if itemName then
      attachments = attachments + 1
      if attachment == nil or attachment == i then
        link = GetInboxItemLink(index, i)
        name = GetNameFromLink(link) or itemName
        items = items + (count or 1)
      end
    end
  end

  if name then
    -- Large stacks come back as several attachments. Count the auction with the last one.
    local isFinished = attachment == nil or attachments == 1
    return { key = "unsold", name = name, times = isFinished and 1 or 0, items = items, link = link }
  end
end

-- The mail contents being collected, recorded only once the server confirms it. Collecting
-- can fail, for example if the player's bags are full.
local take
local takeWatcher = CreateFrame("Frame")
takeWatcher:Hide()

local TAKE_TIMEOUT = 5

local function StartTake(mail)
  take = mail
  takeWatcher.elapsed = 0
  takeWatcher.wasPending = false
  takeWatcher:SetShown(mail ~= nil)
end

local function FinishTake()
  if take then
    Record(take)
    StartTake(nil)
  end
end

-- Backs up MAIL_SUCCESS, which might not fire for mails that only contain money.
takeWatcher:SetScript("OnUpdate", function(self, elapsed)
  self.elapsed = self.elapsed + elapsed
  if C_Mail.IsCommandPending() then
    self.wasPending = true
  elseif self.wasPending then
    FinishTake()
  elseif self.elapsed > TAKE_TIMEOUT then
    StartTake(nil) -- the request was never sent
  end
end)

local function HookMail()
  hooksecurefunc("TakeInboxMoney", function(index)
    StartTake(ReadSoldMail(index))
  end)
  hooksecurefunc("TakeInboxItem", function(index, attachment)
    StartTake(ReadExpiredMail(index, attachment or 1))
  end)
  hooksecurefunc("AutoLootMailItem", function(index)
    StartTake(ReadSoldMail(index) or ReadExpiredMail(index))
  end)
end

--------------------------------------------------------------------------------
-- Tooltip
--------------------------------------------------------------------------------

local function IsSecret(value)
  return issecretvalue and issecretvalue(value)
end

-- Returns the most recent sale with a known price.
local function GetLastSale(entry)
  local log = entry.log or {}
  for i = #log, 1, -1 do
    if log[i].type == "sold" and log[i].price then
      return log[i]
    end
  end
end

local function AddTooltipLines(tooltip)
  -- Skip the comparison tooltips for equipped items.
  if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip then
    return
  end

  local name, link = TooltipUtil.GetDisplayedItem(tooltip)
  if IsSecret(name) or IsSecret(link) then
    return
  end

  name = GetNameFromLink(link) or name
  local entry = name and history[name]
  if not entry then
    return
  end

  if entry.sold or entry.unsold then
    for _, line in ipairs(TOOLTIP_LINES) do
      local stat = entry[line.key]
      local text = tostring(stat and stat.times or 0)
      if stat and stat.items ~= stat.times then
        text = ("%s (%d items)"):format(text, stat.items)
      end
      tooltip:AddDoubleLine(line.label, text, 1, 0.82, 0, 1, 1, 1)
    end
  end

  -- Shows the buyout, or the starting bid on bid-only auctions.
  local listing = entry.lastListing
  if listing then
    local text = GetMoneyString(listing.buyout or listing.bid, true)
    if not listing.buyout then
      text = text .. " bid"
    end
    if listing.count > 1 then
      text = text .. " each"
    end
    text = ("%s (%s)"):format(text, date("%d %b", listing.time))
    tooltip:AddDoubleLine("Last listed for", text, 1, 0.82, 0, 1, 1, 1)
  end

  local sale = GetLastSale(entry)
  if sale then
    local text = GetMoneyString(math.floor(sale.price / sale.count + 0.5), true)
    if sale.count > 1 then
      text = text .. " each"
    end
    text = ("%s (%s)"):format(text, date("%d %b", sale.time))
    tooltip:AddDoubleLine("Last sold for", text, 1, 0.82, 0, 1, 1, 1)
  end
end

--------------------------------------------------------------------------------

local events = CreateFrame("Frame")
events:SetScript("OnEvent", function(_, event)
  if event == "MAIL_SUCCESS" then
    FinishTake()
  elseif event == "MAIL_FAILED" then
    StartTake(nil)
  end
end)

-- Must run after saved variables have loaded.
function ns.InitHistory()
  TidesAuctionatorPlusDB.history = TidesAuctionatorPlusDB.history or {}
  history = TidesAuctionatorPlusDB.history

  HookPosting()
  HookMail()
  TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, AddTooltipLines)

  events:RegisterEvent("MAIL_SUCCESS")
  events:RegisterEvent("MAIL_FAILED")
end
