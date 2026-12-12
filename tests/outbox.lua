local test = require "core.test"
local Outbox = require "plugins.lsp.outbox"

local FlushOutcome = Outbox.FlushOutcome

local STALL_LIMIT_SECONDS = 30


---Stands in for a server's input pipe. Each write takes the next answer from
---`accepts`: a byte count, 0 for "not ready", or false for a broken pipe.
---With no answers left, it takes everything offered.
---@param accepts (integer|false)[]
local function create_fake_transport(accepts)
  local transport = { received = {}, accepts = accepts }
  function transport:write(data)
    local accept = table.remove(self.accepts, 1)
    if accept == false then return nil, "broken pipe" end
    local taken = math.min(accept or #data, #data)
    self.received[#self.received + 1] = data:sub(1, taken)
    return taken
  end
  function transport:received_bytes()
    return table.concat(self.received)
  end
  return transport
end


local function frame(body)
  return ("Content-Length: %d\r\n\r\n%s"):format(#body, body)
end


test.describe("lsp outbox", function()
  test.it("a message the server takes in pieces arrives whole", function()
    local transport = create_fake_transport({ 5, 0, 7, 0, 0, 3 })
    local outbox = Outbox(transport, STALL_LIMIT_SECONDS)
    local body = ('{"method":"textDocument/didChange","text":"%s"}'):format(("x"):rep(200))
    outbox:enqueue_message(body, 0)

    local now = 0
    while outbox:flush(now) == FlushOutcome.Waiting do now = now + 0.1 end

    test.equal(transport:received_bytes(), frame(body))
    test.ok(outbox:is_empty(), "the outbox is empty once drained")
  end)


  -- The defect this module replaces: after about one second of refused
  -- writes, the old writer gave up halfway through a message and later sent
  -- it again from the start, so the server read garbage for ever after.
  test.it("a pause longer than one second resumes at the exact byte", function()
    local refusals = {}
    for _ = 1, 40 do refusals[#refusals + 1] = 0 end
    local accepts = { 10 }
    for _, refusal in ipairs(refusals) do accepts[#accepts + 1] = refusal end
    local transport = create_fake_transport(accepts)
    local outbox = Outbox(transport, STALL_LIMIT_SECONDS)
    outbox:enqueue_message('{"id":1,"method":"textDocument/documentSymbol"}', 0)
    outbox:enqueue_message('{"id":2,"method":"textDocument/definition"}', 0)

    local now = 0
    local outcome = outbox:flush(now)
    while outcome == FlushOutcome.Waiting do
      now = now + 0.1 -- forty refusals span four seconds
      outcome = outbox:flush(now)
    end

    test.equal(outcome, FlushOutcome.Drained)
    test.equal(
      transport:received_bytes(),
      frame('{"id":1,"method":"textDocument/documentSymbol"}')
        .. frame('{"id":2,"method":"textDocument/definition"}')
    )
  end)


  test.it("a message is reported written only after its last byte", function()
    local transport = create_fake_transport({ 4, 0 })
    local outbox = Outbox(transport, STALL_LIMIT_SECONDS)
    local written = 0
    outbox:enqueue_message('{"method":"initialized"}', 0, function() written = written + 1 end)

    outbox:flush(0)
    test.equal(written, 0)
    outbox:flush(1)
    test.equal(written, 1)
  end)


  test.it("a server that accepts nothing for the stall limit is reported", function()
    local accepts = {}
    for _ = 1, 100 do accepts[#accepts + 1] = 0 end
    local outbox = Outbox(create_fake_transport(accepts), STALL_LIMIT_SECONDS)
    outbox:enqueue_message('{"method":"exit"}', 100)

    test.equal(outbox:flush(100 + STALL_LIMIT_SECONDS - 1), FlushOutcome.Waiting)
    test.equal(outbox:flush(100 + STALL_LIMIT_SECONDS), FlushOutcome.Stalled)
  end)


  test.it("time spent idle does not count as a stall", function()
    local outbox = Outbox(create_fake_transport({ 0, 1000, 0 }), STALL_LIMIT_SECONDS)
    outbox:enqueue_message('{"method":"a"}', 0)
    outbox:flush(0)
    outbox:flush(1)
    test.ok(outbox:is_empty(), "first message drained")

    -- Nothing was queued between second 1 and second 500.
    outbox:enqueue_message('{"method":"b"}', 500)
    test.equal(outbox:flush(501), FlushOutcome.Waiting)
  end)


  test.it("a broken pipe is reported as a failed write", function()
    local outbox = Outbox(create_fake_transport({ false }), STALL_LIMIT_SECONDS)
    outbox:enqueue_message('{"method":"a"}', 0)
    local outcome, errmsg = outbox:flush(0)
    test.equal(outcome, FlushOutcome.WriteFailed)
    test.equal(errmsg, "broken pipe")
  end)


  test.it("a message bigger than a pipe is written in slices", function()
    local transport = create_fake_transport({})
    local outbox = Outbox(transport, STALL_LIMIT_SECONDS)
    local body = ('{"text":"%s"}'):format(("y"):rep(150 * 1024))
    outbox:enqueue_message(body, 0)

    test.equal(outbox:flush(0), FlushOutcome.Drained)
    test.equal(transport:received_bytes(), frame(body))
    for _, slice in ipairs(transport.received) do
      test.ok(#slice <= 64 * 1024, "no slice is larger than a pipe")
    end
  end)
end)
