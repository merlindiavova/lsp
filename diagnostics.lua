-- Store diagnostic messages received by an LSP.
-- @copyright Jefferson Gonzalez
-- @license MIT

local core = require "core"
local config = require "core.config"
local util = require "plugins.lsp.util"
local protocol = require "plugins.lsp.protocol"
local Timer = require "plugins.lsp.timer"

---@class lsp.diagnostics
local diagnostics = {}

---@alias lsp.diagnostics.message lsp.protocol.Diagnostic

---A diagnostic item. Each server owns its own list for the file, so one
---server's report never replaces another's; `messages` is every server's
---list merged, for readers that do not care which server found what.
---@class lsp.diagnostics.item
---@field filename string
---@field messages lsp.protocol.Diagnostic[]
---@field messages_by_server table<string, lsp.protocol.Diagnostic[]>

---@type table<integer, lsp.diagnostics.item>
diagnostics.list = {}

---@type integer
diagnostics.count = 0

---The name diagnostics are kept under when no server reported them.
diagnostics.UNNAMED_SOURCE = "<unnamed>"

-- Try to load lintplus plugin if available for diagnostics rendering
local lintplus_found, lintplus = nil, nil
if config.plugins.lintplus ~= false then
  lintplus_found, lintplus = pcall(require, "plugins.lintplus")
end
local lintplus_kinds = { "error", "warning", "info", "hint" }

---List of linplus coroutines to delay messages population
---@type table<string,lsp.timer>
local lintplus_delays = {}

---Used to set proper diagnostic type on lintplus
---@type table<integer, string>
diagnostics.lintplus_kinds = lintplus_kinds

---@type boolean
diagnostics.lintplus_found = lintplus_found

---@param a lsp.diagnostics.message
---@param b lsp.diagnostics.message
local function sort_helper(a, b)
  local a_severity = a.severity or protocol.DiagnosticSeverity.Error
  local b_severity = b.severity or protocol.DiagnosticSeverity.Error
  return a_severity < b_severity
end

---Helper to catch some trange occurances where nil is given as filename
---@param filename string|nil
---@return string | nil
local function get_absolute_path(filename)
  if not filename then
    core.error(
      "[LSP Diagnostics]: nil filename given",
      tostring(filename)
    )
    return nil
  end
  return core.project_absolute_path(filename)
end

---Get the position of diagnostics associated to a file.
---@param filename string
---@return integer | nil
function diagnostics.get_index(filename)
  ---@cast filename +nil
  filename = get_absolute_path(filename)
  if not filename then return nil end
  for index, diagnostic in ipairs(diagnostics.list) do
    if diagnostic.filename == filename then
      return index
    end
  end
  return nil
end

