-- The bytes waiting to be written to one language server.
--
-- The server's input is a non-blocking pipe. A write may take only part of a
-- message, or nothing at all while the server is busy, and Pragtical's
-- process API asks callers to retry later rather than give up. A message
-- abandoned half-written leaves the server reading the next message from the
-- middle of the last one, and it never recovers. So every message is framed
-- once, queued here, and written strictly in order until its last byte has
-- gone, however many ticks that takes. Only a server that accepts nothing at
-- all for a long time is reported, so the caller can restart it cleanly.

local Object = require "core.object"

---@enum lsp.outbox.FlushOutcome
local FlushOutcome = {
  ---Every queued byte has been written.
  Drained = "drained",
  ---The server is not accepting bytes right now; try again on a later tick.
  Waiting = "waiting",
  ---The server has accepted nothing for longer than the stall limit.
  Stalled = "stalled",
  ---The transport reported an error; the connection is unusable.
  WriteFailed = "write_failed",
}

-- A pipe on macOS holds at most 64 KiB, so a larger slice could never be
-- accepted whole and would only be copied again on the next attempt.
local MAX_WRITE_SLICE_BYTES = 64 * 1024

---A message framed for the wire, with what to do once it has gone.
---@class lsp.outbox.frame
---@field bytes string
---@field on_written fun()|nil

---@class lsp.outbox : core.object
---@field transport lsp.transport
---@field stall_limit_seconds number
---@field frames lsp.outbox.frame[]
---@field written_bytes_of_first_frame integer
---@field last_progress_time number|nil
local Outbox = Object:extend()

Outbox.FlushOutcome = setmetatable({}, {
  __index = FlushOutcome,
  __newindex = function() error("attempt to modify FlushOutcome", 2) end,
})

---@param transport lsp.transport
---@param stall_limit_seconds number
function Outbox:new(transport, stall_limit_seconds)
  Outbox.super.new(self)
  self.transport = transport
  self.stall_limit_seconds = stall_limit_seconds
  self.frames = {}
  self.written_bytes_of_first_frame = 0
  self.last_progress_time = nil
end

---Frames a JSON-RPC body with its header and queues it behind every message
---already waiting.
---@param body string Encoded JSON.
---@param now number Seconds, from `system.get_time()`.
---@param on_written? fun() Called once the last byte has been written.
function Outbox:enqueue_message(body, now, on_written)
  if #self.frames == 0 then
    -- Time spent idle is not time spent stalled.
    self.last_progress_time = now
  end
  self.frames[#self.frames + 1] = {
    bytes = string.format("Content-Length: %d\r\n\r\n%s", #body, body),
    on_written = on_written,
  }
end

---@return boolean
function Outbox:is_empty()
  return #self.frames == 0
end

---@param now number
---@return number
function Outbox:seconds_without_progress(now)
  if #self.frames == 0 or not self.last_progress_time then return 0 end
  return now - self.last_progress_time
end

---Writes as much as the server accepts right now, in order.
---@param now number Seconds, from `system.get_time()`.
---@return lsp.outbox.FlushOutcome outcome
---@return string|nil errmsg Set when the outcome is WriteFailed.
function Outbox:flush(now)
  while #self.frames > 0 do
    local frame = self.frames[1]
    local start = self.written_bytes_of_first_frame + 1
    local slice = frame.bytes:sub(start, start + MAX_WRITE_SLICE_BYTES - 1)

    local written, errmsg = self.transport:write(slice)
    if not written then
      return FlushOutcome.WriteFailed, errmsg or "unknown write error"
    end

    if written <= 0 then
      if self:seconds_without_progress(now) >= self.stall_limit_seconds then
        return FlushOutcome.Stalled
      end
      return FlushOutcome.Waiting
    end

    self.last_progress_time = now
    self.written_bytes_of_first_frame = self.written_bytes_of_first_frame + written

    if self.written_bytes_of_first_frame >= #frame.bytes then
      table.remove(self.frames, 1)
      self.written_bytes_of_first_frame = 0
      if frame.on_written then frame.on_written() end
    end
  end
  return FlushOutcome.Drained
end

---Forgets every queued message, for a server that is being stopped.
function Outbox:discard()
  self.frames = {}
  self.written_bytes_of_first_frame = 0
  self.last_progress_time = nil
end

return Outbox
