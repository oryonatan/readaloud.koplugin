--[[--
A headphones tab in KOReader's bottom menu: tap reads aloud or pauses, hold
opens the panel.

KOReader builds that menu from two shared tables and handles tab taps in
ConfigDialog.onShowConfigPanel, so one entry is added to the tables and taps
on it are caught.  Installed once per run; `plugin` is the open book's.
--]]

local ConfigDialog = require("ui/widget/configdialog")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")

local M = {}

local function icon(dir)
    -- Icons are found by name inside KOReader's icon folders; from any of
    -- them this climbs to the root and down again to the plugin.
    if dir:sub(1, 1) ~= "/" then dir = lfs.currentdir() .. "/" .. dir:gsub("^%./", "") end
    return string.rep("../", 16) .. dir:gsub("^/", ""):gsub("/$", "") .. "/icons/appbar.readaloud"
end

local function later(method)
    -- After the menu has closed.
    UIManager:scheduleIn(0.2, function()
        local p = ConfigDialog._readaloud
        if p and p.ui and p.ui.document then p[method](p) end
    end)
end

function M.install(plugin, dir)
    ConfigDialog._readaloud = plugin
    if ConfigDialog._readaloud_installed then return end
    ConfigDialog._readaloud_installed = true
    table.insert(require("ui/data/creoptions"), { icon = icon(dir), readaloud_tab = true, options = {} })

    local onShow = ConfigDialog.onShowConfigPanel
    ConfigDialog.onShowConfigPanel = function(self, index)
        local tab = self.config_options and self.config_options[index]
        if not (tab and tab.readaloud_tab) then return onShow(self, index) end
        -- Opening the menu shows the last tab again; that must not be ours.
        if not self.panel_index or self.panel_index == index then
            self.panel_index = 1
            return onShow(self, 1)
        end
        self:closeDialog()
        later("onReadAloudToggle")
        return true
    end

    local update = ConfigDialog.update
    ConfigDialog.update = function(self, ...)
        local r = update(self, ...)
        local items = self.config_menubar and self.config_menubar.menu_items or {}
        for i, tab in ipairs(self.config_options or {}) do
            if tab.readaloud_tab and items[i] then
                items[i].hold_callback = function()
                    self:closeDialog()
                    later("onReadAloudPanel")
                end
            end
        end
        return r
    end
end

return M