---Merges every server's list for a file, most severe first.
---@param messages_by_server table<string, lsp.protocol.Diagnostic[]>
---@return lsp.protocol.Diagnostic[]
local function merge_server_messages(messages_by_server)
  local server_names = {}
  for server_name in pairs(messages_by_server) do
    server_names[#server_names + 1] = server_name
  end
  -- A fixed server order keeps the merged list stable between reports.
  table.sort(server_names)

  local merged = {}
  for _, server_name in ipairs(server_names) do
    for _, message in ipairs(messages_by_server[server_name]) do
      merged[#merged + 1] = message
    end
  end
  table.sort(merged, sort_helper)
  return merged
end

---Get the diagnostics associated to a file.
---@param filename string
---@param severity? lsp.protocol.DiagnosticSeverity | integer
---@param server_name? string This server's diagnostics and those no server
---reported; all when nil.
---@return lsp.protocol.Diagnostic[] | nil
function diagnostics.get(filename, severity, server_name)
  ---@cast filename +nil
  filename = get_absolute_path(filename)
  if not filename then return nil end
  for _, diagnostic in ipairs(diagnostics.list) do
    if diagnostic.filename == filename then
      local messages = diagnostic.messages
      if server_name then
        messages = merge_server_messages({
          [server_name] = diagnostic.messages_by_server[server_name],
          [diagnostics.UNNAMED_SOURCE] =
            diagnostic.messages_by_server[diagnostics.UNNAMED_SOURCE],
        })
        if #messages == 0 then return nil end
      end
      if not severity then return messages end

      local results = {}
      for _, message in ipairs(messages) do
        if (message.severity or protocol.DiagnosticSeverity.Error) == severity then
          table.insert(results, message)
        end
      end

      return #results > 0 and results or nil
    end
  end
  return nil
end

---Replaces one server's diagnostics for a file. Other servers' diagnostics
---for the same file are kept.
---@param filename string
---@param messages lsp.protocol.Diagnostic[]
---@param server_name? string The server that reported them; when nil they are
---kept under diagnostics.UNNAMED_SOURCE.
---@return boolean
function diagnostics.add(filename, messages, server_name)
  if server_name == nil or server_name == "" then
    server_name = diagnostics.UNNAMED_SOURCE
  end
  local index = diagnostics.get_index(filename)

  ---@cast filename +nil
  filename = get_absolute_path(filename)
  if not filename then return false end

  table.sort(messages, sort_helper)

  if not index then
    diagnostics.count = diagnostics.count + 1
    table.insert(diagnostics.list, {
      filename = filename,
      messages = messages,
      messages_by_server = { [server_name] = messages },
    })
  else
    local item = diagnostics.list[index]
    item.messages_by_server[server_name] = messages
    item.messages = merge_server_messages(item.messages_by_server)
  end

  core.redraw = true
  return true
end

---Removes one server's diagnostics for a file, or every server's when no
---server is named. The file is forgotten once no server has any left.
---@param filename string
---@param server_name? string
function diagnostics.clear(filename, server_name)
  local index = diagnostics.get_index(filename)
  if not index then return end

  local item = diagnostics.list[index]
  if server_name then
    item.messages_by_server[server_name] = nil
  else
    item.messages_by_server = {}
  end

  if next(item.messages_by_server) == nil then
    table.remove(diagnostics.list, index)
    diagnostics.count = diagnostics.count - 1
  else
    item.messages = merge_server_messages(item.messages_by_server)
  end

  core.redraw = true
end

---Get the amount of diagnostics associated to a file.
---@param filename string
---@param severity? lsp.protocol.DiagnosticSeverity | integer
function diagnostics.get_messages_count(filename, severity)
  local index = diagnostics.get_index(filename)

  if not index then return 0 end

  if not severity then return #diagnostics.list[index].messages end

  local count = 0
  for _, message in ipairs(diagnostics.list[index].messages) do
    if (message.severity or protocol.DiagnosticSeverity.Error) == severity then
      count = count + 1
    end
  end

  return count
end

---@param doc core.doc
function diagnostics.lintplus_init_doc(doc)
  if lintplus_found then
    lintplus.init_doc(doc.filename, doc)
  end
end

---Remove registered diagnostics from lintplus for the given file or for
---all files if no filename is given.
---@param filename? string
---@param force boolean
function diagnostics.lintplus_clear_messages(filename, force)
  if lintplus_found then
    if
      not force and lintplus_delays[filename]
      and
      lintplus_delays[filename]:running()
    then
      return
    end
    if filename then
      lintplus.clear_messages(filename, "lsp")
    else
      for fname, _ in pairs(lintplus.messages) do
        if lintplus_delays[fname] then
          lintplus_delays[fname]:stop()
          lintplus_delays[fname] = nil
        end
        lintplus.clear_messages(fname, "lsp")
      end
    end
  end
end

---@param filename string
function diagnostics.lintplus_populate(filename)
  if lintplus_found then
    diagnostics.lintplus_clear_messages(filename, true)

    if not filename then
      for _, diagnostic in ipairs(diagnostics.list) do
        local fname = core.normalize_to_project_dir(diagnostic.filename)
        for _, message in pairs(diagnostic.messages) do
          local line, col = util.toselection(message.range)
          local text = message.message
          local kind = lintplus_kinds[message.severity or protocol.DiagnosticSeverity.Error]

          lintplus.add_message(fname, line, col, kind, text, nil, "lsp")
        end
      end
    else
      local messages = diagnostics.get(filename)
      if messages then
        for _, message in pairs(messages) do
          local line, col = util.toselection(message.range)
          local text = message.message
          local kind = lintplus_kinds[message.severity or protocol.DiagnosticSeverity.Error]

          lintplus.add_message(
            core.normalize_to_project_dir(filename),
            line, col, kind, text, nil, "lsp"
          )
        end
      end
    end
  end
end

---@param filename string
function diagnostics.lintplus_populate_delayed(filename)
  if lintplus_found then
    if not lintplus_delays[filename] then
      lintplus_delays[filename] = Timer(
        config.plugins.lsp.diagnostics_delay or 500,
        true
      )
      lintplus_delays[filename].on_timer = function()
        diagnostics.lintplus_populate(filename)
        lintplus_delays[filename] = nil
      end
      lintplus_delays[filename]:start()
    else
      lintplus_delays[filename]:reset()
      lintplus_delays[filename]:start()
    end
  end
end


return diagnostics
