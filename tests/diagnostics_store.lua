local test = require "core.test"
local diagnostics = require "plugins.lsp.diagnostics"


local PATH = "/tmp/lsp-test/server.php"
local ERROR, WARNING = 1, 2


local function report(line, severity, message)
  return {
    range = {
      start = { line = line, character = 0 },
      ["end"] = { line = line, character = 1 },
    },
    severity = severity,
    message = message,
  }
end


local function forget_test_file()
  diagnostics.clear(PATH)
end


test.describe("lsp diagnostics store", function()
  test.it("two servers on one file keep their own reports", function()
    forget_test_file()
    diagnostics.add(PATH, { report(0, WARNING, "from phpactor") }, "phpactor")
    diagnostics.add(PATH, { report(1, ERROR, "from psalm") }, "psalm")

    local messages = diagnostics.get(PATH)
    test.equal(#messages, 2)
    test.equal(messages[1].message, "from psalm")
    test.equal(#diagnostics.get(PATH, nil, "phpactor"), 1)
    test.equal(diagnostics.get_messages_count(PATH), 2)
  end)


  test.it("a new report replaces only that server's list", function()
    forget_test_file()
    diagnostics.add(PATH, { report(0, ERROR, "first") }, "phpactor")
    diagnostics.add(PATH, { report(1, ERROR, "from psalm") }, "psalm")
    diagnostics.add(PATH, { report(2, ERROR, "second") }, "phpactor")

    local phpactor = diagnostics.get(PATH, nil, "phpactor")
    test.equal(#phpactor, 1)
    test.equal(phpactor[1].message, "second")
    test.equal(diagnostics.get(PATH, nil, "psalm")[1].message, "from psalm")
  end)


  test.it("one server clearing a file keeps the other server's reports", function()
    forget_test_file()
    diagnostics.add(PATH, { report(0, ERROR, "from phpactor") }, "phpactor")
    diagnostics.add(PATH, { report(1, ERROR, "from psalm") }, "psalm")

    diagnostics.clear(PATH, "psalm")
    local messages = diagnostics.get(PATH)
    test.equal(#messages, 1)
    test.equal(messages[1].message, "from phpactor")
    test.equal(diagnostics.get(PATH, nil, "psalm"), nil)
  end)


  test.it("the file is forgotten once no server has reports", function()
    forget_test_file()
    local files_before = diagnostics.count
    diagnostics.add(PATH, { report(0, ERROR, "from phpactor") }, "phpactor")
    diagnostics.clear(PATH, "phpactor")

    test.equal(diagnostics.get(PATH), nil)
    test.equal(diagnostics.count, files_before)
  end)


  test.it("a report without a server name goes to every server asked", function()
    forget_test_file()
    diagnostics.add(PATH, { report(0, ERROR, "anonymous") })
    diagnostics.add(PATH, { report(1, ERROR, "from psalm") }, "psalm")

    local phpactor = diagnostics.get(PATH, nil, "phpactor")
    test.equal(#phpactor, 1)
    test.equal(phpactor[1].message, "anonymous")
    test.equal(#diagnostics.get(PATH, nil, "psalm"), 2)
    test.equal(#diagnostics.get(PATH), 2)
  end)
end)
