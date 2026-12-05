local _, ns = ...

local THRESHOLD_VARIABLE = "TidesAuctionatorPlus_ThresholdPercent"
local MIN_THRESHOLD, MAX_THRESHOLD, THRESHOLD_STEP = 50, 300, 1

-- Adds the page under Options > AddOns. Must run after saved variables have loaded.
function ns.RegisterOptions()
  local category = Settings.RegisterVerticalLayoutCategory("Tides Auctionator Plus")

  local setting = Settings.RegisterAddOnSetting(
    category,
    THRESHOLD_VARIABLE,
    "thresholdPercent",
    TidesAuctionatorPlusDB,
    Settings.VarType.Number,
    "Vendor price threshold",
    ns.DEFAULT_THRESHOLD
  )

  local options = Settings.CreateSliderOptions(MIN_THRESHOLD, MAX_THRESHOLD, THRESHOLD_STEP)
  options:SetLabelFormatter(MinimalSliderWithSteppersMixin.Label.Right, function(value)
    return ("%d%%"):format(value)
  end)

  Settings.CreateSlider(
    category,
    setting,
    options,
    "Show a red dot on auction house results and auctions when the item's price is lower than "
      .. "this percentage of what a vendor pays for it."
  )

  -- Checked because no other addon on this client is known to use it.
  if CreateSettingsButtonInitializer then
    local addSearchTags = true
    Settings.RegisterInitializer(category, CreateSettingsButtonInitializer(
      "Sales log",
      "Open",
      function()
        ns.ShowLog()
      end,
      "Lists every sale and unsold return you've collected from the mailbox. You can also type /tap.",
      addSearchTags
    ))
  end

  Settings.SetOnValueChangedCallback(THRESHOLD_VARIABLE, function()
    ns.RefreshRows()
  end, ns)

  Settings.RegisterAddOnCategory(category)
end
