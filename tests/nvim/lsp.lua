-- Drive typescript-language-server with Neovim's built-in LSP client, as an editor
-- would: open a valid and an invalid document from the workspace given as
-- the first argument, then check diagnostics, hover, completion and
-- formatting against the workspace.
-- nvim is a classic snap, so runs under a complain-mode AppArmor profile,
-- and snap-confine's profile denies inheriting file descriptors created
-- under that label - so `snap run typescript-language-server` silently exits when
-- given the unix socketpair nvim creates for its stdio (LP: #1849753, seen
-- on 20.04). Like the opencode snap's CLI wrapper, arm an AppArmor onexec
-- transition and re-run this script in a fresh nvim, which then runs (and
-- creates the server's socketpair) unconfined - nvim has no exec(), so the
-- original process just relays the child's output and exit code.
local attr_dir = vim.uv.fs_stat('/proc/thread-self/attr/apparmor/current')
  and '/proc/thread-self/attr/apparmor/' or '/proc/thread-self/attr/'
local f = io.open(attr_dir .. 'current')
local label = f and f:read('*a') or ''
if f then f:close() end
if label:match('^snap%.nvim%.') and label:match('%(complain%)%s*$') then
  f = assert(io.open(attr_dir .. 'exec', 'w'))
  assert(f:write('exec unconfined'))
  assert(f:close())
  local relay = function(out)
    return function(_, data)
      if data then out:write(data) end
    end
  end
  local res = vim.system({ vim.v.progpath, '--clean', '-l', arg[0], unpack(arg) }, {
    stdout = relay(io.stdout),
    stderr = relay(io.stderr),
  }):wait()
  os.exit(res.code)
end

local root = vim.fn.fnamemodify(arg[1], ':p'):gsub('/$', '')
local timeout = 120000

local function fail(msg)
  -- the server's stderr ends up in the LSP log
  local log = io.open(vim.lsp.log.get_filename())
  if log then
    io.stderr:write(log:read('*a'))
    log:close()
  end
  io.stderr:write(msg .. '\n')
  os.exit(1)
end

local function open(name)
  vim.cmd.edit(root .. '/' .. name)
  local buf = vim.api.nvim_get_current_buf()
  local id = vim.lsp.start({
    name = 'typescript-language-server',
    cmd = { 'typescript-language-server', '--stdio' },
    root_dir = root,
  })
  local client = id and vim.lsp.get_client_by_id(id)
  if not client then
    fail("could not start typescript-language-server for " .. name)
  end
  return buf, client
end

local function request(client, buf, method, params)
  local res, err = client:request_sync(method, params, timeout, buf)
  if not res or res.err then
    fail(method .. ' failed: ' .. vim.inspect(err or res))
  end
  return res.result
end

local function wait_diagnostic(buf, msg)
  local found = vim.wait(timeout, function()
    for _, d in ipairs(vim.diagnostic.get(buf)) do
      if d.message:find(msg, 1, true) then
        print('diagnostic: ' .. d.lnum + 1 .. ':' .. d.col + 1 .. ': ' .. d.message)
        return true
      end
    end
    return false
  end)
  if not found then
    fail('timed out waiting for diagnostic "' .. msg .. '": '
      .. vim.inspect(vim.diagnostic.get(buf)))
  end
end

local valid, client = open('valid.ts')
if not vim.wait(timeout, function() return client.initialized or client:is_stopped() end)
    or not client.initialized then
  fail('timed out waiting for typescript-language-server to initialize')
end

-- Hover on the greet call in valid.ts (line 5, character 0 is on "g" of greet)
local hover = request(client, valid, 'textDocument/hover', {
  textDocument = { uri = vim.uri_from_bufnr(valid) },
  position = { line = 4, character = 0 },
})
local contents = type(hover) == 'table' and hover.contents
local hover_text = type(contents) == 'table' and (contents.value or contents[1] and contents[1].value) or contents
print('hover: ' .. vim.inspect(hover_text))
if not hover_text or not tostring(hover_text):find('greet', 1, true) then
  fail('unexpected hover result: ' .. vim.inspect(hover))
end

-- the schema is only applied once loaded, so check for the violations it
-- reports before relying on it for completion
local broken = open('broken.ts')
wait_diagnostic(broken, 'expected')
if #vim.diagnostic.get(valid) ~= 0 then
  fail('unexpected diagnostics for valid.ts: ' .. vim.inspect(vim.diagnostic.get(valid)))
end

-- edit the valid document to a prefix, which should then complete to greet
vim.api.nvim_set_current_buf(valid)
vim.api.nvim_buf_set_lines(valid, 4, 5, true, { 'gre' })
local result = request(client, valid, 'textDocument/completion', {
  textDocument = { uri = vim.uri_from_bufnr(valid) },
  position = { line = 4, character = 3 },
})
local labels = {}
for _, item in ipairs(result.items or result) do
  table.insert(labels, item.label)
end
table.sort(labels)
print('completions: ' .. table.concat(labels, ' '))
if not vim.tbl_contains(labels, 'greet') then
  fail('unexpected completions: ' .. table.concat(labels, ' '))
end

-- formatting through the editor tidies up the buffer
vim.api.nvim_buf_set_lines(valid, 0, -1, true, { 'function greet(name: string) {', 'console.log(`Hello, ${name}!`);', '}', '', 'greet("World");' })
vim.lsp.buf.format({ bufnr = valid, timeout_ms = timeout })
local lines = table.concat(vim.api.nvim_buf_get_lines(valid, 0, -1, true), '\n')
print('formatted: ' .. lines)
if not lines:find('console.log', 1, true) then
  fail('unexpected formatting')
end

client:stop()
if not vim.wait(timeout, function() return client:is_stopped() end) then
  fail('typescript-language-server did not shut down')
end
os.exit(0)